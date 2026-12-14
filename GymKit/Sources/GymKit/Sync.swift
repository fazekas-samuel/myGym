import Foundation

/// Sync with the myGym server without porting the web's merge (docs/PLAN.md §0): what the phone changes is kept as
/// operations; a push reads the server's document, plays the operations onto it and writes it back over exactly that
/// revision (`baseRev`, `baseWid`). The server then stamps the change itself (api/sync-stamps.js, a writer that does
/// not stamp), and a 409 hands back its newer copy to play the operations onto again. Nothing the phone does not
/// own is ever rebuilt, so the web's fields go back as they came.
public enum Sync {
  /// A finished workout: the workout itself, and the confirmed weights it raised (and only those).
  public static func finishedOp(workout: Obj, exWeightsBefore: Obj, exWeightsAfter: Obj) -> JSON {
    let raised = exWeightsAfter.filter { exWeightsBefore[$0.key] != $0.value }
    return .object(["kind": .string("finished"), "workout": .object(workout), "exWeights": .object(raised)])
  }

  // MARK: the edits the screens make

  /// A top-level setting (restSec, startFrom, …); nil removes it.
  public static func setOp(_ key: String, _ value: JSON?) -> JSON {
    var o: Obj = ["kind": .string("set"), "key": .string(key)]; o["value"] = value; return .object(o)
  }
  /// One key of a map kept per key (week, dayPlan, exNotes, barWeights); nil removes it.
  public static func setKeyOp(_ map: String, _ key: String, _ value: JSON?) -> JSON {
    var o: Obj = ["kind": .string("setKey"), "map": .string(map), "key": .string(key)]; o["value"] = value; return .object(o)
  }
  /// An entry of a list, added or replacing the one with its key (api/sync-stamps.js DEL_LISTS: id, a workout's
  /// id or day|start, a weigh-in's day).
  public static func upsertOp(_ list: String, _ entry: JSON) -> JSON {
    .object(["kind": .string("upsert"), "list": .string(list), "entry": entry])
  }
  /// The routine editor's Save: a new routine is added; an edit changes only the fields the editor changed, on the
  /// routine as the server has it, and nothing when the web deleted it meanwhile (an upsert of the whole routine would
  /// bring it back, and would undo a field the web added since).
  public static func routineSaveOp(original: JSON?, edited: JSON) -> JSON {
    guard case .object(let before)? = original else { return upsertOp("routines", edited) }
    let after = JS.objectOf(edited)
    var set: Obj = [:]
    for (k, v) in after where before[k] != v { set[k] = v }
    return patchOp("routines", key: entryKey("routines", original), set: set, unset: before.keys.filter { after[$0] == nil }.sorted())
  }
  /// Some fields of an entry the list has; nothing when it has none by that key any more.
  public static func patchOp(_ list: String, key: String, set: Obj, unset: [String] = []) -> JSON {
    .object(["kind": .string("patch"), "list": .string(list), "key": .string(key), "set": .object(set), "unset": .array(unset.map(JSON.string))])
  }
  public static func removeOp(_ list: String, _ key: String) -> JSON {
    .object(["kind": .string("remove"), "list": .string(list), "key": .string(key)])
  }
  /// After a finished workout: a rotation's pass it completed starts the next one (rotation.js refillAfter), on the copy
  /// the operation reaches, so a pass the web moved on meanwhile is not set back.
  public static func refillOp(_ workoutKey: String, today: String, now: Double) -> JSON {
    .object(["kind": .string("refill"), "workout": .string(workoutKey), "today": .string(today), "now": .num(now)])
  }
  /// A change to the loop, as a command (Plan): "save" (ids, label), "choose" (train in a loop), "fixedWeek",
  /// "newPass" (start over; `active` is the session running on this phone, which counts for it), "stop".
  public static func rotationOp(_ action: String, ids: [JSON]? = nil, label: JSON? = nil, today: String, now: Double,
                                newId: String? = nil, active: JSON? = nil, adopt: Bool = false, pass: JSON? = nil) -> JSON {
    var o: Obj = ["kind": .string("rotation"), "action": .string(action), "today": .string(today), "now": .num(now)]
    o["ids"] = ids.map(JSON.array); o["label"] = label; o["newId"] = newId.map(JSON.string); o["active"] = active
    if adopt { o["adopt"] = .bool(true) }
    // The queue the user was shown: an adoption takes only that pass, a discard only that unreadable queue.
    o["pass"] = pass
    return .object(o)
  }

