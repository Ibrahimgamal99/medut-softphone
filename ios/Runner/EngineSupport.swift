import AVFoundation
import Foundation
import Security
import SQLite3
import UIKit
import medut

// The engine's settings, accounts, history and helpers: the Swift twins of
// android/…/engine/*.kt. Keep the two in step.

/// "Numbers matching [pattern] go out through [accountId]": X is any digit, else a prefix.
struct DialRule {
  let pattern: String
  let accountId: String

  func matches(_ number: String) -> Bool {
    let n = Array(number.replacingOccurrences(of: "[\\s\\-()]", with: "", options: .regularExpression))
    let p = Array(pattern)
    if !pattern.contains("X") { return String(n).hasPrefix(pattern) }
    if n.count != p.count { return false }
    for i in 0..<n.count {
      if p[i] == "X" {
        if !n[i].isNumber { return false }
      } else if p[i] != n[i] {
        return false
      }
    }
    return true
  }
}

/// The app settings the engine works from, as Dart last pushed them
/// (`setConfig`) and kept across launches, so a call that rings with no
/// Flutter UI follows the same rules and speaks the same language.
struct EngineConfig {
  let raw: [String: Any]

  init(_ raw: [String: Any] = [:]) { self.raw = raw }

  private func s(_ k: String, _ d: String) -> String { raw[k] as? String ?? d }
  private func b(_ k: String, _ d: Bool) -> Bool { (raw[k] as? NSNumber)?.boolValue ?? (raw[k] as? Bool) ?? d }
  private func i(_ k: String, _ d: Int) -> Int { (raw[k] as? NSNumber)?.intValue ?? d }
  private func strings(_ k: String) -> [String] { (raw[k] as? [Any])?.compactMap { $0 as? String } ?? [] }

  /// Translated text from Dart's string table, so native and Flutter share one.
  func label(_ key: String, _ fallback: String, _ args: [String: String] = [:]) -> String {
    var t = (raw["labels"] as? [String: Any])?[key] as? String ?? ""
    if t.isEmpty { t = fallback }
    for (k, v) in args { t = t.replacingOccurrences(of: "{\(k)}", with: v) }
    return t
  }

