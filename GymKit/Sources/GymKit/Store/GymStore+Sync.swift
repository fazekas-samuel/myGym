import CryptoKit
import Foundation

/// Sync with the paired myGym server (GymKit Sync): what this phone saves goes to the server as operations played
/// onto the server's own document, and what the web changed comes down. The connection (server, account) is a file
/// beside the document and the token is in the Keychain: neither is part of the document the web shares. The
/// operation log names the account it belongs to, and nothing of it goes to another account.
extension GymStore {
  private var connectionFile: URL? { dir?.appendingPathComponent("connection.json") }
  var opLog: OpLog? { dir.map { OpLog(url: $0.appendingPathComponent("ops.json"), disk: env.disk) } }
  /// The Keychain entry of this folder's connection to `server` (a UI test's own folder has its own).
  func tokenKey(_ server: String) -> String { (dir?.path ?? "") + "|" + server }

  /// Edits are queued for the server while the document is an account's: paired now, or paired before and
  /// disconnected (they go when that account is paired again).
  var queues: Bool { !demo && pending == nil && (connection != nil || owner != nil) }

  func loadConnection() {
    guard !demo else { return }
    if let url = connectionFile {
      if let data = try? env.disk.read(url) { connection = try? JSONDecoder().decode(Connection.self, from: data) }
    }
    guard let log = opLog else { return }
    do {
      let c = try log.load()
      ops = c.ops
      owner = c.owner
    } catch {
      // Unreadable: kept as it is, beside a new log (never replaced by an empty one).
      if let name = try? log.setAside() { opsSetAside = name } else { opsLocked = true; opsSetAside = "ops.json (left as it was)" }
    }
    // A log from before logs named their account: the document is the paired account's.
    if owner == nil, let c = connection { owner = OpLog.Owner(server: c.server, userId: c.userId, account: c.account) }
  }

  func saveConnection() throws {
    guard let url = connectionFile else { return }
    do {
      if let connection { try env.disk.write(try JSONEncoder().encode(connection), to: url) } else { try env.disk.remove(url) }
      connectionUnsaved = false
    } catch { connectionUnsaved = true; throw error }
  }

  /// The log as it is in memory, written whole; a failure is shown (`storageIssue`) and tried again at the next change.
  func persistOps() {
    guard let log = opLog, !opsLocked else { opsUnsaved = opLog != nil; return }
    do { try log.save(OpLog.Contents(owner: owner, ops: ops)); opsUnsaved = false } catch { opsUnsaved = true }
  }

  func setOps(_ next: [JSON]) { ops = next; persistOps() }

  private var link: ServerLink? {
    guard let c = connection, let base = ServerLink.url(from: c.server), let token = env.tokens.read(tokenKey(c.server)) else { return nil }
    return ServerLink(base: base, token: token, transport: env.transport)
  }

  /// Every edit the screens make: played onto the document here at once, and (the document being an account's)
  /// queued for the server, which gets it played onto its own copy (GymKit Sync). Otherwise it stays on this phone.
  func apply(_ ops: [JSON]) {
    guard !ops.isEmpty else { return }
    let next = Sync.replay(ops, onto: doc.raw)
    commit(next)
    Catalog.shared.registerCustom(next["customEx"])
    guard queues else { return }
    for op in ops { queue(op) }
    kick()
  }

  /// A sync in the background, after an edit.
  func kick() { guard connection != nil else { return }; background = Task { await syncNow() } }
  /// Waits for the background sync an edit started.
  func settled() async { await background?.value }

  /// An exercise's picture or clip on the paired server (exercises.js imgSrc / gifSrc: exercise-media/still|clip/).
  func mediaURL(_ kind: String, _ file: JSON?) -> URL? {
    guard let c = connection, let base = ServerLink.url(from: c.server), let f = file?.string, !f.isEmpty else { return nil }
    return base.appendingPathComponent("exercise-media/\(kind)/\(f)")
  }

  /// A file the profile uploaded (a custom exercise's picture, /api/media/<sha256>): from this phone's copy, else from
  /// the server, kept only when it is the file its hash names. nil offline before the first fetch, or with no server.
  func uploadedMedia(_ hash: String) async -> Data? {
    guard hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
    let cached = dir?.appendingPathComponent("media/\(hash)")
    if let cached, let d = try? Data(contentsOf: cached) { return d }
    guard let link, let d = try? await link.data("api/media/\(hash)"),
          SHA256.hash(data: d).map({ String(format: "%02x", $0) }).joined() == hash else { return nil }
    if let cached {
      try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? d.write(to: cached, options: .atomic)
    }
    return d
  }

