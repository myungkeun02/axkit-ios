import AxKitCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// One room: the main chat ("") or a bot's channel. Same look everywhere.

struct ChatComposer: View {
    var room: String
    var placeholder: String
    var focused: FocusState<Bool>.Binding
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var draftLoaded = false
    @State private var dictation = Dictation()
    /// When dictated words last landed in the box: the send button takes that spot, so a second tap on the
    /// stop button must not send them unread.
    @State private var dictatedAt = Date.distantPast
    /// When the box was last sent: the mic takes the send button's spot, so a double tap must not start a recording.
    @State private var sentAt = Date.distantPast
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var pickingFiles = false

    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// §30: only when the Mac says it can write speech down.
    private var canDictate: Bool { model.capabilities.has("dictation") }

    /// "@" typed in the main conversation: the bots to offer.
    private var mentionChoices: [BotsView.Bot] {
        guard room.isEmpty, let bots = model.bots, let query = Mentions.query(in: draft) else { return [] }
        return Mentions.candidates(bots.allBots, query: query)
    }

    var body: some View {
        VStack(spacing: 0) {
        let choices = mentionChoices
        if !choices.isEmpty {
            MentionBar(bots: choices) { bot in draft = Mentions.insert(bot.name, into: draft) }
        }
        HStack(alignment: .bottom, spacing: 8) {
            // §37: team and bot rooms too, when the Mac puts a file in the room it came from (`share-rooms`).
            if model.canAttach(in: room) && !dictation.isBusy {
                Menu {
                    Button { pickingPhotos = true } label: { Label("사진 보내기", systemImage: "photo") }
                    Button { pickingFiles = true } label: { Label("파일 보내기", systemImage: "doc") }
                } label: {
                    Image(systemName: model.sendingFiles > 0 ? "arrow.up.doc" : "plus.circle")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                        .frame(height: 40)
                        .symbolEffect(.pulse, isActive: model.sendingFiles > 0)
                }
                .accessibilityLabel(model.sendingFiles > 0 ? "보내는 중" : "사진이나 파일 보내기")
            }
            if dictation.isRecording {
                DictationStrip(dictation: dictation)
            } else {
                TextField(dictation.phase == .transcribing ? "맥이 받아쓰는 중…" : placeholder, text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .focused(focused)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .submitLabel(.send)
                    .accessibilityIdentifier("composer")
            }
            if canDictate {
                switch dictation.phase {
                case .recording:
                    // Tap again: stop and let the Mac write it down.
                    Button { dictation.finish() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 34)).foregroundStyle(.red)
                    }
                    .accessibilityLabel("말하기 끝내고 받아쓰기")
                case .transcribing:
                    Button { dictation.cancel() } label: {
                        ZStack {
                            ProgressView()
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .frame(width: 34, height: 34)
                        .background(Theme.cardBackground, in: Circle())
                    }
                    .accessibilityLabel("받아쓰는 중, 누르면 취소")
                case .idle:
                    Button {
                        guard Date().timeIntervalSince(sentAt) > 1.2 else { return }
                        focused.wrappedValue = false
                        Task { await dictation.start() }
                    } label: {
                        Image(systemName: "mic.circle").font(.system(size: isEmpty ? 34 : 28))
                            .foregroundStyle(isEmpty ? Color.accentColor : .secondary)
                    }
                    .disabled(model.recorder.isRecording)
                    .accessibilityLabel("말로 입력하기")
                }
            }
            if !dictation.isBusy && (!isEmpty || !canDictate) {
                Button {
                    guard Date().timeIntervalSince(dictatedAt) > 1.2 else { return }
                    // The last Hangul syllable may still be in composition: finish it, then send the whole text once.
                    sentAt = Date()
                    TextComposition.finish {
                        model.send(draft, in: room)
                        draft = ""
                        sentAt = Date()
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
                }
                .disabled(isEmpty)
                .accessibilityLabel("보내기")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        }
        .onAppear { dictation.onText = { words in draft = DictationRules.insert(words, into: draft); dictatedAt = Date() } }
        .onChange(of: dictation.problem) { _, problem in
            guard let problem else { return }
            model.toast = problem
            dictation.problem = nil
        }
        .onDisappear { dictation.cancel() }
        // What was typed stays with its room, across room changes and launches.
        .onAppear { if !draftLoaded { draft = model.drafts[room] ?? ""; draftLoaded = true } }
        .onChange(of: draft) { _, text in
            let kept = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            if model.drafts[room] != kept { model.drafts[room] = kept }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoPicks, maxSelectionCount: 5, matching: .images)
        .onChange(of: photoPicks) { _, picks in
            guard !picks.isEmpty else { return }
            photoPicks = []
            Task {
                for (i, pick) in picks.enumerated() {
                    guard let data = try? await pick.loadTransferable(type: Data.self) else { continue }
                    // Decoding and shrinking a 48 MP photo takes a while: never on the main thread.
                    let (bytes, type) = await Task.detached(priority: .userInitiated) { ChatRoomView.photoForSending(data) }.value
                    model.sendFile(bytes, in: room, name: "사진-\(Int(Date().timeIntervalSince1970))-\(i + 1).\(type == "image/jpeg" ? "jpg" : "png")", contentType: type)
                }
            }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let name = url.lastPathComponent
                let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                Task {
                    // Size first (a 2 GB video is never read into memory), then read off the main thread.
                    let read: Result<Data, AttachError> = await Task.detached(priority: .userInitiated) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > AppModel.fileLimit { return .failure(.tooBig) }
                        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .failure(.unreadable) }
                        return .success(data)
                    }.value
                    switch read {
                    case .success(let data): model.sendFile(data, in: room, name: name, contentType: type)
                    case .failure(.tooBig): model.toast = AppModel.tooBigWords
                    case .failure(.unreadable): model.toast = "\(name)을(를) 열지 못했어요."
                    }
                }
            }
        }
    }

}

enum AttachError: Error { case tooBig, unreadable }

/// The owner's own line: right side, a light bubble so bots' words stay the focus.

struct DictationStrip: View {
    var dictation: Dictation

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(.red).frame(width: 8, height: 8)
            Text(DictationRules.clock(dictation.elapsed))
                .font(.subheadline.monospacedDigit())
            LevelBars(level: dictation.level)
                .frame(height: 22)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            Button("취소") { dictation.cancel() }
                .font(.subheadline)
                .accessibilityLabel("말한 것 버리기")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.red.opacity(0.6), lineWidth: 1.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("듣고 있어요, \(DictationRules.clock(dictation.elapsed))")
    }
}

private struct LevelBars: View {
    var level: Double
    private let shape: [Double] = [0.45, 0.75, 1, 0.8, 0.55, 0.9, 0.6]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(shape.indices, id: \.self) { i in
                Capsule()
                    .fill(level > 0.05 ? Color.red.opacity(0.8) : Color.secondary.opacity(0.4))
                    .frame(width: 3, height: max(3, 22 * min(1, level * 1.4) * shape[i]))
            }
        }
        .animation(.easeOut(duration: 0.08), value: level)
    }
}
