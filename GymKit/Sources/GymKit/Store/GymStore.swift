import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// What the store reaches outside itself, each replaceable in a test: the token's keeper, the network, the files,
/// this phone's own settings and the demo profile.
struct StoreEnv {
  var tokens: TokenStore
  var transport: HTTPTransport
  var disk: Disk
  var defaults: UserDefaults
  var demoDocument: () -> Data?

  static var live: StoreEnv {
    StoreEnv(tokens: Keychain(), transport: URLSession.shared.transport, disk: LocalDisk(), defaults: .standard,
             demoDocument: { Bundle.main.url(forResource: "demo-state", withExtension: "json").flatMap { try? Data(contentsOf: $0) } })
  }
}

/// The app's state: the profile's document, the running session in it, the rest timer. Every change goes
/// through GymKit (Live, Session) and is saved right away, off the main thread and in order, so a set ticked
/// is on disk before the phone goes back in the bag. Demo mode runs on the web's demo profile and saves nothing.
/// What could not be saved stays in memory and says so (`storageIssue`); a file that could not be read is never
/// written over.
@MainActor @Observable
final class GymStore {
  private(set) var doc: GymDocument
  private let file: DocumentFile?
  let saveQueue = DispatchQueue(label: "mygym.save")
  @ObservationIgnored private let saves = SaveLedger()
  let demo: Bool
  let env: StoreEnv

  /// The rest running after a set: when it ends and how long it was.
  struct Rest: Equatable {
    var ends: Date; var total: Double
    /// Seconds to go at `now` (negative once it is over): the panel's countdown and the notification's delay.
    func left(at now: Date) -> Double { ends.timeIntervalSince(now) }
  }
  var rest: Rest?
  /// What the last finish found, for the summary sheet.
  var summary: Live.Finished?
  /// Whether that finished workout is on this phone's disk: Saved only once the write holding it has succeeded.
  /// Separate from the server: a finish saved here is saved, whether or not it has reached the server yet.
  enum SaveState: Equatable { case pending, saved, failed, demo }
  var finishSave: SaveState?
  @ObservationIgnored private var finishTicket: Int?
  /// Whether a ticked set starts the rest timer. Off until switched on (the workout's ⋯ menu); a setting of this
  /// phone, not of the profile, so it stays out of the document the web app shares. Demo mode keeps it in memory.
  var autoRest: Bool {
    didSet {
      if !autoRest { rest = nil }
      if !demo { env.defaults.set(autoRest, forKey: Self.autoRestKey) }
    }
  }
  static let autoRestKey = "autoRest"

  // MARK: sync state (GymStore+Sync.swift); none in demo mode
  /// The folder the document lives in (nil in demo mode): the connection file and the operation log sit beside it.
  let dir: URL?
  /// The server this phone is paired with now, and the account (by the server's user id).
  var connection: Connection?
  struct Connection: Codable, Equatable { var server: String; var account: String; var userId: String? = nil }
  enum SyncState: Equatable { case idle, syncing, offline(String), signedOut }
  var syncState: SyncState = .idle
  var lastSynced: Date?
  /// What Home shows about the server: whether this phone reaches it (from the last sync's answer).
  enum ServerStatus: Equatable { case notPaired, demo, syncing, connected(Date?), offline(String), signedOut }
  var serverStatus: ServerStatus {
    if demo { return .demo }
    guard connection != nil else { return .notPaired }
    switch syncState {
    case .syncing: return .syncing
    case .signedOut: return .signedOut
    case .offline(let why): return .offline(why)
    case .idle: return .connected(lastSynced)
    }
  }
  /// The changes made here and not on the server yet, and the account they (and the document) belong to: kept
  /// through a disconnect, sent when the same account is paired again, set aside when another one is.
  var ops: [JSON] = []
  var owner: OpLog.Owner?
  var waiting: Int { ops.count }
  /// A first pairing waiting for its answer (upload the workouts only here, or leave them out): nothing of it is
  /// saved until then, so a sync, a closed screen or a restart meanwhile leaves the phone as it was.
  struct PendingPairing { var server: String; var token: String; var account: ServerLink.Account; var remote: Obj; var foreign: Bool }
  var pending: PendingPairing?
  /// Why the answer to a first pairing could not be carried out (the question stays).
  var pairingIssue: String?
  var pendingUpload: [JSON]? { pending.map { $0.foreign ? [] : Sync.onlyHere(local: doc.raw, server: $0.remote) } }
  @ObservationIgnored var syncing = false
  @ObservationIgnored var syncAgain = false
  @ObservationIgnored var renewed = false
  /// Whether the paired server takes gzipped pushes (ServerLink.acceptsGzip): asked once per connection, before the
  /// first push; nil until it answers.
  @ObservationIgnored var gzipPushes: Bool?
  /// Which connection a sync's answer belongs to: every pairing and disconnect moves it on, and an answer for an
  /// older one is dropped (it arrived after the phone was disconnected or paired elsewhere).
  @ObservationIgnored var epoch = 0
  /// The sync an edit started in the background (a test waits for it with `settled()`).
  @ObservationIgnored var background: Task<Void, Never>?