  /// What names a pass for an adoption: whose it is, when it began, its sessions (the document's own values).
  public static func passIdentity(_ S: JSON?) -> JSON? {
    guard let q = Rotation.queueOf(S) else { return nil }
    return .object(["rotationId": q["rotationId"] ?? .null, "since": q["since"] ?? .null, "ids": q["ids"] ?? .array([])])
  }

  /// An adoption applies to the pass it was confirmed for. One from before passes were named (no `pass`) takes the
  /// current pass only when it has the same sessions it adopted.
  static func adoptsCurrentPass(_ op: JSON, _ doc: Obj) -> Bool {
    guard op["adopt"] == .bool(true) else { return false }
    if let p = op["pass"], p != .null { return p == passIdentity(.object(doc)) }
    return JS.arrayOf(op["ids"]) == Rotation.loopIds(.object(doc))
  }

  /// The key an entry of `list` is known by, as the server's removal records know it.
  public static func entryKey(_ list: String, _ x: JSON?) -> String {
    switch list {
    case "workouts": return workoutKey(x)
    case "bodyweight", "measurements": return JS.string(x["d"])
    case "favEx": return JS.string(x)
    default: return JS.string(x["id"])
    }
  }

  /// The operations played onto a document: a workout added unless it is there already, a weight raised only where
  /// it beats what the document has (the web may have gone further meanwhile). Playing one twice changes nothing.
  public static func replay(_ ops: [JSON], onto doc: Obj) -> Obj {
    var out = doc
    for raw in ops {
      let op = inUnit(raw, of: out)
      switch op["kind"]?.string {
      case "set":
        out[JS.string(op["key"])] = JS.isNullish(op["value"]) ? nil : op["value"]
        continue
      case "setKey":
        let map = JS.string(op["map"])
        var m = JS.objectOf(out[map])
        m[JS.string(op["key"])] = JS.isNullish(op["value"]) ? nil : op["value"]
        out[map] = .object(m)
        continue
      case "upsert":
        let list = JS.string(op["list"])
        guard let entry = op["entry"] else { continue }
        let key = entryKey(list, entry)
        var xs = JS.arrayOf(out[list])
        if let i = xs.firstIndex(where: { entryKey(list, $0) == key }) { xs[i] = entry } else { xs.append(entry) }
        out[list] = .array(xs)
        continue
      case "patch":
        let list = JS.string(op["list"]), key = JS.string(op["key"])
        var xs = JS.arrayOf(out[list])
        guard let i = xs.firstIndex(where: { entryKey(list, $0) == key }) else { continue }   // deleted meanwhile: it stays deleted
        var e = JS.objectOf(xs[i])
        // Made from a version that has changed since (Finish's routine update): the newer one stays.
        if JS.objectOf(op["if"]).contains(where: { e[$0.key] != $0.value }) { continue }
        for (k, v) in JS.objectOf(op["set"]) { e[k] = v }
        for k in JS.arrayOf(op["unset"]) { e[JS.string(k)] = nil }
        xs[i] = .object(e)
        out[list] = .array(xs)
        continue
      case "remove":
        let list = JS.string(op["list"]), key = JS.string(op["key"])
        guard let xs = out[list]?.array else { continue }
        out[list] = .array(xs.filter { entryKey(list, $0) != key })
        continue
      case "refill":
        let key = JS.string(op["workout"])
        if let w = JS.arrayOf(out["workouts"]).first(where: { workoutKey($0) == key }) {
          out = Rotation.refillAfter(out, w, today: JS.string(op["today"]), now: JS.number(op["now"])).0
        }
        continue
      case "rotation":
        let today = JS.string(op["today"]), now = JS.number(op["now"])
        // A coach's pass is never this app's to change by an ordinary edit: only a save marked as the adoption the
        // user confirmed takes it. The check is here, on every replay, so an edit queued before a coach's new week
        // arrived does not overwrite it either.
        let external = Rotation.ownership(.object(out)) == .external
        // A queue that cannot be read is kept for the user to look at: nothing replaces, stops or restarts it, and
        // only a discard made for that very queue takes it away.
        if Rotation.queueRecovery(.object(out)) {
          if op["action"] == .string("discard"), let shown = op["pass"], shown != .null, shown == out["queue"] { out = Rotation.discardRecovery(out) }
          continue
        }
        switch op["action"]?.string {
        case "save" where !external || adoptsCurrentPass(op, out):
          out = Rotation.saveRotation(out, ids: JS.arrayOf(op["ids"]), label: op["label"] ?? .string(""), today: today, now: now, newId: JS.string(op["newId"]))
        case "choose": if external { out["scheduleMode"] = .string("rotation") } else { out = Rotation.chooseRotation(out, today: today, now: now).0 }
        case "fixedWeek": out = Rotation.chooseFixedWeek(out, today: today)
        case "stop" where !external: out = Rotation.stopPass(out, today: today)
        case "empty" where !external: out = Rotation.emptyLoop(out, today: today)
        case "discard": out = Rotation.discardRecovery(out)
        case "newPass" where !external:
          // the session running on the phone counts for the new pass; the copy keeps its own running session
          let kept = out["active"]
          if let a = op["active"] { out["active"] = a }
          out = Rotation.startNewPass(out, today: today, now: now)
          out["active"] = kept
        default: break
        }
        continue
      case "finished": break
      default: continue
      }
      guard let w = op["workout"]?.object else { continue }
      var workouts = JS.arrayOf(out["workouts"])
      let key = workoutKey(.object(w))
      if !workouts.contains(where: { workoutKey($0) == key }) { workouts.append(.object(w)) }
      out["workouts"] = .array(workouts)
      var exW = JS.objectOf(out["exWeights"])
      for (id, v) in JS.objectOf(op["exWeights"]) {
        let cur = JS.or0(exW[id]?["w"])   // JS.number(nil) is NaN, like Number(undefined)
        if cur == 0 || Exercises.beatsWeight(.string(id), JS.number(v["w"]), cur) { exW[id] = v }
      }
      out["exWeights"] = .object(exW)
    }
    return out
  }

