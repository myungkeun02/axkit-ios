import AxKitCore
import Foundation
import SwiftUI

@MainActor
extension AppModel {
    // MARK: rooms

    func roomTitle(_ room: String) -> String {
        if room.isEmpty { return assistantName }
        if let team = bots?.team(forChannel: room) { return team.name }
        if let group = bots?.group(forMeeting: room) { return "\(group.label) 팀장회의" }
        if let channel = channels?.channels.first(where: { $0.id == room }) { return channel.label }
        return bots?.bot(forChannel: room)?.name ?? room
    }

    func markRead(_ room: String) {
        let before = timeline.readUpTo[room] ?? 0
        timeline.markRead(room)
        let upTo = timeline.readUpTo[room] ?? 0
        if upTo > before { timelineSave.request { [weak self] in await self?.saveTimelineNow() } }
        // §21.4: tell the Mac so the other devices clear this room too.
        guard upTo > before, capabilities.has("read-sync"), let client else { return }
        Task { try? await client.markRead(channel: room, upTo: upTo) }
    }

    /// A picture or file from the chat box goes to the assistant (`POST share`, 12 MB at most).
    var canAttach: Bool { capabilities.has("share") }

    nonisolated static let fileLimit = 12 * 1024 * 1024
    nonisolated static let tooBigWords = "12MB보다 큰 파일은 맥에서 직접 넣어 주세요."

    /// The + in a room: the main chat always (with `share`), team and bot rooms only when the Mac knows `share-rooms`
    /// (an older Mac would drop the file in the main chat).
    func canAttach(in room: String) -> Bool {
        canAttach && (room.isEmpty || capabilities.has("share-rooms"))
    }

    func sendFile(_ bytes: Data, in room: String = "", name: String, contentType: String) {
        guard let client else { return }
        guard bytes.count <= Self.fileLimit else { toast = Self.tooBigWords; return }
        sendingFiles += 1
        Task {
            defer { sendingFiles -= 1 }
            do { _ = try await client.share(bytes, name: name, contentType: contentType, channel: room.isEmpty ? nil : room) }
            catch let error as APIError where !room.isEmpty {
                // A room's file isn't queued: the share queue only knows the main chat.
                toast = "\(name)을(를) 보내지 못했어요. \(error.friendly)"
            }
            catch let error as APIError where !error.isFinalRefusal && error != .unauthorized {
                // Mac out of reach: kept with what the share extension queues, sent when the connection is back.
                let item = SharedPlace.SharedItem(fileName: name, contentType: contentType)
                await Task.detached(priority: .utility) { SharedPlace.queue(item, bytes: bytes) }.value
                waitingFiles.append(name)
            }
            catch { toast = "\(name)을(를) 보내지 못했어요. \(error.friendly)" }
        }
    }

    var canReact: Bool { capabilities.has("reactions") }

    func react(_ seq: Int, _ emoji: String) {
        guard let client else { return }
        let before = reactions[seq]
        reactions[seq] = emoji
        Task {
            do {
                try await client.react(seq: seq, emoji: emoji)
                toast = emoji == "👍" ? "좋았다고 전했어요. 이런 걸 더 할게요." : "별로였다고 전했어요. 이런 건 덜 할게요."
            } catch {
                reactions[seq] = before
                toast = error.friendly
            }
        }
    }

    struct RoomListItem: Identifiable {
        var id: String
        var title: String
        var subtitle: String?
        var faces: [String]
        var avatar: String?
        var status: String?
        var chips: [String] = []
        var last: (text: String, at: Date)?
        var unread: Int
    }

    struct RoomSection: Identifiable {
        var id: String
        var label: String
        var summary: String?
        var rooms: [RoomListItem]
    }