  // MARK: storage
  /// The document could not be read when the app started: nothing is written over it until the next start.
  var documentUnreadable = false
  var documentSetAside: String?
  var documentUnsaved = false
  var opsUnsaved = false
  var opsSetAside: String?
  /// The log file is there and unreadable, and could not be moved aside either: it is not written over.
  @ObservationIgnored var opsLocked = false
  var connectionUnsaved = false
  /// What is only in memory, or was set aside; nil when everything is on disk as shown.
  var storageIssue: String? {
    var parts: [String] = []
    if documentUnreadable { parts.append("The saved data could not be read, so nothing is saved over it until the app starts again.") }
    if documentUnsaved { parts.append("Your latest changes are only in memory: the phone could not save them.") }
    if opsUnsaved { parts.append("\(Labels.count(ops.count, "change", "changes")) for the server \(ops.count == 1 ? "is" : "are") only in memory: the phone could not save \(ops.count == 1 ? "it" : "them").") }
    if connectionUnsaved { parts.append("The connection could not be saved: pair again after the app restarts.") }
    if let n = documentSetAside { parts.append("Saved data that could not be read was kept aside as \(n).") }
    if let n = opsSetAside { parts.append("A list of changes that could not be read was kept aside as \(n).") }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
  }

  init(launch: Launch, env: StoreEnv = .live) {
    self.env = env
    demo = launch.demo
    dir = launch.demo ? nil : launch.dataDir.map { URL(fileURLWithPath: $0) } ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    autoRest = !launch.demo && env.defaults.bool(forKey: Self.autoRestKey)
    let demoDoc = { env.demoDocument().flatMap { try? GymDocument(data: $0) } ?? GymDocument() }
    if demo {
      doc = demoDoc()
      file = nil
    } else {
      let f = DocumentFile(url: dir!.appendingPathComponent("state.json"), disk: env.disk)
      file = f
      var loaded = GymDocument(), aside: String?, unreadable = false
      do { (loaded, aside) = try f.loadReporting() } catch { unreadable = true }
      if launch.seedDemo && loaded.raw.isEmpty && !unreadable {
        var seeded = demoDoc()
        if launch.seedHistoryOnly { seeded.raw["routines"] = .array([]); seeded.raw["week"] = .object([:]); seeded.raw["active"] = nil }
        doc = seeded
        try? f.save(doc)
      } else {
        doc = loaded
      }
      documentSetAside = aside
      documentUnreadable = unreadable
    }
    Catalog.shared.registerCustom(doc.raw["customEx"])
    loadConnection()
  }

  var S: JSON { .object(doc.raw) }
  var active: Obj? { doc.raw["active"]?.object }
  var routines: [JSON] { doc.routines }
  var restSec: Double { doc.restSec }

