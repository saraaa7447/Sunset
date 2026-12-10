import Foundation

extension ATProtoBridge {

    // MARK: Notifications

    func notifications(_ params: [String: Any]) async throws -> [String: Any] {
        do {
            return try await notificationsGrouped(params)
        } catch {
            return try await notificationsLegacy(params)
        }
    }

    private func notificationsGrouped(_ params: [String: Any]) async throws -> [String: Any] {
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let requestedFilter = ATProtoSerializers.notificationFilterName(params)
        let fetchCount = requestedFilter == "all" ? count : ATProtoConstants.maxPageSize
        let viewer = await viewerDID()
        let bookmarks = bookmarkedURIs()

        let response = try await client.xrpcGet(
            nsid: "app.bsky.notification.getGroupedNotifications",
            query: [("limit", String(fetchCount)), ("cursor", ATProtoHelpers.requestCursor(params))]
        )

        let groups = ATProtoHelpers.array(response["groups"]).map { ATProtoHelpers.dict($0) }
        var related: [String: [String: Any]] = [:]
        for rawView in ATProtoHelpers.array(response["relatedViews"] ?? response["related_views"]) {
            let viewData = ATProtoHelpers.dict(rawView)
            let profile = ATProtoHelpers.nonEmptyStr(viewData["handle"]) != nil
                ? viewData
                : ATProtoHelpers.dict(viewData["author"])
            if let did = ATProtoHelpers.nonEmptyStr(profile["did"]) {
                related[did] = profile
            }
        }

        var postURIs: [String] = []
        for group in groups {
            let kindData = ATProtoHelpers.dict(group["kind"])
            for uri in ATProtoSerializers.groupedNotificationPosts(kindData) where !postURIs.contains(uri) {
                postURIs.append(uri)
            }
            let pyType = ATProtoHelpers.firstStr(kindData, ["$type", "py_type"])
            if ATProtoSerializers.groupedNotificationKind(pyType) == "reply",
               let parentURI = ATProtoHelpers.nonEmptyStr(kindData["parent"]),
               !postURIs.contains(parentURI) {
                postURIs.append(parentURI)
            }
        }

        let skeets = await fetchSkeets(postURIs)
        for skeet in skeets.values {
            let author = ATProtoHelpers.dict(skeet["author"])
            let authorDID = ATProtoHelpers.firstStr(author, ["did", "id"])
            if !authorDID.isEmpty && related[authorDID] == nil {
                related[authorDID] = author
            }
        }

        var items: [[String: Any]] = []
        for data in groups {
            let kindData = ATProtoHelpers.dict(data["kind"])
            let typeName = ATProtoHelpers.firstStr(kindData, ["$type", "py_type"]).isEmpty
                ? ATProtoHelpers.firstStr(data, ["$type", "py_type"])
                : ATProtoHelpers.firstStr(kindData, ["$type", "py_type"])
            let kind = ATProtoSerializers.groupedNotificationKind(typeName)
            let posts = ATProtoSerializers.groupedNotificationPosts(kindData)

            var actors: [[String: Any]] = []
            for did in ATProtoSerializers.groupedNotificationDIDs(kindData) {
                let profile = related[did] ?? ["did": did, "handle": did, "displayName": did]
                if profile["profile_image_url"] != nil {
                    actors.append(profile)
                } else {
                    actors.append(ATProtoSerializers.serializeUser(profile, viewerDID: viewer))
                }
            }
            if actors.isEmpty {
                actors.append(ATProtoSerializers.serializeUser(
                    ["did": "", "handle": "unknown", "displayName": "Unknown account"],
                    viewerDID: viewer
                ))
            }

            let isFromFollowed = actors.contains { ATProtoHelpers.asBool($0["is_following"]) }
            guard ATProtoSerializers.notificationMatchesFilter(
                typeName: typeName,
                reason: "",
                wanted: requestedFilter,
                isFromFollowed: isFromFollowed
            ) else { continue }

            let groupID = ATProtoHelpers.str(data["id"])
            guard !groupID.isEmpty else { continue }

            let indexedAt = data["indexedAt"] ?? data["indexed_at"]
            let bucket = ATProtoSerializers.notificationBucket(indexedAt)
            let legacySubjects = posts.isEmpty ? ["viewer"] : posts
            var sourceIDs = [groupID]
            for subj in legacySubjects {
                let gid = ATProtoSerializers.notificationGroupID(kind: kind, bucket: bucket, subject: subj)
                if !sourceIDs.contains(gid) { sourceIDs.append(gid) }
            }

            let primarySubject: [String: Any]? = posts.first.flatMap { skeets[$0] }
            let primaryPayload: [String: Any]? = primarySubject.map {
                ATProtoSerializers.serializeSkeet($0, viewerDID: viewer, bookmarkedURIs: bookmarks)
            }
            var groupedPayloads: [[String: Any]] = []
            for (index, uri) in posts.enumerated() {
                if index == 0, let primaryPayload {
                    groupedPayloads.append(primaryPayload)
                } else if let s = skeets[uri] {
                    groupedPayloads.append(ATProtoSerializers.serializeSkeet(s, viewerDID: viewer, bookmarkedURIs: bookmarks))
                }
            }

            var replyText = ""
            var replyContext: [String: Any]? = nil
            if kind == "reply" {
                if let primarySubject {
                    let record = ATProtoHelpers.dict(primarySubject["record"])
                    replyText = ATProtoHelpers.firstStr(record, ["text"])
                    if replyText.isEmpty {
                        replyText = ATProtoHelpers.firstStr(primarySubject, ["text"])
                    }
                    if replyText.isEmpty, let primaryPayload {
                        replyText = ATProtoHelpers.str(primaryPayload["text"])
                    }
                }
                if let parentURI = ATProtoHelpers.nonEmptyStr(kindData["parent"]) {
                    replyContext = ATProtoSerializers.embeddedSkeet(skeets[parentURI], viewerDID: viewer)
                }
            }

            let actorCount = ATProtoHelpers.asInt(data["count"])
            items.append([
                "id": groupID,
                "from_user": actors[0],
                "from_users": actors,
                "source_ids": sourceIDs,
                "type": kind,
                "message": ATProtoSerializers.groupedNotificationMessage(
                    pyType: typeName,
                    handles: actors.map { ATProtoHelpers.str($0["handle"]) },
                    count: actorCount > 0 ? actorCount : actors.count,
                    postCount: posts.count
                ),
                "timestamp_ms": ATProtoHelpers.isoToMs(indexedAt),
                "is_read": ATProtoHelpers.asBool(data["isRead"] ?? data["is_read"]),
                "skeet": primaryPayload ?? NSNull(),
                "reply_text": replyText,
                "reply_context": replyContext ?? NSNull(),
                "grouped_skeets": groupedPayloads.count > 1 ? groupedPayloads : [] as [[String: Any]],
            ])
        }

        return [
            "notifications": ATProtoSerializers.collapseSingleActorNotifications(items),
            "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull(),
        ]
    }

