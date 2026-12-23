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

    /// True only when the service rejected the saved session. Network errors,
    /// timeouts, and a stopped bridge are transient and must keep the session.
    var isAuthInvalid: Bool {
        errorCode == "auth_invalid"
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
///
/// Locking note: every critical section is a small synchronous method using
/// explicit `lock()`/`unlock()`. Closure-based locking (`NSLock.withLock`,
/// or a generic helper) inside async methods hung in Swift 5.10 debug
/// builds, so don't convert these to closures.
final class PythonBridge: @unchecked Sendable {
    /// One launched helper. Swapped as a unit under `lock` so a request never
    /// sees a half-started or half-stopped process.
    private struct Running {
        let process: Process
        let stdin: Pipe
        let stdout: Pipe
        let stderr: Pipe
    }

    private var running: Running?
    private var outputBuffer = Data()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "Sunset.PythonBridge.write")

    /// Writing to the helper's stdin after it died raises SIGPIPE, whose
    /// default action kills the whole app. Ignore it so the write throws.
    private static let ignoreSIGPIPE: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    /// Unsolicited lines from the bridge (currently the OAuth authorization
    /// URL) arrive here instead of matching a pending request.
    var onEvent: ((String, [String: Any]) -> Void)?

    /// Called on a background thread when the helper exits without `stop()`,
    /// for example after a crash. Pending requests have already failed.
    var onUnexpectedExit: ((Int32) -> Void)?

    var isRunning: Bool {
        liveStdin() != nil
    }

    deinit {
        stop()
    }

    func start(pythonPath: String, scriptPath: String) throws {
        stop()
        _ = Self.ignoreSIGPIPE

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
            guard !data.isEmpty else {
                // EOF. Foundation keeps calling the handler with empty data
                // until it is removed, which spins a CPU core.
                handle.readabilityHandler = nil
                return
            }
            self?.consume(data)
        }

        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                let line = "[bridge] \(text)"
                FileHandle.standardError.write(Data(line.utf8))
                NSLog("%@", line)
            }
        }

        process.terminationHandler = { [weak self] proc in
            self?.processDidExit(proc)
        }

        try process.run()
        install(Running(process: process, stdin: stdin, stdout: stdout, stderr: stderr))
    }

    func stop() {
        if let old = takeRunning(ifProcess: nil) {
            old.stdout.fileHandleForReading.readabilityHandler = nil
            old.stderr.fileHandleForReading.readabilityHandler = nil
            if old.process.isRunning {
                old.process.terminate()
            }
        }
        resumePending(with: BridgeError.notRunning)
    }

    /// Runs for every exit. Only an exit of the current helper that `stop()`
    /// did not ask for is reported as unexpected.
    private func processDidExit(_ proc: Process) {
        // A helper replaced by stop()/start() exits later. Its pending work was
        // already failed by stop(); don't fail the new helper's requests.
        guard let exited = takeRunning(ifProcess: proc) else { return }
        resumePending(
            with: BridgeError.processExited("status \(proc.terminationStatus)")
        )
        exited.stdout.fileHandleForReading.readabilityHandler = nil
        exited.stderr.fileHandleForReading.readabilityHandler = nil
        onUnexpectedExit?(proc.terminationStatus)
    }

    func request(
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 75
    ) async throws -> Any {
        guard let stdin = liveStdin() else {
            throw BridgeError.notRunning
        }

        let id = makeRequestID()
        let payload: [String: Any] = [
            "id": id,
            "method": method,
            "params": params
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard register(continuation, id: id) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                // Close the race where cancellation arrives between the check
                // in register() and the continuation being stored.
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
                    guard self.isPending(id) else { return }

                    do {
                        try stdin.fileHandleForWriting.write(contentsOf: data)
                        try stdin.fileHandleForWriting.write(contentsOf: Data([0x0A]))
                    } catch {
                        self.takeContinuation(id)?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    private func consume(_ data: Data) {
        for line in appendOutput(data) {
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

        guard let id = object["id"] as? Int,
              let continuation = takeContinuation(id) else { return }

        if let error = object["error"] as? String {
            let code = object["error_code"] as? String
            continuation.resume(throwing: BridgeError.remote(error, code: code))
        } else {
            continuation.resume(returning: object["result"] ?? NSNull())
        }
    }

    private func expire(id: Int, method: String) {
        takeContinuation(id)?.resume(throwing: BridgeError.timedOut(method))
    }

    private func cancel(id: Int) {
        takeContinuation(id)?.resume(throwing: CancellationError())
    }

    private func resumePending(with error: Error) {
        for continuation in takeAllContinuations() {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Locked state access (synchronous, see the note on the class)

    private func install(_ new: Running) {
        lock.lock()
        defer { lock.unlock() }
        running = new
    }

    /// Removes the current helper. With a process, only when it is that one.
    private func takeRunning(ifProcess process: Process?) -> Running? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = running else { return nil }
        if let process, current.process !== process { return nil }
        running = nil
        outputBuffer.removeAll()
        return current
    }

    private func liveStdin() -> Pipe? {
        lock.lock()
        defer { lock.unlock() }
        guard let running, running.process.isRunning else { return nil }
        return running.stdin
    }

    private func makeRequestID() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }

    private func register(_ continuation: CheckedContinuation<Any, Error>, id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !Task.isCancelled else { return false }
        pending[id] = continuation
        return true
    }

    private func isPending(_ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending[id] != nil
    }

    private func takeContinuation(_ id: Int) -> CheckedContinuation<Any, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return pending.removeValue(forKey: id)
    }

    private func takeAllContinuations() -> [CheckedContinuation<Any, Error>] {
        lock.lock()
        defer { lock.unlock() }
        let all = Array(pending.values)
        pending.removeAll()
        return all
    }

    /// Appends helper output and returns every complete line.
    private func appendOutput(_ data: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        outputBuffer.append(data)
        var lines: [Data] = []
        while let newline = outputBuffer.firstIndex(of: 0x0A) {
            let line = outputBuffer[outputBuffer.startIndex..<newline]
            if !line.isEmpty {
                lines.append(Data(line))
            }
            outputBuffer.removeSubrange(outputBuffer.startIndex...newline)
        }
        return lines
    }
}