  var dark: Bool { b("dark", false) }
  var rtl: Bool { b("rtl", false) }
  var codecs: [String] { strings("codecs").isEmpty ? ["alaw", "ulaw", "opus"] : strings("codecs") }
  var jitterMode: String { s("jitterMode", "auto") }
  var aecMode: Int { i("aecMode", 2) }
  var noiseSuppression: Bool { b("ns", true) }
  var autoGain: Bool { b("agc", true) }
  var forceRelay: Bool { b("forceRelay", false) }
  var regExpires: Int { i("regExpires", 300) }
  var keepaliveSec: Int { i("keepaliveSec", 30) }
  var debugLogging: Bool { b("debugLogging", false) }
  var traceSip: Bool { b("traceSip", false) }
  var iceServers: [ICEServer] {
    (raw["iceServers"] as? [[String: Any]] ?? []).compactMap { o in
      let url = (o["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
      if url.isEmpty { return nil }
      func opt(_ k: String) -> String? {
        let v = (o[k] as? String ?? "").trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
      }
      return ICEServer(url: url, username: opt("user"), password: opt("pass"))
    }
  }
  /// A file path, or "system".
  var ringtone: String { s("ringtone", "system") }
  var vibrate: Bool { b("vibrate", true) }
  var ringback: Bool { b("ringback", true) }
  var autoAnswer: Bool { b("autoAnswer", false) }
  var autoAnswerDelay: Int { i("autoAnswerDelay", 3) }
  /// A number tapped elsewhere is called at once; off, it waits in the keypad.
  var linkOneTap: Bool { b("linkOneTap", true) }
  var showCallQuality: Bool { b("showCallQuality", true) }
  var blocked: Set<String> { Set(strings("blocked")) }
  var status: String { s("status", "available") }
  var officeHours: Bool { b("officeHours", false) }
  var officeDays: [Int] { s("officeDays", "7,1,2,3,4").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
  var officeStart: String { s("officeStart", "09:00") }
  var officeEnd: String { s("officeEnd", "17:00") }
  var letFavourites: Bool { b("letFavourites", true) }
  var letRepeat: Bool { b("letRepeat", true) }
  var favourites: Set<String> { Set(strings("favourites")) }
  /// Colleagues on the Team list: (name, extension).
  var watched: [(String, String)] {
    (raw["watched"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["ext"] as? String ?? "") }
  }
  var recordingMode: String { s("recordingMode", "manual") }
  var recordingDir: String { s("recordingDir", "") }
  var dialRules: [DialRule] {
    (raw["dialRules"] as? [[String: Any]] ?? []).map {
      DialRule(pattern: $0["pattern"] as? String ?? "", accountId: $0["accountId"] as? String ?? "")
    }
  }
  var activitySeenAt: Double { (raw["activitySeenAt"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000 }

  /// The status in force now: Do not disturb outside office hours when that
  /// switch is on, otherwise the one the user picked.
  func effectiveStatus(_ now: Date = Date()) -> String {
    if !officeHours { return status }
    func mins(_ hhmm: String) -> Int {
      let p = hhmm.split(separator: ":").map { Int($0) ?? 0 }
      return (p.first ?? 0) * 60 + (p.count > 1 ? p[1] : 0)
    }
    let cal = Calendar(identifier: .gregorian)
    let c = cal.dateComponents([.weekday, .hour, .minute], from: now)
    // Calendar: Sunday 1 … Saturday 7; Dart: Monday 1 … Sunday 7.
    let weekday = (c.weekday ?? 1) == 1 ? 7 : (c.weekday ?? 1) - 1
    let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
    let start = mins(officeStart), end = mins(officeEnd)
    let day = start > end && m < end ? ((weekday + 5) % 7) + 1 : weekday
    let inHours = start > end ? (m >= start || m < end) : (m >= start && m < end)
    return officeDays.contains(day) && inHours ? status : "dnd"
  }

  private static let defaultsKey = "medut.engine.config"

  private static let vault = EngineVault(account: "config")

  static func load() -> EngineConfig {
    let old = UserDefaults.standard.data(forKey: defaultsKey)
    guard let data = (try? vault.read()) ?? old,
          let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return EngineConfig() }
    if old != nil { try? save(raw) }
    return EngineConfig(raw)
  }

  static func save(_ raw: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
    if try vault.read() != data { try vault.write(data) }
    UserDefaults.standard.removeObject(forKey: defaultsKey)
  }
}

/// Status feature codes as each PBX ships them (kPbxPresets in lib/core/accounts.dart).
private let pbxPresets: [String: [String: String]] = [
  "freepbx": ["dndOn": "*78", "dndOff": "*79", "queueLogin": "*45", "queueLogout": "*45"],
  "fusionpbx": ["dndOn": "*78", "dndOff": "*79", "queueLogin": "*22", "queueLogout": "*22"],
  "3cx": ["dndOn": "", "dndOff": "", "queueLogin": "*62", "queueLogout": "*63"],
]

/// One SIP account as the user configured it: the JSON of Dart's
/// `SipAccountConfig.toJson()` plus `password` and `turnPass`.
struct AccountCfg {
  let json: [String: Any]

  private func s(_ k: String, _ d: String = "") -> String { json[k] as? String ?? d }
  private func b(_ k: String, _ d: Bool) -> Bool { (json[k] as? NSNumber)?.boolValue ?? (json[k] as? Bool) ?? d }

  var id: String { s("id") }
  var name: String { s("name") }
  var user: String { s("user") }
  var domain: String { s("domain") }
  var password: String { s("password") }
  var transport: String { s("transport", "udp") }
  var port: Int { (json["port"] as? NSNumber)?.intValue ?? 0 }
  var serverUrl: String { s("serverUrl") }
  var authUser: String { s("authUser") }
  var displayName: String { s("displayName") }
  var outboundProxy: String { s("outboundProxy") }
  var mediaEnc: String { s("mediaEnc", "none") }
  var ice: Bool { b("ice", false) }
  var stun: String { s("stun") }
  var turn: String { s("turn") }
  var turnUser: String { s("turnUser") }
  var turnPass: String { s("turnPass") }
  var verifyTls: Bool { b("verifyTls", true) }
  var enabled: Bool { b("enabled", true) }
  var isDefault: Bool { b("isDefault", false) }
  var push: Bool { b("push", true) }
  var dtmf: String { s("dtmf", "rfc4733") }
  var recordCalls: Bool { b("recordCalls", true) }
  var dialPrefix: String { s("dialPrefix") }
  var plusReplace: String { s("plusReplace") }
  var headers: String { s("headers") }
  var pbx: String { s("pbx", "freepbx") }

  var aor: String { port > 0 ? "\(user)@\(domain):\(port)" : "\(user)@\(domain)" }
  var label: String { name.isEmpty ? domain : name }

  func code(_ key: String) -> String {
    if let own = json["codes"] as? [String: Any], let v = own[key] as? String { return v }
    return pbxPresets[pbx]?[key] ?? ""
  }

  /// The app-wide codec order, except that a web link puts Opus first.
  func codecsFrom(_ order: [String]) -> [String] {
    transport == "ws" || transport == "wss" ? ["opus"] + order.filter { $0 != "opus" } : order
  }

  /// What the SDK account is built from: a change here re-creates it.
  func signature(_ config: EngineConfig, pushProvider: String) -> String {
    var j = json
    for k in ["name", "isDefault", "voicemail", "recordCalls", "dialPrefix", "plusReplace", "pbx", "codes"] {
      j.removeValue(forKey: k)
    }
    let body = (try? JSONSerialization.data(withJSONObject: j, options: [.sortedKeys]))
      .flatMap { String(data: $0, encoding: .utf8) } ?? ""
    let ice = config.iceServers.map { "\($0.url)|\($0.username ?? "")|\($0.password ?? "")" }.joined(separator: ",")
    return "\(body)|\(push ? pushProvider : "")|\(ice)|\(config.forceRelay)|\(config.codecs)"
  }

  func toSDK(_ config: EngineConfig, pushProvider: PushProvider, pushToken: String?) -> AccountConfig {
    func opt(_ v: String) -> String? {
      let t = v.trimmingCharacters(in: .whitespaces)
      return t.isEmpty ? nil : t
    }
    var c = AccountConfig(uri: aor, password: password)
    let transports: [String: Transport] = ["tcp": .tcp, "tls": .tls, "ws": .ws, "wss": .wss]
    c.transport = transports[transport] ?? .udp
    c.serverURL = transport == "ws" || transport == "wss" ? opt(serverUrl) : nil
    c.authUser = opt(authUser)
    c.displayName = opt(displayName)
    c.outboundProxy = opt(outboundProxy)
    c.mediaEncryption = mediaEnc == "sdes" ? .sdes : mediaEnc == "dtls" ? .dtlsSRTP : .none
    c.iceEnabled = ice
    c.stunServer = opt(stun)
    c.turnServer = opt(turn)
    c.turnUser = opt(turnUser)
    c.turnPass = opt(turnPass)
    c.iceServers = config.iceServers
    c.iceTransportPolicy = config.forceRelay ? .relay : .all
    c.verifyTLS = verifyTls
    let usePush = push && pushToken != nil && pushProvider != .none
    c.pushProvider = usePush ? pushProvider : .none
    c.pushToken = usePush ? pushToken : nil
    c.audioCodecs = codecsFrom(config.codecs)
    c.dtmfMode = dtmf == "info" ? .sipInfo : dtmf == "auto" ? .auto : .rfc4733
    return c
  }

  /// "Name: value" lines of [headers].
  func headerPairs() -> [(String, String)] {
    headers.split(separator: "\n").compactMap { line in
      guard let i = line.firstIndex(of: ":"), i != line.startIndex else { return nil }
      return (line[..<i].trimmingCharacters(in: .whitespaces),
              line[line.index(after: i)...].trimmingCharacters(in: .whitespaces))
    }
  }
}

/// The accounts, kept by native so a VoIP push can register them with no
/// Flutter UI: one Keychain item (the SIP and TURN passwords are in it).
private struct EngineVault {
  let account: String

  private var query: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.medut.app.accounts",
     kSecAttrAccount as String: account]
  }

  func read() throws -> Data? {
    var q = query
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &out)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = out as? Data else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return data
  }

  func write(_ data: Data) throws {
    let attrs: [String: Any] = [kSecValueData as String: data,
                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
    if status == errSecItemNotFound {
      var add = query
      add.merge(attrs) { $1 }
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess, try read() == data else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
  }
}

final class AccountRepository {
  private let vault = EngineVault(account: "accounts")
  private var cache: [AccountCfg]?

  func all() -> [AccountCfg] {
    if let c = cache { return c }
    guard let list = try? readPersisted() else { return [] }
    cache = list
    return list
  }

  func readPersisted() throws -> [AccountCfg] {
    guard let data = try vault.read() else { return [] }
    guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return list.map(AccountCfg.init(json:))
  }

  func replace(_ list: [AccountCfg]) throws {
    _ = try readPersisted()
    try vault.write(JSONSerialization.data(withJSONObject: list.map { $0.json }))
    cache = list
  }

  func byId(_ id: String?) -> AccountCfg? { all().first { $0.id == id } }

  func defaultAccount() -> AccountCfg? {
    let enabled = all().filter { $0.enabled }
    return enabled.first { $0.isDefault } ?? enabled.first
  }
}

/// Writes finished calls and SIP messages into `medut.db`, the database the
/// Flutter history screens read (lib/core/db.dart, sqflite's Documents/).
/// Dart owns the schema; the app is opened before any account exists, so the
/// file is there by the time a call can be written.
final class HistoryWriter {
  private var db: OpaquePointer?
  private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private func open() -> OpaquePointer? {
    if let db = db { return db }
    guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
    let path = docs.appendingPathComponent("medut.db").path
    guard FileManager.default.fileExists(atPath: path) else {
      NSLog("Medut: medut.db not created yet; nothing written")
      return nil
    }
    var handle: OpaquePointer?
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
      sqlite3_close(handle)
      return nil
    }
    // sqflite holds its own connection to the same file.
    sqlite3_busy_timeout(handle, 3000)
    if userVersion(handle) == 4 { upgradeTo5(handle) }
    db = handle
    return handle
  }

  private func userVersion(_ db: OpaquePointer?) -> Int {
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK,
          sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
    return Int(sqlite3_column_int(stmt, 0))
  }

  /// Updated, and a call arrives before the app has opened its history: the
  /// app's own upgrade (lib/core/db.dart, repairQuality) would then put the
  /// row written here through a repair meant for the old rows. Do it here
  /// first, the same statements, so the app finds nothing left to upgrade.
  private func upgradeTo5(_ db: OpaquePointer?) {
    let sql = """
      BEGIN IMMEDIATE;
      UPDATE calls SET mos = mos_rx, mos_rx = mos, mos_min = NULL;
      UPDATE calls SET rtt = NULL WHERE rtt = 0;
      UPDATE calls SET jitter = NULL, loss = NULL WHERE jitter = 0 AND IFNULL(loss, 0) = 0;
      UPDATE calls SET mos = NULL WHERE rtt IS NULL AND jitter IS NULL AND ROUND(mos, 2) IN (4.41, 4.43);
      UPDATE calls SET mos_rx = NULL WHERE rtt IS NULL AND ROUND(mos_rx, 2) IN (4.41, 4.43);
      UPDATE calls SET mos = NULL, mos_rx = NULL, rtt = NULL, jitter = NULL, loss = NULL, packets_lost = NULL, codec = '', ice = '', remote_media = '', encryption = '' WHERE IFNULL(remote_media, '') IN ('', '?');
      PRAGMA user_version = 5;
      COMMIT;
      """
    if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
      NSLog("Medut: upgrade medut.db failed")
      sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
    }
  }

  /// Inserts [row] (column → Int, Double, String or nil) into [table].
  @discardableResult
  func insert(_ table: String, _ row: [String: Any?]) -> Bool {
    guard let db = open() else { return false }
    let cols = Array(row.keys)
    let sql = "INSERT INTO \(table) (\(cols.joined(separator: ","))) VALUES (\(cols.map { _ in "?" }.joined(separator: ",")))"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
    defer { sqlite3_finalize(stmt) }
    for (i, k) in cols.enumerated() {
      let idx = Int32(i + 1)
      switch row[k] ?? nil {
      case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
      case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
      case let v as Double: sqlite3_bind_double(stmt, idx, v)
      case let v as Float: sqlite3_bind_double(stmt, idx, Double(v))
      case let v as String: sqlite3_bind_text(stmt, idx, v, -1, transient)
      default: sqlite3_bind_null(stmt, idx)
      }
    }
    return sqlite3_step(stmt) == SQLITE_DONE
  }

  func addMessage(accountId: String, peer: String, body: String, outgoing: Bool) {
    insert("messages", ["account_id": accountId, "peer": peer, "body": body, "outgoing": outgoing ? 1 : 0,
                        "at": Int(Date().timeIntervalSince1970 * 1000), "read": outgoing ? 1 : 0])
  }

  private func count(_ sql: String, _ args: [String]) -> Int {
    guard let db = open() else { return 0 }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
    defer { sqlite3_finalize(stmt) }
    for (i, a) in args.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), a, -1, transient) }
    return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
  }

  func missedSince(_ since: Double) -> Int {
    count("SELECT COUNT(*) FROM calls WHERE result='missed' AND started_at > ?", [String(Int64(since))])
  }

  /// [calledRecently] on a connection of its own, for the SDK's event
  /// thread (the incoming-call filter).
  static func calledRecentlyReadOnly(_ number: String) -> Bool {
    guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
    var db: OpaquePointer?
    guard sqlite3_open_v2(docs.appendingPathComponent("medut.db").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      sqlite3_close(db)
      return false
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 1000)
    var stmt: OpaquePointer?
    let sql = "SELECT COUNT(*) FROM calls WHERE number = ? AND started_at > ?"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, number, -1, transient)
    sqlite3_bind_int64(stmt, 2, Int64(Date().timeIntervalSince1970 * 1000) - 3 * 60 * 1000)
    return sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int64(stmt, 0) > 0
  }

  /// Two calls from the same number within 3 minutes: "repeat caller".
  func calledRecently(_ number: String) -> Bool {
    let since = Int64(Date().timeIntervalSince1970 * 1000) - 3 * 60 * 1000
    return count("SELECT COUNT(*) FROM calls WHERE number = ? AND started_at > ?", [number, String(since)]) > 0
  }
}

