import Foundation
@testable import GymKit

/// The store's world in a test: a fake myGym server with two accounts whose answers the test can hold back, lose or
/// spoil; a token keeper it can look into; a disk that fails where it is told to; a folder of its own.
final class Gate: @unchecked Sendable {
  private let lock = NSLock()
  private var opened = false, arrived = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var arrivals: [@Sendable (Bool) -> Void] = []

  /// Returns once the request has reached the server and waits here: false when none came within five seconds.
  @discardableResult func reached() async -> Bool {
    let box = Once()
    return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
      let resume: @Sendable (Bool) -> Void = { ok in if box.claim() { c.resume(returning: ok) } }
      let now = lock.withLock { () -> Bool in if arrived { return true }; arrivals.append(resume); return false }
      if now { resume(true); return }
      Task { try? await Task.sleep(for: .seconds(5)); resume(false) }
    }
  }
  func open() {
    let w = lock.withLock { () -> [CheckedContinuation<Void, Never>] in opened = true; let w = waiters; waiters = []; return w }
    w.forEach { $0.resume() }
  }
  func pass() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      let (go, a) = lock.withLock { () -> (Bool, [@Sendable (Bool) -> Void]) in
        arrived = true; let a = arrivals; arrivals = []
        if opened { return (true, a) }
        waiters.append(c); return (false, a)
      }
      a.forEach { $0(true) }
      if go { c.resume() }
    }
  }
}

final class Once: @unchecked Sendable {
  private let lock = NSLock(); private var done = false
  func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

final class ScriptedServer: @unchecked Sendable {
  struct User { let id: String, name: String }
  static let base = URL(string: "https://gym.test:8081")!
  static let A = User(id: "uA", name: "Anna"), B = User(id: "uB", name: "Bela")

  private let lock = NSLock()
  private var _docs: [String: Obj] = [:]
  private var _log: [String] = []
  private var tokens: [String: User] = [:]
  private var codes: [String: User] = [:]
  private var gates: [String: Gate] = [:]
  private var overrides: [String: (Data, Int)] = [:]
  private var lose: Set<String> = []
  private var renew: [String: String] = [:]
  private var _down = false
  private var _gateway = false
  private var _encodings: [String] = []
  private var issued = 0
  /// Files uploaded to the account (api/server.js GET /api/media/<sha256>), by hash.
  var media: [String: Data] { get { locked { _media } } set { locked { _media = newValue } } }
  private var _media: [String: Data] = [:]

  func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
  var log: [String] { locked { _log } }
  /// Requests that change something on the server (anything but a read).
  var writes: [String] { log.filter { $0.hasPrefix("PUT") || $0.hasPrefix("POST") } }
  func doc(_ u: User) -> Obj { locked { _docs[u.id] ?? [:] } }
  func setDoc(_ u: User, _ d: Obj) { locked { _docs[u.id] = d } }
  var down: Bool { get { locked { _down } } set { locked { _down = newValue } } }
  /// myGym's sync gateway in front of the API (api/fork/sync-gateway.js): /api/config says it takes gzipped pushes,
  /// and it inflates them. Without it, a gzipped body is refused as upstream's server.js refuses it (400).
  var gateway: Bool { get { locked { _gateway } } set { locked { _gateway = newValue } } }
  /// Each PUT's Content-Encoding, in order ("identity" when it had none).
  var encodings: [String] { locked { _encodings } }
  /// A one-time code that pairs a phone with `u`.
  func code(for u: User) -> String { locked { issued += 1; let c = "CODE\(issued)"; codes[c] = u; return c } }
  /// The next request `"METHOD /path"` waits at the gate until the test opens it.
  func hold(_ route: String) -> Gate { locked { let g = Gate(); gates[route] = g; return g } }
  /// The next request `route` gets this answer instead.
  func answer(_ route: String, status: Int, body: String) { locked { overrides[route] = (Data(body.utf8), status) } }
  /// The next request `route` is carried out, and its answer never reaches the phone.
  func loseReply(_ route: String) { locked { _ = lose.insert(route) } }
  /// /api/me hands this token back (a session past half its life).
  func renewToken(_ old: String, to new: String) { locked { renew[old] = new; tokens[new] = tokens[old] } }
  func token(_ t: String, is u: User) { locked { tokens[t] = u } }

  var transport: HTTPTransport { { [self] r in try await handle(r) } }