  /// The document changed: shown at once, saved in the background in order. A save that fails says so, and the
  /// next one (every change writes the whole document) or `flush()` tries again.
  @discardableResult func commit(_ raw: [String: JSON]) -> Int? {
    doc.raw = raw
    guard let file, !documentUnreadable else { return nil }
    let snapshot = doc, ledger = saves
    let n = ledger.next()
    saveQueue.async { [weak self] in
      let ok = (try? file.save(snapshot)) != nil
      ledger.done(n, ok: ok)
      Task { @MainActor in self?.noteSaves() }
    }
    return n
  }

  /// Waits for the saves already queued (the app is going to the background), and tries again what failed.
  func flush() {
    saveQueue.sync {}
    noteSaves()
    if documentUnsaved, let file, !documentUnreadable {
      let snapshot = doc, ledger = saves, n = ledger.next()
      saveQueue.sync { ledger.done(n, ok: (try? file.save(snapshot)) != nil) }
      noteSaves()
    }
    if opsUnsaved { persistOps() }
    if connectionUnsaved { try? saveConnection() }
  }

  private func noteSaves() {
    let snap = saves.snapshot   // one read: a save completing meanwhile cannot mix its result with another's
    if documentUnsaved != snap.failed { documentUnsaved = snap.failed }
    if let t = finishTicket, let next = Self.finishState(ticket: t, snap) {
      if finishSave != next { finishSave = next }
      if next == .saved { finishTicket = nil }
    }
  }

  /// The finish written in save `ticket`: saved once a save at or after it succeeded (every save writes the whole
  /// document, the finished workout in it); failed when the saves since it are done and none succeeded; nil while
  /// it is still being written.
  static func finishState(ticket t: Int, _ s: SaveLedger.Snapshot) -> SaveState? {
    s.newestOK >= t ? .saved : s.newestDone >= t ? .failed : nil
  }

  /// The summary's "Try again": writes the document as it is now (the finished workout in it) once more.
  func retrySave() { flush() }

  private func setActive(_ a: Obj?) {
    var raw = doc.raw
    raw["active"] = a.map(JSON.object) ?? .null
    commit(raw)
  }

  // MARK: the session

  func start(_ routineIds: [JSON]) {
    guard active == nil else { return }
    let now = Date()
    setActive(Live.begin(S, routineIds: routineIds, bw: nil, now: now.timeIntervalSince1970 * 1000,
                         id: String(Int64(now.timeIntervalSince1970 * 1000), radix: 36) + String(Int.random(in: 1000...9999), radix: 36),
                         today: Dates.isoOf(now)))
    rest = nil
  }

  func discard() { setActive(nil); rest = nil }

  func setField(_ idx: Int, _ i: Int, _ field: String, _ v: Double?) {
    guard let a = active else { return }
    setActive(Live.setField(a, idx, i, field, v.map(JSON.num)))
  }

  func setSideField(_ idx: Int, _ i: Int, _ side: String, _ field: String, _ v: Double?) {
    guard let a = active else { return }
    setActive(Live.setSideField(a, idx, i, side, field, v.map(JSON.num) ?? .null))
  }