/// Call quality: the grade, the weak-link rule, and the figures a call keeps
/// for its history (lib/sip/quality.dart and Quality.kt: keep the three the same).
///
/// Targets are the usual VoIP ones (ITU-T G.114 / Cisco): round trip up to
/// 300 ms (G.114's 150 ms is one way), jitter up to 30 ms, loss up to 1 %.
/// A figure misses only when it is above its target.
enum Quality {
  static let rttTargetMs = 300.0
  static let jitterTargetMs = 30.0
  static let lossTargetPct = 1.0

  /// Where a call sounds bad: MOS under 3.6 (E-model R < 70), or one figure in
  /// the poor band on its own, for `weakAfterBadTicks` ticks in a row.
  static let weakMosBelow = 3.6
  static let weakLossPct = 3.0
  static let weakJitterMs = 50.0
  static let weakRttMs = 400.0
  static let weakAfterBadTicks = 2

  /// Grade 0–4: 4 excellent · 3 good · 2 fair · 1 poor · 0 checking (nothing
  /// measured yet). Missing a target counts once, missing it twice over counts
  /// twice; a figure not measured is skipped, never a pass.
  static func level(mos: Double?, rtt: Double?, jitter: Double?, loss: Double?) -> Int {
    var byMos: Int?
    // Graded as shown (one decimal): 4.27 reads "4.3", the same as 4.31.
    if let raw = mos, raw > 0 {
      let m = (raw * 10).rounded() / 10
      byMos = m >= 4.3 ? 4 : m >= 3.6 ? 3 : m >= 3.1 ? 2 : 1
    }
    var measured = 0
    var misses = 0
    func judge(_ v: Double?, _ target: Double) {
      guard let v = v else { return }
      measured += 1
      if v > target * 2 { misses += 2 } else if v > target { misses += 1 }
    }
    judge(rtt, rttTargetMs)
    judge(jitter, jitterTargetMs)
    judge(loss, lossTargetPct)
    let byNetwork: Int? = measured == 0 ? nil : (misses == 0 ? 4 : misses == 1 ? 2 : 1)
    // Excellent needs a MOS: clean counters alone are not evidence of one.
    guard let mosGrade = byMos else { return byNetwork.map { min($0, 3) } ?? 0 }
    guard let net = byNetwork else { return mosGrade }
    return min(mosGrade, net)
  }