  private func handle(_ r: URLRequest) async throws -> (Data, Int) {
    let method = r.httpMethod ?? "GET", path = r.url!.path, route = "\(method) \(path)"
    if locked({ _down }) { locked { _log.append("\(route) (offline)") }; throw URLError(.notConnectedToInternet) }
    if let g = locked({ gates.removeValue(forKey: route) }) { await g.pass() }
    let encoding = r.value(forHTTPHeaderField: "Content-Encoding")
    let plain = locked { () -> Data? in
      if method == "PUT" { _encodings.append(encoding ?? "identity") }
      return encoding == "gzip" ? (_gateway ? r.httpBody.flatMap(gunzipped) : nil) : r.httpBody
    }
    let body = (plain.flatMap { try? JSON(data: $0) }) ?? .null
    let bearer = r.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
    let (data, status, entry) = locked { () -> (Data, Int, String) in
      if let o = overrides.removeValue(forKey: route) { return (o.0, o.1, "\(route) → \(o.1) (scripted)") }
      if encoding == "gzip" && plain == nil { let x = reply(400, ["error": .string("invalid json")]); return (x.0, x.1, "\(route) gzip → 400") }
      return respond(method, path, body, bearer)
    }
    let lost = locked { () -> Bool in _log.append(entry); return lose.remove(route) != nil }
    if lost { throw URLError(.networkConnectionLost) }
    return (data, status)
  }

  private func reply(_ status: Int, _ o: Obj) -> (Data, Int) { (JSON.object(o).data(), status) }

  /// api/server.js, the parts the phone uses. Called under the lock.
  private func respond(_ method: String, _ path: String, _ body: JSON, _ bearer: String?) -> (Data, Int, String) {
    let route = "\(method) \(path)"
    if route == "GET /api/config" {   // public, as on the real server
      var o: Obj = ["invite_only": .bool(false)]
      if _gateway { o["sync"] = .object(["gzip": .bool(true), "delta": .num(1)]) }
      let r = reply(200, o); return (r.0, r.1, route)
    }
    if route == "POST /api/pair/redeem" {
      let c = JS.string(body["code"])
      guard let u = codes.removeValue(forKey: c) else { let r = reply(400, ["code": .string("pair-invalid")]); return (r.0, r.1, "\(route) \(c) → 400") }
      issued += 1
      let t = "tok-\(u.id)-\(issued)"; tokens[t] = u
      let r = reply(200, ["token": .string(t), "user": .object(["id": .string(u.id), "name": .string(u.name)])])
      return (r.0, r.1, "\(route) → \(u.id)")
    }
    guard let b = bearer, let u = tokens[b] else { let r = reply(401, ["error": .string("not signed in")]); return (r.0, r.1, "\(route) → 401") }
    var doc = _docs[u.id] ?? [:]
    if method == "GET", path.hasPrefix("/api/media/") {
      guard let d = _media[String(path.dropFirst("/api/media/".count))] else { let r = reply(404, ["error": .string("media-missing")]); return (r.0, r.1, "\(route) → 404") }
      return (d, 200, route)
    }
    switch route {
    case "GET /api/me":
      var o: Obj = ["user": .object(["id": .string(u.id), "name": .string(u.name)])]
      if let t = renew[b] { o["token"] = .string(t) }
      let r = reply(200, o); return (r.0, r.1, "\(route) \(u.id)")
    case "GET /api/data/rev":
      var o: Obj = ["rev": doc["_rev"] ?? .num(0)]; if let w = doc["_wid"] { o["wid"] = w }
      let r = reply(200, o); return (r.0, r.1, "\(route) \(u.id)")
    case "GET /api/data":
      let r = reply(200, ["state": .object(doc), "rev": doc["_rev"] ?? .num(0)]); return (r.0, r.1, "\(route) \(u.id)")
    case "PUT /api/data":
      let cur = JS.or0(doc["_rev"]), baseRev = body["baseRev"], baseWid = body["baseWid"]?.string
      if let baseRev, JS.number(baseRev) != cur || (baseWid != nil && doc["_wid"] != nil && .string(baseWid!) != doc["_wid"]) {
        let r = reply(409, ["error": .string("conflict"), "rev": .num(cur), "state": .object(doc)])
        return (r.0, r.1, "\(route) \(u.id) base \(Int(JS.number(baseRev))) → 409")
      }
      doc = JS.objectOf(body["state"]); doc["active"] = nil
      doc["_rev"] = .num(cur + 1); doc["_wid"] = .string("\(u.id)-\(Int(cur + 1))")
      _docs[u.id] = doc
      let r = reply(200, ["ok": .bool(true), "rev": .num(cur + 1), "wid": doc["_wid"]!])
      return (r.0, r.1, "\(route) \(u.id) base \(Int(JS.number(baseRev))) → 200")
    default:
      let r = reply(404, [:]); return (r.0, r.1, "\(route) → 404")
    }
  }
}

final class MemoryTokens: TokenStore, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: String] = [:]
  private var _writes = 0
  var failWrites = false
  var writes: Int { lock.lock(); defer { lock.unlock() }; return _writes }
  var values: [String] { lock.lock(); defer { lock.unlock() }; return Array(items.values) }
  func read(_ account: String) -> String? { lock.lock(); defer { lock.unlock() }; return items[account] }
  @discardableResult func write(_ account: String, _ value: String) -> Bool {
    lock.lock(); defer { lock.unlock() }
    _writes += 1
    if failWrites { return false }
    items[account] = value; return true
  }
  func delete(_ account: String) { lock.lock(); items[account] = nil; lock.unlock() }
}