  func addExercise(_ id: JSON) { if let a = active { setActive(Live.addExercise(S, a, id)) } }
  func addSet(_ idx: Int) { if let a = active { setActive(Live.addSet(a, idx)) } }
  func addWarmup(_ idx: Int) { if let a = active { setActive(Live.addWarmup(S, a, idx)) } }
  func makeWarmup(_ idx: Int, _ i: Int) { if let a = active { setActive(Live.makeWarmup(a, idx, i)) } }
  func makeWork(_ idx: Int, _ i: Int) { if let a = active { setActive(Live.makeWork(a, idx, i)) } }
  func copySet(_ idx: Int, _ i: Int) { if let a = active { setActive(Live.copySet(a, idx, i)) } }
  /// The set number's actions (Live.setActions): one more drop (each limb its own on a per-side set), a drop stage edited
  /// or removed.
  func addDrop(_ idx: Int, _ i: Int) { if let a = active { setActive(Live.addDrop(a, idx, i, S: .object(doc.raw))) } }
  func setDropField(_ idx: Int, _ i: Int, _ k: Int, _ field: String, _ v: Double?) { if let a = active { setActive(Live.setDropField(a, idx, i, k, field, v.map(JSON.num))) } }
  func setSideDropField(_ idx: Int, _ i: Int, _ side: String, _ k: Int, _ field: String, _ v: Double?) {
    if let a = active { setActive(Live.setSideDropField(a, idx, i, side, k, field, v.map(JSON.num))) }
  }
  func removeDropStage(_ idx: Int, _ i: Int, _ k: Int) { if let a = active { setActive(Live.removeDropStage(a, idx, i, k)) } }
  func setNote(_ idx: Int, _ text: String) { if let a = active { setActive(Live.setNote(a, idx, text)) } }
  /// false when it is the exercise's last set (one always stays).
  @discardableResult func removeSet(_ idx: Int, _ i: Int) -> Bool {
    guard let a = active, let next = Live.removeSetAt(a, idx, i) else { return false }
    setActive(next)
    return true
  }