  /// A codec as people write it: "opus" is Opus, the rest in capitals (PCMU, G722).
  static func codecLabel(_ name: String) -> String {
    name.lowercased() == "opus" ? "Opus" : name.uppercased()
  }

  /// A network path end as WebRTC writes it (host, srflx, prflx, relay), as on the desktop.
  static func iceLabel(_ type: ICECandidateType) -> String {
    switch type {
    case .host: return "host"
    case .serverReflexive: return "srflx"
    case .peerReflexive: return "prflx"
    case .relay: return "relay"
    case .none: return "none"
    }
  }

  static func wordKey(_ level: Int) -> String {
    ["signalChecking", "signalPoor", "signalFair", "signalGood", "signalExcellent"][max(0, min(4, level))]
  }

  static func wordFallback(_ level: Int) -> String {
    ["Checking…", "Poor", "Fair", "Good", "Excellent"][max(0, min(4, level))]
  }
}

/// One stats tick, reduced to what it measured: a figure is nil until there is
/// something behind it. The SDK scores a stream from zeros until its first RTCP
/// figures exist, which reads as a flawless MOS 4.4 with 0 ms jitter, so this
/// side's figures count only once audio has arrived and one of them has moved
/// off zero. Round trip needs the other side's receiver report: 0 is "not
/// measured", never "no delay".
struct Tick {
  /// What this phone hears (receive-path listening MOS).
  let mos: Double?
  /// What the other side hears (send-path listening MOS).
  let mosThem: Double?
  let jitterMs: Double?
  /// Receive-side loss over the last window.
  let lossPct: Double?
  /// `lossPct` less the share of lost frames Opus FEC rebuilt: what is heard.
  let audibleLossPct: Double?
  let rttMs: Double?
  /// Audio from the other side has arrived.
  let audio: Bool