/// The real disk, failing where a test says: writes or reads of files by name.
final class FaultyDisk: Disk, @unchecked Sendable {
  private let lock = NSLock()
  private var _failWrites: Set<String> = [], _failReads: Set<String> = []
  private let real = LocalDisk()
  var failWrites: Set<String> { get { lock.lock(); defer { lock.unlock() }; return _failWrites } set { lock.lock(); _failWrites = newValue; lock.unlock() } }
  var failReads: Set<String> { get { lock.lock(); defer { lock.unlock() }; return _failReads } set { lock.lock(); _failReads = newValue; lock.unlock() } }
  struct Refused: Error {}
  func read(_ url: URL) throws -> Data? { if failReads.contains(url.lastPathComponent) { throw Refused() }; return try real.read(url) }
  private func refused(_ url: URL) -> Bool { failWrites.contains { $0 == "*" || url.lastPathComponent.hasPrefix($0) } }
  func write(_ data: Data, to url: URL) throws {
    if refused(url) { throw Refused() }
    try real.write(data, to: url)
  }
  func move(_ from: URL, to: URL) throws { if failWrites.contains("*") { throw Refused() }; try real.move(from, to: to) }
  func remove(_ url: URL) throws { if refused(url) { throw Refused() }; try real.remove(url) }
}

/// A folder, a server, tokens and a disk; `open()` is the app starting on that folder (again: a restart).
@MainActor final class World {
  let dir: URL
  let server = ScriptedServer()
  let tokens = MemoryTokens()
  let disk = FaultyDisk()
  let defaults: UserDefaults
  var demo = false
  init(subfolder: String? = nil) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
    dir = subfolder.map { root.appendingPathComponent($0) } ?? root
    // A folder that is there, as on a phone that has run the app before; `subfolder` names one that is not.
    if subfolder == nil { try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    defaults = UserDefaults(suiteName: "store-\(UUID().uuidString)")!
  }
  var env: StoreEnv {
    StoreEnv(tokens: tokens, transport: server.transport, disk: disk, defaults: defaults, demoDocument: { DemoData.json })
  }
  func open() -> GymStore {
    var e: [String: String] = ["MYGYM_DATA_DIR": dir.path]
    if demo { e["MYGYM_DEMO"] = "1" }
    return GymStore(launch: Launch(environment: e), env: env)
  }
  var address: String { ScriptedServer.base.absoluteString }
  func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
  func json(_ name: String) -> JSON? { (try? Data(contentsOf: file(name))).flatMap { try? JSON(data: $0) } }
  func files(prefix: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(prefix) }.sorted() }
  /// Pairs a fresh store with `u` and syncs once: a phone that has been in use with that account.
  func paired(_ u: ScriptedServer.User, local: Obj = [:]) async throws -> GymStore {
    let s = open()
    if !local.isEmpty { s.commit(local); s.flush() }
    let r = try await s.pair(address: address, code: server.code(for: u))
    if case .askUpload = r { await s.finishPairing(upload: true) }
    return s
  }
}

enum DemoData {
  static let json = Data(#"{"workouts":[],"routines":[{"id":"demo","name":"Demo","ex":[]}],"unit":"kg"}"#.utf8)
  static func workout(_ id: String, d: String = "2026-11-20", w: Double = 60) -> JSON {
    .object(["id": .string(id), "d": .string(d), "name": .string("Push"), "start": .num(1), "end": .num(2),
             "entries": .array([.object(["id": .string("0025"), "sets": .array([.object(["w": .num(w), "r": .num(5), "done": .bool(true)])])])])])
  }
  /// A running session of one bench-press set, ready to be finished.
  static let active: JSON = .object(["id": .string("act1"), "name": .string("Push"), "start": .num(1_764_000_000_000), "routineIds": .array([]),
    "entries": .array([.object(["id": .string("0025"), "sets": .array([.object(["w": .num(100), "r": .num(5), "done": .bool(true)])])])])])
}
