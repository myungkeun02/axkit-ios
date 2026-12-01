import AxKitCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// One room: the main chat ("") or a bot's channel. Same look everywhere.
struct ChatRoomView: View {
    var room: String
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    /// The laid-out rows, rebuilt only when this room (or who speaks for it) changes — not on every redraw.
    @State private var feed = FeedCache()

    private var items: [Timeline.Item] { model.timeline.items(in: room) }
    private var bot: BotsView.Bot? { model.bots?.bot(forChannel: room) }
    @State private var openFolds: Set<String> = []
    /// The newest line is on screen; new lines scroll into view only then.
    @State private var atBottom = true
    @State private var unseenBelow = false

    /// Who speaks for this room when a line has no author: the team lead, else the assistant.
    private var lead: RoomFeed.Speaker? {
        guard !room.isEmpty, model.bots?.group(forMeeting: room) == nil, let bot else { return nil }
        return RoomFeed.Speaker(id: bot.id, name: bot.name, avatar: bot.avatar)
    }

    var body: some View {
        let rows = feed.rows(items, room: room, lead: lead, assistant: model.assistantName, timeline: model.timeline,
                             short: room.isEmpty || model.shortRooms.contains(room))
        let recent = Set(items.suffix(2).map(\.seq))
        let asking = Timeline.openQuestion(items)
        let waiting = model.pendingMessages(in: room)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if items.isEmpty && waiting.isEmpty { intro.padding(.top, 40) }
                    if model.oldestSeq > 1, let first = items.first, first.seq <= model.oldestSeq + 1 {
                        Text("이전 기록은 맥에 없어요").font(.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    ForEach(rows) { row in
                        self.row(row, recent: recent, asking: asking).id(row.id)
                    }
                    ForEach(waiting) { message in
                        PendingBubble(message: message)
                    }
                    if room.isEmpty {
                        ForEach(model.waitingFiles, id: \.self) { name in
                            OwnerBubble(text: "파일 · \(name)", footnote: "맥이 연결되면 보낼게요")
                        }
                    }
                    if let busy = model.activity[room] {
                        BusyRow(busy: busy).transition(.opacity)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .onAppear { atBottom = true; unseenBelow = false; model.markRead(room) }
                        .onDisappear { atBottom = false }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded { focused = false })
            .defaultScrollAnchor(.bottom)
            .animation(.easeOut(duration: 0.2), value: model.activity[room])
            .onChange(of: model.activity[room] != nil) { _, busy in
                if busy, atBottom { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            // The work strip above the box came or went: the box got taller or shorter, keep the last line in view.
            .onChange(of: model.work.flatMap(WorkSheet.strip) != nil) {
                if atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: waiting.count) { before, after in
                // The owner just sent something: always show it.
                if after > before { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            .onChange(of: items.last?.seq) {
                // Reading further up: leave the place alone and say there is more below.
                if atBottom {
                    // A long answer opens at its first line, not its last.
                    if case .message(let m)? = items.last, m.role != .owner, m.text.count > 600 {
                        withAnimation { proxy.scrollTo("e-\(m.seq)", anchor: .top) }
                    } else {
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    model.markRead(room)
                } else {
                    unseenBelow = true
                }
            }
            .onAppear { model.markRead(room) }
            .overlay(alignment: .bottom) {
                if unseenBelow {
                    Text("새 글 ↓")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.accentColor, in: Capsule())
                        .padding(.bottom, 8)
                        .safeTap { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }; unseenBelow = false }
                        .accessibilityLabel("새 글 보기")
                        .accessibilityAddTraits(.isButton)
                        .transition(.opacity)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.canWrite(in: room) {
                VStack(spacing: 0) {
                    WorkStrip()
                    ChatComposer(room: room, placeholder: placeholder, focused: $focused)
                }
            } else {
                Text("이 방은 보기만 해요. 지시는 \(model.assistantName)에게 해 주세요.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 12).background(.bar)
            }
        }
        .background(Theme.page)
    }

    @ViewBuilder private var intro: some View {
        if let group = model.bots?.group(forMeeting: room) {
            VStack(spacing: 8) {
                AvatarStack(names: group.bots.filter { $0.rank == "lead" }.map(\.name), size: 44)
                Text("\(group.label) 팀장회의").font(.title3.bold())
                Text("팀장들이 모여 이야기하는 방이에요. 여기에 쓰면 다음 회의 주제가 돼요.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        } else if let bot {
            VStack(spacing: 8) {
                BotAvatar(icon: nil, name: bot.name, size: 88, avatar: bot.avatar, status: bot.status)
                Text(bot.name).font(.title3.bold())
                if let role = bot.role { Text(role).foregroundStyle(.secondary) }
                Text("아직 나눈 이야기가 없어요. 여기에 쓰면 \(bot.name)에게 바로 가요.").font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        } else if room.isEmpty {
            EmptyStateView(icon: "bubble.left", title: "무엇이든 말해 보세요",
                           message: "예: \"내일 일정 알려 줘\", \"앱 버그 고쳐 줘\", \"원두 주문해 줘\"\n알맞은 봇이 있으면 \(model.assistantName)가 알아서 맡겨요.")
        } else {
            EmptyStateView(icon: "bubble.left.and.bubble.right", title: "아직 조용해요", message: "새 이야기가 생기면 여기에 보여요.")
        }
    }

    @ViewBuilder private func row(_ row: RoomFeed.Row, recent: Set<Int>, asking: Int?) -> some View {
        switch row {
        case .day(let label):
            DayLine(label: label)
        case .entry(let entry):
            FeedEntry(entry: entry, room: room, showFace: !room.isEmpty, showChoices: recent.contains(entry.seq), asking: asking == entry.seq)
        case .folded(let fold):
            FoldedRun(fold: fold, room: room, isOpen: openFolds.contains(fold.id)) {
                withAnimation(.snappy) {
                    if openFolds.contains(fold.id) { openFolds.remove(fold.id) } else { openFolds.insert(fold.id) }
                }
            }
        case .system(let item):
            switch item {
            case .notice(let n): NoticeRow(notice: n, room: room, showChoices: asking == n.seq)
            case .card(let id, _):
                if let card = model.timeline.card(id), !model.timeline.isDuplicate(id) { CardLine(card: card) }
            case .delegation(let d): DelegationRow(event: d)
            case .message: EmptyView()
            }
        }
    }

    private var placeholder: String {
        if model.bots?.group(forMeeting: room) != nil { return "팀장들에게 한마디 하기" }
        if let bot { return "\(bot.name)에게 바로 지시하기" }
        return "\(model.assistantName)에게 무엇이든 말해 보세요"
    }

    /// Photos go as JPEG, made smaller until they fit the Mac's 12 MB limit.
    static func photoForSending(_ data: Data) -> (Data, String) {
        guard var image = UIImage(data: data) else { return (data, "image/png") }
        let limit = 12 * 1024 * 1024
        var out = image.jpegData(compressionQuality: 0.85) ?? data
        while out.count > limit, max(image.size.width, image.size.height) > 800 {
            let scale = 0.7
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            out = image.jpegData(compressionQuality: 0.8) ?? out
        }
        return (out, "image/jpeg")
    }
}

/// Remembers the rows of one room; RoomFeed.build runs again only when the room's items or speaker change.
@MainActor final class FeedCache {
    private struct Key: Equatable {
        var count: Int, first: Int?, last: Int?, cards: Int, lead: RoomFeed.Speaker?, assistant: String, day: Int, short: Bool
    }
    private var key: Key?
    private var cached: [RoomFeed.Row] = []

    func rows(_ items: [Timeline.Item], room: String, lead: RoomFeed.Speaker?, assistant: String, timeline: Timeline, short: Bool) -> [RoomFeed.Row] {
        let now = Date()
        // The day is in the key so "오늘" turns into "어제" after midnight.
        let key = Key(count: items.count, first: items.first?.seq, last: items.last?.seq, cards: timeline.cards.count,
                      lead: lead, assistant: assistant, day: Int(now.timeIntervalSince1970 + 9 * 3600) / 86_400, short: short)
        if key == self.key { return cached }
        self.key = key
        cached = RoomFeed.build(items, room: room, lead: lead, assistant: assistant, cardDates: timeline.cards.mapValues(\.at), now: now, short: short)
        return cached
    }
}

/// The input box. Its own view, so typing a letter redraws only the box and not the whole room.