  var level: Int { Quality.level(mos: mos, rtt: rttMs, jitter: jitterMs, loss: audibleLossPct) }

  /// In the poor band: one tick toward the weak-link warning.
  var bad: Bool {
    (mos.map { $0 < Quality.weakMosBelow } ?? false)
      || (audibleLossPct.map { $0 > Quality.weakLossPct } ?? false)
      || (jitterMs.map { $0 > Quality.weakJitterMs } ?? false)
      || (rttMs.map { $0 > Quality.weakRttMs } ?? false)
  }

  init(mos: Double?, mosThem: Double?, jitterMs: Double?, lossPct: Double?, audibleLossPct: Double?,
       rttMs: Double?, audio: Bool) {
    self.mos = mos
    self.mosThem = mosThem
    self.jitterMs = jitterMs
    self.lossPct = lossPct
    self.audibleLossPct = audibleLossPct
    self.rttMs = rttMs
    self.audio = audio
  }

  init(_ s: MediaStats) {
    let audio = s.packetsReceived > 0
    let heard = audio && s.mosLQRx > 0
      && (s.jitterMs > 0 || s.rttMs > 0 || s.lossPctRx > 0 || s.packetsLostRx > 0)
    // The other side's receiver report is what moves these.
    let theirReport = s.mosLQ > 0 && (s.rttMs > 0 || s.txJitterMs > 0 || s.lossPct > 0)
    let loss = heard ? Double(s.lossPctRx) : nil
    let gaps = Double(s.fecRecovered) + Double(s.plcConcealed)
    self.init(
      mos: heard ? Double(s.mosLQRx) : nil,
      mosThem: theirReport ? Double(s.mosLQ) : nil,
      jitterMs: heard ? Double(s.jitterMs) : nil,
      lossPct: loss,
      audibleLossPct: loss.map { gaps == 0 ? $0 : $0 * Double(s.plcConcealed) / gaps },
      rttMs: s.rttMs > 0 ? Double(s.rttMs) : nil,
      audio: audio)
  }
}

/// A call's quality from its ticks: the latest one for the live grade, the
/// weak-link run, and the talk-time averages the history keeps. Only ticks
/// while talking count toward the averages and the weak link.
final class CallFigures {
  private(set) var last: Tick?
  /// Audio has arrived at some point: the call had a media path.
  private(set) var audio = false
  private var badRun = 0
  private var mosSum = 0.0, mosN = 0, mosLow = 0.0
  private var jitterSum = 0.0, lossSum = 0.0
  private var rttSum = 0.0, rttN = 0
  private var themSum = 0.0, themN = 0

  func add(_ t: Tick, talking: Bool) {
    last = t
    if t.audio { audio = true }
    guard talking else { return }
    badRun = t.bad ? badRun + 1 : 0
    if let m = t.mos {
      mosSum += m
      mosLow = mosN == 0 ? m : min(mosLow, m)
      mosN += 1
      jitterSum += t.jitterMs ?? 0
      lossSum += t.lossPct ?? 0
    }
    if let r = t.rttMs { rttSum += r; rttN += 1 }
    if let m = t.mosThem { themSum += m; themN += 1 }
  }

  /// Bad ticks in a row: the link is weak even with no SDK event saying so.
  var weak: Bool { badRun >= Quality.weakAfterBadTicks }
  var mos: Double? { mosN > 0 ? mosSum / Double(mosN) : nil }
  var mosMin: Double? { mosN > 0 ? mosLow : nil }
  var mosThem: Double? { themN > 0 ? themSum / Double(themN) : nil }
  var jitterMs: Double? { mosN > 0 ? jitterSum / Double(mosN) : nil }
  var lossPct: Double? { mosN > 0 ? lossSum / Double(mosN) : nil }
  var rttMs: Double? { rttN > 0 ? rttSum / Double(rttN) : nil }
}

