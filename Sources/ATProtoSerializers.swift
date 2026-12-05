import Foundation

// MARK: - Dictionary & Type Helpers

enum ATProtoHelpers {
    static func dict(_ value: Any?) -> [String: Any] {
        value as? [String: Any] ?? [:]
    }

    static func array(_ value: Any?) -> [Any] {
        value as? [Any] ?? []
    }

    static func str(_ value: Any?, default fallback: String = "") -> String {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return fallback
    }

    static func nonEmptyStr(_ value: Any?) -> String? {
        let s = str(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    static func firstStr(_ dict: [String: Any], _ keys: [String], default fallback: String = "") -> String {
        for key in keys {
            if let s = nonEmptyStr(dict[key]) {
                return s
            }
        }
        return fallback
    }

    static func asInt(_ value: Any?, default fallback: Int = 0) -> Int {
        if let i = value as? Int { return i }
        if let i64 = value as? Int64 { return Int(i64) }
        if let d = value as? Double { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String, let i = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return i
        }
        return fallback
    }

    static func asBool(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            return ["1", "true", "yes", "y"].contains(s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return false
    }

    static func nowMs() -> Int {
        Int(Date().timeIntervalSince1970 * 1000.0)
    }

    static func utcNow() -> String {
        formatISO(Date())
    }

    private static func formatISO(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func isoToMs(_ value: Any?) -> Int {
        guard let value, !(value is NSNull) else { return 0 }
        if let n = value as? NSNumber, !(value is Bool) {
            let number = n.doubleValue
            return number < 10_000_000_000 ? Int(number * 1000.0) : Int(number)
        }
        if let date = value as? Date {
            return Int(date.timeIntervalSince1970 * 1000.0)
        }
        let text = str(value).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return 0 }
        if let number = Int64(text) {
            return number < 10_000_000_000 ? Int(number * 1000) : Int(number)
        }

        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = frac.date(from: text) {
            return Int(date.timeIntervalSince1970 * 1000.0)
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) {
            return Int(date.timeIntervalSince1970 * 1000.0)
        }
        return 0
    }

    static func isoString(_ value: Any?) -> String {
        if let date = value as? Date {
            return formatISO(date)
        }
        if let s = value as? String {
            return s
        }
        let ms = isoToMs(value)
        guard ms > 0 else { return "" }
        return formatISO(Date(timeIntervalSince1970: Double(ms) / 1000.0))
    }

    static func clampCount(_ value: Any?, default fallback: Int = 40) -> Int {
        let raw = value == nil || value is NSNull ? fallback : asInt(value, default: fallback)
        return max(1, min(ATProtoConstants.maxPageSize, raw))
    }

    static func requestCursor(_ params: [String: Any]) -> String? {
        for key in ["cursor", "next_cursor", "max_id"] {
            if let v = params[key], !(v is NSNull) {
                if let i = v as? Int, i == 0 { continue }
                let s = str(v).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return s }
            }
        }
        return nil
    }

    static func resultCursor(_ response: [String: Any]) -> String? {
        nonEmptyStr(response["cursor"])
    }

    static func statusID(uri: String, cid: String?) -> String {
        if let cid, !cid.isEmpty {
            return "\(uri)|\(cid)"
        }
        return uri
    }

    static func parseURI(_ uri: String) -> [String: String] {
        guard uri.hasPrefix("at://") else { return [:] }
        let rest = String(uri.dropFirst(5))
        let trimmed = rest.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? rest
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, !parts[0].isEmpty, !parts[1].isEmpty, !parts[2].isEmpty else {
            return [:]
        }
        return ["did": parts[0], "collection": parts[1], "rkey": parts[2]]
    }

    static func parseRef(_ value: Any?) -> [String: String] {
        guard let value, !(value is NSNull) else { return [:] }
        let text = str(value).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [:] }

        if text.contains("|") {
            let parts = text.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            let uri = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let cid = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            var result: [String: String] = ["uri": uri]
            if !cid.isEmpty { result["cid"] = cid }
            for (k, v) in parseURI(uri) { result[k] = v }
            return result
        }

        if text.hasPrefix("at://") {
            var result: [String: String] = ["uri": text]
            for (k, v) in parseURI(text) { result[k] = v }
            return result
        }

        let urlText = text.contains("://") ? text : "https://\(text)"
        if let url = URL(string: urlText),
           let host = url.host?.lowercased() {
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if host.contains("bsky.app"), parts.count >= 4, parts[0] == "profile", parts[2] == "post" {
                let handle = parts[1].hasPrefix("@") ? String(parts[1].dropFirst()) : parts[1]
                return ["handle": handle, "rkey": parts[3]]
            }
        }

        if text.contains("/") && !text.hasPrefix("@") {
            if let slashIdx = text.lastIndex(of: "/") {
                let handle = String(text[..<slashIdx])
                let rkey = String(text[text.index(after: slashIdx)...])
                if handle.contains(".") {
                    return ["handle": handle.trimmingCharacters(in: CharacterSet(charactersIn: "@")), "rkey": rkey]
                }
            }
        }

        if text.hasPrefix("@") && text.contains(".") {
            return ["handle": String(text.dropFirst())]
        }
        if text.contains(".") && !text.contains(" ") {
            return ["handle": text.trimmingCharacters(in: CharacterSet(charactersIn: "@"))]
        }
        return [:]
    }

    static func listRepoRkey(_ listURI: Any?) throws -> (repo: String, rkey: String) {
        let parsed = parseURI(str(listURI).trimmingCharacters(in: .whitespacesAndNewlines))
        guard let repo = parsed["did"], !repo.isEmpty,
              let rkey = parsed["rkey"], !rkey.isEmpty else {
            throw ATProtoError(message: "A valid list AT URI is required.")
        }
        return (repo, rkey)
    }

    static func purposeForRecord(_ value: Any?) throws -> String {
        let raw = str(value, default: "curatelist")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if raw.hasSuffix("modlist") {
            return "app.bsky.graph.defs#modlist"
        }
        if raw.hasSuffix("curatelist") {
            return "app.bsky.graph.defs#curatelist"
        }
        throw ATProtoError(message: "purpose must be modlist or curatelist.")
    }

    static func queryPurposes() -> [String] {
        ["modlist", "curatelist"]
    }

    static func chunked<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0, !items.isEmpty else { return [] }
        var result: [[T]] = []
        var index = 0
        while index < items.count {
            let end = min(index + size, items.count)
            result.append(Array(items[index..<end]))
            index = end
        }
        return result
    }