    private func notificationsLegacy(_ params: [String: Any]) async throws -> [String: Any] {
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let requestedFilter = ATProtoSerializers.notificationFilterName(params)
        let fetchCount = requestedFilter == "all" ? count : ATProtoConstants.maxPageSize
        let viewer = await viewerDID()
        let bookmarks = bookmarkedURIs()

        let response = try await client.xrpcGet(
            nsid: "app.bsky.notification.listNotifications",
            query: [("limit", String(fetchCount)), ("cursor", ATProtoHelpers.requestCursor(params))]
        )
        let rawList = ATProtoHelpers.array(response["notifications"]).map { ATProtoHelpers.dict($0) }

        var urisToFetch: [String] = []
        for item in rawList {
            let kind = ATProtoSerializers.notificationType(ATProtoHelpers.str(item["reason"]))
            if ["like", "reskeet", "mention", "reply"].contains(kind),
               let subj = ATProtoHelpers.nonEmptyStr(item["reasonSubject"] ?? item["reason_subject"]) {
                urisToFetch.append(subj)
            }
            if ["mention", "reply"].contains(kind),
               let uri = ATProtoHelpers.nonEmptyStr(item["uri"]) {
                urisToFetch.append(uri)
            }
        }
        let skeets = await fetchSkeets(urisToFetch)

        var items: [[String: Any]] = []
        var groupedIndices: [String: Int] = [:]

        for data in rawList {
            let actor = ATProtoSerializers.serializeUser(data["author"], viewerDID: viewer)
            let reason = ATProtoHelpers.firstStr(data, ["reason"], default: "mention")
            guard ATProtoSerializers.notificationMatchesFilter(
                typeName: "",
                reason: reason,
                wanted: requestedFilter,
                isFromFollowed: ATProtoHelpers.asBool(actor["is_following"])
            ) else { continue }

            let kind = ATProtoSerializers.notificationType(reason)
            let indexedAt = data["indexedAt"] ?? data["indexed_at"]
            let notifID = "\(ATProtoHelpers.str(data["uri"]))|\(ATProtoHelpers.str(indexedAt))"
            let subjectURI = ATProtoHelpers.firstStr(data, ["reasonSubject", "reason_subject"])
            let postURI = ATProtoHelpers.str(data["uri"])

            var skeet: [String: Any]? = nil
            if kind == "like" || kind == "reskeet" {
                skeet = skeets[subjectURI]
            } else if kind == "mention" || kind == "reply" {
                skeet = skeets[postURI] ?? skeets[subjectURI]
            }

            let skeetPayload = skeet.map { ATProtoSerializers.serializeSkeet($0, viewerDID: viewer, bookmarkedURIs: bookmarks) }
            var replyText = ""
            var replyContext: [String: Any]? = nil
            if kind == "mention" || kind == "reply" {
                replyText = ATProtoHelpers.str(skeetPayload?["text"])
                if kind == "reply" && !subjectURI.isEmpty {
                    replyContext = ATProtoSerializers.embeddedSkeet(skeets[subjectURI], viewerDID: viewer)
                }
            }

            var groupKey: String? = nil
            var groupID = notifID
            if ["like", "reskeet", "follow"].contains(kind) {
                let groupSubject = (kind == "like" || kind == "reskeet") ? subjectURI : "viewer"
                let bucket = ATProtoSerializers.notificationBucket(indexedAt)
                groupKey = "\(kind)|\(groupSubject)|\(bucket)"
                groupID = ATProtoSerializers.notificationGroupID(kind: kind, bucket: bucket, subject: groupSubject)
            }

            if let groupKey, let existingIdx = groupedIndices[groupKey] {
                var group = items[existingIdx]
                var fromUsers = (group["from_users"] as? [[String: Any]]) ?? []
                let actorKey = ATProtoHelpers.firstStr(actor, ["id", "handle"]).lowercased()
                let knownKeys = Set(fromUsers.map { ATProtoHelpers.firstStr($0, ["id", "handle"]).lowercased() })
                if !knownKeys.contains(actorKey) {
                    fromUsers.append(actor)
                    group["from_users"] = fromUsers
                }
                var sourceIDs = (group["source_ids"] as? [String]) ?? []
                if !sourceIDs.contains(notifID) {
                    sourceIDs.append(notifID)
                    group["source_ids"] = sourceIDs
                }
                if (group["skeet"] == nil || group["skeet"] is NSNull), let skeetPayload {
                    group["skeet"] = skeetPayload
                }
                if ATProtoHelpers.str(group["reply_text"]).isEmpty && !replyText.isEmpty {
                    group["reply_text"] = replyText
                }
                if (group["reply_context"] == nil || group["reply_context"] is NSNull), let replyContext {
                    group["reply_context"] = replyContext
                }
                group["message"] = ATProtoSerializers.notificationGroupMessage(
                    reason: reason,
                    handles: fromUsers.map { ATProtoHelpers.str($0["handle"]) }
                )
                items[existingIdx] = group
                continue
            }

            let payload: [String: Any] = [
                "id": groupID,
                "from_user": actor,
                "from_users": [actor],
                "source_ids": [notifID],
                "type": kind,
                "message": ATProtoSerializers.notificationMessage(reason: reason, handle: ATProtoHelpers.str(actor["handle"])),
                "timestamp_ms": ATProtoHelpers.isoToMs(indexedAt),
                "skeet": skeetPayload ?? NSNull(),
                "reply_text": replyText,
                "reply_context": replyContext ?? NSNull(),
            ]
            if let groupKey {
                groupedIndices[groupKey] = items.count
            }
            items.append(payload)
        }

        return [
            "notifications": ATProtoSerializers.collapseSingleActorNotifications(items),
            "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull(),
        ]
    }