/// Numbers and SIP addresses, written the way lib/sip/sip_service.dart does.
enum Numbers {
  // In an Arabic line "+20 100 123 4567" comes out as "4567 123 100 20+": the
  // "+", spaces and dashes take the line's direction. A left-to-right isolate
  // (U+2066 … U+2069) keeps a number whole and in order; the marks are invisible.
  // Service codes too: the "*" and "#" of *43 or *72*1002# flip the same way.
  private static let numberRun = try! NSRegularExpression(pattern: #"[+(*#]?\d[\d\s().\-*#]*[\d*#]|[+*#]\d"#)
  private static let reorderable = try! NSRegularExpression(pattern: #"[+*#]\d|\d[*#]|\d[\s().\-]+\d"#)

  private static func hasReorderable(_ s: String) -> Bool {
    reorderable.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
  }

  /// [text] with each phone number in it kept left to right; plain digits and names as they are.
  static func ltrNumbers(_ text: String) -> String {
    guard hasReorderable(text) else { return text }
    var out = ""
    var last = text.startIndex
    for m in numberRun.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      guard let r = Range(m.range, in: text) else { continue }
      out += text[last..<r.lowerBound]
      let run = String(text[r])
      out += hasReorderable(run) ? "\u{2066}\(run)\u{2069}" : run
      last = r.upperBound
    }
    out += text[last...]
    return out
  }

  private static func replacing(_ s: String, _ pattern: String, _ with: String = "") -> String {
    s.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
  }

  /// "sip:201@pbx;transport=tls" or "Sara <sip:201@pbx>" -> "201".
  static func userPart(_ uri: String) -> String {
    var s = replacing(replacing(uri, "^.*<"), ">.*$")
    s = replacing(s, "^sips?:")
    if let at = s.firstIndex(of: "@"), at != s.startIndex { return String(s[..<at]) }
    return s
  }

  static func uriFor(_ input: String, domain: String, port: Int, plusReplace: String, dialPrefix: String) -> String {
    var s = replacing(input.trimmingCharacters(in: .whitespaces), "^sips?:")
    let user = String(s.prefix { $0 != "@" })
    let digits = foldDigits(user)
    if digits.range(of: #"^[+0-9*#().\s-]+$"#, options: .regularExpression) != nil {
      s = digits + s.dropFirst(user.count)
    }
    if s.contains("@") { return s }
    s = replacing(s, "[\\s\\-().]")
    if s.hasPrefix("+") && !plusReplace.isEmpty { s = plusReplace + s.dropFirst() }
    // The line-out prefix is for outside numbers, not extensions or codes.
    if !dialPrefix.isEmpty && s.range(of: "^\\+?\\d{7,}$", options: .regularExpression) != nil { s = dialPrefix + s }
    return port > 0 ? "\(s)@\(domain):\(port)" : "\(s)@\(domain)"
  }

  /// The Refer-To of a transfer: a full sip: URI.
  static func referUri(_ uri: String) -> String {
    uri.range(of: "^sips?:", options: [.regularExpression, .caseInsensitive]) != nil ? uri : "sip:\(uri)"
  }

  /// Arabic-Indic and Persian digits as 0-9, one for one.
  static func foldDigits(_ s: String) -> String {
    String(String.UnicodeScalarView(s.unicodeScalars.map { u in
      switch u.value {
      case 0x0660...0x0669: return Unicode.Scalar(0x30 + u.value - 0x0660)!
      case 0x06F0...0x06F9: return Unicode.Scalar(0x30 + u.value - 0x06F0)!
      default: return u
      }
    }))
  }

  /// A number as written by people, as a dial string: digits, * and #, and a leading + kept.
  static func dialString(_ raw: String) -> String {
    let s = foldDigits(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    let digits = s.filter { "0123456789*#".contains($0) }
    return s.hasPrefix("+") && !digits.isEmpty ? "+" + digits : digits
  }

  /// The number in a `tel:` link's body (or a contact handle): without its
  /// parameters (`;ext=`, `;phone-context=`) and pauses (`,`).
  static func linkTarget(_ raw: String) -> String {
    let body = raw.trimmingCharacters(in: .whitespaces)
      .split(whereSeparator: { $0 == ";" || $0 == "," }).first.map(String.init) ?? ""
    return dialString(String(body.drop(while: { $0 == "/" })))
  }

  /// "<code> <phrase>" of a SIP response at the start of [reason], or nil.
  static func sipStatus(_ reason: String?) -> (code: Int, phrase: String)? {
    guard let r = reason,
          let m = r.range(of: "^\\s*[1-6]\\d\\d\\b", options: .regularExpression) else { return nil }
    let code = Int(r[m].trimmingCharacters(in: .whitespaces)) ?? 0
    // The phrase only: a Reason header's tail (",Q.850;cause=17") is not for people.
    let phrase = r[m.upperBound...].split(whereSeparator: { $0 == "," || $0 == ";" }).first.map(String.init) ?? ""
    return (code, phrase.trimmingCharacters(in: .whitespaces))
  }

  /// An outgoing call's RINGING means the far end rings with "180 Ringing".
  /// "183 Session Progress" is early media only (a carrier announcement
  /// rides on one). No status at all reads as ringing.
  static func farEndRinging(_ reason: String?) -> Bool {
    guard let st = sipStatus(reason) else { return true }
    return st.code == 180
  }

  /// Rang, then ended with a timeout-like status (408 / 480, or 503 when a
  /// PBX's ring time runs out): nobody picked up. Anything else was refused.
  static func rangOut(_ rang: Bool, _ code: Int) -> Bool { rang && [408, 480, 503].contains(code) }

  /// The same number however it is written: the last nine digits.
  static func sameNumber(_ a: String, _ b: String) -> Bool {
    if a.contains("@") || b.contains("@") { return a == b }
    func tail(_ n: String) -> String {
      let d = foldDigits(n).filter { $0.isNumber }
      return d.count > 9 ? String(d.suffix(9)) : d
    }
    let x = tail(a)
    return !x.isEmpty && x == tail(b)
  }
}

/// Call recordings: names, and fixing the WAV header of one the SDK left unfinished.
enum Recordings {
  static func dir(_ config: EngineConfig) -> URL {
    if !config.recordingDir.isEmpty { return URL(fileURLWithPath: config.recordingDir) }
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    return docs.appendingPathComponent("Recordings", isDirectory: true)
  }

  /// `201 Sara_261013_182405.wav`, the way the phone's own recorder names them.
  static func name(number: String, name: String, at: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyMMdd_HHmmss"
    var who: [String] = []
    for p in [number.trimmingCharacters(in: .whitespaces), name.trimmingCharacters(in: .whitespaces)]
      where !p.isEmpty && !who.contains(p) { who.append(p) }
    var safe = who.joined(separator: " ")
      .replacingOccurrences(of: "[\\\\/:*?\"<>|\\x00-\\x1f]+", with: "_", options: .regularExpression)
    safe = safe.replacingOccurrences(of: "^[_\\s]+|[_\\s]+$", with: "", options: .regularExpression)
    return "\(safe.isEmpty ? "call" : safe)_\(f.string(from: at)).wav"
  }

  static func repairWav(_ path: String) {
    guard !path.isEmpty, let h = FileHandle(forUpdatingAtPath: path) else { return }
    defer { try? h.close() }
    let len = h.seekToEndOfFile()
    guard len >= 44 else { return }
    h.seek(toFileOffset: 0)
    let head = [UInt8](h.readData(ofLength: 44))
    func tag(_ at: Int) -> String { String(bytes: head[at..<at + 4], encoding: .ascii) ?? "" }
    guard head.count == 44, tag(0) == "RIFF", tag(8) == "WAVE", tag(36) == "data" else { return }
    func u32(_ at: Int) -> UInt64 { (0..<4).reduce(0) { $0 | UInt64(head[at + $1]) << (8 * UInt64($1)) } }
    let align = UInt64(max(1, min(64, Int(head[32]) | Int(head[33]) << 8)))
    let data = ((len - 44) / align) * align
    if u32(40) == data && u32(4) == 36 + data { return }
    func le(_ v: UInt64) -> Data { Data((0..<4).map { UInt8((v >> (8 * UInt64($0))) & 0xff) }) }
    h.seek(toFileOffset: 4)
    h.write(le(36 + data))
    h.seek(toFileOffset: 40)
    h.write(le(data))
  }

  static func wavSeconds(_ path: String) -> Int? {
    guard !path.isEmpty, let h = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? h.close() }
    let head = [UInt8](h.readData(ofLength: 44))
    guard head.count == 44 else { return nil }
    let byteRate = Int(head[28]) | Int(head[29]) << 8 | Int(head[30]) << 16 | Int(head[31]) << 24
    let len = Int(h.seekToEndOfFile())
    return byteRate > 0 ? (len - 44) / byteRate : nil
  }
}

/// The connection log and the SIP trace (Settings → Diagnostics), with
/// sequence numbers so Flutter fetches only what it has not seen.
/// The two logs Settings shows: the connection log and the SIP trace, as
/// EngineLog.kt keeps them. Every line is redacted first ([redact]):
/// passwords, digest answers and tokens never reach the screen, the file or
/// a shared log. Both are also written to Application Support/logs/medut.log
/// (and one older file, 1 MB each) every 2 s; the file stays on the phone.
enum EngineLog {
  private final class Ring {
    let max: Int
    var lines: [String] = []
    var seq = 0
    init(_ max: Int) { self.max = max }
    func add(_ l: String) {
      lines.append(l)
      seq += 1
      if lines.count > max { lines.removeFirst(lines.count - max) }
    }
  }

