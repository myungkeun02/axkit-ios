import AxKitCore
import Foundation
import SwiftUI
import UserNotifications
import WidgetKit

@MainActor
extension AppModel {
    // MARK: recordings (R14)

    var recordingFeature: Bool { capabilities.has("recordings") || capabilities.hasView("recordings") }

    func startRecording() async {
        await recorder.start(into: recordings.folder)
        if let problem = recorder.problem { toast = problem; recorder.problem = nil }
    }

    func stopRecording() {
        guard let recording = recorder.stop() else {
            if let problem = recorder.problem { toast = problem; recorder.problem = nil }
            return
        }
        Task {
            await recordings.add(recording)
            pendingRecordings = await recordings.pending
            toast = "녹음을 맥으로 보낼게요. 정리되면 문서에 생겨요."
            await uploadRecordings()
        }
    }

    func uploadRecordings() async {
        guard let client, !uploadingRecordings else { return }
        uploadingRecordings = true
        defer { uploadingRecordings = false }
        let queue = recordings
        _ = await queue.upload { recording, index, data in
            let result = try await client.uploadRecordingChunk(recording, index: index, bytes: data)
            await MainActor.run { [weak self] in
                Task { self?.pendingRecordings = await queue.pending }
            }
            return result
        }
        pendingRecordings = await recordings.pending
    }

    // MARK: cards

    var cardReplyAllowed: Bool { capabilities.has("card-reply") }

    /// Returns the server's one-line reply, if any.
    @discardableResult
    func answer(_ card: CardEvent, _ answer: CardAnswer, remember: Bool = false) async -> Bool {
        guard let client else { return false }
        // A server without `card-reply` (today's ax-kit): answer "edit" (this action is declined, the assistant asks
        // what to change) and send the owner's words to the same room so nothing typed is lost.
        if case .text(let text) = answer, !cardReplyAllowed {
            do {
                let result = try await client.answerCard(card.cardId, .decision("edit"))
                timeline.closeLocally(card.cardId, state: result.state, answer: text)
                send("[결재 답: \(card.summary)] \(text)", in: card.channel ?? "")
                return true
            } catch {
                toast = error.friendly
                return false
            }
        }
        do {
            let result = try await client.answerCard(card.cardId, answer, remember: remember)
            if result.state == "open" {
                // The Mac may re-send this card with more to fill in (an input window); only say something if it did.
                if let reply = result.reply, !Self.echoes(reply, answer) { toast = reply }
                return false
            }
            var label: String? = result.answer
            if label == nil, case .text(let text) = answer { label = text }
            // The button tapped here, by name (an older Mac sends no `answer`; the chat shows it as the owner's line).
            if label == nil, case .option(let id) = answer { label = card.options?.first { $0.id == id }?.label }
            timeline.closeLocally(card.cardId, state: result.state, answer: label)
            if remember { toast = "앞으로 이런 일은 알아서 할게요" } else if let reply = result.reply, !Self.echoes(reply, answer) { toast = reply }
            return true
        } catch APIError.gone {
            timeline.closeLocally(card.cardId, state: "closed")
            toast = APIError.gone.friendlyMessage
            return false
        } catch {
            toast = error.friendly
            return false
        }
    }

    /// A reply that only repeats what the owner wrote ("답함: …") says nothing new: no toast.
    static func echoes(_ reply: String, _ answer: CardAnswer) -> Bool {
        guard case .text(let text) = answer else { return false }
        let r = reply.trimmingCharacters(in: .whitespacesAndNewlines), t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return r == t || r.hasSuffix(": " + t) || r.hasSuffix(" " + t) || r.contains("“\(t)”") || r.contains("\"\(t)\"")
    }

    // MARK: bot pictures

    /// Place of a name in the bot list (assistant first), so neighbouring bots get different colours and faces.
    func characterOrdinal(_ name: String) -> Int? {
        if name == assistantName { return 0 }
        guard let index = bots?.allBots.firstIndex(where: { $0.name == name }) else { return nil }
        return index + 1
    }