    // MARK: Direct Messages

    func dmConversations(_ params: [String: Any]) async throws -> [String: Any] {
        let mine = try await myDID()
        let response = try await client.xrpcGet(
            nsid: "chat.bsky.convo.listConvos",
            query: [
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 40))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ],
            useChatProxy: true
        )

        let convos = ATProtoHelpers.array(response["convos"])
        var profiles: [String: Any] = [:]
        for rawConvo in convos {
            let convo = ATProtoHelpers.dict(rawConvo)
            for rawMember in ATProtoHelpers.array(convo["members"]) + ATProtoHelpers.array(convo["participants"]) {
                let member = ATProtoHelpers.dict(rawMember)
                if let did = ATProtoHelpers.nonEmptyStr(member["did"]) {
                    profiles[did] = member["profile"] ?? member
                }
            }
            let last = ATProtoHelpers.dict(convo["lastMessage"] ?? convo["last_message"])
            let sender = ATProtoHelpers.dict(last["sender"])
            if let did = ATProtoHelpers.nonEmptyStr(sender["did"]) {
                profiles[did] = sender["profile"] ?? sender
            }
        }

        await hydrateProfileMap(&profiles)

        var conversations = convos.compactMap {
            ATProtoSerializers.serializeConversation($0, myDID: mine, profiles: profiles)
        }
        conversations.sort { a, b in
            let aMsgs = ATProtoHelpers.array(a["messages"])
            let bMsgs = ATProtoHelpers.array(b["messages"])
            let aTs = ATProtoHelpers.asInt(ATProtoHelpers.dict(aMsgs.last)["timestamp_ms"])
            let bTs = ATProtoHelpers.asInt(ATProtoHelpers.dict(bMsgs.last)["timestamp_ms"])
            return aTs > bTs
        }

        var recipients: [[String: Any]] = []
        var seen: Set<String> = []
        for convo in conversations {
            let parts = (convo["participants"] as? [[String: Any]]) ?? [ATProtoHelpers.dict(convo["participant"])]
            for participant in parts {
                let did = ATProtoHelpers.str(participant["id"])
                if !did.isEmpty && !seen.contains(did) {
                    seen.insert(did)
                    recipients.append(participant)
                }
            }
        }

        return [
            "conversations": conversations,
            "recipients": recipients,
            "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull(),
        ]
    }

    func dmHistory(_ params: [String: Any]) async throws -> [String: Any] {
        let mine = try await myDID()
        var convoID = ATProtoHelpers.firstStr(params, ["conversation_id", "convo_id"])
        let recipient = ATProtoHelpers.firstStr(params, ["user_id", "handle"])

        func resolveConversation() async throws -> String {
            guard !recipient.isEmpty else { return "" }
            let otherDID = try await resolveActor(recipient)
            let convoResp = try await client.xrpcGet(
                nsid: "chat.bsky.convo.getConvoForMembers",
                query: [("members", mine), ("members", otherDID)],
                useChatProxy: true
            )
            convoID = ATProtoHelpers.convoID(from: convoResp)
            return convoID
        }

        if convoID.isEmpty && recipient.isEmpty {
            throw ATProtoError(message: "dm_history requires a conversation_id or recipient.")
        }
        if convoID.isEmpty {
            _ = try await resolveConversation()
        }
        guard !convoID.isEmpty else {
            throw ATProtoError(message: "Couldn’t find that Bluesky conversation.")
        }

        let limit = String(ATProtoHelpers.clampCount(params["count"], default: 50))
        let cursor = ATProtoHelpers.requestCursor(params)

        let response: [String: Any]
        do {
            response = try await client.xrpcGet(
                nsid: "chat.bsky.convo.getMessages",
                query: [("convoId", convoID), ("limit", limit), ("cursor", cursor)],
                useChatProxy: true
            )
        } catch let err as ATProtoError where !recipient.isEmpty && err.isNotFound {
            let resolved = try await resolveConversation()
            guard !resolved.isEmpty else { throw err }
            response = try await client.xrpcGet(
                nsid: "chat.bsky.convo.getMessages",
                query: [("convoId", convoID), ("limit", limit), ("cursor", cursor)],
                useChatProxy: true
            )
        }

        var profiles: [String: Any] = [:]
        for rawProfile in ATProtoHelpers.array(response["relatedProfiles"] ?? response["related_profiles"]) {
            let profile = ATProtoHelpers.dict(rawProfile)
            if let did = ATProtoHelpers.nonEmptyStr(profile["did"]) {
                profiles[did] = profile
            }
        }
        await hydrateProfileMap(&profiles)

        var messages = ATProtoHelpers.array(response["messages"]).compactMap {
            ATProtoSerializers.serializeMessage($0, myDID: mine, profiles: profiles)
        }
        messages.sort { ATProtoHelpers.asInt($0["timestamp_ms"]) < ATProtoHelpers.asInt($1["timestamp_ms"]) }
        return ["messages": messages, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    func sendDM(_ params: [String: Any]) async throws -> [String: Any] {
        if let mediaList = params["media"] as? [Any], !mediaList.isEmpty {
            throw ATProtoError(message: ATProtoConstants.unsupportedDMMedia)
        }
        if let mediaDict = params["media"] as? [String: Any], !mediaDict.isEmpty {
            throw ATProtoError(message: ATProtoConstants.unsupportedDMMedia)
        }
        let text = ATProtoHelpers.str(params["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw ATProtoError(message: "Enter a message before sending.")
        }

        let mine = try await myDID()
        var convoID = ATProtoHelpers.firstStr(params, ["conversation_id", "convo_id"])
        var otherDID = ""
        let recipient = ATProtoHelpers.firstStr(params, ["user_id", "handle"])

        func resolveConversation() async throws -> String {
            guard !recipient.isEmpty else { return "" }
            otherDID = try await resolveActor(recipient)
            let convoResp = try await client.xrpcGet(
                nsid: "chat.bsky.convo.getConvoForMembers",
                query: [("members", mine), ("members", otherDID)],
                useChatProxy: true
            )
            convoID = ATProtoHelpers.convoID(from: convoResp)
            return convoID
        }

        if convoID.isEmpty && recipient.isEmpty {
            throw ATProtoError(message: "send_dm requires a recipient or conversation_id.")
        }
        if convoID.isEmpty {
            _ = try await resolveConversation()
        }
        guard !convoID.isEmpty else {
            throw ATProtoError(message: "Couldn’t open that Bluesky conversation.")
        }

        if otherDID.isEmpty {
            if let convoResp = try? await client.xrpcGet(
                nsid: "chat.bsky.convo.getConvo",
                query: [("convoId", convoID)],
                useChatProxy: true
            ) {
                let convoData = ATProtoHelpers.dict(convoResp["convo"])
                for rawMember in ATProtoHelpers.array(convoData["members"]) {
                    let did = ATProtoHelpers.str(ATProtoHelpers.dict(rawMember)["did"])
                    if !did.isEmpty && did != mine {
                        otherDID = did
                        break
                    }
                }
            }
        }

        let response: [String: Any]
        do {
            response = try await client.xrpcPost(
                nsid: "chat.bsky.convo.sendMessage",
                body: ["convoId": convoID, "message": ["text": text]],
                useChatProxy: true
            )
        } catch let err as ATProtoError where !recipient.isEmpty && err.isNotFound {
            let resolved = try await resolveConversation()
            guard !resolved.isEmpty else { throw err }
            response = try await client.xrpcPost(
                nsid: "chat.bsky.convo.sendMessage",
                body: ["convoId": convoID, "message": ["text": text]],
                useChatProxy: true
            )
        }

        let msgObj = response["message"] ?? response
        let serialized = ATProtoSerializers.serializeMessage(msgObj, myDID: mine) ?? [
            "id": "local-\(ATProtoHelpers.nowMs())",
            "text": text,
            "conversation_id": convoID,
            "sender_id": mine,
            "is_from_me": true,
            "timestamp_ms": ATProtoHelpers.nowMs(),
            "time": ATProtoHelpers.isoString(ATProtoHelpers.nowMs()),
            "media": NSNull(),
            "reactions": [] as [[String: Any]],
        ]

        var recipientUser: [String: Any]? = nil
        if !otherDID.isEmpty,
           let prof = try? await client.xrpcGet(nsid: "app.bsky.actor.getProfile", query: [("actor", otherDID)]) {
            recipientUser = ATProtoSerializers.serializeUser(prof, viewerDID: mine)
        }
        let finalUser: [String: Any]
        if let recipientUser {
            finalUser = recipientUser
        } else {
            finalUser = try await myProfile()
        }

        return [
            "message": serialized,
            "conversation_id": convoID,
            "user": finalUser,
        ]
    }

    func deleteDM(_ params: [String: Any]) async throws -> [String: Any] {
        let convoID = ATProtoHelpers.firstStr(params, ["conversation_id", "convo_id"])
        let messageID = ATProtoHelpers.firstStr(params, ["message_id", "id"])
        guard !convoID.isEmpty, !messageID.isEmpty else {
            throw ATProtoError(message: "delete_dm requires a conversation_id and message_id.")
        }
        _ = try await client.xrpcPost(
            nsid: "chat.bsky.convo.deleteMessageForSelf",
            body: ["convoId": convoID, "messageId": messageID],
            useChatProxy: true
        )
        return ["ok": true, "id": messageID]
    }

    func dmReaction(_ params: [String: Any]) async throws -> [String: Any] {
        let convoID = ATProtoHelpers.firstStr(params, ["conversation_id", "convo_id"])
        let messageID = ATProtoHelpers.firstStr(params, ["message_id", "id"])
        let emoji = ATProtoHelpers.firstStr(params, ["emoji", "value"])
        guard !convoID.isEmpty, !messageID.isEmpty, !emoji.isEmpty else {
            throw ATProtoError(message: "dm_reaction requires a conversation_id, message_id, and emoji.")
        }
        let body: [String: Any] = ["convoId": convoID, "messageId": messageID, "value": emoji]
        let isRemove = ATProtoHelpers.asBool(params["remove"]) || ATProtoHelpers.str(params["action"]).lowercased() == "remove"
        let nsid = isRemove ? "chat.bsky.convo.removeReaction" : "chat.bsky.convo.addReaction"
        let response = try await client.xrpcPost(nsid: nsid, body: body, useChatProxy: true)
        let mine = try await myDID()
        let serialized = response["message"].flatMap { ATProtoSerializers.serializeMessage($0, myDID: mine) }
        return ["message": serialized ?? NSNull(), "ok": true]
    }

    // MARK: Likes, Reskeets, Bookmarks, Follows, Blocks

    func like(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let viewer = await viewerDID()
        let (uri, cid, _) = try await resolveSkeet(skeetID, fallbackDID: viewer)
        guard let cid, !cid.isEmpty else {
            throw ATProtoError(message: "Couldn’t like this skeet because Bluesky did not return its CID.")
        }
        let repo = try await myDID()
        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": repo,
                "collection": "app.bsky.feed.like",
                "record": [
                    "$type": "app.bsky.feed.like",
                    "subject": ["uri": uri, "cid": cid],
                    "createdAt": ATProtoHelpers.utcNow(),
                ],
            ]
        )
        let likeURI = ATProtoHelpers.str(response["uri"])
        return ["ok": true, "uri": likeURI, "like_uri": likeURI]
    }

    func unlike(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let parsed = ATProtoHelpers.parseRef(skeetID)
        var likeURI = ATProtoHelpers.nonEmptyStr(params["like_uri"]) ?? parsed["uri"] ?? ""
        if !likeURI.contains("app.bsky.feed.like") {
            let viewer = await viewerDID()
            let (_, _, skeet) = try await resolveSkeet(skeetID, fallbackDID: viewer)
            likeURI = ATProtoHelpers.str(ATProtoHelpers.dict(skeet["viewer"])["like"])
        }
        guard !likeURI.isEmpty else {
            throw ATProtoError(message: "Couldn’t find the like record to remove.")
        }
        let parts = ATProtoHelpers.parseURI(likeURI)
        guard let repo = parts["did"], let rkey = parts["rkey"] else {
            throw ATProtoError(message: "Couldn’t find the like record to remove.")
        }
        _ = try await client.xrpcPost(
            nsid: "com.atproto.repo.deleteRecord",
            body: ["repo": repo, "collection": "app.bsky.feed.like", "rkey": rkey]
        )
        return ["ok": true]
    }

    func reskeet(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let viewer = await viewerDID()
        let (uri, cid, _) = try await resolveSkeet(skeetID, fallbackDID: viewer)
        guard let cid, !cid.isEmpty else {
            throw ATProtoError(message: "Couldn’t reskeet this skeet because Bluesky did not return its CID.")
        }
        let repo = try await myDID()
        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": repo,
                "collection": "app.bsky.feed.repost",
                "record": [
                    "$type": "app.bsky.feed.repost",
                    "subject": ["uri": uri, "cid": cid],
                    "createdAt": ATProtoHelpers.utcNow(),
                ],
            ]
        )
        let reskeetURI = ATProtoHelpers.str(response["uri"])
        return ["ok": true, "uri": reskeetURI, "reskeet_uri": reskeetURI]
    }

    func unreskeet(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let parsed = ATProtoHelpers.parseRef(skeetID)
        var reskeetURI = ATProtoHelpers.nonEmptyStr(params["reskeet_uri"]) ?? parsed["uri"] ?? ""
        if !reskeetURI.contains("app.bsky.feed.repost") {
            let viewer = await viewerDID()
            let (_, _, skeet) = try await resolveSkeet(skeetID, fallbackDID: viewer)
            reskeetURI = ATProtoHelpers.str(ATProtoHelpers.dict(skeet["viewer"])["repost"])
        }
        guard !reskeetURI.isEmpty else {
            throw ATProtoError(message: "Couldn’t find the reskeet record to remove.")
        }
        let parts = ATProtoHelpers.parseURI(reskeetURI)
        guard let repo = parts["did"], let rkey = parts["rkey"] else {
            throw ATProtoError(message: "Couldn’t find the reskeet record to remove.")
        }
        _ = try await client.xrpcPost(
            nsid: "com.atproto.repo.deleteRecord",
            body: ["repo": repo, "collection": "app.bsky.feed.repost", "rkey": rkey]
        )
        return ["ok": true]
    }

    func bookmark(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let viewer = await viewerDID()
        let (uri, cid, _) = try await resolveSkeet(skeetID, fallbackDID: viewer)
        var serverOK = true
        do {
            _ = try await client.xrpcPost(
                nsid: "app.bsky.bookmark.createBookmark",
                body: ["uri": uri, "cid": cid ?? ""]
            )
        } catch let err as ATProtoError where err.isMethodNotFound {
            serverOK = false
        }
        var bookmarks = ATProtoStorage.loadLocalBookmarks()
        let reference = ATProtoHelpers.statusID(uri: uri, cid: cid)
        for val in [uri, reference] where !bookmarks.contains(val) {
            bookmarks.append(val)
        }
        ATProtoStorage.saveLocalBookmarks(bookmarks)
        return ["ok": true, "used_server": serverOK, "status_id": reference]
    }

    func unbookmark(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let parsed = ATProtoHelpers.parseRef(skeetID)
        let uri = parsed["uri"] ?? skeetID
        let cid = parsed["cid"]
        var serverOK = true
        do {
            _ = try await client.xrpcPost(
                nsid: "app.bsky.bookmark.deleteBookmark",
                body: ["uri": uri]
            )
        } catch let err as ATProtoError where err.isMethodNotFound {
            serverOK = false
        }
        let bookmarks = ATProtoStorage.loadLocalBookmarks()
        let reference = ATProtoHelpers.statusID(uri: uri, cid: cid)
        var removable: Set<String> = [uri, reference]
        if let cid { removable.insert("\(uri)|\(cid)") }
        ATProtoStorage.saveLocalBookmarks(bookmarks.filter { !removable.contains($0) })
        return ["ok": true, "used_server": serverOK]
    }

    func follow(_ params: [String: Any]) async throws -> [String: Any] {
        let target = ATProtoHelpers.firstStr(params, ["user_id", "handle"])
        let did = try await resolveActor(target)
        let repo = try await myDID()
        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": repo,
                "collection": "app.bsky.graph.follow",
                "record": [
                    "$type": "app.bsky.graph.follow",
                    "subject": did,
                    "createdAt": ATProtoHelpers.utcNow(),
                ],
            ]
        )
        return ["ok": true, "uri": ATProtoHelpers.str(response["uri"])]
    }

    func unfollow(_ params: [String: Any]) async throws -> [String: Any] {
        let target = ATProtoHelpers.firstStr(params, ["user_id", "handle"])
        let did = try await resolveActor(target)
        let mine = try await myDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.graph.getRelationships",
            query: [("actor", mine), ("others", did)]
        )
        var followURI = ""
        for raw in ATProtoHelpers.array(response["relationships"]) {
            if let candidate = ATProtoHelpers.nonEmptyStr(ATProtoHelpers.dict(raw)["following"]) {
                followURI = candidate
                break
            }
        }
        guard !followURI.isEmpty, let rkey = ATProtoHelpers.parseURI(followURI)["rkey"] else {
            throw ATProtoError(message: "Couldn’t find the follow record to remove.")
        }
        _ = try await client.xrpcPost(
            nsid: "com.atproto.repo.deleteRecord",
            body: ["repo": mine, "collection": "app.bsky.graph.follow", "rkey": rkey]
        )
        return ["ok": true]
    }

    func block(_ params: [String: Any]) async throws -> [String: Any] {
        let didText = ATProtoHelpers.firstStr(params, ["did", "user_id", "handle"])
        guard !didText.isEmpty else {
            throw ATProtoError(message: "block requires a target did.")
        }
        let targetDID = try await resolveActor(didText)
        let repo = try await myDID()

        if let relResp = try? await client.xrpcGet(
            nsid: "app.bsky.graph.getRelationships",
            query: [("actor", repo), ("others", targetDID)]
        ) {
            for raw in ATProtoHelpers.array(relResp["relationships"]) {
                if ATProtoHelpers.nonEmptyStr(ATProtoHelpers.dict(raw)["blocking"]) != nil {
                    return ["ok": true, "already_blocked": true, "did": targetDID]
                }
            }
        }

        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": repo,
                "collection": "app.bsky.graph.block",
                "record": [
                    "$type": "app.bsky.graph.block",
                    "subject": targetDID,
                    "createdAt": ATProtoHelpers.utcNow(),
                ],
            ]
        )
        return [
            "ok": true,
            "uri": ATProtoHelpers.str(response["uri"]),
            "cid": ATProtoHelpers.str(response["cid"]),
            "did": targetDID,
        ]
    }

    // MARK: Creating & Deleting Skeets

    private func validateMedia(_ media: Any?, poll: Any?) throws -> [[String: Any]] {
        if let poll, !(poll is NSNull) {
            if let d = poll as? [String: Any], !d.isEmpty { throw ATProtoError(message: ATProtoConstants.unsupportedPolls) }
            if let a = poll as? [Any], !a.isEmpty { throw ATProtoError(message: ATProtoConstants.unsupportedPolls) }
            if let s = poll as? String, !s.isEmpty { throw ATProtoError(message: ATProtoConstants.unsupportedPolls) }
        }
        guard let media, !(media is NSNull) else { return [] }
        let rawList: [Any]
        if let dict = media as? [String: Any] {
            rawList = [dict]
        } else if let list = media as? [Any] {
            rawList = list
        } else {
            return []
        }
        let items = rawList.map { ATProtoHelpers.dict($0) }.filter { !$0.isEmpty }
        if items.count > 4 {
            throw ATProtoError(message: "Bluesky allows up to four photos per skeet.")
        }
        let videos = items.filter {
            let kind = ATProtoHelpers.firstStr($0, ["kind", "media_kind"]).lowercased()
            return kind == "video" || kind == "gif"
        }
        if !videos.isEmpty && items.count > 1 {
            throw ATProtoError(message: "Bluesky allows one video per skeet, and videos can’t be mixed with photos.")
        }
        return items
    }

    private func uploadMedia(_ items: [[String: Any]]) async throws -> [[String: Any]] {
        var uploaded: [[String: Any]] = []
        for item in items {
            let pathText = ATProtoHelpers.firstStr(item, ["path", "url", "file_path"])
            let binary: Data
            if let dataStr = item["data"] as? String {
                guard let decoded = Data(base64Encoded: dataStr) else {
                    throw ATProtoError(message: "A skeet attachment could not be decoded.")
                }
                binary = decoded
            } else if let rawData = item["data"] as? Data {
                binary = rawData
            } else if !pathText.isEmpty && !pathText.hasPrefix("http://") && !pathText.hasPrefix("https://") {
                let expanded = (pathText as NSString).expandingTildeInPath
                let url = URL(fileURLWithPath: expanded)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw ATProtoError(message: "Attachment no longer exists: \(url.lastPathComponent)")
                }
                binary = try Data(contentsOf: url)
            } else {
                throw ATProtoError(message: "A skeet attachment could not be read.")
            }

            let kind = ATProtoHelpers.firstStr(item, ["kind", "media_kind"], default: "image").lowercased()
            let blobResp = try await client.uploadBlob(data: binary)
            guard let blob = blobResp["blob"] else {
                throw ATProtoError(message: "Bluesky did not accept an attachment.")
            }
            let ratio = ATProtoHelpers.dict(item["aspect_ratio"] ?? item["aspectRatio"])
            let width = ATProtoHelpers.asInt(ratio["width"])
            let height = ATProtoHelpers.asInt(ratio["height"])
            var entry: [String: Any] = [
                "kind": (kind == "video" || kind == "gif") ? "video" : "image",
                "blob": blob,
                "alt": ATProtoHelpers.firstStr(item, ["alt_text", "alt"]),
            ]
            if width > 0 && height > 0 {
                entry["aspectRatio"] = ["width": width, "height": height]
            }
            uploaded.append(entry)
        }
        return uploaded
    }

    private func buildMediaEmbed(_ uploaded: [[String: Any]]) -> [String: Any]? {
        let images = uploaded.filter { ATProtoHelpers.str($0["kind"]) == "image" }
        let videos = uploaded.filter { ATProtoHelpers.str($0["kind"]) == "video" }
        if let video = videos.first {
            var embed: [String: Any] = [
                "$type": "app.bsky.embed.video",
                "video": video["blob"]!,
                "alt": ATProtoHelpers.str(video["alt"]),
            ]
            if let aspect = video["aspectRatio"] { embed["aspectRatio"] = aspect }
            return embed
        }
        if !images.isEmpty {
            let imageEntries: [[String: Any]] = images.prefix(4).map { item in
                var entry: [String: Any] = [
                    "image": item["blob"]!,
                    "alt": ATProtoHelpers.str(item["alt"]),
                ]
                if let aspect = item["aspectRatio"] { entry["aspectRatio"] = aspect }
                return entry
            }
            return [
                "$type": "app.bsky.embed.images",
                "images": imageEntries,
            ]
        }
        return nil
    }

    func createSkeet(_ params: [String: Any]) async throws -> [String: Any] {
        let text = ATProtoHelpers.str(params["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let media = try validateMedia(params["media"], poll: params["poll"])
        if text.isEmpty && media.isEmpty {
            throw ATProtoError(message: "Write something before skeeting.")
        }

        let uploaded = try await uploadMedia(media)
        let mediaEmbed = buildMediaEmbed(uploaded)

        var quoteEmbed: [String: Any]? = nil
        let attachmentURL = params["attachment_url"] ?? params["quote_url"] ?? params["url"]
        if let attachmentURL, !(attachmentURL is NSNull), !ATProtoHelpers.str(attachmentURL).isEmpty {
            let viewer = await viewerDID()
            let (qURI, qCID, _) = try await resolveSkeet(attachmentURL, fallbackDID: viewer)
            guard let qCID, !qCID.isEmpty else {
                throw ATProtoError(message: "Couldn’t quote this skeet because Bluesky did not return its CID.")
            }
            quoteEmbed = [
                "$type": "app.bsky.embed.record",
                "record": ["uri": qURI, "cid": qCID],
            ]
        }

        var embed: [String: Any]? = nil
        if let mediaEmbed, let quoteEmbed {
            embed = [
                "$type": "app.bsky.embed.recordWithMedia",
                "record": quoteEmbed,
                "media": mediaEmbed,
            ]
        } else if let mediaEmbed {
            embed = mediaEmbed
        } else if let quoteEmbed {
            embed = quoteEmbed
        }

        var replyRef: [String: Any]? = nil
        let replyTo = params["reply_to_id"] ?? params["reply_to"] ?? params["in_reply_to"]
        if let replyTo, !(replyTo is NSNull), !ATProtoHelpers.str(replyTo).isEmpty {
            let viewer = await viewerDID()
            let (pURI, pCID, pPost) = try await resolveSkeet(replyTo, fallbackDID: viewer)
            guard let pCID, !pCID.isEmpty else {
                throw ATProtoError(message: "Couldn’t reply to this skeet because Bluesky did not return its CID.")
            }
            let record = ATProtoHelpers.dict(pPost["record"])
            let reply = ATProtoHelpers.dict(record["reply"])
            let rootData = ATProtoHelpers.dict(reply["root"])
            let rootURI = ATProtoHelpers.nonEmptyStr(rootData["uri"]) ?? pURI
            let rootCID = ATProtoHelpers.nonEmptyStr(rootData["cid"]) ?? pCID
            replyRef = [
                "root": ["uri": rootURI, "cid": rootCID],
                "parent": ["uri": pURI, "cid": pCID],
            ]
        }

        var record: [String: Any] = [
            "$type": "app.bsky.feed.post",
            "text": text,
            "createdAt": ATProtoHelpers.utcNow(),
        ]
        if let embed { record["embed"] = embed }
        if let replyRef { record["reply"] = replyRef }

        if !text.isEmpty {
            let facets = await ATProtoSerializers.detectFacets(in: text) { [weak self] handle in
                guard let self else { return nil }
                return try? await self.resolveActor(handle)
            }
            if !facets.isEmpty {
                record["facets"] = facets
            }
        }

        let repo = try await myDID()
        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": repo,
                "collection": "app.bsky.feed.post",
                "record": record,
            ]
        )

        let uri = ATProtoHelpers.str(response["uri"])
        let cid = ATProtoHelpers.nonEmptyStr(response["cid"])
        var skeeted: [String: Any]? = nil
        if !uri.isEmpty {
            let fetched = await fetchSkeets([uri])
            skeeted = fetched[uri]
        }
        let viewer = await viewerDID()
        let skeet: [String: Any]
        if let skeeted {
            skeet = ATProtoSerializers.serializeSkeet(skeeted, viewerDID: viewer, bookmarkedURIs: bookmarkedURIs())
        } else {
            skeet = [
                "id": uri,
                "status_id": ATProtoHelpers.statusID(uri: uri, cid: cid),
                "text": text,
                "created_at": ATProtoHelpers.isoString(ATProtoHelpers.nowMs()),
                "author": try await myProfile(),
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
                "reply_to_id": NSNull(),
                "is_reskeet": false,
                "reskeeted_by": NSNull(),
                "is_sensitive": false,
                "lang": NSNull(),
                "editable_until_ms": NSNull(),
                "is_edit_eligible": false,
            ]
        }
        return [
            "skeet": skeet,
            "id": uri,
            "status_id": ATProtoHelpers.statusID(uri: uri, cid: cid),
        ]
    }

    func deleteSkeet(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        let viewer = await viewerDID()
        let (uri, _, _) = try await resolveSkeet(skeetID, fallbackDID: viewer)
        let parts = ATProtoHelpers.parseURI(uri)
        guard let repo = parts["did"], let rkey = parts["rkey"] else {
            throw ATProtoError(message: "Invalid skeet URI for deletion.")
        }
        _ = try await client.xrpcPost(
            nsid: "com.atproto.repo.deleteRecord",
            body: ["repo": repo, "collection": "app.bsky.feed.post", "rkey": rkey]
        )
        return ["ok": true, "id": uri]
    }

    // MARK: Engagement Lists

    private func skeetTarget(_ params: [String: Any]) async throws -> (uri: String, cid: String?) {
        let value = params["skeet_id"] ?? params["id"] ?? params["uri"] ?? params["url"]
        let viewer = await viewerDID()
        let (uri, cid, _) = try await resolveSkeet(value, fallbackDID: viewer)
        return (uri, cid)
    }

    func skeetLikes(_ params: [String: Any]) async throws -> [String: Any] {
        let (uri, cid) = try await skeetTarget(params)
        let viewer = await viewerDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getLikes",
            query: [
                ("uri", uri),
                ("cid", cid),
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 100))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ]
        )
        let users = ATProtoHelpers.array(response["likes"]).compactMap { raw -> [String: Any]? in
            guard let actor = ATProtoHelpers.dict(raw)["actor"] else { return nil }
            return ATProtoSerializers.serializeUser(actor, viewerDID: viewer)
        }
        return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    func skeetReskeets(_ params: [String: Any]) async throws -> [String: Any] {
        let (uri, cid) = try await skeetTarget(params)
        let viewer = await viewerDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getRepostedBy",
            query: [
                ("uri", uri),
                ("cid", cid),
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 100))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ]
        )
        let users = ATProtoHelpers.array(response["repostedBy"] ?? response["reposted_by"]).map {
            ATProtoSerializers.serializeUser($0, viewerDID: viewer)
        }
        return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    func skeetQuotes(_ params: [String: Any]) async throws -> [String: Any] {
        let (uri, cid) = try await skeetTarget(params)
        let viewer = await viewerDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getQuotes",
            query: [
                ("uri", uri),
                ("cid", cid),
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 100))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
                ("sort", "latest"),
            ]
        )
        var users: [[String: Any]] = []
        var seen: Set<String> = []
        for rawPost in ATProtoHelpers.array(response["posts"]) {
            guard let author = ATProtoHelpers.dict(rawPost)["author"] else { continue }
            let serialized = ATProtoSerializers.serializeUser(author, viewerDID: viewer)
            let key = ATProtoHelpers.firstStr(serialized, ["id", "handle"])
            if !key.isEmpty && !seen.contains(key) {
                seen.insert(key)
                users.append(serialized)
            }
        }
        return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    // MARK: Unread Counts & Moderation

    func notificationUnreadCount(_ params: [String: Any]) async throws -> [String: Any] {
        var query: [(String, String?)] = []
        if let seenAt = ATProtoHelpers.nonEmptyStr(params["seen_at"]) {
            query.append(("seenAt", seenAt))
        }
        if params["priority"] != nil {
            query.append(("priority", ATProtoHelpers.asBool(params["priority"]) ? "true" : "false"))
        }
        let response = try await client.xrpcGet(nsid: "app.bsky.notification.getUnreadCount", query: query)
        return ["count": ATProtoHelpers.asInt(response["count"])]
    }

    func markNotificationsRead(_ params: [String: Any]) async throws -> [String: Any] {
        let seenAt = ATProtoHelpers.nonEmptyStr(params["seen_at"]) ?? ATProtoHelpers.utcNow()
        _ = try await client.xrpcPost(
            nsid: "app.bsky.notification.updateSeen",
            body: ["seenAt": seenAt]
        )
        return ["ok": true, "seen_at": seenAt]
    }

    func dmUnreadCounts() async throws -> [String: Any] {
        let response = try await client.xrpcGet(
            nsid: "chat.bsky.convo.getUnreadCounts",
            query: [("includeGroupChats", "true")],
            useChatProxy: true
        )
        let accepted = ATProtoHelpers.asInt(response["unreadAcceptedConvos"] ?? response["unread_accepted_convos"])
        let requests = ATProtoHelpers.asInt(response["unreadRequestConvos"] ?? response["unread_request_convos"])
        return ["count": accepted + requests, "accepted": accepted, "requests": requests]
    }

    func markDMRead(_ params: [String: Any]) async throws -> [String: Any] {
        let convoID = ATProtoHelpers.firstStr(params, ["conversation_id", "id", "convo_id"])
        guard !convoID.isEmpty else {
            throw ATProtoError(message: "A conversation ID is required.")
        }
        var body: [String: Any] = ["convoId": convoID]
        if let messageID = ATProtoHelpers.nonEmptyStr(params["message_id"]) {
            body["messageId"] = messageID
        }
        _ = try await client.xrpcPost(nsid: "chat.bsky.convo.updateRead", body: body, useChatProxy: true)
        return ["ok": true, "conversation_id": convoID]
    }

    func markAllDMRead() async throws -> [String: Any] {
        let response = try await client.xrpcPost(
            nsid: "chat.bsky.convo.updateAllRead",
            body: ["status": "accepted"],
            useChatProxy: true
        )
        return ["ok": true, "updated_count": ATProtoHelpers.asInt(response["updatedCount"] ?? response["updated_count"])]
    }

    func muteUser(_ params: [String: Any]) async throws -> [String: Any] {
        let did = try await resolveActor(params["did"] ?? params["handle"] ?? params["user_id"])
        _ = try await client.xrpcPost(nsid: "app.bsky.graph.muteActor", body: ["actor": did])
        return ["ok": true, "did": did]
    }

    func unmuteUser(_ params: [String: Any]) async throws -> [String: Any] {
        let did = try await resolveActor(params["did"] ?? params["handle"] ?? params["user_id"])
        _ = try await client.xrpcPost(nsid: "app.bsky.graph.unmuteActor", body: ["actor": did])
        return ["ok": true, "did": did]
    }

    func mutedUsers(_ params: [String: Any]) async throws -> [String: Any] {
        let viewer = await viewerDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.graph.getMutes",
            query: [
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 100))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ]
        )
        let users = ATProtoHelpers.array(response["mutes"]).map { ATProtoSerializers.serializeUser($0, viewerDID: viewer) }
        return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    func blockedUsers(_ params: [String: Any]) async throws -> [String: Any] {
        let viewer = await viewerDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.graph.getBlocks",
            query: [
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 100))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ]
        )
        let users = ATProtoHelpers.array(response["blocks"]).map { ATProtoSerializers.serializeUser($0, viewerDID: viewer) }
        return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    func unblockUser(_ params: [String: Any]) async throws -> [String: Any] {
        let did = try await resolveActor(params["did"] ?? params["handle"] ?? params["user_id"])
        var uri = ATProtoHelpers.str(params["block_uri"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if uri.isEmpty {
            let response = try await client.xrpcGet(
                nsid: "app.bsky.graph.getBlocks",
                query: [("limit", String(ATProtoConstants.maxPageSize))]
            )
            for raw in ATProtoHelpers.array(response["blocks"]) {
                let item = ATProtoHelpers.dict(raw)
                if ATProtoHelpers.str(item["did"]) == did {
                    if let blocking = ATProtoHelpers.nonEmptyStr(ATProtoHelpers.dict(item["viewer"])["blocking"]) {
                        uri = blocking
                    }
                    break
                }
            }
        }
        let parts = ATProtoHelpers.parseURI(uri)
        guard let repo = parts["did"], let rkey = parts["rkey"] else {
            throw ATProtoError(message: "Couldn’t find the block record to remove.")
        }
        _ = try await client.xrpcPost(
            nsid: "com.atproto.repo.deleteRecord",
            body: ["repo": repo, "collection": "app.bsky.graph.block", "rkey": rkey]
        )
        return ["ok": true, "did": did]
    }
}