  private static let conn = Ring(1000)
  private static let sip = Ring(400)
  private static let lock = NSLock()
  private static var unwritten = ""
  private static let queue = DispatchQueue(label: "medut.log")
  private static var timer: DispatchSourceTimer?
  private static let maxFileBytes = 1024 * 1024

  private static let dir: URL? = {
    guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
    let d = base.appendingPathComponent("logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
  }()

  private static func stamp(_ format: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = format
    return f.string(from: Date())
  }

  /// At engine start: write the file every 2 s from now on.
  static func start() {
    lock.lock()
    defer { lock.unlock() }
    guard timer == nil else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + 2, repeating: 2)
    t.setEventHandler { flush() }
    t.resume()
    timer = t
  }

  static func conn(_ line: String) {
    let clean = redact(line.trimmingCharacters(in: .whitespacesAndNewlines))
    lock.lock()
    defer { lock.unlock() }
    conn.add("\(stamp("HH:mm:ss"))  \(clean)")
    toFile("CONN", clean)
  }

  static func sip(_ entry: String) {
    let clean = redact(entry.trimmingCharacters(in: .whitespacesAndNewlines))
    lock.lock()
    defer { lock.unlock() }
    sip.add(clean)
    toFile("SIP ", clean)
  }

  /// Under the lock.
  private static func toFile(_ tag: String, _ text: String) {
    unwritten += "\(stamp("yyyy-MM-dd HH:mm:ss.SSS")) \(tag) \(text.replacingOccurrences(of: "\n", with: "\n    "))\n"
  }

  static func seq(_ kind: String) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return (kind == "sip" ? sip : conn).seq
  }