    /// https pictures load directly; `files/<id>` ones need the device token.
    func avatarImage(_ ref: String?) async -> UIImage? {
        guard let ref, !ref.isEmpty else { return nil }
        if let cached = avatarCache[ref] { return cached }
        var data: Data?
        if ref.hasPrefix("https://"), let url = URL(string: ref) {
            data = try? await URLSession.shared.data(from: url).0
        } else if ref.hasPrefix("files/") {
            data = try? await client?.file(ref)
        }
        guard let data else { return nil }
        // Decoded (and made ready to draw) off the main thread.
        let decoded = await Task.detached(priority: .utility) { UIImage(data: data)?.preparingForDisplay() ?? UIImage(data: data) }.value
        guard let image = decoded else { return nil }
        avatarCache[ref] = image
        return image
    }

    // MARK: notifications, share extension, widget

    /// A lock-screen 승인/거절. iOS gives a background answer about 30 seconds: each try gets 8, the whole thing 25.
    /// If it can't be sent, or the Mac wants more than a yes/no, a local notification says so.
    func answerFromNotification(cardId: String, _ answer: CardAnswer, title: String? = nil) async {
        guard let client else { return }
        let deadline = Date().addingTimeInterval(25)
        var problem = "알림에서 고른 답을 맥에 보내지 못했어요. 앱의 결재에서 다시 골라 주세요."
        while Date() < deadline {
            do {
                let result = try await Self.withTimeout(seconds: 8) { try await client.answerCard(cardId, answer) }
                if result.state == "open" {
                    // The Mac wants more (an input window): the card stays and it will be asked again in the app.
                    problem = result.reply.map { "\($0) 앱에서 이어서 답해 주세요." } ?? "맥이 더 물어볼 게 있어요. 앱의 결재에서 이어서 답해 주세요."
                    break
                }
                timeline.closeLocally(cardId, state: result.state)
                // The badge is the number of open cards: count them from an up-to-date timeline.
                if Date().addingTimeInterval(8) < deadline { _ = try? await Self.withTimeout(seconds: 8) { await self.catchUp() } }
                await refreshWidget()
                return
            } catch APIError.gone {
                timeline.closeLocally(cardId, state: "closed")
                await refreshWidget()
                return
            } catch let error as APIError where error.isTransient {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            } catch is TimedOut {
                continue
            } catch {
                break
            }
        }
        await Self.notifyLocally(title: title ?? "결재", body: problem, cardId: cardId)
    }

    struct TimedOut: Error {}

    /// Runs `work`, giving up after `seconds` (the work is cancelled).
    nonisolated static func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOut() }
            return first
        }
    }

    static func notifyLocally(title: String, body: String, cardId: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["cardId": cardId]
        content.categoryIdentifier = "AX_OPEN"
        let request = UNNotificationRequest(identifier: "answer-failed-" + cardId, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }



    func sendSharedWhileOffline() async {
        guard let client, !sendingShared else { return }
        sendingShared = true
        defer {
            sendingShared = false
            waitingFiles = SharedPlace.queued().compactMap { $0.0.fileName }
        }
        for (item, bytes) in SharedPlace.queued() {
            do {
                if let bytes, let name = item.fileName {
                    _ = try await client.share(bytes, name: name, contentType: item.contentType ?? "application/octet-stream")
                } else if let text = item.text {
                    _ = try await client.sendMessage(text: text, clientId: item.id)
                }
                SharedPlace.remove(item)
            } catch let error as APIError where error.isTransient { return }
            catch { SharedPlace.remove(item) }
        }
    }

    /// Writes what the home-screen widget shows, then asks it to redraw.
    func refreshWidget() async {
        var events: [SharedPlace.Snapshot.Event] = []
        if let client, capabilities.hasView("today"), let today = try? await client.view(TodayView.self, "today") {
            events = (today.events ?? []).prefix(4).map { .init(title: $0.title, start: ISODates.parse($0.start), allDay: $0.allDay == true) }
        }
        let open = timeline.openCards()
        SharedPlace.save(.init(updatedAt: Date(), openCards: open.count, firstCard: open.first?.summary, events: events))
        WidgetBridge.reload()
        // The app icon's number = 결재 waiting.
        try? await UNUserNotificationCenter.current().setBadgeCount(open.count)
    }

}