  /// The profile as the web's "Export backup (JSON)" writes it (the running session left out), in a file to share.
  /// Written only when Export is tapped, into `export/` beside the document (only the latest one is kept); throws
  /// when it cannot be written, so the screen can say so and offer to try again.
  func backupFile(today: String = Dates.todayISO()) throws -> URL {
    var raw = doc.raw
    raw["active"] = nil
    let folder = (dir ?? FileManager.default.temporaryDirectory).appendingPathComponent("export")
    let url = folder.appendingPathComponent("mygym-backup-\(today).json")
    // Written whole first (an atomic write: a file of the same name stays as it was if this fails); older exports
    // go only after it is there.
    try env.disk.write(JSON.object(raw).data(), to: url)
    let others = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    for old in others where old.lastPathComponent != url.lastPathComponent { try? env.disk.remove(old) }
    return url
  }

  /// One operation onto the log, in the unit its weights are written in (Sync.inUnit converts it if the web
  /// switches units before it arrives).
  func queue(_ op: JSON) {
    var o = JS.objectOf(op)
    if o["unit"] == nil { o["unit"] = Units.of(doc.raw) }
    setOps(ops + [.object(o)])
  }

  /// One sync now (or once more after the one running). Quiet when not paired, in demo mode, or signed out. Only
  /// the run of the connection that is still current changes the document, the log or the status.
  func syncNow() async {
    guard !demo, connection != nil, syncState != .signedOut, link != nil else { return }
    if syncing { syncAgain = true; return }
    syncing = true
    defer { syncing = false }
    repeat {
      syncAgain = false
      let mine = epoch
      guard let c = connection, var link = self.link, syncState != .signedOut else { break }
      syncState = .syncing
      do {
        if !renewed || c.userId == nil || owner?.userId == nil {
          let me = try await link.me()
          guard mine == epoch else { if connection != nil { syncAgain = true }; continue }
          try bind(me.account, server: c.server)
          if let fresh = me.token { env.tokens.write(tokenKey(c.server), fresh); link = ServerLink(base: link.base, token: fresh, transport: env.transport) }
          renewed = true
        }
        if gzipPushes == nil, !ops.isEmpty {
          let takes = await link.acceptsGzip()
          guard mine == epoch else { if connection != nil { syncAgain = true }; continue }
          gzipPushes = takes
        }
        link.gzip = gzipPushes ?? false
        let out = try await Sync.run(link, local: doc.raw, ops: ops)
        guard mine == epoch else { if connection != nil { syncAgain = true }; continue }
        // Things went on here while it ran: settle against the document and the log as they are now.
        let (next, remaining) = Sync.settle(out, current: doc.raw, ops: ops)
        setOps(remaining)
        if out.changed { commit(next); Catalog.shared.registerCustom(next["customEx"]) }
        lastSynced = Date()
        syncState = .idle
      } catch {
        guard mine == epoch else { if connection != nil { syncAgain = true }; continue }
        switch error {
        case ServerLink.Failure.unauthorized: syncState = .signedOut; return
        case is CancellationError: syncState = .idle; return      // the app left the foreground mid-sync: what was not sent is still queued
        case let e as URLError where e.code == .cancelled: syncState = .idle; return
        default: syncState = .offline(Self.describe(error)); return
        }
      }
    } while syncAgain
  }

  /// The account the token turned out to be (/api/me): a connection from before ids were kept learns its own; a log
  /// written for another account is kept aside, never sent.
  private func bind(_ account: ServerLink.Account, server: String) throws {
    if connection?.userId == nil {
      connection?.userId = account.id
      try? saveConnection()
    }
    if let o = owner, o.userId != nil, o.userId != account.id || o.server != server {
      if !ops.isEmpty, let log = opLog { _ = try log.keep(OpLog.Contents(owner: o, ops: ops), as: "other-account") }
      ops = []
    }
    owner = OpLog.Owner(server: server, userId: account.id, account: account.name)
    persistOps()
  }

  static func describe(_ error: Error) -> String {
    switch error {
    case ServerLink.Failure.server(let code): return "The server answered \(code)."
    case ServerLink.Failure.conflicting: return "The server kept changing. Trying again later."
    case ServerLink.Failure.badReply: return "The server's answer was not readable."
    case let e as URLError where e.code == .notConnectedToInternet: return "No connection."
    case let e as URLError where e.code == .timedOut: return "The server did not answer."
    case let e as URLError where e.code == .cannotFindHost || e.code == .cannotConnectToHost: return "The server cannot be reached."
    default: return error.localizedDescription
    }
  }

  enum PairResult: Equatable { case done, askUpload(Int) }
  enum PairError: Error, Equatable { case badAddress, badCode, unreachable(String), demo, storage }