  /// An operation as the document it reaches needs it: written in one unit (its `unit`) and played onto a profile the
  /// web has switched to the other, its weights are converted as the web converted the rest (units.js), so 80 kg
  /// arrives as 176.4 lb, not as 80 lb. An operation from before units were noted is taken as it is.
  public static func inUnit(_ op: JSON, of doc: Obj) -> JSON {
    guard let u = op["unit"], !JS.isNullish(u) else { return op }
    let to = Units.of(doc)
    guard u != to, case .object(var o) = op else { return op }
    func conv(_ part: Obj) -> Obj { var p = part; p["unit"] = u; return Units.convertState(p, to: to) }
    switch o["kind"]?.string {
    case "finished":
      let c = conv(["workouts": .array([o["workout"] ?? .null]), "exWeights": .object(JS.objectOf(o["exWeights"]))])
      o["workout"] = JS.arrayOf(c["workouts"]).first; o["exWeights"] = c["exWeights"]
    case "upsert":
      let list = JS.string(o["list"])
      if ["workouts", "bodyweight", "routines"].contains(list) { o["entry"] = JS.arrayOf(conv([list: .array([o["entry"] ?? .null])])[list]).first }
    case "patch":
      if JS.string(o["list"]) == "routines" {
        for part in ["set", "if"] where o[part]?["ex"] != nil {
          var set = JS.objectOf(o[part])
          set["ex"] = JS.arrayOf(conv(["routines": .array([.object(["ex": set["ex"]!])])])["routines"]).first?["ex"]
          o[part] = .object(set)
        }
      }
    case "set":
      if JS.string(o["key"]) == "targetW" { o["value"] = conv(["targetW": o["value"] ?? .null])["targetW"] }
    case "setKey":
      let map = JS.string(o["map"]), key = JS.string(o["key"])
      if ["barWeights", "exWeights"].contains(map), let v = o["value"] { o["value"] = conv([map: .object([key: v])])[map]?[key] }
    default: break
    }
    o["unit"] = to
    return .object(o)
  }

  /// Which workout this is, the way the web tells them apart (session-edit.js, history.js pinnedNoteFor): its id,
  /// else its day and start, for a workout logged before workouts had ids.
  public static func workoutKey(_ w: JSON?) -> String {
    !JS.isNullish(w["id"]) ? JS.string(w["id"]) : "\(JS.string(w["d"]))|\(JS.string(w["start"]))"
  }

