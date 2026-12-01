import Foundation
import XCTest
@testable import AxKitCore

final class ProtocolAlignmentTests: XCTestCase {
    func testLockedErrorIsNotTransientAndHasClearMessage() {
        let err = APIError.locked
        XCTAssertFalse(err.isTransient)
        XCTAssertFalse(err.isFinalRefusal)
        XCTAssertTrue(err.friendlyMessage.contains("잠겼어요"))
    }

    func testChannelsViewDecodesReadSeqAndSyncsTimeline() throws {
        let json = """
        {
          "channels": [
            {
              "id": "개발",
              "label": "개발",
              "writable": true,
              "lastSeq": 42,
              "readSeq": 42,
              "unread": 0,
              "preview": "배포 준비 끝"
            },
            {
              "id": "결재",
              "label": "결재",
              "writable": false,
              "lastSeq": 50,
              "readSeq": 40,
              "unread": 3,
              "preview": "승인 요청"
            }
          ]
        }
        """
        let decoded = try EventDecoding.decoder.decode(ChannelsView.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.channels.count, 2)
        XCTAssertEqual(decoded.channels[0].readSeq, 42)
        XCTAssertEqual(decoded.channels[0].preview, "배포 준비 끝")
        XCTAssertEqual(decoded.channels[1].writable, false)

        var timeline = Timeline()
        let msgJSON = """
        {"type":"message","seq":41,"at":"2026-12-01T01:00:00Z","role":"assistant","text":"확인했어요","channel":"개발"}
        """
        if let ev = EventDecoding.event(from: Data(msgJSON.utf8)) {
            timeline.apply(ev)
        }
        XCTAssertEqual(timeline.unreadCount(in: "개발"), 1)

        timeline.syncChannelReads(decoded.channels)
        XCTAssertEqual(timeline.unreadCount(in: "개발"), 0)
        XCTAssertEqual(timeline.effectiveUnreadCount(for: decoded.channels[0]), 0)
        XCTAssertEqual(timeline.effectiveUnreadCount(for: decoded.channels[1]), 3)
    }

    func testShareEncodesNonAsciiChannelHeader() {
        let creds = ServerCredentials(baseURL: URL(string: "http://127.0.0.1:47617")!, token: "tok", deviceId: "d1", deviceName: "iPhone")
        let client = APIClient(credentials: creds)
        var req = client.request("share", method: "POST")
        let channel = "개발"
        let encoded = channel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channel
        req.setValue(encoded, forHTTPHeaderField: "x-channel")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-channel"), "%EA%B0%9C%EB%B0%9C")
        XCTAssertEqual(encoded.removingPercentEncoding, "개발")
    }
}