  /// Pairs with the code from the web app (Settings → Pair the mobile app).
  /// - The account this phone's data already belongs to (paired before, or disconnected since): carries on, and what
  ///   waited is sent.
  /// - Another account: this phone's document and waiting changes are kept aside in files, and the account's profile
  ///   is taken; nothing of the first goes to it.
  /// - A first pairing: workouts only on this phone are asked about (`finishPairing`) before anything is saved.
  func pair(address: String, code: String) async throws -> PairResult {
    guard !demo else { throw PairError.demo }
    guard let base = ServerLink.url(from: address) else { throw PairError.badAddress }
    let server = base.absoluteString
    let paired: (token: String, account: ServerLink.Account)
    do { paired = try await ServerLink.redeem(base: base, code: code, transport: env.transport) }
    catch ServerLink.Failure.badCode { throw PairError.badCode }
    catch { throw PairError.unreachable(Self.describe(error)) }
    epoch += 1          // whatever was in flight belongs to the connection before this one
    pending = nil
    let mine = epoch
    if let o = owner, o.server == server, o.userId == paired.account.id {
      try connect(server: server, token: paired.token, account: paired.account)
      await syncNow()
      return .done
    }
    let remote: Obj
    do { remote = try await ServerLink(base: base, token: paired.token, transport: env.transport).pull() }
    catch { throw PairError.unreachable(Self.describe(error)) }
    guard mine == epoch else { throw PairError.unreachable("Another pairing started meanwhile.") }
    // Another account than the one this phone's data is known to belong to (by id, or for a connection from before
    // ids were kept, by name): its data is not offered for upload.
    let foreign = owner.map { $0.server != server || ($0.userId.map { $0 != paired.account.id } ?? ($0.account != paired.account.name)) } ?? false
    pending = PendingPairing(server: server, token: paired.token, account: paired.account, remote: remote, foreign: foreign)
    let here = pendingUpload ?? []
    if here.isEmpty { try adoptFirst(upload: false); return .done }
    return .askUpload(here.count)
  }

  /// The answer to "this phone has N workouts the server does not": upload them, or leave them out. Either way
  /// the phone's document as it was is kept in a file beside it (state.before-pairing-<time>.json) first; when that
  /// file cannot be written, nothing is replaced and the question stays.
  func finishPairing(upload: Bool) async {
    guard pending != nil else { return }
    do { try adoptFirst(upload: upload) } catch { return }
    if upload { await syncNow() }
  }

  /// Takes the account's profile: the side copies first (nothing is replaced unless they are on disk), then the
  /// log with its new owner and the document, then the connection and the token.
  private func adoptFirst(upload: Bool) throws {
    guard let p = pending, let dir else { return }
    let stamp = Int64(Date().timeIntervalSince1970 * 1000)
    do {
      if !isBlank { try env.disk.write(doc.data(), to: dir.appendingPathComponent("state.before-pairing-\(stamp).json")) }
      if !ops.isEmpty, let log = opLog { _ = try log.keep(OpLog.Contents(owner: owner, ops: ops), as: "before-pairing") }
    } catch {
      pairingIssue = "This phone's data could not be copied aside, so nothing was replaced. Make some space on the phone and answer again."
      throw PairError.storage
    }
    pairingIssue = nil
    var up = Sync.uploadOps(upload ? (pendingUpload ?? []) : [])
    up = up.map { var o = JS.objectOf($0); o["unit"] = Units.of(doc.raw); return .object(o) }
    let previous = (owner, ops)
    owner = OpLog.Owner(server: p.server, userId: p.account.id, account: p.account.name)
    ops = up
    persistOps()
    if opsUnsaved {
      (owner, ops) = previous; opsUnsaved = false
      pairingIssue = "The phone could not save the connection's changes, so nothing was replaced. Try again."
      throw PairError.storage
    }
    let next = Sync.replay(up, onto: Sync.adopt(server: p.remote, local: doc.raw))
    commit(next)
    Catalog.shared.registerCustom(next["customEx"])
    try connect(server: p.server, token: p.token, account: p.account)
    pending = nil
    lastSynced = Date()
  }

  /// Saves the connection and its token; on a failure neither is kept.
  private func connect(server: String, token: String, account: ServerLink.Account) throws {
    let before = connection
    connection = Connection(server: server, account: account.name, userId: account.id)
    do { try saveConnection() } catch { connection = before; try? saveConnection(); throw PairError.storage }
    guard env.tokens.write(tokenKey(server), token) else { connection = before; try? saveConnection(); throw PairError.storage }
    epoch += 1
    syncState = .idle
    renewed = true
    gzipPushes = nil
  }

  /// Unpairs this phone: the document stays as it is here, the token goes. Changes not sent yet stay queued, with
  /// the account they belong to, and go up when that account is paired again.
  func disconnect() {
    if let c = connection { env.tokens.delete(tokenKey(c.server)) }
    epoch += 1
    pending = nil
    pairingIssue = nil
    connection = nil
    try? saveConnection()
    syncState = .idle
    lastSynced = nil
    renewed = false
    gzipPushes = nil
  }
}