    /// The room list: per company its 팀장회의 and teams (or bots), newest first; then other rooms the owner can write in
    /// (개발 세션 …). Read-only notice rooms (결재·브리핑·장애·로그·알림) are not rooms to the owner and are left out.
    var roomSections: [RoomSection] {
        var sections: [RoomSection] = []
        var seen = Set<String>([""])
        func item(_ id: String, title: String, subtitle: String?, faces: [String], avatar: String? = nil, status: String? = nil, chips: [String] = []) -> RoomListItem {
            seen.insert(id)
            let channelMeta = channels?.channels.first { $0.id == id }
            let unread = channelMeta.map { timeline.effectiveUnreadCount(for: $0) } ?? timeline.unreadCount(in: id)
            return RoomListItem(id: id, title: title, subtitle: subtitle.map { ChatText.preview($0, limit: 80) }, faces: faces, avatar: avatar, status: status,
                                chips: chips, last: roomPreview(id), unread: unread)
        }
        func newestFirst(_ rooms: [RoomListItem]) -> [RoomListItem] {
            rooms.enumerated().sorted { a, b in
                switch (a.element.last?.at, b.element.last?.at) {
                case let (x?, y?): return x > y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.offset < b.offset
                }
            }.map(\.element)
        }
        for group in bots?.groups ?? [] {
            var rooms: [RoomListItem] = []
            let leads = group.bots.filter { $0.rank == "lead" }
            if let meeting = group.meetingChannel, leads.count > 1 {
                rooms.append(item(meeting, title: "팀장회의", subtitle: "팀장 \(leads.count)명이 모여 이야기해요", faces: leads.map(\.name)))
            }
            if let teams = group.teams, !teams.isEmpty {
                for team in teams where !seen.contains(team.channel) {
                    let members = bots?.members(of: team) ?? []
                    let lead = members.first { $0.rank == "lead" }
                    var chips: [String] = []
                    if lead?.isNew == true { chips.append("새 팀") }
                    if lead?.status == "working" { chips.append("일하는 중") }
                    rooms.append(item(team.channel, title: team.name, subtitle: lead?.statusText.map(Self.statusLine) ?? team.purpose,
                                      faces: members.map(\.name), status: lead?.status, chips: chips))
                }
            } else {
                for bot in group.bots where !seen.contains(bot.channel) {
                    var chips: [String] = []
                    if bot.isNew == true { chips.append("새 봇") }
                    if bot.status == "working" { chips.append("일하는 중") }
                    rooms.append(item(bot.channel, title: roomTitle(bot.channel), subtitle: bot.statusText.map(Self.statusLine) ?? bot.role,
                                      faces: [bot.name], avatar: bot.avatar, status: bot.status, chips: chips))
                }
            }
            sections.append(RoomSection(id: group.id, label: group.label, summary: group.summary, rooms: newestFirst(rooms)))
        }
        let others = (channels?.channels ?? []).filter { c in
            !seen.contains(c.id) && !Self.isHiddenRoom(c) && (c.writable == true || c.kind == "team" || !timeline.items(in: c.id).isEmpty)
        }
        // Grouped by what the Mac says (§21.2 `group`), in the order it lists them.
        var groupOrder: [String] = []
        var byGroup: [String: [RoomListItem]] = [:]
        for c in others {
            let label = c.group ?? "그 밖의 방"
            if byGroup[label] == nil { groupOrder.append(label) }
            byGroup[label, default: []].append(item(c.id, title: c.label, subtitle: c.id == "dev-session" ? "이 맥의 개발 세션과 바로 이야기해요" : nil,
                                                    faces: [c.lead?.name ?? c.label]))
        }
        for label in groupOrder { sections.append(RoomSection(id: "_g:" + label, label: label, rooms: newestFirst(byGroup[label] ?? []))) }
        // Sections follow the Mac's room order (§21.2: 결재 · 팀장회의 · 팀 · 브리핑 · 장애 · 개발 세션).
        let order = (channels?.channels ?? []).enumerated().reduce(into: [String: Int]()) { $0[$1.element.id] = $1.offset }
        if !order.isEmpty {
            sections = sections.enumerated().sorted { a, b in
                let x = a.element.rooms.compactMap { order[$0.id] }.min() ?? Int.max
                let y = b.element.rooms.compactMap { order[$0.id] }.min() ?? Int.max
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
        return sections
    }

    /// "[AX] [개선] improve… 하는 중" → "improve… 하는 중": tags in brackets mean nothing in a status line.
    static func statusLine(_ text: String) -> String {
        text.replacingOccurrences(of: #"^(\s*\[[^\]]{1,16}\]\s*)+"#, with: "", options: .regularExpression)
    }

    /// Rooms that only carry notices: never shown as rooms, even when an older Mac still lists them.
    /// Rooms the owner never sees (§21.1–21.2): the old log room and any "알림 방" an older Mac still lists.
    /// Read-only rooms (결재·브리핑·장애) show only when they have something in them.
    static func isHiddenRoom(_ c: ChannelsView.Channel) -> Bool {
        let name = c.label.replacingOccurrences(of: " ", with: "")
        return c.id == "로그" || name == "로그" || name.contains("알림방") || name == "알림"
    }

    /// The last line of a room for the list, with who said it: "Leo: …", "Leo → Mia: …", "나: …".
    func roomPreview(_ room: String) -> (text: String, at: Date)? {
        for item in timeline.items(in: room).reversed() {
            switch item {
            case .message(let m):
                let who = m.role == .owner ? "나" : m.author?.name ?? (room.isEmpty ? assistantName : nil)
                let text = ChatText.preview(m.text, limit: 90)
                if text.isEmpty { continue }
                return (who.map { "\($0): \(text)" } ?? text, m.at)
            case .notice(let n):
                if let talk = BotTalk.parse(n.text) { return ("\(talk.from) → \(talk.to): \(ChatText.preview(talk.text, limit: 90))", n.at) }
                let text = ChatText.preview(n.text, limit: 90)
                if text.isEmpty { continue }
                return (n.author.map { "\($0.name): \(text)" } ?? text, n.at)
            case .delegation(let d):
                return (ChatText.preview(d.summary ?? d.task, limit: 90), d.at)
            case .card(let id, _):
                if let c = timeline.card(id) { return ("결재: " + ChatText.preview(ChatText.cardTitle(summary: c.summary, note: c.note), limit: 80), c.at) }
            }
        }
        return nil
    }

    /// false for read-only rooms (no input box).
    func canWrite(in room: String) -> Bool {
        channels?.channels.first(where: { $0.id == room })?.writable ?? true
    }

    func showRoom(_ room: String) {
        tab = .home
        openRoom = room
    }

}