  /// The workouts this phone has and the server does not, oldest first as they are stored.
  public static func onlyHere(local: Obj, server: Obj) -> [JSON] {
    let there = Set(JS.arrayOf(server["workouts"]).map(workoutKey))
    return JS.arrayOf(local["workouts"]).filter { !there.contains(workoutKey($0)) }
  }

  /// Uploading workouts the server has never seen (a first pairing): one `finished` operation each, carrying the
  /// confirmed weight its best set would make, which replay applies only where it beats the server's.
  public static func uploadOps(_ workouts: [JSON]) -> [JSON] {
    workouts.map { w in
      var raised: Obj = [:]
      for e in JS.arrayOf(w["entries"]) {
        let best = History.bestWeightForEntry(e)
        let key = JS.string(e["id"])
        guard best > 0, Exercises.beatsWeight(e["id"], best, JS.or0(raised[key]?["w"])) else { continue }
        var o: Obj = ["w": .num(best)]; o["d"] = w["d"]
        raised[key] = .object(o)
      }
      return finishedOp(workout: JS.objectOf(w), exWeightsBefore: [:], exWeightsAfter: raised)
    }
  }

  /// What goes to the server: everything but the session running on this phone (the server drops it anyway).
  public static func forPush(_ doc: Obj) -> Obj { var d = doc; d["active"] = nil; return d }

  /// The server's document as this phone's, with the session that is running here kept.
  /// The session running here is in this phone's unit: in the server's when the web switched it meanwhile.
  public static func adopt(server: Obj, local: Obj) -> Obj {
    var d = server
    if let a = local["active"], JS.truthy(a), Units.of(local) != Units.of(server) {
      d["active"] = Units.convertState(["unit": Units.of(local), "active": a], to: Units.of(server))["active"]
    } else {
      d["active"] = local["active"]
    }
    return d
  }

  public struct Outcome: Sendable {
    public let doc: Obj; public let changed: Bool; public let sent: Int
    public init(doc: Obj, changed: Bool, sent: Int) { self.doc = doc; self.changed = changed; self.sent = sent }
  }

  /// What the phone keeps once a sync returns, when things went on here while it ran: the operations it sent leave
  /// the log (they are the oldest; newer ones were appended), what came down is taken with the session running
  /// now, and the operations still queued are played onto it again so a workout finished meanwhile stays shown.
  public static func settle(_ out: Outcome, current: Obj, ops: [JSON]) -> (doc: Obj, remaining: [JSON]) {
    let remaining = Array(ops.dropFirst(out.sent))
    guard out.changed else { return (current, remaining) }
    return (replay(remaining, onto: adopt(server: out.doc, local: current)), remaining)
  }

  /// One sync. With nothing to send: ask the revision, and read the document only when it moved. With operations:
  /// read, play them on, write over that revision; on a conflict, again on the copy the 409 carried (three tries).
  /// `sent` is how many of `ops` are now on the server (all or none); the caller drops that many from its log.
  public static func run(_ link: ServerLink, local: Obj, ops: [JSON]) async throws -> Outcome {
    if ops.isEmpty {
      let (rev, wid) = try await link.rev()
      if rev == JS.number(local["_rev"]) && (wid == nil || local["_wid"] == nil || .string(wid!) == local["_wid"]) {
        return Outcome(doc: local, changed: false, sent: 0)
      }
      return Outcome(doc: adopt(server: try await link.pull(), local: local), changed: true, sent: 0)
    }
    var base = try await link.pull()
    for _ in 0..<3 {
      let state = forPush(replay(ops, onto: base))
      switch try await link.push(state, baseRev: JS.or0(base["_rev"]), baseWid: base["_wid"]?.string) {  // an empty profile is revision 0
      case .saved(let rev, let wid):
        var d = state
        d["_rev"] = .num(rev)
        d["_wid"] = wid.map(JSON.string) ?? .null
        return Outcome(doc: adopt(server: d, local: local), changed: true, sent: ops.count)
      case .conflict(let newer):
        base = newer
      }
    }
    throw ServerLink.Failure.conflicting
  }
}

/// The myGym server's API as the phone uses it (api/server.js), signed in with the token pairing gave
/// (`Authorization: Bearer`, the paired-phone session of docs/MOBILE.md).
public struct ServerLink: Sendable {
  public enum Failure: Error, Equatable { case badCode, unauthorized, server(Int), badReply, conflicting }
  public enum Pushed: Sendable { case saved(rev: Double, wid: String?), conflict(Obj) }