  static func read(_ kind: String, since: Int) -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let r = kind == "sip" ? sip : conn
    let reset = since <= 0 || since > r.seq || r.seq - since > r.lines.count
    return ["seq": r.seq, "lines": reset ? r.lines : Array(r.lines.suffix(r.seq - since)), "reset": reset]
  }

  /// Everything in the files, oldest first, with what is not written yet.
  static func full() -> String {
    queue.sync { flush() }
    guard let d = dir else { return "" }
    return ["medut.log.1", "medut.log"].map {
      (try? String(contentsOf: d.appendingPathComponent($0), encoding: .utf8)) ?? ""
    }.joined()
  }

  /// Both logs, on screen and in the files.
  static func clear() {
    lock.lock()
    conn.lines.removeAll()
    sip.lines.removeAll()
    conn.seq += 1
    sip.seq += 1
    unwritten = ""
    lock.unlock()
    queue.async {
      guard let d = dir else { return }
      for f in ["medut.log", "medut.log.1"] { try? FileManager.default.removeItem(at: d.appendingPathComponent(f)) }
    }
  }

  /// On [queue]: append what is pending, moving the full file aside first.
  private static func flush() {
    lock.lock()
    let batch = unwritten
    unwritten = ""
    lock.unlock()
    guard !batch.isEmpty, let d = dir, let data = batch.data(using: .utf8) else { return }
    let file = d.appendingPathComponent("medut.log"), old = d.appendingPathComponent("medut.log.1")
    let fm = FileManager.default
    let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
    if size + data.count > maxFileBytes {
      try? fm.removeItem(at: old)
      try? fm.moveItem(at: file, to: old)
    }
    if let h = try? FileHandle(forWritingTo: file) {
      h.seekToEndOfFile()
      h.write(data)
      try? h.close()
    } else {
      try? data.write(to: file)
    }
  }

  // MARK: Redaction

  /// Each keeps the name visible (that an Authorization header was there helps), never the value.
  private static let redactions: [(NSRegularExpression, String)] = [
    // A quoted value to its closing quote, commas and spaces too; a bare one
    // to a space, ; or >. pn-prid is the phone's push token, in every REGISTER.
    (#"(password|passwd|pwd|secret|token|credential|auth_pass|turn_pass|turnpass|pass|ice-pwd|apikey|api_key|pn-prid)("?\s*[:=]\s*)"(?:[^"\\]|\\.)*""#, "$1$2\"***\""),
    (#"(password|passwd|pwd|secret|token|credential|auth_pass|turn_pass|turnpass|pass|ice-pwd|apikey|api_key|pn-prid)("?\s*[:=]\s*)([^\s"';})>]+)"#, "$1$2***"),
    (#"(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]{8,}"#, "$1 ***"),
    (#"(response|nonce|cnonce|opaque)="([^"]*)""#, "$1=\"***\""),
    (#"eyJ[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]+"#, "<jwt>"),
  ].compactMap { p, r in (try? NSRegularExpression(pattern: p, options: [.caseInsensitive])).map { ($0, r) } }

  static func redact(_ text: String) -> String {
    var out = text
    for (re, template) in redactions {
      out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
    }
    return out
  }
}

/// The ringback while the far end rings, in the call's own audio session.
enum Ringback {
  private static var player: AVAudioPlayer?

  static func start() {
    guard player == nil, let url = Bundle.main.url(forResource: "ringback", withExtension: "wav") else { return }
    let p = try? AVAudioPlayer(contentsOf: url)
    p?.numberOfLoops = -1
    p?.play()
    player = p
  }

  static func stop() {
    player?.stop()
    player = nil
  }
}

/// What the app keeps, on Android's terms (allowBackup off,
/// res/xml/data_extraction_rules.xml): nothing goes into an iCloud or
/// computer backup, and a new install starts empty.
enum AppData {
  private static let installedKey = "medut.installed"

  /// didFinishLaunching, before the engine reads the accounts.
  static func prepare() {
    // Before the first unlock after a restart (a VoIP push can launch the app
    // then) neither the defaults nor the Keychain can be read: leave both be.
    guard UIApplication.shared.isProtectedDataAvailable else { return }
    let defaults = UserDefaults.standard
    if !defaults.bool(forKey: installedKey) {
      // The Keychain outlives an uninstall on iOS, so an earlier install's
      // accounts and passwords would come back. The defaults and Documents go
      // with the app: both empty is a new install, not an update from a build
      // without this mark.
      if !hasLocalData() { wipeKeychain() }
      defaults.set(true, forKey: installedKey)
    }
    excludeFromBackup()
  }

  private static func hasLocalData() -> Bool {
    if let id = Bundle.main.bundleIdentifier,
       let d = UserDefaults.standard.persistentDomain(forName: id), !d.isEmpty { return true }
    let fm = FileManager.default
    guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
          let items = try? fm.contentsOfDirectory(atPath: docs.path) else { return false }
    return !items.isEmpty
  }

  private static func wipeKeychain() {
    for cls in [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassKey,
                kSecClassCertificate, kSecClassIdentity] {
      SecItemDelete([kSecClass as String: cls] as CFDictionary)
    }
  }

  /// Documents (history, messages, recordings) and Library (settings) stay
  /// out of backups; the Keychain items are ThisDeviceOnly already.
  private static func excludeFromBackup() {
    let fm = FileManager.default
    let dirs = fm.urls(for: .documentDirectory, in: .userDomainMask)
      + fm.urls(for: .libraryDirectory, in: .userDomainMask)
    for dir in dirs {
      var url = dir
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
    }
  }
}

/// The rules of connection recovery, as engine/Recovery.kt on Android (its
/// tests pin them): the reconnect ladder, the gap between connection resets,
/// the INVITE deadline after a call push, the grace for a call with no audio.
enum Recovery {
  static let ladderS = [20, 45, 120, 300]
  static let flushGap: TimeInterval = 15
  static let pushInviteDeadline: TimeInterval = 6
  static let lostGrace: TimeInterval = 60

  static func rungDelay(_ rung: Int) -> TimeInterval {
    TimeInterval(ladderS[min(max(rung, 0), ladderS.count - 1)])
  }

  static func flushAllowed(last: Date?, now: Date) -> Bool {
    guard let last = last else { return true }
    return now.timeIntervalSince(last) >= flushGap
  }

  /// A refusal no retry fixes (wrong password, unknown user).
  static func escalates(_ sipCode: Int) -> Bool { ![401, 403, 404, 407].contains(sipCode) }

  /// No INVITE after a call push: wait once more for an account registered
  /// only just now, else reset the connections.
  static func pushDeadlineExtends(registeredAgo: TimeInterval?, extended: Bool) -> Bool {
    guard !extended, let ago = registeredAgo else { return false }
    return ago < pushInviteDeadline
  }
}

/// The microphone, asked through AVAudioSession (the session the stack
/// captures on) if it never was. Bounded, so a prompt that cannot show never
/// holds an answer back; a refusal still answers (the call is up, only silent).
enum MicPermission {
  static func ensure(_ done: @escaping (Bool) -> Void) {
    let session = AVAudioSession.sharedInstance()
    switch session.recordPermission {
    case .granted: done(true)
    case .denied: done(false)
    default:
      var finished = false
      let finish: (Bool) -> Void = { granted in
        DispatchQueue.main.async {
          if finished { return }
          finished = true
          done(granted)
        }
      }
      session.requestRecordPermission { finish($0) }
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(false) }
    }
  }
}
