import AxKitCore
import Foundation
import SwiftUI

@MainActor
extension AppModel {

    /// Reads every document not read yet, up to three at a time to stay friendly to phone rate limits.
    func loadDocBodies(_ docs: [DocShelf.Doc]) async {
        guard docBodiesLoading == nil, let client else { return }
        let todo = docs.filter { docBodies[$0.key] == nil }
        guard !todo.isEmpty else { return }
        docBodiesLoading = (0, todo.count)
        docBodiesFailed = 0
        defer { docBodiesLoading = nil }
        var index = 0
        await withTaskGroup(of: (String, String?).self) { group in
            func add() {
                guard index < todo.count else { return }
                let d = todo[index]; index += 1
                group.addTask { (d.key, try? await client.view(DocumentEnvelope.self, d.source, query: ["doc": d.id]).document?.markdown) }
            }
            for _ in 0..<3 { add() }
            for await (key, body) in group {
                if let body { docBodies[key] = body } else { docBodiesFailed += 1 }
                docBodiesLoading = ((docBodiesLoading?.done ?? 0) + 1, todo.count)
                add()
            }
        }
    }


    /// `axkit://open/...` links (widget, notifications, screenshots). Only opens screens; never acts.
    func open(_ url: URL) {
        showingToday = url.path == "/today"
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { query.first { $0.name == name }?.value }
        switch url.path {
        case "/approvals": tab = .approvals
        case "/docs": tab = .docs; docQuery = q("q")
        case "/doc": tab = .docs; docRoute = q("id")
        case "/calendar": tab = .calendar
        case "/room": showRoom(q("id") ?? "")
        case "/rooms": tab = .home; openRoomList = true
        case "/today": showRoom("")
        case "/more": tab = .more; moreRoute = q("v")
        default: showRoom("")
        }
    }
}

/// Runs a job now, then at most once per interval; requests in between are folded into one run at the end.
@MainActor final class Throttle {
    private let interval: UInt64
    private var running = false
    private var again = false

    init(seconds: Double) { interval = UInt64(seconds * 1_000_000_000) }

    func request(_ job: @escaping @MainActor () async -> Void) {
        if running { again = true; return }
        running = true
        Task {
            repeat {
                again = false
                await job()
                try? await Task.sleep(nanoseconds: interval)
            } while again
            running = false
        }
    }
}