  public let base: URL
  public let token: String?
  /// Pushes go gzipped (`Content-Encoding: gzip`): only for a server that said it takes them (`acceptsGzip`).
  public var gzip = false
  let transport: HTTPTransport

  public init(base: URL, token: String?, transport: @escaping HTTPTransport) {
    self.base = base; self.token = token; self.transport = transport
  }
  public init(base: URL, token: String?, session: URLSession = .shared) { self.init(base: base, token: token, transport: session.transport) }

  /// The address as typed: `https://` when it names no scheme (docs/MOBILE.md), no trailing slash.
  public static func url(from address: String) -> URL? {
    var s = address.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix("/") { s.removeLast() }
    guard !s.isEmpty else { return nil }
    if !s.contains("://") { s = "https://" + s }
    guard let u = URL(string: s), u.host != nil else { return nil }
    return u
  }

  /// Pairing: the one-time code from the web's Settings → "Pair the mobile app" for a token (POST /api/pair/redeem).
  /// The account a token belongs to (the server's user id: names are not unique).
  public struct Account: Sendable, Equatable, Codable { public let id: String; public let name: String }

  public static func redeem(base: URL, code: String, session: URLSession = .shared) async throws -> (token: String, account: Account) {
    try await redeem(base: base, code: code, transport: session.transport)
  }
  public static func redeem(base: URL, code: String, transport: @escaping HTTPTransport) async throws -> (token: String, account: Account) {
    let link = ServerLink(base: base, token: nil, transport: transport)
    let (status, reply) = try await link.call("POST", "/api/pair/redeem", body: .object(["code": .string(code.trimmingCharacters(in: .whitespaces).uppercased())]))
    if status == 400 { throw Failure.badCode }
    guard status == 200 else { throw Failure.server(status) }
    guard let token = reply["token"]?.string, let id = reply["user"]?["id"]?.string, !id.isEmpty else { throw Failure.badReply }
    return (token, Account(id: id, name: JS.string(reply["user"]?["name"])))
  }

  /// Who the token belongs to, and a new token when the old one is past half its life (GET /api/me).
  public func me() async throws -> (account: Account, token: String?) {
    let (_, reply) = try await ok("GET", "/api/me")
    guard let id = reply["user"]?["id"]?.string, !id.isEmpty else { throw Failure.badReply }
    return (Account(id: id, name: JS.string(reply["user"]?["name"])), reply["token"]?.string)
  }

  public func rev() async throws -> (rev: Double, wid: String?) {
    let (_, reply) = try await ok("GET", "/api/data/rev")
    guard case .number(let rev)? = reply["rev"], rev.isFinite else { throw Failure.badReply }
    return (rev, reply["wid"]?.string)
  }

  /// The whole document, with its `_rev` and `_wid`.
  public func pull() async throws -> Obj {
    let (_, reply) = try await ok("GET", "/api/data")
    guard var state = reply["state"]?.object ?? (reply["state"] == .null ? [:] : nil) else { throw Failure.badReply }
    if state["_rev"] == nil { state["_rev"] = reply["rev"] ?? .num(0) }
    return state
  }

  /// Whether the server inflates a gzipped push. myGym's sync gateway (api/fork/sync-gateway.js) says so in its
  /// public /api/config (`sync.gzip`); upstream's server.js, without the gateway, would read the bytes as JSON and
  /// refuse them. nil when there was no answer (offline, a proxy's page): ask again later.
  public func acceptsGzip() async -> Bool? {
    guard let (status, reply) = try? await call("GET", "/api/config"), status == 200, reply.object != nil else { return nil }
    return reply["sync"]?["gzip"] == .bool(true)
  }

  /// A write over exactly this revision; a 409 carries the server's current document.
  public func push(_ state: Obj, baseRev: Double, baseWid: String?) async throws -> Pushed {
    var body: Obj = ["state": .object(state), "baseRev": .num(baseRev)]
    if let baseWid { body["baseWid"] = .string(baseWid) }
    var (status, reply) = try await call("PUT", "/api/data", body: .object(body), gzip: gzip)
    // Refused as unreadable (the gateway switched off since the server said it takes gzip): nothing was written, so
    // the same push goes again, plain.
    if gzip, status == 400 || status == 415 { (status, reply) = try await call("PUT", "/api/data", body: .object(body)) }
    if status == 409, let s = reply["state"]?.object { return .conflict(s) }
    try check(status)
    // The receipt is what says the write is on the server (api/server.js: { ok, rev, wid }, rev one past the one
    // written over, two when the server put something back). Anything else (a proxy's page, an empty answer) is no
    // receipt: the operations stay queued, and a later sync plays them again, which changes nothing twice.
    guard case .number(let rev)? = reply["rev"], rev.isFinite, rev == rev.rounded(), rev > baseRev else { throw Failure.badReply }
    return .saved(rev: rev, wid: reply["wid"]?.string)
  }

