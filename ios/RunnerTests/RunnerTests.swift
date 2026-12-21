import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testRecordingFailuresAndRemoteEnd() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("call.wav")
    let recording = RecordingSession()
    XCTAssertThrowsError(try recording.start(file) { _ in throw CocoaError(.fileWriteOutOfSpace) })
    XCTAssertEqual(recording.path, "")
    XCTAssertFalse(recording.active)
    var pcm = Data(count: 48)
    pcm.replaceSubrange(0..<4, with: "RIFF".utf8)
    pcm.replaceSubrange(8..<16, with: "WAVEfmt ".utf8)
    pcm.replaceSubrange(36..<40, with: "data".utf8)
    pcm[28] = 4
    pcm[32] = 2
    pcm[44] = 7
    for _ in 0..<2 {
      try recording.start(file) { try pcm.write(to: URL(fileURLWithPath: $0)) }
      try recording.finish()
    }
    let merged = try Data(contentsOf: file)
    XCTAssertEqual(merged.count, 52)
    XCTAssertEqual(merged[40], 8)
    XCTAssertEqual(merged[48], 7)
    try recording.start(file) { try Data().write(to: URL(fileURLWithPath: $0)) }
    XCTAssertThrowsError(try recording.finish())
    XCTAssertEqual(recording.path, file.path)
    XCTAssertEqual(try Data(contentsOf: file), merged)
  }

  func testActualTransferRequestInvalidatesEarlierTicketOnFailure() throws {
    let transfer = TransferAttempt()
    let ticket = try transfer.send {}
    XCTAssertTrue(transfer.pending(ticket))
    XCTAssertThrowsError(try transfer.send { throw CocoaError(.userCancelled) })
    XCTAssertFalse(transfer.waiting)
    XCTAssertFalse(transfer.pending(ticket))
    let interrupted = try transfer.send { transfer.cancel() }
    XCTAssertFalse(transfer.pending(interrupted))
  }

  func testSharedScenarios() throws {
    let file = try XCTUnwrap(Bundle(for: RunnerTests.self).url(forResource: "engine_scenarios", withExtension: "tsv"))
    let contents = try String(contentsOf: file, encoding: .utf8)
    for row in contents.split(whereSeparator: { $0.isNewline }) where !row.hasPrefix("#") {
      let columns = row.split(separator: "\t").map(String.init)
      let raw = columns[1]
      let p = raw.split(separator: ",").map(String.init)
      let actual: String
      switch columns[0] {
      case "transfer": actual = simulateTransfer(p[0], Int(p[1])!)
      case "history": actual = EnginePolicy.outcome(p[0] == "incoming", p[1], p[2] == "1", p[3] == "1")
      case "account": actual = EnginePolicy.line(p[0] == "-" ? nil : p[0], p[1], p[2].components(separatedBy: "+")) ?? "-"
      case "queue": actual = EnginePolicy.queueStatus(p[0] == "registered", p[1])
      case "peer": actual = EnginePolicy.peer(raw)
      default: return XCTFail(String(row))
      }
      XCTAssertEqual(actual, columns[2], String(row))
    }
  }

  private func simulateTransfer(_ event: String, _ nowMs: Int) -> String {
    let transfer = TransferAttempt()
    let ticket = transfer.begin()
    if event == "lateAccept" { transfer.cancel() }
    if event == "error" { transfer.cancel() } else { transfer.accept(ticket) }
    if event == "refused" { transfer.cancel() }
    if event == "retryError" {
      _ = transfer.begin()
      transfer.cancel()
    }
    if nowMs >= TransferAttempt.timeoutMs && transfer.pending(ticket) { return "expired" }
    return transfer.waiting ? "waiting" : "active"
  }

  func testReversedInvitesAndUnknownCancellation() {
    let pushes = [
      PendingPush(uri: "sip:201@pbx", name: nil, aor: "sip:me@pbx", callId: "first"),
      PendingPush(uri: "sip:202@pbx", name: nil, aor: "sip:me@pbx", callId: "second"),
    ]
    XCTAssertEqual(PendingPush.match(in: pushes, callId: "second", aor: nil, uri: nil), 1)
    XCTAssertEqual(PendingPush.match(in: pushes, callId: "first", aor: nil, uri: nil), 0)
    XCTAssertNil(PendingPush.match(in: pushes, callId: "unknown", aor: nil, uri: nil))
    XCTAssertNil(PendingPush.match(in: pushes, callId: nil, aor: "me@pbx", uri: nil))
    XCTAssertEqual(PendingPush.match(in: pushes, callId: nil, aor: "me@pbx", uri: "202@pbx"), 1)
  }
}
