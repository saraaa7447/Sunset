import Foundation

enum BridgeError: LocalizedError {
    case notRunning
    case processExited(String)
    case invalidResponse(String)
    case remote(String, code: String?)
    case timedOut(String)
    case missingScript
    case missingPython

    /// Code supplied by bridge.py, used for archive deletion markers instead of
    /// matching error text in Swift.
    var errorCode: String? {
        guard case .remote(_, let code) = self else { return nil }
        return code
    }

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "The Python bridge is not running."
        case .processExited(let detail):
            return "The Python bridge exited (\(detail))."
        case .invalidResponse(let detail):
            return "Invalid response from the Python bridge: \(detail)"
        case .remote(let detail, _):
            return detail
        case .timedOut(let method):
            if method == "create_skeet" {
                return "The ATProto service did not respond in time. Check your profile before trying again; the Skeet may have been accepted."
            }
            return "The ATProto service did not respond in time. Try again."
        case .missingScript:
            return "bridge.py was not found in the app bundle."
        case .missingPython:
            return "No Python interpreter was found for the bridge."
        }
    }
}

/// Small JSON-lines client for the bundled `bridge.py` helper. It runs in a
/// separate process so an atproto crash can't bring down the UI.
final class PythonBridge: @unchecked Sendable {
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?

    private var outputBuffer = Data()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "Sunset.PythonBridge.write")

    /// Unsolicited lines from the bridge (currently the OAuth authorization
    /// URL) arrive here instead of matching a pending request.
    var onEvent: ((String, [String: Any]) -> Void)?

    var isRunning: Bool {
        process?.isRunning ?? false
    }

    deinit {
        stop()
    }

    func start(pythonPath: String, scriptPath: String) throws {
        stop()

        guard FileManager.default.fileExists(atPath: scriptPath) else {
            throw BridgeError.missingScript
        }
        guard FileManager.default.isExecutableFile(atPath: pythonPath) else {
            throw BridgeError.missingPython
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = [scriptPath]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "PYTHONUNBUFFERED": "1",
            "PYTHONIOENCODING": "utf-8",
            "PYTHONDONTWRITEBYTECODE": "1"
        ]) { _, new in new }

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.consume(data)
        }

        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                let line = "[bridge] \(text)"
                FileHandle.standardError.write(Data(line.utf8))
                NSLog("%@", line)
            }
        }

        process.terminationHandler = { [weak self] proc in
            self?.resumePending(
                with: BridgeError.processExited("status \(proc.terminationStatus)")
            )
        }

        try process.run()

        self.process = process
        self.stdinPipe = stdin
        self.stdoutPipe = stdout
        self.stderrPipe = stderr
    }

    func stop() {
        let runningProcess = process
        process = nil
        stdinPipe = nil

        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutPipe = nil
        stderrPipe = nil

        runningProcess?.terminate()

        lock.lock()
        outputBuffer.removeAll()
        lock.unlock()

        resumePending(with: BridgeError.notRunning)
    }

    func request(
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 75
    ) async throws -> Any {
        guard let stdin = stdinPipe, let process, process.isRunning else {
            throw BridgeError.notRunning
        }

        lock.lock()
        let id = nextID
        nextID += 1
        lock.unlock()

        let payload: [String: Any] = [
            "id": id,
            "method": method,
            "params": params
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !Task.isCancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                lock.unlock()

                // Close the race where cancellation arrives between the guard
                // above and registering the continuation.
                if Task.isCancelled {
                    self.cancel(id: id)
                    return
                }

                if timeout > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.expire(id: id, method: method)
                    }
                }

                // Serialize writes so concurrent requests don't interleave JSON
                // and newlines on stdin. Write async so a big image payload doesn't block the UI.
                writeQueue.async { [weak self] in
                    guard let self else { return }

                    // The view that asked for this may be gone before the write
                    // reaches the front of the queue.
                    self.lock.lock()
                    let isPending = self.pending[id] != nil
                    self.lock.unlock()
                    guard isPending else { return }

                    do {
                        try stdin.fileHandleForWriting.write(contentsOf: data)
                        try stdin.fileHandleForWriting.write(contentsOf: Data([0x0A]))
                    } catch {
                        self.lock.lock()
                        let pendingContinuation = self.pending.removeValue(forKey: id)
                        self.lock.unlock()
                        pendingContinuation?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    private func consume(_ data: Data) {
        var lines: [Data] = []

        lock.lock()
        outputBuffer.append(data)
        while let newline = outputBuffer.firstIndex(of: 0x0A) {
            let line = outputBuffer[outputBuffer.startIndex..<newline]
            if !line.isEmpty {
                lines.append(Data(line))
            }
            outputBuffer.removeSubrange(outputBuffer.startIndex...newline)
        }
        lock.unlock()

        for line in lines {
            handle(line: line)
        }
    }

    private func handle(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return
        }

        if let event = object["event"] as? String {
            onEvent?(event, object)
            return
        }

        guard let id = object["id"] as? Int else { return }

        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()

        guard let continuation else { return }

        if let error = object["error"] as? String {
            let code = object["error_code"] as? String
            continuation.resume(throwing: BridgeError.remote(error, code: code))
        } else {
            continuation.resume(returning: object["result"] ?? NSNull())
        }
    }

    private func expire(id: Int, method: String) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()

        continuation?.resume(throwing: BridgeError.timedOut(method))
    }

    private func cancel(id: Int) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()

        continuation?.resume(throwing: CancellationError())
    }

    private func resumePending(with error: Error) {
        lock.lock()
        let continuations = Array(pending.values)
        pending.removeAll()
        lock.unlock()

        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }
}