  /// A set ticked: saved with when it happened, then the rest it earned (none after the workout's last set,
  /// none in the middle of a superset round, none before a warm-up).
  func toggle(_ idx: Int, _ i: Int, side: String? = nil) {
    guard let a = active else { return }
    let t = Live.toggle(a, idx, i, side: side, now: Date().timeIntervalSince1970 * 1000)
    setActive(t.active)
    guard t.checked else { return }
    // A tap for a set; the "success" buzz when an exercise (or the whole session) is complete.
    #if canImport(UIKit)
    if t.exerciseDone || t.workoutDone { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    else { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    #endif
    if t.workoutDone || !autoRest { rest = nil; return }
    let entries = JS.arrayOf(t.active["entries"])
    let units = History.supersetUnits(entries)
    let unit = units.first { $0.contains(idx) } ?? [idx]
    let unitDone = unit.allSatisfy { ui in JS.arrayOf(entries[ui]["sets"]).allSatisfy { JS.truthy($0["done"]) } }
    if unit.count > 1, let step = Session.supersetFlowStep(entries, unit, idx), !step.unitDone, !step.roundDone { return }
    let next = unitDone ? Session.nextUnfinishedUnit(entries, units, idx) : nil
    if let next, next.contains(where: { ui in JS.arrayOf(entries[ui]["sets"]).contains { WorkoutModel.isWarmupRow($0) && !JS.truthy($0["done"]) } }) { rest = nil; return }
    let pyramidRest = Pyramid.pyramidRestFor(entries[idx]["target"], JS.arrayOf(entries[idx]["sets"]), i)
    let sec = Session.restSecFor(entries, unit, restSec, setRest: (idx, pyramidRest))
    let after = Session.warmupRestSecFor(entries[idx], i, sec)
    guard after > 0, Session.restAfterSet(unitDone: unitDone, lastUnit: next == nil && unitDone) else { rest = nil; return }
    rest = Rest(ends: Date().addingTimeInterval(after), total: after)
  }

  func skipRest() { rest = nil }
  /// +30 s: a rest still running ends that much later; one already over starts again from now.
  func addRest(_ sec: Double, now: Date = Date()) {
    guard let r = rest else { return }
    rest = r.ends > now ? Rest(ends: r.ends.addingTimeInterval(sec), total: r.total + sec) : Rest(ends: now.addingTimeInterval(sec), total: sec)
  }

  /// Finish and save: records, the workout appended, the confirmed weights raised, the session closed; with
  /// `updateRoutines`, the structure it changed written back to its routines. A second call finds no session and
  /// does nothing, so a double tap saves once.
  func finish(_ mode: Live.FinishMode = .asLogged, updateRoutines: Set<String> = []) {
    let raw = doc.raw
    let now = Date().timeIntervalSince1970 * 1000
    guard let f = Live.finish(raw, now: now, mode: mode, updateRoutines: updateRoutines) else { return }
    let before = JS.objectOf(doc.raw["exWeights"])
    let ticket = commit(f.state)
    finishTicket = ticket
    finishSave = demo ? .demo : ticket == nil ? .failed : .pending
    rest = nil
    summary = f
    // Paired: the workout goes to the server as an operation (and stays here meanwhile), right away when it can;
    // with it, the rotation's next pass when this workout completed one (Live.finish started it here).
    if queues {
      queue(Sync.finishedOp(workout: f.workout, exWeightsBefore: before, exWeightsAfter: JS.objectOf(f.state["exWeights"])))
      for r in f.routines { queue(r.op) }
      if f.state["queue"] != raw["queue"] {
        queue(Sync.refillOp(Sync.workoutKey(.object(f.workout)), today: Dates.isoOf(Date(timeIntervalSince1970: now / 1000)), now: now))
      }
      kick()
    }
  }

  // MARK: the whole profile

  enum ProfileError: Error, Equatable {
    /// The profile is a server account's: a backup goes in on the web, where the server's copy is.
    case paired
    /// A workout is running.
    case running
    /// There is data here and the replacement was not asked for in so many words.
    case notEmpty
  }

  /// Nothing logged or planned yet: the start card, and the demo, are for this only.
  var isBlank: Bool {
    let r = doc.raw
    return active == nil && ["workouts", "routines", "bodyweight", "measurements", "customEx"].allSatisfy { JS.arrayOf(r[$0]).isEmpty }
      && JS.objectOf(r["exWeights"]).isEmpty
  }

  /// Replaces the profile with a backup's (the web's JSON export). Throws when the file is not one, when this phone's
  /// data is a server account's, when a workout is running, and when there is data here and `replace` was not said.
  func importBackup(_ data: Data, replace: Bool = false) throws {
    if connection != nil || owner != nil || pending != nil { throw ProfileError.paired }
    if active != nil { throw ProfileError.running }
    let next = try Backup.read(data)   // first: a file that is not a backup is never offered as a replacement
    if !isBlank && !replace { throw ProfileError.notEmpty }
    Catalog.shared.registerCustom(next.raw["customEx"])
    rest = nil
    commit(next.raw)
  }

  /// The web's demo profile, to try the app with: on an empty phone only.
  func loadDemo() throws {
    guard let data = env.demoDocument() else { return }
    try importBackup(data, replace: false)
  }

  // MARK: reading

  /// What each exercise of a routine is set to next time: "60 kg · 3 × 8".
  func nextLine(_ cfg: JSON, routine: JSON) -> String {
    let built = JSON.object(Session.buildPlannedEntry(S, cfg, routine))
    let f = Today.firstWork(built)   // the rows the workout opens with, as the preview shows them
    let mode = History.modeOf(cfg)
    let unit = doc.unit
    if mode == "cardio" { return "\(Today.num(f.min)) min" }
    let sets = "\(History.setCount(built["target"]))"   // the sets it starts with: pairs for a timed per-side exercise
    if mode == "time" { return "\(sets) × \(History.fmtSec(.num(f.sec)))" }
    let load = f.w > 0 ? "\(Today.num(f.w)) \(unit) · " : ""
    return "\(load)\(sets) × \(Today.num(f.r))"
  }
}

/// Which document saves are done, and whether the latest one failed (written on the save queue, read on the main actor).
final class SaveLedger: @unchecked Sendable {
  /// The newest save done, whether it failed, and the newest that succeeded, read together.
  struct Snapshot: Equatable { var newestDone = 0, failed = false, newestOK = 0 }
  private let lock = NSLock()
  private var issued = 0, s = Snapshot()
  func next() -> Int { lock.withLock { issued += 1; return issued } }
  func done(_ n: Int, ok: Bool) {
    lock.withLock {
      if n >= s.newestDone { s.newestDone = n; s.failed = !ok }
      if ok { s.newestOK = Swift.max(s.newestOK, n) }
    }
  }
  var snapshot: Snapshot { lock.withLock { s } }
  var lastFailed: Bool { snapshot.failed }
}
