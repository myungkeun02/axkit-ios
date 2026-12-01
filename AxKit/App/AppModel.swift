import AxKitCore
import Foundation
import Network
import Observation
import SwiftUI
import UserNotifications

extension APIError: APIErrorFriendly {}

enum Tab: Hashable { case home, approvals, docs, calendar, more }

enum Connection: Equatable {
    case unpaired
    case connecting
    case live
    case offline(String)
    case locked
    case unauthorized

    var label: String {
        switch self {
        case .unpaired: "연결 안 됨"
        case .connecting: "연결하는 중"
        case .live: "연결됨"
        case .offline: "맥에 닿지 않아요"
        case .locked: "잠시 잠겼어요 (15분 뒤 자동 해제)"
        case .unauthorized: "다시 연결이 필요해요"
        }
    }

    var color: Color {
        switch self {
        case .live: .green
        case .connecting, .locked: .orange
        default: .red
        }
    }
}

/// Everything the screens share: pairing, the live event stream, the timeline and the outbox.
@MainActor @Observable
final class AppModel {
    private(set) var credentials: ServerCredentials?
    private(set) var client: APIClient?
    private(set) var capabilities = Capabilities()
    private(set) var assistantName = "비서"
    private(set) var connection: Connection = .unpaired
    private(set) var stopped = false
    var timeline = Timeline()
    private(set) var pending: [PendingMessage] = []
    private(set) var bots: BotsView?
    /// §7.2 (ax-hq): rooms such as 결재·브리핑·장애·로그 — some read-only.
    private(set) var channels: ChannelsView?
    var toast: String?
    var tab: Tab = .home
    /// A room the home tab should open (from a delegation line or a card).
    var openRoom: String?

    let store: CredentialStore
    private let outbox: Outbox
    private let timelines: TimelineStore
    let recorder = Recorder()
    /// Sends the phone's place when the Mac lists the `location` feature.
    let location = LocationReporter()
    let signals = SignalsReporter()
    /// A double tap on 보내기 sends once.
    private var repeatGuard = RepeatGuard()
    let recordings: RecordingQueue
    var pendingRecordings: [PendingRecording] = []
    var uploadingRecordings = false
    private var stream: EventStreamClient?
    private var running = false

    static let mockLink = "axkit://pair?u=http%3A%2F%2F127.0.0.1%3A47790&n=dev&c=123456"

    /// One model for the app and the notification delegate: a lock-screen 승인 can arrive (cold launch, in the
    /// background) before any screen exists, and must still be sent.
    static let shared = AppModel()

    weak var push: PushDelegate? {
        didSet { if push != nil, capabilities.has("push") { Task { await push?.enable(for: self) } } }
    }

    init(store: CredentialStore = SharedPlace.credentialStore()) {
        self.store = store
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        outbox = Outbox(fileURL: dir.appendingPathComponent("outbox.json"))
        recordings = RecordingQueue(folder: dir.appendingPathComponent("recordings", isDirectory: true))
        if ProcessInfo.processInfo.arguments.contains("-resetPairing") { store.clear() }
        timelines = TimelineStore(dir: dir)
        if let saved = store.load() { adopt(saved); restoreTimeline() }
        // Relaunched in the background for a move: keep listening and send it (capabilities load later).
        if LocationReporter.macWantsIt { location.update(client: client, wanted: true, active: false) }
    }

    var isPaired: Bool { credentials != nil }
    var openCardCount: Int { timeline.openCards().count }

    private func adopt(_ credentials: ServerCredentials) {
        self.credentials = credentials
        client = APIClient(credentials: credentials)
        connection = .connecting
    }

    // MARK: lifecycle

    func start() {
        guard let client, !running else { return }
        running = true
        location.appOpened()
        Task { await signals.check() }
        watchNetwork()
        Task {
            pending = await outbox.pending
            pendingRecordings = await recordings.pending
            waitingFiles = SharedPlace.queued().compactMap { $0.0.fileName }
            await refreshBasics()
            // Catch up page by page first, then stream from where that ended — not both at once from 0.
            await catchUp()
            // The widget and the app badge count open cards: only once the timeline is up to date.
            await refreshWidget()
            guard running, self.client === client else { return }
            startStream()
            await flushOutbox()
            await uploadRecordings()
        }
    }