  private func ok(_ method: String, _ path: String) async throws -> (Int, JSON) {
    let r = try await call(method, path)
    try check(r.0)
    return r
  }

  private func check(_ status: Int) throws {
    if status == 401 { throw Failure.unauthorized }
    if !(200..<300).contains(status) { throw Failure.server(status) }
  }

  /// A file's bytes (an uploaded picture), not JSON.
  func data(_ path: String) async throws -> Data {
    var r = URLRequest(url: base.appendingPathComponent(path))
    r.timeoutInterval = 30
    if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    let (d, status) = try await transport(r)
    try check(status)
    return d
  }

  func call(_ method: String, _ path: String, body: JSON? = nil, gzip: Bool = false) async throws -> (Int, JSON) {
    var r = URLRequest(url: base.appendingPathComponent(path))
    r.httpMethod = method
    r.timeoutInterval = 30
    if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
      let plain = body.data()
      if gzip, let packed = Gzip.compress(plain) {
        r.httpBody = packed
        r.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
      } else {
        r.httpBody = plain
      }
      r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, status) = try await transport(r)
    return (status, (try? JSON(data: data)) ?? .null)
  }
}

/// The operations not yet on the server (`Sync`), in a file beside the document, written whole each time, with the
/// account they belong to: the log and its owner are one write, so a log is never sent to an account it was not
/// written for. A file the first builds wrote (a bare list) has no owner.
public struct OpLog: Sendable {
  public struct Owner: Equatable, Sendable {
    public var server: String, userId: String?, account: String
    public init(server: String, userId: String?, account: String) { self.server = server; self.userId = userId; self.account = account }
    var json: JSON { var o: Obj = ["server": .string(server), "account": .string(account)]; o["userId"] = userId.map(JSON.string); return .object(o) }
    init?(_ j: JSON?) {
      guard let server = j?["server"]?.string else { return nil }
      self.init(server: server, userId: j?["userId"]?.string, account: JS.string(j?["account"]))
    }
  }
  public struct Contents: Equatable, Sendable {
    public var owner: Owner?, ops: [JSON]
    public init(owner: Owner?, ops: [JSON]) { self.owner = owner; self.ops = ops }
  }
  public enum Failure: Error { case unreadable }

  public let url: URL
  let disk: Disk
  public init(url: URL, disk: Disk = LocalDisk()) { self.url = url; self.disk = disk }

  /// No file: nothing queued. A file that cannot be read or parsed throws: it is the only copy of what waits.
  public func load() throws -> Contents {
    guard let data = try disk.read(url) else { return Contents(owner: nil, ops: []) }
    guard let j = try? JSON(data: data) else { throw Failure.unreadable }
    if let list = j.array { return Contents(owner: nil, ops: list) }
    guard let ops = j["ops"]?.array else { throw Failure.unreadable }
    return Contents(owner: Owner(j["owner"]), ops: ops)
  }

  public func save(_ c: Contents) throws {
    var o: Obj = ["ops": .array(c.ops)]
    o["owner"] = c.owner?.json
    try disk.write(JSON.object(o).data(), to: url)
  }

  /// A copy beside the log, `ops.<why>-<ms>.json` (a log set aside, or one kept for its account); its name.
  public func keep(_ c: Contents, as why: String) throws -> String {
    let name = "ops.\(why)-\(Int64(Date().timeIntervalSince1970 * 1000)).json"
    try OpLog(url: url.deletingLastPathComponent().appendingPathComponent(name), disk: disk).save(c)
    return name
  }

  /// Moves an unreadable log out of the way, untouched: `ops.unreadable-<ms>.json`.
  public func setAside() throws -> String {
    let name = "ops.unreadable-\(Int64(Date().timeIntervalSince1970 * 1000)).json"
    try disk.move(url, to: url.deletingLastPathComponent().appendingPathComponent(name))
    return name
  }
}