    static func profileHasIdentity(_ profile: Any?) -> Bool {
        let data = dict(profile)
        let handle = str(data["handle"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = firstStr(data, ["displayName", "display_name", "name"])
        return !handle.isEmpty && !name.isEmpty
    }

    static func convoID(from response: [String: Any]) -> String {
        let convo = dict(response["convo"])
        return str(convo["id"])
    }
}

// MARK: - Core Serializers

enum ATProtoSerializers {
    static func threadViewPost(_ thread: Any?) -> [String: Any]? {
        let data = ATProtoHelpers.dict(thread)
        let pyType = ATProtoHelpers.firstStr(data, ["$type", "py_type"])
        if pyType.contains("notFoundPost") || pyType.contains("blockedPost") {
            return nil
        }
        if let post = data["post"] as? [String: Any], ATProtoHelpers.nonEmptyStr(post["uri"]) != nil {
            return post
        }
        return ATProtoHelpers.nonEmptyStr(data["uri"]) != nil ? data : nil
    }

    static func blockedThreadSkeet(_ thread: Any?) -> [String: Any]? {
        let data = ATProtoHelpers.dict(thread)
        let pyType = ATProtoHelpers.firstStr(data, ["$type", "py_type"])
        if !pyType.contains("blockedPost") && !ATProtoHelpers.asBool(data["blocked"]) {
            return nil
        }
        guard let uri = ATProtoHelpers.nonEmptyStr(data["uri"]) else { return nil }
        let authorData = ATProtoHelpers.dict(data["author"])
        let authorDID = ATProtoHelpers.str(authorData["did"])
        var author = serializeUser(["did": authorDID], viewerDID: nil)
        author["id"] = authorDID.isEmpty ? uri : authorDID
        author["name"] = "Blocked skeet"
        author["handle"] = "blocked"
        return [
            "id": uri,
            "status_id": uri,
            "cid": NSNull(),
            "text": "",
            "link_facets": [] as [[String: Any]],
            "created_at": "",
            "author": author,
            "reply_count": 0,
            "reskeet_count": 0,
            "like_count": 0,
            "favorite_count": 0,
            "quote_count": 0,
            "bookmark_count": 0,
            "is_liked": false,
            "is_reskeeted": false,
            "is_bookmarked": false,
            "media": [] as [[String: Any]],
            "media_urls": [] as [String],
            "poll": NSNull(),
            "quoted_skeet": NSNull(),
            "reply_context": NSNull(),
            "reply_to_id": NSNull(),
            "lang": NSNull(),
            "is_reskeet": false,
            "reskeeted_by": NSNull(),
            "is_sensitive": false,
            "editable_until_ms": NSNull(),
            "is_edit_eligible": false,
            "is_blocked": true,
            "like_uri": NSNull(),
            "reskeet_uri": NSNull(),
        ]
    }

    static func serializeProfileLink(_ link: Any?) -> [String: Any] {
        let data = ATProtoHelpers.dict(link)
        return [
            "uri": ATProtoHelpers.str(data["uri"]),
            "cid": ATProtoHelpers.str(data["cid"]),
            "url": ATProtoHelpers.str(data["url"]).trimmingCharacters(in: .whitespacesAndNewlines),
            "title": ATProtoHelpers.str(data["title"]).trimmingCharacters(in: .whitespacesAndNewlines),
            "icon": ATProtoHelpers.str(data["icon"]).trimmingCharacters(in: .whitespacesAndNewlines),
        ]
    }

    static func serializeUser(
        _ account: Any?,
        viewerDID: String? = nil,
        followedBy: Bool = false,
        website: String? = nil
    ) -> [String: Any] {
        let data = ATProtoHelpers.dict(account)
        let did = ATProtoHelpers.firstStr(data, ["did", "id"])
        let handle = ATProtoHelpers.str(data["handle"])
        let displayName = ATProtoHelpers.firstStr(data, ["displayName", "display_name", "name"])
        let viewer = ATProtoHelpers.dict(data["viewer"])
        let verification = ATProtoHelpers.dict(data["verification"])
        let verifiedStatus = ATProtoHelpers.firstStr(verification, ["verifiedStatus", "verified_status"])
        let isVerified = (verifiedStatus == "valid")
            || ATProtoHelpers.asBool(data["verified"])
            || ATProtoHelpers.asBool(data["is_verified"])

        let followingValue = viewer["following"]
        let isFollowing = ((followingValue as? String)?.hasPrefix("at://") == true)
            || ATProtoHelpers.asBool(followingValue)
            || ATProtoHelpers.asBool(data["is_following"])

        let followedByValue = viewer["followedBy"] ?? viewer["followed_by"]
        let isFollowedBy = followedBy
            || ((followedByValue as? String)?.hasPrefix("at://") == true)
            || ATProtoHelpers.asBool(followedByValue)
            || ATProtoHelpers.asBool(data["is_followed_by"])

        let followingURI: Any = (followingValue as? String).flatMap { $0.isEmpty ? nil : $0 } ?? NSNull()
        let blockingURI: Any = (viewer["blocking"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? NSNull()
        let blockedByRaw = viewer["blockedBy"] ?? viewer["blocked_by"]
        let blockedByURI: Any = (blockedByRaw as? String).flatMap { $0.isEmpty ? nil : $0 } ?? NSNull()

        var websiteURL = (website ?? ATProtoHelpers.str(data["website"])).trimmingCharacters(in: .whitespacesAndNewlines)
        if !websiteURL.hasPrefix("http://") && !websiteURL.hasPrefix("https://") {
            websiteURL = ""
        }

        let profileLinks: [[String: Any]]
        if let rawLinks = data["links"] as? [Any] {
            profileLinks = rawLinks.map { serializeProfileLink($0) }
        } else {
            profileLinks = []
        }

        let cleanHandle = handle.hasPrefix("@") ? String(handle.dropFirst()) : handle
        let avatar = ATProtoHelpers.firstStr(data, ["avatar", "profile_image_url"])
        let banner = ATProtoHelpers.firstStr(data, ["banner", "profile_banner_url"])
        let bio = ATProtoHelpers.firstStr(data, ["description", "bio"])
        let pronouns = ATProtoHelpers.str(data["pronouns"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let followingCount = ATProtoHelpers.asInt(data["followsCount"] ?? data["follows_count"] ?? data["following_count"])
        let followersCount = ATProtoHelpers.asInt(data["followersCount"] ?? data["followers_count"])

        return [
            "id": did.isEmpty ? handle : did,
            "name": displayName.isEmpty ? handle : displayName,
            "handle": cleanHandle,
            "profile_image_url": avatar,
            "banner_url": banner,
            "is_verified": isVerified,
            "bio": bio,
            "pronouns": pronouns,
            "website": websiteURL,
            "profile_links": profileLinks,
            "following": followingCount,
            "followers": followersCount,
            "is_following": isFollowing,
            "is_followed_by": isFollowedBy,
            "did": did,
            "follow_uri": followingURI,
            "block_uri": blockingURI,
            "blocked_by_uri": blockedByURI,
            "viewer_did": viewerDID ?? NSNull(),
        ]
    }

    static func serializeLabel(_ label: Any?) -> [String: Any] {
        let data = ATProtoHelpers.dict(label)
        return [
            "value": ATProtoHelpers.firstStr(data, ["val", "value"]),
            "source": ATProtoHelpers.firstStr(data, ["src", "source"]),
            "uri": ATProtoHelpers.str(data["uri"]),
            "created_at": ATProtoHelpers.isoString(data["cts"] ?? data["createdAt"] ?? data["created_at"]),
        ]
    }

    static func serializeListSummary(_ item: Any?, isMember: Bool? = nil) -> [String: Any] {
        let data = ATProtoHelpers.dict(item)
        let owner = ATProtoHelpers.dict(data["creator"])
        let viewerState = ATProtoHelpers.dict(data["viewer"])
        let resolvedMember: Bool
        if let isMember {
            resolvedMember = isMember
        } else {
            let listItem = ATProtoHelpers.dict(data["listItem"] ?? data["list_item"])
            resolvedMember = ATProtoHelpers.asBool(viewerState["is_member"]) || !listItem.isEmpty
        }
        return [
            "id": ATProtoHelpers.str(data["uri"]),
            "name": ATProtoHelpers.str(data["name"]),
            "purpose": ATProtoHelpers.str(data["purpose"]),
            "description": ATProtoHelpers.str(data["description"]),
            "owner_handle": ATProtoHelpers.str(owner["handle"]),
            "is_member": resolvedMember,
        ]
    }

    static func serializeList(_ item: Any?) -> [String: Any] {
        let data = ATProtoHelpers.dict(item)
        let count = ATProtoHelpers.asInt(data["listItemCount"] ?? data["list_item_count"])
        return [
            "id": ATProtoHelpers.str(data["uri"]),
            "name": ATProtoHelpers.str(data["name"]),
            "description": ATProtoHelpers.str(data["description"]),
            "member_count": count,
            "subscriber_count": count,
            "is_private": false,
            "uri": ATProtoHelpers.str(data["uri"]),
            "cid": ATProtoHelpers.str(data["cid"]),
            "purpose": ATProtoHelpers.str(data["purpose"]),
            "avatar_url": data["avatar"] ?? NSNull(),
        ]
    }

    static func serializeMediaItem(_ item: [String: Any]) -> [String: Any] {
        let aspect = ATProtoHelpers.dict(item["aspect_ratio"] ?? item["aspectRatio"])
        let widthVal = ATProtoHelpers.asInt(aspect["width"])
        let heightVal = ATProtoHelpers.asInt(aspect["height"])
        let durationVal = ATProtoHelpers.asInt(item["duration_ms"])
        let thumb = item["thumbnail_url"] ?? item["thumb"] ?? item["thumbnail"] ?? NSNull()
        let playback = item["playback_url"] ?? item["playlist"] ?? NSNull()
        let altRaw = item["alt_text"] ?? item["alt"]
        let alt: Any = (altRaw as? String).flatMap { $0.isEmpty ? nil : $0 } ?? NSNull()
        return [
            "id": item["cid"] ?? item["id"] ?? NSNull(),
            "kind": ATProtoHelpers.nonEmptyStr(item["kind"]) ?? "photo",
            "thumbnail_url": thumb,
            "playback_url": playback,
            "alt_text": alt,
            "is_sensitive": ATProtoHelpers.asBool(item["is_sensitive"]),
            "width": widthVal > 0 ? widthVal : NSNull(),
            "height": heightVal > 0 ? heightVal : NSNull(),
            "duration_ms": durationVal > 0 ? durationVal : NSNull(),
        ]
    }

    static func mediaFromEmbed(_ embed: Any?, authorDID: String = "") -> [[String: Any]] {
        let data = ATProtoHelpers.dict(embed)
        guard !data.isEmpty else { return [] }

        let pyType = ATProtoHelpers.firstStr(data, ["$type", "py_type"])
        var media: [[String: Any]] = []

        if pyType.contains("recordWithMedia") {
            media.append(contentsOf: mediaFromEmbed(data["media"], authorDID: authorDID))
        }

        if pyType.contains("images#view") || pyType.contains("images") {
            for raw in ATProtoHelpers.array(data["images"]) {
                let img = ATProtoHelpers.dict(raw)
                var item: [String: Any] = [
                    "kind": "photo",
                    "thumbnail_url": img["thumb"] ?? img["fullsize"] ?? NSNull(),
                    "alt": img["alt"] ?? NSNull(),
                ]
                if let aspect = img["aspectRatio"] ?? img["aspect_ratio"] {
                    item["aspect_ratio"] = aspect
                }
                media.append(serializeMediaItem(item))
            }
        } else if pyType.contains("gallery") {
            for raw in ATProtoHelpers.array(data["items"]) {
                let img = ATProtoHelpers.dict(raw)
                var item: [String: Any] = [
                    "kind": "photo",
                    "thumbnail_url": img["thumbnail"] ?? img["fullsize"] ?? NSNull(),
                    "alt": img["alt"] ?? NSNull(),
                ]
                if let aspect = img["aspectRatio"] ?? img["aspect_ratio"] {
                    item["aspect_ratio"] = aspect
                }
                media.append(serializeMediaItem(item))
            }
        } else if pyType.contains("video") {
            let cid = ATProtoHelpers.nonEmptyStr(data["cid"])
            let presentation = ATProtoHelpers.str(data["presentation"])
            var thumbnail = ATProtoHelpers.nonEmptyStr(data["thumbnail"])
            if thumbnail == nil, let cid, !authorDID.isEmpty {
                thumbnail = "https://video.bsky.app/watch/\(authorDID)/\(cid)/thumbnail.jpg"
            }
            var item: [String: Any] = [
                "kind": presentation == "gif" ? "gif" : "video",
                "cid": cid ?? NSNull(),
                "thumbnail_url": thumbnail ?? NSNull(),
                "playback_url": data["playlist"] ?? NSNull(),
                "alt": data["alt"] ?? NSNull(),
            ]
            if let aspect = data["aspectRatio"] ?? data["aspect_ratio"] {
                item["aspect_ratio"] = aspect
            }
            media.append(serializeMediaItem(item))
        } else if pyType.contains("external") {
            let external = ATProtoHelpers.dict(data["external"] ?? data)
            if let thumb = external["thumb"], !(thumb is NSNull) {
                let thumbURL: Any
                if let thumbDict = thumb as? [String: Any] {
                    thumbURL = thumbDict["url"] ?? NSNull()
                } else {
                    thumbURL = thumb
                }
                media.append(serializeMediaItem([
                    "kind": "photo",
                    "thumbnail_url": thumbURL,
                    "alt": external["title"] ?? NSNull(),
                ]))
            }
        }

        return media
    }

    static func serializeLinkFacets(_ record: Any?) -> [[String: Any]] {
        let data = ATProtoHelpers.dict(record)
        var facets: [[String: Any]] = []
        for rawFacet in ATProtoHelpers.array(data["facets"]) {
            let facet = ATProtoHelpers.dict(rawFacet)
            let index = ATProtoHelpers.dict(facet["index"])
            let rawStart = index["byteStart"] ?? index["byte_start"]
            let rawEnd = index["byteEnd"] ?? index["byte_end"]
            guard rawStart != nil, rawEnd != nil else { continue }
            let start = ATProtoHelpers.asInt(rawStart, default: -1)
            let end = ATProtoHelpers.asInt(rawEnd, default: -1)
            guard start >= 0, end > start else { continue }
            for rawFeature in ATProtoHelpers.array(facet["features"]) {
                let feature = ATProtoHelpers.dict(rawFeature)
                let featureType = ATProtoHelpers.firstStr(feature, ["$type", "py_type"])
                guard featureType.contains("link") else { continue }
                guard let uri = ATProtoHelpers.nonEmptyStr(feature["uri"]) else { continue }
                facets.append(["start": start, "end": end, "url": uri])
                break
            }
        }
        return facets
    }

    static func isSensitive(_ skeetData: [String: Any]) -> Bool {
        let sensitiveValues: Set<String> = ["nsfw", "nudity", "sexual", "graphic-media", "porn", "adult"]
        var labels = ATProtoHelpers.array(skeetData["labels"])
        let record = ATProtoHelpers.dict(skeetData["record"])
        let recordLabels = record["labels"]
        if let arr = recordLabels as? [Any] {
            labels.append(contentsOf: arr)
        } else if let dictLabels = recordLabels as? [String: Any], let vals = dictLabels["values"] as? [Any] {
            labels.append(contentsOf: vals)
        }
        for raw in labels {
            let item = ATProtoHelpers.dict(raw)
            let val = ATProtoHelpers.firstStr(item, ["val", "value"]).lowercased()
            if sensitiveValues.contains(val) {
                return true
            }
        }
        return ATProtoHelpers.asBool(skeetData["sensitive"])
    }

    static func serializeQuoted(_ embed: Any?, viewerDID: String? = nil) -> [String: Any]? {
        let data = ATProtoHelpers.dict(embed)
        guard !data.isEmpty else { return nil }
        let pyType = ATProtoHelpers.firstStr(data, ["$type", "py_type"])
        if pyType.contains("recordWithMedia") {
            return serializeQuoted(data["record"], viewerDID: viewerDID)
        }
        guard pyType.contains("record#view") else { return nil }

        let recordView = ATProtoHelpers.dict(data["record"])
        let recordType = ATProtoHelpers.firstStr(recordView, ["$type", "py_type"])
        guard recordType.contains("viewRecord") else { return nil }

        let author = ATProtoHelpers.dict(recordView["author"])
        let value = ATProtoHelpers.dict(recordView["value"])
        let uri = ATProtoHelpers.str(recordView["uri"])
        let cid = ATProtoHelpers.nonEmptyStr(recordView["cid"])
        let authorDID = ATProtoHelpers.str(author["did"])
        let verification = ATProtoHelpers.dict(author["verification"])
        let verifiedStatus = ATProtoHelpers.firstStr(verification, ["verifiedStatus", "verified_status"])

        var media: [[String: Any]] = []
        for nested in ATProtoHelpers.array(recordView["embeds"]) {
            media.append(contentsOf: mediaFromEmbed(nested, authorDID: authorDID))
        }

        return [
            "id": uri,
            "status_id": ATProtoHelpers.statusID(uri: uri, cid: cid),
            "text": ATProtoHelpers.str(value["text"]),
            "link_facets": serializeLinkFacets(value),
            "author": ATProtoHelpers.firstStr(author, ["displayName", "display_name", "handle"], default: "Unknown"),
            "handle": ATProtoHelpers.firstStr(author, ["handle"], default: "unknown"),
            "username": ATProtoHelpers.firstStr(author, ["handle"], default: "unknown"),
            "author_avatar_url": ATProtoHelpers.str(author["avatar"]),
            "author_is_verified": (verifiedStatus == "valid") || ATProtoHelpers.asBool(author["verified"]),
            "created_at": ATProtoHelpers.isoString(recordView["indexedAt"] ?? recordView["indexed_at"] ?? value["createdAt"] ?? value["created_at"]),
            "media": Array(media.prefix(4)),
            "is_sensitive": isSensitive(["labels": recordView["labels"] ?? [], "record": value]),
            "viewer_did": viewerDID ?? "",
        ]
    }

    static func serializeSkeet(
        _ skeet: Any?,
        viewerDID: String? = nil,
        bookmarkedURIs: Set<String> = [],
        reason: Any? = nil
    ) -> [String: Any] {
        let data = ATProtoHelpers.dict(skeet)
        let uri = ATProtoHelpers.str(data["uri"])
        let cid = ATProtoHelpers.nonEmptyStr(data["cid"])
        let authorData = ATProtoHelpers.dict(data["author"])
        let author = serializeUser(authorData, viewerDID: viewerDID)
        let record = ATProtoHelpers.dict(data["record"])
        let viewer = ATProtoHelpers.dict(data["viewer"])
        let reasonData = ATProtoHelpers.dict(reason)
        var reskeetedBy: Any = NSNull()
        if !reasonData.isEmpty {
            let by = ATProtoHelpers.dict(reasonData["by"])
            if !by.isEmpty {
                reskeetedBy = serializeUser(by, viewerDID: viewerDID)
            }
        }

        let embed = data["embed"]
        let languages = ATProtoHelpers.array(record["langs"]).compactMap { $0 as? String }
        let reply = ATProtoHelpers.dict(record["reply"])
        let replyParent = ATProtoHelpers.dict(reply["parent"])
        let likeURI = ATProtoHelpers.nonEmptyStr(viewer["like"])
        let reskeetURI = ATProtoHelpers.nonEmptyStr(viewer["repost"])
        let authorDID = ATProtoHelpers.str(authorData["did"])
        let media = mediaFromEmbed(embed, authorDID: authorDID)
        let mediaURLs = media.compactMap { item -> String? in
            if let u = ATProtoHelpers.nonEmptyStr(item["thumbnail_url"]) { return u }
            if let u = ATProtoHelpers.nonEmptyStr(item["playback_url"]) { return u }
            return nil
        }
        let likeCount = ATProtoHelpers.asInt(data["likeCount"] ?? data["like_count"])

        return [
            "id": uri,
            "status_id": ATProtoHelpers.statusID(uri: uri, cid: cid),
            "cid": cid ?? NSNull(),
            "text": ATProtoHelpers.str(record["text"]),
            "link_facets": serializeLinkFacets(record),
            "created_at": ATProtoHelpers.isoString(record["createdAt"] ?? record["created_at"] ?? data["indexedAt"] ?? data["indexed_at"]),
            "author": author,
            "reply_count": ATProtoHelpers.asInt(data["replyCount"] ?? data["reply_count"]),
            "reskeet_count": ATProtoHelpers.asInt(data["repostCount"] ?? data["repost_count"]),
            "like_count": likeCount,
            "favorite_count": likeCount,
            "quote_count": ATProtoHelpers.asInt(data["quoteCount"] ?? data["quote_count"]),
            "bookmark_count": ATProtoHelpers.asInt(data["bookmarkCount"] ?? data["bookmark_count"]),
            "is_liked": likeURI != nil,
            "is_reskeeted": reskeetURI != nil,
            "is_bookmarked": ATProtoHelpers.asBool(viewer["bookmarked"]) || bookmarkedURIs.contains(uri),
            "media": media,
            "media_urls": mediaURLs,
            "poll": NSNull(),
            "quoted_skeet": serializeQuoted(embed, viewerDID: viewerDID) ?? NSNull(),
            "reply_context": NSNull(),
            "reply_to_id": ATProtoHelpers.nonEmptyStr(replyParent["uri"]) ?? NSNull(),
            "lang": languages.first ?? NSNull(),
            "is_reskeet": !reasonData.isEmpty,
            "reskeeted_by": reskeetedBy,
            "is_sensitive": isSensitive(data),
            "is_blocked": ATProtoHelpers.asBool(data["blocked"]),
            "editable_until_ms": NSNull(),
            "is_edit_eligible": false,
            "like_uri": likeURI ?? NSNull(),
            "reskeet_uri": reskeetURI ?? NSNull(),
        ]
    }

    static func embeddedSkeet(_ skeet: Any?, viewerDID: String? = nil) -> [String: Any]? {
        guard let skeet, !(skeet is NSNull) else { return nil }
        let serialized = serializeSkeet(skeet, viewerDID: viewerDID)
        let author = ATProtoHelpers.dict(serialized["author"])
        return [
            "id": serialized["id"] ?? "",
            "status_id": serialized["status_id"] ?? "",
            "text": serialized["text"] ?? "",
            "link_facets": serialized["link_facets"] ?? [] as [[String: Any]],
            "author": ATProtoHelpers.nonEmptyStr(author["name"]) ?? "Unknown",
            "handle": ATProtoHelpers.nonEmptyStr(author["handle"]) ?? "unknown",
            "username": ATProtoHelpers.nonEmptyStr(author["handle"]) ?? "unknown",
            "author_avatar_url": ATProtoHelpers.str(author["profile_image_url"]),
            "author_is_verified": ATProtoHelpers.asBool(author["is_verified"]),
            "created_at": serialized["created_at"] ?? "",
            "media": serialized["media"] ?? [] as [[String: Any]],
            "is_sensitive": ATProtoHelpers.asBool(serialized["is_sensitive"]),
            "viewer_did": viewerDID ?? "",
        ]
    }

    static func skeetHasSearchMedia(_ skeet: [String: Any]) -> Bool {
        for raw in ATProtoHelpers.array(skeet["media"]) {
            let item = ATProtoHelpers.dict(raw)
            let kind = ATProtoHelpers.nonEmptyStr(item["kind"]) ?? "photo"
            guard ["photo", "video", "gif"].contains(kind) else { continue }
            if ATProtoHelpers.nonEmptyStr(item["thumbnail_url"]) != nil
                || ATProtoHelpers.nonEmptyStr(item["playback_url"]) != nil {
                return true
            }
        }
        return false
    }

    static func feedItems(_ response: [String: Any]) -> [(Any, Any?)] {
        var items: [(Any, Any?)] = []
        let combined = ATProtoHelpers.array(response["feed"]) + ATProtoHelpers.array(response["posts"])
        for item in combined {
            let data = ATProtoHelpers.dict(item)
            if let post = data["post"] {
                items.append((post, data["reason"]))
            } else if ATProtoHelpers.nonEmptyStr(data["uri"]) != nil {
                items.append((item, nil))
            }
        }
        return items
    }

    static func serializeFeed(
        _ response: [String: Any],
        viewerDID: String?,
        bookmarkedURIs: Set<String>,
        filter: (([String: Any]) -> Bool)? = nil
    ) -> [String: Any] {
        var skeets: [[String: Any]] = []
        for (raw, reason) in feedItems(response) {
            let s = serializeSkeet(raw, viewerDID: viewerDID, bookmarkedURIs: bookmarkedURIs, reason: reason)
            if let filter, !filter(s) { continue }
            skeets.append(s)
        }
        return [
            "skeets": skeets,
            "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull(),
        ]
    }

    // MARK: Messages & Conversations

    static func serializeMessage(
        _ message: Any?,
        myDID: String,
        profiles: [String: Any] = [:]
    ) -> [String: Any]? {
        let data = ATProtoHelpers.dict(message)
        let pyType = ATProtoHelpers.firstStr(data, ["$type", "py_type"])
        let text: String
        let isDeleted: Bool
        if pyType.contains("deletedMessageView") {
            text = "Message deleted"
            isDeleted = true
        } else if pyType.contains("systemMessageView") {
            text = "Bluesky system message"
            isDeleted = true
        } else {
            if let textDict = data["text"] as? [String: Any] {
                text = ATProtoHelpers.str(textDict["text"])
            } else {
                text = ATProtoHelpers.str(data["text"])
            }
            isDeleted = false
        }

        let sender = ATProtoHelpers.dict(data["sender"])
        let senderDID = ATProtoHelpers.str(sender["did"])

        var reactions: [[String: Any]] = []
        for rawReaction in ATProtoHelpers.array(data["reactions"]) {
            let item = ATProtoHelpers.dict(rawReaction)
            let rSender = ATProtoHelpers.dict(item["sender"])
            let rSenderDID = ATProtoHelpers.str(rSender["did"])
            let participants = rSenderDID.isEmpty ? [] : [rSenderDID]
            let isMine = !myDID.isEmpty && participants.contains(myDID)
            reactions.append([
                "emoji": ATProtoHelpers.str(item["value"]),
                "count": ATProtoHelpers.asInt(item["count"], default: 1),
                "participants": participants,
                "sender_id": isMine ? myDID : (participants.first ?? ""),
                "is_mine": isMine,
            ])
        }

        let messageID = ATProtoHelpers.str(data["id"])
        if text.isEmpty && !isDeleted {
            return nil
        }
        let sentAt = data["sentAt"] ?? data["sent_at"]
        return [
            "id": messageID,
            "text": text,
            "conversation_id": ATProtoHelpers.firstStr(data, ["convoId", "convo_id"]),
            "sender_id": senderDID,
            "is_from_me": senderDID == myDID,
            "timestamp_ms": ATProtoHelpers.isoToMs(sentAt),
            "time": ATProtoHelpers.isoString(sentAt),
            "media": NSNull(),
            "reactions": reactions,
            "is_deleted": isDeleted,
        ]
    }

    static func serializeConversation(
        _ convo: Any?,
        myDID: String,
        profiles: [String: Any] = [:]
    ) -> [String: Any]? {
        let data = ATProtoHelpers.dict(convo)
        let convoID = ATProtoHelpers.str(data["id"])
        guard !convoID.isEmpty else { return nil }
        let members = ATProtoHelpers.array(data["members"]).map { ATProtoHelpers.dict($0) }
        let others = members.filter { ATProtoHelpers.str($0["did"]) != myDID }
        let activeMembers = others.isEmpty ? members : others
        var participants: [[String: Any]] = []
        for member in activeMembers {
            let did = ATProtoHelpers.str(member["did"])
            let profile = profiles[did] ?? member
            participants.append(serializeUser(profile, viewerDID: myDID))
        }
        let participant: [String: Any] = participants.first ?? [
            "id": myDID,
            "name": "Bluesky DM",
            "handle": "bluesky",
            "profile_image_url": "",
            "is_verified": false,
            "bio": "",
            "following": 0,
            "followers": 0,
            "is_following": false,
        ]
        let lastRaw = data["lastMessage"] ?? data["last_message"]
        let lastMessage = lastRaw != nil ? serializeMessage(lastRaw, myDID: myDID, profiles: profiles) : nil
        return [
            "id": convoID,
            "conversation_id": convoID,
            "participant": participant,
            "participants": participants,
            "is_group": members.count > 2 || ATProtoHelpers.str(data["kind"]).lowercased().contains("group"),
            "messages": lastMessage != nil ? [lastMessage!] : [] as [[String: Any]],
            "unread_count": ATProtoHelpers.asInt(data["unreadCount"] ?? data["unread_count"]),
        ]
    }

    // MARK: Notifications

    static func notificationType(_ reason: String) -> String {
        switch reason {
        case "like", "like-via-repost": return "like"
        case "repost", "repost-via-repost": return "reskeet"
        case "follow", "starterpack-joined", "contact-match": return "follow"
        case "reply": return "reply"
        default: return "mention"
        }
    }

    static func notificationMessage(reason: String, handle: String) -> String {
        let name = handle.isEmpty ? "Someone" : handle
        switch reason {
        case "like": return "\(name) liked your skeet"
        case "like-via-repost": return "\(name) liked your reskeet"
        case "repost": return "\(name) reskeeted your skeet"
        case "repost-via-repost": return "\(name) reskeeted your reskeet"
        case "follow": return "\(name) followed you"
        case "starterpack-joined": return "\(name) joined from a starter pack"
        case "mention": return "\(name) mentioned you"
        case "reply": return "\(name) replied to your skeet"
        case "quote": return "\(name) quoted your skeet"
        case "subscribed-post": return "\(name) skeeted something you follow"
        case "verified": return "\(name) was verified"
        case "unverified": return "\(name) lost verification"
        case "contact-match": return "\(name) is in your contacts"
        default: return "\(name) sent a notification"
        }
    }

    static func notificationBucket(_ value: Any?) -> String {
        let ms = ATProtoHelpers.isoToMs(value)
        if ms > 0 {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
            let formatter = DateFormatter()
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMddHH"
            return formatter.string(from: date)
        }
        let cleaned = ATProtoHelpers.str(value).filter { $0.isLetter || $0.isNumber }
        return cleaned.isEmpty ? "unknown" : String(cleaned.prefix(16))
    }

    static func notificationGroupID(kind: String, bucket: String, subject: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let sanitized = String(subject.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let suffix = sanitized.isEmpty ? "viewer" : String(sanitized.suffix(100))
        return "group|\(kind)|\(bucket)|\(suffix)"
    }

    static func notificationGroupMessage(reason: String, handles: [String]) -> String {
        let verb: String
        switch reason {
        case "like": verb = "liked your skeet"
        case "like-via-repost": verb = "liked your reskeet"
        case "repost": verb = "reskeeted your skeet"
        case "repost-via-repost": verb = "reskeeted your reskeet"
        case "follow": verb = "followed you"
        case "starterpack-joined": verb = "joined from a starter pack"
        case "contact-match": verb = "is in your contacts"
        default: verb = "sent you a notification"
        }
        var names: [String] = []
        var seen: Set<String> = []
        for raw in handles {
            let h = raw.trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
            if !h.isEmpty && !seen.contains(h) {
                seen.insert(h)
                names.append(h)
            }
        }
        if names.isEmpty { return notificationMessage(reason: reason, handle: "") }
        if names.count == 1 { return notificationMessage(reason: reason, handle: names[0]) }
        if names.count == 2 { return "\(names[0]) and \(names[1]) \(verb)" }
        return "\(names[0]), \(names[1]) and \(names.count - 2) others \(verb)"
    }

    static func notificationDay(_ timestampMs: Any?) -> String {
        let ms = ATProtoHelpers.asInt(timestampMs)
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func notificationSkeetPayloads(_ item: [String: Any]) -> [[String: Any]] {
        if let grouped = item["grouped_skeets"] as? [Any], !grouped.isEmpty {
            let payloads = grouped.map { ATProtoHelpers.dict($0) }.filter { !$0.isEmpty }
            if !payloads.isEmpty { return payloads }
        }
        let skeet = ATProtoHelpers.dict(item["skeet"])
        return skeet.isEmpty ? [] : [skeet]
    }

    static func notificationSkeetID(_ payload: [String: Any]) -> String {
        ATProtoHelpers.firstStr(payload, ["id", "status_id"])
    }

    static func notificationSubjects(_ item: [String: Any]) -> [String] {
        let payloads = notificationSkeetPayloads(item)
        if ATProtoHelpers.str(item["type"]) == "reply" {
            let context = ATProtoHelpers.dict(item["reply_context"])
            let id = ATProtoHelpers.firstStr(context, ["id", "status_id"])
            if !id.isEmpty { return [id] }
        }
        var subjects: [String] = []
        for payload in payloads {
            let subject = notificationSkeetID(payload)
            if !subject.isEmpty && !subjects.contains(subject) {
                subjects.append(subject)
            }
        }
        return subjects
    }

    static func collapseSingleActorNotifications(_ items: [[String: Any]]) -> [[String: Any]] {
        let templates: [String: (String, Int) -> String] = [
            "like": { "\($0) liked \($1) of your skeets" },
            "reskeet": { "\($0) reskeeted \($1) of your skeets" },
            "reply": { "\($0) replied to \($1) of your skeets" },
            "quote": { "\($0) quoted \($1) of your skeets" },
            "mention": { "\($0) mentioned you in \($1) skeets" },
        ]

        var groups: [String: [Int]] = [:]
        for (index, item) in items.enumerated() {
            if let fromUsers = item["from_users"] as? [Any], fromUsers.count > 1 {
                continue
            }
            let kind = ATProtoHelpers.str(item["type"])
            guard templates[kind] != nil else { continue }
            let day = notificationDay(item["timestamp_ms"])
            guard !day.isEmpty else { continue }
            let actor = ATProtoHelpers.dict(item["from_user"])
            let actorKey = ATProtoHelpers.firstStr(actor, ["did", "id", "handle"]).lowercased()
            guard !actorKey.isEmpty else { continue }
            let key = "\(kind)|\(actorKey)|\(day)"
            groups[key, default: []].append(index)
        }

        var replacements: [Int: [String: Any]] = [:]
        var removed: Set<Int> = []

        for (key, indices) in groups {
            guard indices.count >= 2 else { continue }
            let kind = String(key.split(separator: "|").first ?? "")
            guard let formatter = templates[kind] else { continue }

            var subjectsByIndex: [Int: [String]] = [:]
            var allSubjects: Set<String> = []
            for idx in indices {
                let vals = notificationSubjects(items[idx])
                if !vals.isEmpty {
                    subjectsByIndex[idx] = vals
                    allSubjects.formUnion(vals)
                }
            }
            guard allSubjects.count >= 2 else { continue }

            guard let newest = indices.max(by: {
                ATProtoHelpers.asInt(items[$0]["timestamp_ms"]) < ATProtoHelpers.asInt(items[$1]["timestamp_ms"])
            }) else { continue }

            var merged = items[newest]
            var actor = ATProtoHelpers.dict(merged["from_user"])
            let name = ATProtoHelpers.firstStr(actor, ["handle", "name"], default: "Someone")
            merged["message"] = formatter(name, allSubjects.count)
            if name != "Someone" {
                actor["handle"] = name
                merged["from_user"] = actor
                merged["from_users"] = [actor]
            }

            var sourceIDs: [String] = []
            for idx in indices {
                let ownID = ATProtoHelpers.str(items[idx]["id"])
                let existing = ATProtoHelpers.array(items[idx]["source_ids"]).map { ATProtoHelpers.str($0) }
                for candidate in ([ownID] + existing) where !candidate.isEmpty && !sourceIDs.contains(candidate) {
                    sourceIDs.append(candidate)
                }
            }
            if !sourceIDs.isEmpty {
                merged["source_ids"] = sourceIDs
            }

            var groupedSkeets: [[String: Any]] = []
            var seenSubjects: Set<String> = []
            let sortedIndices = indices.sorted {
                ATProtoHelpers.asInt(items[$0]["timestamp_ms"]) > ATProtoHelpers.asInt(items[$1]["timestamp_ms"])
            }
            for idx in sortedIndices {
                for payload in notificationSkeetPayloads(items[idx]) {
                    var subject = notificationSkeetID(payload)
                    if subject.isEmpty {
                        subject = subjectsByIndex[idx]?.first ?? ""
                    }
                    if !subject.isEmpty && seenSubjects.contains(subject) { continue }
                    groupedSkeets.append(payload)
                    if !subject.isEmpty { seenSubjects.insert(subject) }
                }
            }
            merged["grouped_skeets"] = groupedSkeets
            replacements[newest] = merged
            for idx in indices where idx != newest {
                removed.insert(idx)
            }
        }

        guard !removed.isEmpty else { return items }
        var output: [[String: Any]] = []
        for (idx, item) in items.enumerated() where !removed.contains(idx) {
            output.append(replacements[idx] ?? item)
        }
        return output
    }

    static func notificationFilterName(_ params: [String: Any]) -> String {
        let value = ATProtoHelpers.firstStr(params, ["type", "filter"], default: "all").lowercased()
        if value == "mentions" || value == "verified" { return "all" }
        let allowed: Set<String> = ["all", "people_i_follow", "replies", "follows", "post_alerts"]
        return allowed.contains(value) ? value : "all"
    }

    static func groupedNotificationKind(_ pyType: String) -> String {
        let suffix = pyType.split(separator: "#").last.map(String.init) ?? pyType
        switch suffix {
        case "likeGroup", "likeViaRepostGroup", "multiPostLikeGroup", "multiPostLikeViaRepostGroup", "generatorLikeGroup":
            return "like"
        case "repostGroup", "repostViaRepostGroup", "multiPostRepostGroup", "multiPostRepostViaRepostGroup":
            return "reskeet"
        case "followGroup", "followBackNotification", "starterPackJoinedNotification", "contactMatchNotification":
            return "follow"
        case "replyNotification":
            return "reply"
        case "quoteNotification":
            return "quote"
        default:
            return "mention"
        }
    }

    static func notificationMatchesFilter(
        typeName: String,
        reason: String,
        wanted: String,
        isFromFollowed: Bool
    ) -> Bool {
        if wanted == "all" { return true }
        if wanted == "people_i_follow" { return isFromFollowed }
        let kind = !typeName.isEmpty ? groupedNotificationKind(typeName) : notificationType(reason.lowercased())
        switch wanted {
        case "replies": return ["reply", "mention", "quote"].contains(kind)
        case "follows": return kind == "follow"
        case "post_alerts": return ["like", "reskeet"].contains(kind)
        default: return true
        }
    }

    static func groupedNotificationDIDs(_ kind: [String: Any]) -> [String] {
        var dids: [String] = []
        if let primary = ATProtoHelpers.nonEmptyStr(kind["actor"]) {
            dids.append(primary)
        }
        for raw in ATProtoHelpers.array(kind["items"]) {
            let item = ATProtoHelpers.dict(raw)
            if let actor = ATProtoHelpers.nonEmptyStr(item["actor"]) {
                dids.append(actor)
            }
        }
        if dids.isEmpty {
            let pyType = ATProtoHelpers.firstStr(kind, ["$type", "py_type"])
            let suffix = pyType.split(separator: "#").last.map(String.init) ?? pyType
            if ["replyNotification", "quoteNotification", "mentionNotification"].contains(suffix) {
                let post = ATProtoHelpers.str(kind["post"])
                if let did = ATProtoHelpers.parseURI(post)["did"], !did.isEmpty {
                    dids.append(did)
                }
            }
        }
        var unique: [String] = []
        for did in dids where !unique.contains(did) {
            unique.append(did)
        }
        return unique
    }

    static func groupedNotificationPosts(_ kind: [String: Any]) -> [String] {
        var posts: [String] = []
        if let primary = ATProtoHelpers.nonEmptyStr(kind["post"]) {
            posts.append(primary)
        }
        for raw in ATProtoHelpers.array(kind["items"]) {
            let item = ATProtoHelpers.dict(raw)
            if let post = ATProtoHelpers.nonEmptyStr(item["post"]) {
                posts.append(post)
            }
        }
        var unique: [String] = []
        for p in posts where !unique.contains(p) {
            unique.append(p)
        }
        return unique
    }

    static func groupedNotificationMessage(
        pyType: String,
        handles: [String],
        count: Int,
        postCount: Int
    ) -> String {
        let suffix = pyType.split(separator: "#").last.map(String.init) ?? pyType
        var names: [String] = []
        var seen: Set<String> = []
        for raw in handles {
            let h = raw.trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
            if !h.isEmpty && !seen.contains(h) {
                seen.insert(h)
                names.append(h)
            }
        }
        if names.isEmpty { names = ["Someone"] }

        let subject: String
        switch names.count {
        case 1: subject = names[0]
        case 2: subject = "\(names[0]) and \(names[1])"
        case 3: subject = "\(names[0]), \(names[1]) and \(names[2])"
        default: subject = "\(names[0]), \(names[1]) and \(names.count - 2) others"
        }

        if suffix == "multiPostLikeGroup" || suffix == "multiPostLikeViaRepostGroup" {
            let noun = suffix == "multiPostLikeViaRepostGroup" ? "reskeets" : "skeets"
            let singular = suffix == "multiPostLikeViaRepostGroup" ? "reskeet" : "skeet"
            let target = postCount > 1 ? "\(postCount) of your \(noun)" : "your \(singular)"
            return "\(subject) liked \(target)"
        }
        if suffix == "multiPostRepostGroup" || suffix == "multiPostRepostViaRepostGroup" {
            let noun = suffix == "multiPostRepostViaRepostGroup" ? "reskeets" : "skeets"
            let singular = suffix == "multiPostRepostViaRepostGroup" ? "reskeet" : "skeet"
            let target = postCount > 1 ? "\(postCount) of your \(noun)" : "your \(singular)"
            return "\(subject) reskeeted \(target)"
        }

        let messages: [String: String] = [
            "likeGroup": "liked your skeet",
            "likeViaRepostGroup": "liked your reskeet",
            "generatorLikeGroup": "liked your feed",
            "repostGroup": "reskeeted your skeet",
            "repostViaRepostGroup": "reskeeted your reskeet",
            "followGroup": "followed you",
            "followBackNotification": "followed you back",
            "starterPackJoinedNotification": "joined from a starter pack",
            "contactMatchNotification": "is in your contacts",
            "replyNotification": "replied to your skeet",
            "quoteNotification": "quoted your skeet",
            "mentionNotification": "mentioned you",
            "subscribedPostGroup": "skeeted something you follow",
            "verifiedNotification": "was verified",
            "unverifiedNotification": "lost verification",
        ]
        var verb = messages[suffix] ?? "sent you a notification"
        if ["likeGroup", "repostGroup", "likeViaRepostGroup", "repostViaRepostGroup"].contains(suffix) && count > names.count {
            verb = verb.replacingOccurrences(of: "your skeet", with: "\(count) of your skeets")
        }
        return "\(subject) \(verb)"
    }

    // MARK: Skylens & PLC Helpers

    static func skylensListURL(kind: String, subject: String, cursor: String?, limit: Int) -> String {
        var components = URLComponents(string: "\(ATProtoConstants.skylensBase)/api/list")!
        var items = [
            URLQueryItem(name: "type", value: kind),
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "limit", value: String(max(1, min(100, limit)))),
        ]
        if let cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        components.queryItems = items
        return components.url?.absoluteString ?? "\(ATProtoConstants.skylensBase)/api/list"
    }

    static func serializeSkylensRecord(_ record: Any?, tab: String) -> [String: Any] {
        let data = ATProtoHelpers.dict(record)
        let recordTime = ATProtoHelpers.isoString(data["time"])
        let status = ATProtoHelpers.str(data["status"])
        let did = ATProtoHelpers.str(data["did"])

        if tab == "onlists" {
            let listURI = ATProtoHelpers.str(data["list"])
            let parsed = ATProtoHelpers.parseURI(listURI)
            let ownerDID = parsed["did"] ?? did
            return [
                "kind": "list",
                "id": listURI.isEmpty ? "\(did):\(ATProtoHelpers.str(data["rkey"]))" : listURI,
                "did": ownerDID,
                "handle": "",
                "display_name": "",
                "avatar_url": "",
                "list_uri": listURI,
                "list_name": "",
                "list_purpose": "",
                "list_owner_handle": ownerDID,
                "list_description": "",
                "record_time": recordTime,
                "status": status,
                "source": "Skylens",
            ]
        }

        return [
            "kind": "account",
            "id": did,
            "did": did,
            "handle": did,
            "display_name": "",
            "avatar_url": "",
            "list_uri": "",
            "list_name": "",
            "list_purpose": "",
            "list_owner_handle": "",
            "list_description": "",
            "record_time": recordTime,
            "status": status,
            "source": "Skylens",
        ]
    }

    static func plcHandle(_ operation: Any?) -> String {
        let op = ATProtoHelpers.dict(operation)
        for raw in ATProtoHelpers.array(op["alsoKnownAs"]) {
            let text = ATProtoHelpers.str(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("at://") {
                return String(text.dropFirst(5))
            }
        }
        return ATProtoHelpers.str(op["handle"])
    }

    static func plcPDS(_ operation: Any?) -> String {
        let op = ATProtoHelpers.dict(operation)
        let services = ATProtoHelpers.dict(op["services"])
        let pds = ATProtoHelpers.dict(services["atproto_pds"])
        var endpoint = ATProtoHelpers.firstStr(pds, ["endpoint", "serviceEndpoint"])
        if endpoint.isEmpty {
            for (key, value) in services where key.hasSuffix("#atproto_pds") {
                let svc = ATProtoHelpers.dict(value)
                endpoint = ATProtoHelpers.firstStr(svc, ["endpoint", "serviceEndpoint"])
                if !endpoint.isEmpty { break }
            }
        }
        return endpoint.isEmpty ? ATProtoHelpers.str(op["service"]) : endpoint
    }

    static func currentPDSFromDoc(_ doc: Any?) -> String {
        let data = ATProtoHelpers.dict(doc)
        for raw in ATProtoHelpers.array(data["service"]) {
            let item = ATProtoHelpers.dict(raw)
            if ATProtoHelpers.str(item["id"]).hasSuffix("#atproto_pds") {
                return ATProtoHelpers.firstStr(item, ["serviceEndpoint", "endpoint"])
            }
        }
        return ""
    }

    static func uniqueHistory(_ items: [[String: String]]) -> [[String: String]] {
        let ordered = items.sorted { ATProtoHelpers.isoToMs($0["at"]) < ATProtoHelpers.isoToMs($1["at"]) }
        var result: [[String: String]] = []
        for item in ordered {
            if let last = result.last, last["value"] == item["value"] {
                continue
            }
            result.append(item)
        }
        return result
    }

    static func parsePLCAudit(_ entries: Any?) -> (handles: [[String: String]], pdses: [[String: String]], joinedAt: String) {
        var handles: [[String: String]] = []
        var pdses: [[String: String]] = []
        var joinMs = 0

        for raw in ATProtoHelpers.array(entries) {
            let item = ATProtoHelpers.dict(raw)
            if ATProtoHelpers.asBool(item["nullified"]) { continue }
            let created = ATProtoHelpers.isoString(item["createdAt"])
            let createdMs = ATProtoHelpers.isoToMs(created)
            if createdMs > 0 && (joinMs == 0 || createdMs < joinMs) {
                joinMs = createdMs
            }
            let op = item["operation"]
            let handle = plcHandle(op)
            if !handle.isEmpty { handles.append(["value": handle, "at": created]) }
            let pds = plcPDS(op)
            if !pds.isEmpty { pdses.append(["value": pds, "at": created]) }
        }
        return (uniqueHistory(handles), uniqueHistory(pdses), ATProtoHelpers.isoString(joinMs))
    }

    // MARK: Rich-Text Facet Detection (Links, Mentions, Hashtags)

    static func detectFacets(
        in text: String,
        resolveHandle: (String) async -> String?
    ) async -> [[String: Any]] {
        var facets: [[String: Any]] = []
        let utf8 = text.utf8

        func byteOffset(of stringIndex: String.Index) -> Int {
            utf8.distance(from: text.startIndex, to: stringIndex)
        }

        // 1. Links (https:// or http://)
        if let linkRegex = try? NSRegularExpression(pattern: #"https?://[^\s<>()\[\]{}"']+"#, options: []) {
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in linkRegex.matches(in: text, options: [], range: nsRange) {
                guard let range = Range(match.range, in: text) else { continue }
                var urlStr = String(text[range])
                while let last = urlStr.last, [".", ",", ";", ":", "!", "?", ")"].contains(last) {
                    if last == ")" && urlStr.filter({ $0 == "(" }).count >= urlStr.filter({ $0 == ")" }).count {
                        break
                    }
                    urlStr.removeLast()
                }
                guard !urlStr.isEmpty else { continue }
                let endIdx = text.index(range.lowerBound, offsetBy: urlStr.count)
                facets.append([
                    "index": [
                        "byteStart": byteOffset(of: range.lowerBound),
                        "byteEnd": byteOffset(of: endIdx),
                    ],
                    "features": [[
                        "$type": "app.bsky.richtext.facet#link",
                        "uri": urlStr,
                    ]],
                ])
            }
        }

        // 2. Mentions (@handle.domain)
        if let mentionRegex = try? NSRegularExpression(pattern: #"(?:^|(?<=\s|\())@([a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+)"#, options: []) {
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in mentionRegex.matches(in: text, options: [], range: nsRange) {
                guard let fullRange = Range(match.range, in: text),
                      let handleRange = Range(match.range(at: 1), in: text) else { continue }
                let handle = String(text[handleRange]).lowercased()
                if let did = await resolveHandle(handle), !did.isEmpty {
                    facets.append([
                        "index": [
                            "byteStart": byteOffset(of: fullRange.lowerBound),
                            "byteEnd": byteOffset(of: fullRange.upperBound),
                        ],
                        "features": [[
                            "$type": "app.bsky.richtext.facet#mention",
                            "did": did,
                        ]],
                    ])
                }
            }
        }

        // 3. Hashtags (#tag)
        if let tagRegex = try? NSRegularExpression(pattern: #"(?:^|(?<=\s))#([^\s\p{P}][^\s#]{0,63})"#, options: []) {
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in tagRegex.matches(in: text, options: [], range: nsRange) {
                guard let fullRange = Range(match.range, in: text),
                      let tagRange = Range(match.range(at: 1), in: text) else { continue }
                var tag = String(text[tagRange])
                while let last = tag.last, last.isPunctuation {
                    tag.removeLast()
                }
                guard !tag.isEmpty else { continue }
                let endIdx = text.index(fullRange.lowerBound, offsetBy: 1 + tag.count)
                facets.append([
                    "index": [
                        "byteStart": byteOffset(of: fullRange.lowerBound),
                        "byteEnd": byteOffset(of: endIdx),
                    ],
                    "features": [[
                        "$type": "app.bsky.richtext.facet#tag",
                        "tag": tag,
                    ]],
                ])
            }
        }

        return facets
    }
}