    /// (Re)opens the live stream from where the timeline ends.
    private func startStream() {
        guard running, let client else { return }
        stream?.stop()
        let stream = EventStreamClient(client: client)
        self.stream = stream
        stream.start(
            lastSeq: { [weak self] in await self?.cursor() ?? 0 },
            onState: { [weak self] state in await self?.streamState(state) },
            onEvent: { [weak self] event in await self?.receive(event) },
            onActivity: { [weak self] activity in await self?.receive(activity) }
        )
    }

    /// Wi-Fi ↔ cellular, Tailscale up: a stream waiting out a long backoff reconnects now.
    private var pathMonitor: NWPathMonitor?
    private var lastPath: String?

    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            // Only what matters for reaching the Mac: up or down, and Wi-Fi / cellular / wired / other.
            let kind: String = path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cell"
                : path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"
            let key = "\(path.status)|\(kind)"
            let usable = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(key, usable: usable) }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func networkChanged(_ key: String, usable: Bool) {
        defer { lastPath = key }
        guard let lastPath, lastPath != key, usable, running else { return }
        // A live stream is fine; only one sitting out a backoff is restarted.
        guard case .offline = connection else { return }
        startStream()
        Task { await flushOutbox() }
    }

    private func cursor() -> Int { timeline.lastSeq }

    func stop() {
        running = false
        location.appClosed()
        activity.clear()
        stream?.stop()
        stream = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPath = nil
        retryTask?.cancel()
        retryTask = nil
        flushIncoming()
        // Going to the background: finish the save, and try once more to send what is waiting.
        let task = UIApplication.shared.beginBackgroundTask(withName: "save-and-send")
        Task {
            await saveTimelineNow()
            if !pending.filter({ !$0.showsFailed }).isEmpty { await flushOutbox() }
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    // MARK: history kept on the phone

    /// Which Mac this history belongs to: its own id once `status` gave one, else its address. Kept per pairing
    /// so the file is found at launch before the Mac answers.
    private var timelineKey: String? {
        guard let credentials else { return nil }
        if let saved = UserDefaults.standard.string(forKey: "timelineKey." + credentials.deviceId) { return saved }
        return TimelineStore.key(credentials.baseURL.host ?? credentials.baseURL.absoluteString)
    }

    private func adoptServerId(_ id: String?) {
        guard let id, !id.isEmpty, let credentials else { return }
        let key = TimelineStore.key("id:" + id)
        guard key != timelineKey else { return }
        UserDefaults.standard.set(key, forKey: "timelineKey." + credentials.deviceId)
        timelineSave.request { [weak self] in await self?.saveTimelineNow() }
    }

    private func restoreTimeline() {
        guard let key = timelineKey, let data = try? Data(contentsOf: timelines.url(key)),
              let snapshot = try? JSONDecoder().decode(Timeline.Snapshot.self, from: data) else { return }
        timeline = Timeline(snapshot)
    }

    let timelineSave = Throttle(seconds: 10)

    /// The snapshot and the file it belongs to are taken now; encoding and writing happen in the store, one at a time.
    func saveTimelineNow() async {
        guard let key = timelineKey else { return }
        let snapshot = timeline.snapshot()
        let store = timelines
        let generation = await store.current()
        await store.save(snapshot, key: key, generation: generation)
    }

    /// The Mac's oldest seq still in its log (0 = all of it). Older lines are only on this phone, if anywhere.
    private(set) var oldestSeq = 0

    /// After the Mac built teams (team plan or first look applied): show the new rooms and bots.
    func refreshBots() async {
        guard let client else { return }
        if capabilities.hasView("bots"), let fresh = try? await client.view(BotsView.self, "bots") { bots = fresh }
        if capabilities.has("channels"), capabilities.hasView("channels"), let fresh = try? await client.view(ChannelsView.self, "channels") {
            channels = fresh
            timeline.syncChannelReads(fresh.channels)
        }
    }

    private var basicsAt: Date?

    func refreshBasics() async {
        guard let client else { return }
        basicsAt = Date()
        do {
            capabilities = try await client.capabilities()
            location.update(client: client, wanted: capabilities.has("location"), active: UIApplication.shared.applicationState == .active)
            let status = try await client.status()
            // A server whose log started over (new install, wiped data): start the timeline over too.
            if status.lastSeq < timeline.lastSeq {
                let read = timeline.readUpTo
                timeline = Timeline()
                if status.lastSeq > 0 { timeline.restoreRead(read.filter { $0.value <= status.lastSeq }) }
            }
            adoptServerId(status.serverId)
            assistantName = status.assistant.name
            stopped = status.stopped ?? false
            if capabilities.hasView("bots") { bots = try? await client.view(BotsView.self, "bots") }
            if capabilities.has("channels"), capabilities.hasView("channels"),
               let freshChannels = try? await client.view(ChannelsView.self, "channels") {
                channels = freshChannels
                timeline.syncChannelReads(freshChannels.channels)
            }
            // Asking for notification permission waits for the owner to answer: never hold up catch-up and the stream on it.
            if capabilities.has("push"), let push { Task { await push.enable(for: self) } }
            Task { await sendSharedWhileOffline() }
        } catch let error as APIError {
            handle(error)
        } catch {}
    }

    func catchUp() async {
        guard let client else { return }
        for _ in 0..<10 {
            guard let page = try? await client.events(after: timeline.lastSeq) else { break }
            oldestSeq = page.oldestSeq
            absorb(page.events.sorted { $0.seq < $1.seq })
            if page.events.count < 200 { break }
        }
        // Anything acknowledged with an older seq (a `duplicate:true` retry) has arrived by now.
        pruneSent(caughtUp: true)
    }

    /// The "맥에 닿지 않아요" banner: only after two failed tries or a few seconds without the Mac, then it stays
    /// through the retries (connecting → waiting → connecting) instead of blinking with each one.
    private(set) var showsConnectionTrouble = false
    private var failedTries = 0
    private var troubleTimer: Task<Void, Never>?

    private func noteTrouble() {
        // One failed request while the stream is live says nothing about the connection.
        guard connection != .live else { return }
        failedTries += 1
        if failedTries >= 2 { showsConnectionTrouble = true; return }
        guard troubleTimer == nil else { return }
        troubleTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, self.connection != .live else { return }
            self.showsConnectionTrouble = true
        }
    }

    private func noteConnected() {
        failedTries = 0
        troubleTimer?.cancel()
        troubleTimer = nil
        showsConnectionTrouble = false
    }

    private func streamState(_ state: StreamState) async {
        switch state {
        case .connecting: if connection != .live { connection = .connecting }
        case .live:
            connection = .live
            noteConnected()
            // A new connection sends each busy room once more; what was shown before may have finished meanwhile.
            activity.clear()
            // The rest runs on its own: the stream goes on reading events meanwhile.
            // Launched offline: capabilities were never read (cards fell back to "[결재 답: …]"). Read them now,
            // at most every 30 seconds however often the connection flaps.
            let stale = capabilities.features.isEmpty || basicsAt.map({ Date().timeIntervalSince($0) > 30 }) ?? true
            Task {
                if stale { await refreshBasics() } else { await sendSharedWhileOffline() }
                await flushOutbox()
                await uploadRecordings()
            }
        case .waiting:
            connection = .offline("다시 연결할게요")
            // Cut off from the Mac: "생각하는 중…" can't be known any more (a reconnect sends it again).
            activity.clear()
            noteTrouble()
        case .unauthorized:
            connection = .unauthorized
            showsConnectionTrouble = true
        }
    }

    /// Events from the stream wait here a moment and go into the timeline together, so a burst (a reconnect replaying
    /// hundreds) redraws the screens a few times instead of once per event. The stream never waits on the network.
    private var incoming: [AppEvent] = []
    private var incomingFlush: Task<Void, Never>?

    /// §4 `activity`: rooms where the assistant is thinking or working right now ("생각하는 중…" under the chat).
    private(set) var activity = ActivityBoard()
    private var activitySweep: Task<Void, Never>?

    private func receive(_ event: ActivityEvent) {
        guard capabilities.has("activity") else { return }
        activity.apply(event)
        // Nothing heard for 3 minutes: the server has forgotten it, so the app lets it go too.
        activitySweep?.cancel()
        guard !activity.rooms.isEmpty else { return }
        activitySweep = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ActivityBoard.forgetAfter + 1) * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.activity.forgetStale()
        }
    }

    private func receive(_ event: AppEvent) {
        incoming.append(event)
        guard incomingFlush == nil else { return }
        incomingFlush = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.flushIncoming()
        }
    }

    private func flushIncoming() {
        incomingFlush?.cancel()
        incomingFlush = nil
        guard !incoming.isEmpty else { return }
        let batch = incoming
        incoming = []
        absorb(batch)
    }

    /// Every event goes in here, from the stream and from catch-up alike, so both do the same follow-up.
    /// Bumped when a long job's result arrives (§28): the 하고 있는 일 screen reads again.
    private(set) var workTick = 0

    /// §28/§31 what the assistant is doing in the background (for the strip above the chat box and its sheet).
    private(set) var work: WorkView?

    /// Reads `views/work` again; keeps the last good answer when the Mac can't be reached.
    @discardableResult
    func loadWork() async -> WorkView? {
        guard capabilities.hasView("work"), let client else { work = nil; return nil }
        if let fresh = try? await client.work() { work = fresh }
        return work
    }

    private func absorb(_ batch: [AppEvent]) {
        guard !batch.isEmpty else { return }
        var changedCards = false, delegated = false, work = false
        var copy = timeline
        for event in batch where copy.apply(event) {
            if case .message(let m) = event, m.role == .assistant, activity[event.channel] != nil { activity.answered(in: event.channel, at: m.at) }
            switch event {
            case .card, .cardClosed: changedCards = true
            case .delegation: delegated = true; work = true
            // §31: any notice may mean a job started, moved or finished (bot hand-offs, team work, results).
            case .notice: work = true
            case .message(let m): if m.role == .assistant, WorkNotice.startsJob(m.text) { work = true }
            default: break
            }
        }
        timeline = copy
        pruneSent()
        if work { workTick += 1 }
        timelineSave.request { [weak self] in await self?.saveTimelineNow() }
        if changedCards { widgetRefresh.request { [weak self] in await self?.refreshWidget() } }
        if delegated, capabilities.hasView("bots") {
            botsRefresh.request { [weak self] in
                guard let self, let client = self.client else { return }
                if let fresh = try? await client.view(BotsView.self, "bots") { self.bots = fresh }
            }
        }
    }

    /// The widget and the bot list are fetched at most once every 2 seconds, however many events ask for it.
    private let widgetRefresh = Throttle(seconds: 2)
    private let botsRefresh = Throttle(seconds: 2)

    private func handle(_ error: APIError) {
        switch error {
        case .unauthorized: connection = .unauthorized; showsConnectionTrouble = true
        case .locked: connection = .locked; showsConnectionTrouble = true
        case .offline:
            // The stream is the judge of the connection; a live one stays live.
            if connection != .live { connection = .offline(error.friendlyMessage) }
            noteTrouble()
        default: break
        }
    }

    // MARK: pairing

    func pair(link raw: String) async throws {
        let link = try PairingLink.parse(raw)
        let credentials = try await APIClient.pair(link)
        // Same Mac = same install id (or, from a server without one, the same address).
        let newStatus = try? await APIClient(credentials: credentials).status()
        let oldKey = timelineKey
        let newKey = newStatus?.serverId.map { TimelineStore.key("id:" + $0) }
            ?? TimelineStore.key(credentials.baseURL.host ?? credentials.baseURL.absoluteString)
        let sameMac = oldKey == newKey
        try store.save(credentials)
        stop()
        await timelines.cancelPending()
        await forgetPairing(keepOutbox: sameMac)
        UserDefaults.standard.set(newKey, forKey: "timelineKey." + credentials.deviceId)
        adopt(credentials)
        restoreTimeline()
        start()
    }

    func unpair() async {
        try? await client?.unpair()
        stop()
        store.clear()
        if let credentials { UserDefaults.standard.removeObject(forKey: "timelineKey." + credentials.deviceId) }
        // Every Mac's history goes: nothing of a past pairing stays on the phone.
        await timelines.forget(key: nil)
        await forgetPairing(keepOutbox: false)
        drafts = [:]
        signals.reset()
        location.setOwnerSwitch(false)
        credentials = nil
        client = nil
        connection = .unpaired
    }

    /// Nothing from the previous pairing carries over: its rooms, bots, reactions, activity, pictures. Messages
    /// typed for the same Mac still go (its new token sends them); for another Mac they are dropped with it.
    private func forgetPairing(keepOutbox: Bool) async {
        if !keepOutbox {
            await outbox.clear()
            await recordings.clear()
        }
        pending = await outbox.pending
        pendingRecordings = await recordings.pending
        sent = [:]
        timeline = Timeline()
        oldestSeq = 0
        bots = nil
        channels = nil
        reactions = [:]
        tapped = [:]
        activity.clear()
        avatarCache = [:]
        capabilities = Capabilities()
        location.update(client: nil, wanted: false, active: false)
        basicsAt = nil
        retryBackoff.reset()
        noteConnected()
    }

    // MARK: chat

    func send(_ text: String, in room: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, repeatGuard.allow(trimmed, in: room) else { return }
        Task {
            await outbox.enqueue(text: String(trimmed.prefix(8000)), channel: room)
            pending = await outbox.pending
            await flushOutbox()
        }
    }

    /// 선택지 the owner tapped this session (message seq → choice id). Together with the outbox (which keeps
    /// `choiceSeq` on disk) it marks the picked button and keeps the others off.
    private var tapped: [Int: String] = [:]

    /// Line seq → the choice id picked there (tapped now, waiting in the outbox, or sent and on its way back).
    var chosen: [Int: String] {
        var all = tapped
        for m in pending { if let seq = m.choiceSeq, let id = m.choice { all[seq] = id } }
        for (_, s) in sent { if let seq = s.message.choiceSeq, let id = s.message.choice { all[seq] = id } }
        return all
    }

    /// Goes through the outbox like typed text (once, in order, kept while offline).
    func choose(_ choice: Choice, of seq: Int, in room: String) {
        guard chosen[seq] == nil else { return }
        tapped[seq] = choice.id
        Task {
            await outbox.enqueue(text: choice.label, channel: room, choice: choice.id, choiceSeq: seq)
            pending = await outbox.pending
            await flushOutbox()
        }
    }

    /// A choice sent late, after a newer question came: the Mac would match it to the newest one, so it goes as the
    /// button's words instead (what the owner meant, in plain text).
    private func sendsAsChoice(_ message: PendingMessage) -> Bool {
        guard message.choice != nil else { return false }
        guard let seq = message.choiceSeq else { return true }
        return timeline.openQuestion(in: message.channel) == seq
    }

    /// Sent and acknowledged (id → seq) but not on the timeline yet: still shown, so the bubble never blinks out.
    private var sent: [String: (message: PendingMessage, seq: Int)] = [:]

    /// `caughtUp`: right after catch-up — a seq at or below the newest one seen has arrived, even if it was an old
    /// line this phone never kept (a `duplicate:true` answer gives the first send's seq).
    private func pruneSent(caughtUp: Bool = false) {
        guard !sent.isEmpty else { return }
        let last = timeline.lastSeq
        sent = sent.filter { !timeline.has(seq: $0.value.seq) && !(caughtUp && $0.value.seq <= last) }
    }

    private func noteSent(_ message: PendingMessage, seq: Int) {
        if !timeline.has(seq: seq) { sent[message.id] = (message, seq) }
    }

    /// The message went to the Mac and is on its way back (shown as "보냄", no delete).
    func isSent(_ message: PendingMessage) -> Bool { sent[message.id] != nil }

    /// What was typed and not sent, per room (kept across launches).
    var drafts: [String: String] = (UserDefaults.standard.dictionary(forKey: "drafts") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(drafts, forKey: "drafts") }
    }

    private var retryTask: Task<Void, Never>?
    private var retryBackoff = Backoff()

    func flushOutbox() async {
        guard let client else { return }
        let result = await outbox.flush { [weak self] message in
            let asChoice = await self?.sendsAsChoice(message) ?? false
            let answer = try await client.sendMessage(text: asChoice ? nil : message.text, choice: asChoice ? message.choice : nil,
                                                      channel: message.channel, clientId: message.id)
            await self?.noteSent(message, seq: answer.seq)
            await self?.refreshPending()
        }
        pending = await outbox.pending
        if result.unauthorized { connection = .unauthorized }
        if !result.sent.isEmpty {
            retryBackoff.reset()
            // It went through while the stream looked down: the stream is the stale one, so reopen it now.
            if connection != .live { startStream() }
            await catchUp()
        }
        scheduleRetry(result)
    }

    private func refreshPending() async { pending = await outbox.pending }

    /// Waiting messages are tried again by themselves, 2 s doubling to a minute, until they go or the owner deletes them.
    private func scheduleRetry(_ result: FlushResult) {
        retryTask?.cancel()
        retryTask = nil
        guard running, result.retrying > 0, !result.unauthorized else { return }
        let wait = retryBackoff.fail()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flushOutbox()
        }
    }

    /// 다시 보내기 under a message that did not go.
    func resend(_ message: PendingMessage) {
        Task {
            await outbox.retry(message.id)
            pending = await outbox.pending
            retryBackoff.reset()
            await flushOutbox()
        }
    }

    /// 삭제 (long press) on a message that did not go.
    func discard(_ message: PendingMessage) {
        Task {
            await outbox.remove(message.id)
            pending = await outbox.pending
            if let seq = message.choiceSeq { tapped[seq] = nil }
        }
    }

    /// Waiting, failed, and sent-but-not-back-yet messages of a room, oldest first. Choices show as the button's label.
    func pendingMessages(in room: String) -> [PendingMessage] {
        let waiting = pending.filter { $0.channel == room && sent[$0.id] == nil }
        let arriving = sent.values.filter { $0.message.channel == room && !timeline.has(seq: $0.seq) }.map(\.message)
        return (arriving + waiting).sorted { $0.createdAt < $1.createdAt }
    }


    // MARK: extension-backed state
    /// 짧게 보기 in team and bot rooms (off by default: every line in order), remembered per room.
    var shortRooms: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "shortRooms") ?? []) {
        didSet { UserDefaults.standard.set(Array(shortRooms), forKey: "shortRooms") }
    }
    var avatarCache: [String: UIImage] = [:]
    /// Things the share extension could not send (Mac out of reach) go now.
    var sendingShared = false
    /// Files picked while the Mac was out of reach (shown as waiting bubbles in the main chat).
    var waitingFiles: [String] = []
    var sendingFiles = 0
    /// 👍 / 👎 the owner gave a bot's message this session (seq → emoji). The Mac keeps the real record.
    var reactions: [Int: String] = [:]
    /// Asks the home tab to slide the room list out.
    var openRoomList = false
    /// The 오늘 sheet on 홈 (a link can open or close it).
    var showingToday = false
    /// Document bodies read for search (key = source:id), kept for the session.
    var docBodies: [String: String] = [:]
    var docBodiesLoading: (done: Int, total: Int)?
    var docBodiesFailed = 0
    /// A search to start in 문서.
    var docQuery: String?
    /// A document to open in 문서.
    var docRoute: String?
    /// A 더보기 screen to push (`MoreView.Route` raw value).
    var moreRoute: String?
}
