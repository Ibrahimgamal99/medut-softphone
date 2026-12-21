import Foundation

// Pure rules also exercised by RunnerTests against the shared scenarios.
enum EnginePolicy {
  static func outcome(_ incoming: Bool, _ state: String, _ answered: Bool, _ local: Bool) -> String {
    if answered { return "answered" }
    if incoming { return local ? "declined" : "missed" }
    return state == "cancelled" || (local && state == "ended") ? "cancelled" : "failed"
  }

  static func line(_ requested: String?, _ automatic: String?, _ enabled: [String]) -> String? {
    guard let id = requested ?? automatic, enabled.contains(id) else { return nil }
    return id
  }

  static func queueStatus(_ registered: Bool, _ event: String) -> String {
    if event == "ended" { return "unknown" }
    return registered && event == "accepted" ? "pending" : "failed"
  }

  static func peer(_ raw: String) -> String {
    let address = (raw.components(separatedBy: "<").last ?? raw)
      .components(separatedBy: CharacterSet(charactersIn: ">;?"))[0]
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^sips?:", with: "", options: [.caseInsensitive, .regularExpression])
    let parts = address.components(separatedBy: "@")
    let number = Numbers.foldDigits(parts[0])
    let numeric = number.range(of: "^[+0-9*#().\\s-]+$", options: .regularExpression) != nil
    let user = numeric ? number.replacingOccurrences(of: "[\\s().-]", with: "", options: .regularExpression) : parts[0]
    return parts.count == 2 ? user + "@" + parts[1].lowercased() : user
  }
}

final class TransferAttempt {
  static let timeoutMs = 20000
  private var generation = 0
  private(set) var waiting = false

  func begin() -> Int {
    waiting = false
    generation += 1
    return generation
  }

  func accept(_ ticket: Int) {
    if ticket == generation { waiting = true }
  }

  func cancel() {
    waiting = false
    generation += 1
  }

  func send(_ request: () throws -> Void) throws -> Int {
    let ticket = begin()
    do {
      try request()
    } catch {
      cancel()
      throw error
    }
    accept(ticket)
    return ticket
  }

  func pending(_ ticket: Int) -> Bool { waiting && ticket == generation }
}

struct PendingPush {
  let at = Date()
  let uri: String?
  let name: String?
  let aor: String?
  let callId: String?

  /// Match a named dialog first. Missing IDs may be inferred only when the
  /// caller / local account identify exactly one pending ring.
  static func match(in pushes: [PendingPush], callId: String?, aor: String?, uri: String?) -> Int? {
    let compatible = pushes.indices.filter { i in
      guard let aor = aor, let candidate = pushes[i].aor else { return true }
      return EnginePolicy.peer(aor) == EnginePolicy.peer(candidate)
    }
    if let id = callId, !id.isEmpty {
      let exact = compatible.filter { pushes[$0].callId == id }
      if exact.count == 1 { return exact[0] }
      if uri == nil { return nil } // A cancel must not consume another ring.
    }
    let candidates = compatible.filter { i in
      if callId != nil && pushes[i].callId != nil { return false }
      guard let uri = uri, let other = pushes[i].uri else { return true }
      return EnginePolicy.peer(uri) == EnginePolicy.peer(other)
    }
    return candidates.count == 1 ? candidates[0] : nil
  }
}
