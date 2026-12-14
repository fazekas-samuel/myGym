import Foundation
import Testing
@testable import GymKit

/// The store as the app uses it (GymStore: pair, syncNow, disconnect, finish, apply, import), against a fake server
/// whose answers the test holds back or spoils, a token keeper and a disk that can fail. Each test is one of the
/// bugs of the November 2026 audit, by its number.
@MainActor @Suite struct StoreSyncTests {
  typealias S = ScriptedServer
  static func doc(rev: Double, _ extra: Obj = [:]) -> Obj {
    var o: Obj = ["_rev": .num(rev), "_wid": .string("w\(Int(rev))"), "workouts": .array([]),
                  "routines": .array([.object(["id": .string("r1"), "name": .string("Push"), "ex": .array([])])])]
    for (k, v) in extra { o[k] = v }
    return o
  }
  static func keys(_ d: Obj) -> [String] { JS.arrayOf(d["workouts"]).map { Sync.workoutKey($0) } }
  /// A finished workout this phone has not sent yet (the server is out of reach while it is finished).
  static func finishOffline(_ s: GymStore, _ w: World) async {
    w.server.down = true
    var raw = s.doc.raw; raw["active"] = DemoData.active; s.commit(raw)
    s.finish()
    await s.settled()
    w.server.down = false
  }
  static func editOffline(_ s: GymStore, _ w: World, _ ops: [JSON]) async {
    w.server.down = true
    s.apply(ops)
    await s.settled()
    w.server.down = false
  }

  // MARK: 1. the account a document belongs to

  @Test func bug01_pairingAnotherAccountSendsItNothingOfTheFirst() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    w.server.setDoc(S.B, Self.doc(rev: 3, ["bOnly": .string("b")]))   // the same revision number as A's
    let s = try await w.paired(S.A)
    await Self.finishOffline(s, w)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    #expect(s.waiting == 2)
    let r = try await s.pair(address: w.address, code: w.server.code(for: S.B))
    if case .askUpload = r { await s.finishPairing(upload: true) }
    await s.settled(); await s.syncNow()
    #expect(!w.server.log.contains { $0.hasPrefix("PUT /api/data uB") }, "\(w.server.log)")
    #expect(Self.keys(w.server.doc(S.B)).isEmpty && w.server.doc(S.B)["restSec"] == nil)
    #expect(s.doc.raw["bOnly"] == .string("b"), "the phone shows B's profile")
    #expect(!Self.keys(s.doc.raw).contains("act1"))
    #expect(s.connection?.userId == S.B.id)
    // A's document and its unsent operations are kept aside, not dropped
    let aside = w.files(prefix: "ops.")
    #expect(aside.contains { $0 != "ops.json" }, "\(aside)")
    #expect(w.files(prefix: "state.before-pairing-").count == 1)
  }

  @Test func bug01_pairingTheSameAccountAgainSendsWhatWaited() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.finishOffline(s, w)
    s.connection = nil   // its token was refused: paired again with a new code
    let r = try await s.pair(address: w.address, code: w.server.code(for: S.A))
    #expect(r == .done)
    await s.settled()
    #expect(Self.keys(w.server.doc(S.A)) == ["act1"])
    #expect(s.waiting == 0)
  }

  /// A phone paired by the build before this one: connection.json has no account id.
  func legacyPhone(_ w: World) throws {
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let op = Sync.finishedOp(workout: JS.objectOf(DemoData.workout("legacy1")), exWeightsBefore: [:], exWeightsAfter: [:])
    var local = Self.doc(rev: 3); local["workouts"] = .array([DemoData.workout("legacy1")])
    try FileManager.default.createDirectory(at: w.dir, withIntermediateDirectories: true)
    try JSON.object(local).data().write(to: w.file("state.json"))
    try JSON.array([op]).data().write(to: w.file("ops.json"))
    try Data(#"{"server":"\#(w.address)","account":"Anna"}"#.utf8).write(to: w.file("connection.json"))
  }

  @Test func bug01_anOldConnectionFileGivesAnotherAccountNothing() async throws {
    let w = World()
    try legacyPhone(w)
    w.server.setDoc(S.B, Self.doc(rev: 3))
    let s = w.open()
    #expect(s.waiting == 1)
    let r = try await s.pair(address: w.address, code: w.server.code(for: S.B))
    if case .askUpload = r { await s.finishPairing(upload: false) }
    await s.settled(); await s.syncNow()
    #expect(Self.keys(w.server.doc(S.B)).isEmpty, "\(w.server.log)")
  }

  @Test func bug01_anOldConnectionWithItsTokenLearnsItsAccount() async throws {
    let w = World()
    try legacyPhone(w)
    w.server.token("legacy-token", is: S.A)
    w.tokens.write(w.dir.path + "|" + w.address, "legacy-token")
    let s = w.open()
    await s.syncNow()
    #expect(s.connection?.userId == S.A.id)
    #expect(Self.keys(w.server.doc(S.A)) == ["legacy1"])
    #expect(s.waiting == 0)
  }

  // MARK: 2. a first pairing waiting for its answer

  @Test(arguments: [true, false]) func bug02_aFirstPairingWaitsForTheAnswer(upload: Bool) async throws {
    let w = World()
    w.server.setDoc(S.A, [:])
    let s = w.open()
    s.commit(["workouts": .array([DemoData.workout("local1")]), "routines": .array([])]); s.flush()
    let r = try await s.pair(address: w.address, code: w.server.code(for: S.A))
    #expect(r == .askUpload(1))
    await s.syncNow()                                    // the minute's sync comes before the answer
    #expect(Self.keys(s.doc.raw) == ["local1"], "the phone's workout is still shown")
    #expect(!w.server.log.contains { $0.hasPrefix("GET /api/data/rev") || $0.hasPrefix("PUT") }, "\(w.server.log)")
    #expect(s.pendingUpload?.count == 1, "the question is the store's: a closed screen asks it again")
    await s.finishPairing(upload: upload)
    await s.settled()
    #expect(Self.keys(w.server.doc(S.A)) == (upload ? ["local1"] : []))
    #expect(Self.keys(s.doc.raw) == (upload ? ["local1"] : []))
    #expect(w.files(prefix: "state.before-pairing-").count == 1)
    #expect(s.connection?.userId == S.A.id)
  }

  @Test func bug02_aFailedFirstDownloadLeavesThePhoneAsItWas() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 2))
    let s = w.open()
    s.commit(["workouts": .array([DemoData.workout("local1")]), "routines": .array([])]); s.flush()
    w.server.answer("GET /api/data", status: 500, body: "{}")
    await #expect(throws: GymStore.PairError.self) { try await s.pair(address: w.address, code: w.server.code(for: S.A)) }
    #expect(s.connection == nil)
    let before = w.server.log.count
    await s.syncNow()
    #expect(w.server.log.count == before, "no sync with a pairing that did not finish")
    s.flush()
    let again = w.open()
    #expect(again.connection == nil && Self.keys(again.doc.raw) == ["local1"])
  }

  @Test func bug02_aRestartBeforeTheAnswerKeepsThePhonesDataAndAsksAgain() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 2))
    let s = w.open()
    s.commit(["workouts": .array([DemoData.workout("local1")]), "routines": .array([])]); s.flush()
    #expect(try await s.pair(address: w.address, code: w.server.code(for: S.A)) == .askUpload(1))
    s.flush()
    let after = w.open()                                  // killed while the question was up
    #expect(after.connection == nil)
    await after.syncNow()
    #expect(Self.keys(after.doc.raw) == ["local1"])
    #expect(try await after.pair(address: w.address, code: w.server.code(for: S.A)) == .askUpload(1))
    await after.finishPairing(upload: true)
    await after.settled()
    #expect(Self.keys(w.server.doc(S.A)) == ["local1"])
  }

  // MARK: 3. answers that come back too late

  @Test func bug03_aLateDownloadAfterDisconnectingChangesNothing() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    w.server.setDoc(S.A, Self.doc(rev: 4, ["web": .string("newer")]))
    let gate = w.server.hold("GET /api/data")
    let t = Task { await s.syncNow() }
    #expect(await gate.reached(), "the request reached the server")
    s.disconnect()
    s.apply([Sync.setOp("restSec", .num(150))])
    gate.open(); await t.value
    #expect(s.doc.raw["restSec"] == .num(150))
    #expect(s.doc.raw["web"] == nil && s.doc.raw["_rev"] == .num(3))
    #expect(s.lastSynced == nil && s.connection == nil && s.syncState == .idle)
  }

  @Test func bug03_aLateTokenRenewalIsNotKept() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    _ = try await w.paired(S.A)
    let s = w.open()                                      // the next launch asks /api/me first
    let old = try #require(w.tokens.values.first)
    w.server.renewToken(old, to: "renewed-late")
    let gate = w.server.hold("GET /api/me")
    let t = Task { await s.syncNow() }
    #expect(await gate.reached(), "the request reached the server")
    s.disconnect()
    gate.open(); await t.value
    #expect(w.tokens.values.isEmpty, "\(w.tokens.values)")
    #expect(s.connection == nil && s.lastSynced == nil)
  }

  @Test func bug03_aLateSaveReceiptDoesNotUndoWhatWasChangedSince() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    let gate = w.server.hold("PUT /api/data")
    let t = Task { await s.syncNow() }
    #expect(await gate.reached(), "the request reached the server")
    s.disconnect()
    s.apply([Sync.setOp("restSec", .num(160))])
    gate.open(); await t.value
    #expect(s.doc.raw["restSec"] == .num(160))
    #expect(s.lastSynced == nil && s.connection == nil)
  }

  @Test func bug03_aLateAnswerForTheOldAccountDoesNotLandOnTheNewOne() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    w.server.setDoc(S.B, Self.doc(rev: 7, ["bOnly": .string("b")]))
    let s = try await w.paired(S.A)
    w.server.setDoc(S.A, Self.doc(rev: 4, ["aOnly": .string("a")]))
    let gate = w.server.hold("GET /api/data/rev")
    let t = Task { await s.syncNow() }
    #expect(await gate.reached(), "the request reached the server")
    s.disconnect()
    let r = try await s.pair(address: w.address, code: w.server.code(for: S.B))
    if case .askUpload = r { await s.finishPairing(upload: false) }
    gate.open(); await t.value
    await s.settled()
    #expect(s.doc.raw["bOnly"] == .string("b") && s.doc.raw["aOnly"] == nil, "\(s.doc.raw.keys.sorted())")
    #expect(s.connection?.userId == S.B.id)
  }

  // MARK: 4. a save the server did not confirm

  @Test(arguments: [("<html>gateway</html>", "HTML"), ("{}", "an empty object"), (#"{"ok":true,"rev":"x","wid":"w"}"#, "a revision that is no number"),
                    (#"{"ok":true,"rev":3,"wid":"w"}"#, "a revision not past the one written over")])
  func bug04_aSaveWithoutAReadableReceiptKeepsItsOperations(body: String, what: String) async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    w.server.answer("PUT /api/data", status: 200, body: body)
    await s.syncNow()
    #expect(s.waiting == 1, "\(what)")
    #expect(w.json("ops.json")?["ops"]?.array?.count == 1, "\(what)")
    #expect(s.syncState != .idle, "\(what)")
    await s.syncNow()                                    // a normal save afterwards
    #expect(s.waiting == 0 && w.server.doc(S.A)["restSec"] == .num(150))
  }

  @Test func bug04_aSaveWhoseAnswerWasLostIsNotDoubled() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.finishOffline(s, w)
    w.server.loseReply("PUT /api/data")
    await s.syncNow()
    #expect(s.waiting == 1)
    #expect(Self.keys(w.server.doc(S.A)) == ["act1"], "the server has it already")
    await s.syncNow()
    #expect(s.waiting == 0)
    #expect(Self.keys(w.server.doc(S.A)) == ["act1"], "once, not twice")
    #expect(Self.keys(s.doc.raw) == ["act1"])
  }

  // MARK: 5. what is on disk, and what is only in memory

  @Test func bug05_anUnwritableLogIsShownAndWrittenOnceItCanBe() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    w.disk.failWrites = ["ops.json"]
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    #expect(s.waiting == 1)
    #expect(s.storageIssue != nil, "the screen must say the change is only in memory")
    w.disk.failWrites = []
    s.flush()
    #expect(s.storageIssue == nil)
    #expect(w.json("ops.json")?["ops"]?.array?.count == 1)
    #expect(w.open().waiting == 1, "a restart finds it")
  }

  @Test func bug05_aDataFolderThatDidNotExistKeepsTheConnection() async throws {
    let w = World(subfolder: "not/there/yet")
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    s.flush()
    #expect(s.storageIssue == nil)
    #expect(w.open().connection?.server == s.connection?.server)
  }

  @Test func bug05_anUnreadableLogIsSetAsideNotEmptied() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    s.flush()
    try Data("[{\"kind\":".utf8).write(to: w.file("ops.json"))
    let again = w.open()
    #expect(again.storageIssue != nil)
    await Self.editOffline(again, w, [Sync.setOp("restSec", .num(150))])
    let aside = w.files(prefix: "ops.unreadable-")
    #expect(aside.count == 1)
    if let f = aside.first { #expect(try String(contentsOf: w.file(f), encoding: .utf8) == "[{\"kind\":") }
  }

  @Test func bug05_aDocumentThatCannotBeReadIsNeverWrittenOver() async throws {
    let w = World()
    let s = w.open()
    s.commit(["workouts": .array([DemoData.workout("mine")]), "routines": .array([])]); s.flush()
    let original = try Data(contentsOf: w.file("state.json"))
    w.disk.failReads = ["state.json"]
    let again = w.open()
    #expect(again.storageIssue != nil)
    again.commit(["workouts": .array([]), "routines": .array([])]); again.flush()
    #expect(try Data(contentsOf: w.file("state.json")) == original)
  }

  @Test func bug05_aFailedDocumentSaveIsShownAndRetried() async throws {
    let w = World()
    let s = w.open()
    w.disk.failWrites = ["state.json"]
    s.commit(["workouts": .array([DemoData.workout("one")]), "routines": .array([])]); s.flush()
    #expect(s.storageIssue != nil)
    w.disk.failWrites = []
    s.apply([Sync.setOp("restSec", .num(120))]); s.flush()
    #expect(s.storageIssue == nil)
    let again = w.open()
    #expect(Self.keys(again.doc.raw) == ["one"] && again.doc.raw["restSec"] == .num(120))
  }

  @Test func bug05_aFinishWhoseOperationCouldNotBeSavedIsShown() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    w.disk.failWrites = ["ops.json"]
    await Self.finishOffline(s, w)
    s.flush()
    #expect(Self.keys(s.doc.raw) == ["act1"])
    #expect(s.storageIssue != nil)
    w.disk.failWrites = []
    s.flush()
    let again = w.open()
    #expect(again.waiting == 1 && Self.keys(again.doc.raw) == ["act1"])
  }

  @Test func bug05_aSideCopyThatCannotBeWrittenStopsTheFirstPairing() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 2))
    let s = w.open()
    s.commit(["workouts": .array([DemoData.workout("local1")]), "routines": .array([])]); s.flush()
    #expect(try await s.pair(address: w.address, code: w.server.code(for: S.A)) == .askUpload(1))
    w.disk.failWrites = ["state.before-pairing-"]
    await s.finishPairing(upload: false)
    #expect(Self.keys(s.doc.raw) == ["local1"], "nothing replaced without its copy on disk")
    #expect(s.storageIssue != nil || s.pendingUpload != nil)
    w.disk.failWrites = []
    await s.finishPairing(upload: false)
    #expect(w.files(prefix: "state.before-pairing-").count == 1)
  }

  @Test func bug05_aConnectionThatCannotBeSavedIsNoPairing() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 2))
    let s = w.open()
    w.disk.failWrites = ["connection.json"]
    await #expect(throws: (any Error).self) { try await s.pair(address: w.address, code: w.server.code(for: S.A)) }
    #expect(s.connection == nil)
  }

  // MARK: 7. the same account after a disconnect

  @Test func bug07_reconnectingTheSameAccountSendsWhatWaited() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    let renamed: JSON = .object(["id": .string("r1"), "name": .string("Push A"), "ex": .array([])])
    s.disconnect()
    s.apply([Sync.routineSaveOp(original: JS.arrayOf(s.doc.raw["routines"]).first, edited: renamed)])   // edited while disconnected
    #expect(try await s.pair(address: w.address, code: w.server.code(for: S.A)) == .done)
    await s.settled()
    #expect(w.server.doc(S.A)["restSec"] == .num(150))
    #expect(JS.arrayOf(w.server.doc(S.A)["routines"]).first?["name"] == .string("Push A"))
    #expect(s.doc.raw["restSec"] == .num(150) && s.waiting == 0)
  }

  @Test func bug07_anotherAccountAfterADisconnectGetsNone() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    w.server.setDoc(S.B, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    s.disconnect()
    let r = try await s.pair(address: w.address, code: w.server.code(for: S.B))
    if case .askUpload = r { await s.finishPairing(upload: true) }
    await s.settled(); await s.syncNow()
    #expect(w.server.doc(S.B)["restSec"] == nil)
    #expect(w.files(prefix: "ops.").contains { $0 != "ops.json" }, "A's change kept aside")
  }

  // MARK: 8. kg on the phone, lb on the web

  @Test func bug08_whatThePhoneLoggedInKgReachesAPoundProfileConverted() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3, ["unit": .string("kg")]))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [AuditFixTests.queuedWeighIn("2026-11-25", 80, now: 1)])
    await Self.finishOffline(s, w)
    var raw = s.doc.raw; raw["active"] = DemoData.active; s.commit(raw)        // and one running when the web switches
    // meanwhile the web switches the profile to lb (units.js converts what it has)
    var web = Units.convertState(w.server.doc(S.A), to: .string("lb")); web["_rev"] = .num(4); web["_wid"] = .string("w4")
    w.server.setDoc(S.A, web)
    await s.syncNow()
    let server = w.server.doc(S.A)
    #expect(JS.arrayOf(server["bodyweight"]).first?["w"] == .num(176.4))
    #expect(AuditFixTests.firstSet(JS.arrayOf(server["workouts"]).first) == .num(220.5))
    #expect(server["exWeights"]?["0025"]?["w"] == .num(220.5))
    #expect(s.doc.unit == "lb" && AuditFixTests.firstSet(s.active.map(JSON.object)) == .num(220.5), "the running session too")
    await s.syncNow()                                                         // nothing played twice
    #expect(JS.arrayOf(w.server.doc(S.A)["workouts"]).count == 1 && JS.arrayOf(w.server.doc(S.A)["bodyweight"]).count == 1)
  }

  // MARK: 10. a rotation's pass closed by a workout on the phone

  static let rotationDoc: Obj = [
    "_rev": .num(3), "_wid": .string("w3"),
    "routines": .array([.object(["id": .string("rA"), "name": .string("Full"), "ex": .array([])])]),
    "rotation": .object(["id": .string("rot"), "sequence": .array([.string("rA")]), "label": .string("Loop")]),
    "queue": .object(["ids": .array([.string("rA")]), "since": .num(1_763_900_000_000), "startsOn": .string("2026-11-23"), "label": .string("Loop"), "rotationId": .string("rot")]),
    "workouts": .array([]), "dayPlan": .object([:]), "week": .object([:]),
  ]

  @Test func bug10_thePassAWorkoutClosedIsClosedOnTheServerToo() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.rotationDoc)
    let s = try await w.paired(S.A)
    w.server.down = true
    var raw = s.doc.raw
    var a = JS.objectOf(DemoData.active); a["routineIds"] = .array([.string("rA")]); raw["active"] = .object(a)
    s.commit(raw)
    s.finish()
    await s.settled()
    w.server.down = false
    let localQueue = s.doc.raw["queue"]
    #expect(localQueue?["since"] != Self.rotationDoc["queue"]?["since"], "the phone started the next pass")
    let ops = try #require(w.json("ops.json")?["ops"]?.array)
    // delivered twice, and onto a copy the web had already moved on
    var server = Self.rotationDoc
    #expect(Sync.replay(ops, onto: server)["queue"] == localQueue)
    #expect(Sync.replay(ops + ops, onto: server)["queue"] == localQueue)
    server["queue"] = .object(["ids": .array([.string("rA")]), "since": .num(1_799_000_000_000), "startsOn": .string("2027-01-01"), "label": .string("Loop"), "rotationId": .string("rot")])
    #expect(Sync.replay(ops, onto: server)["queue"] == server["queue"], "a pass the web moved on is not set back")
    await s.syncNow()
    #expect(w.server.doc(S.A)["queue"] == localQueue)
    #expect(s.doc.raw["queue"] == localQueue && s.waiting == 0)
  }

  // MARK: 12. the start card and replacing the profile

  @Test func bug12_demoAndImportOnlyReplaceAProfileThatIsEmpty() async throws {
    let backup = Data(#"{"workouts":[],"routines":[{"id":"imp","name":"Imported","ex":[]}]}"#.utf8)
    let empty = World().open()
    try empty.loadDemo()
    #expect(empty.routines.first?["id"] == .string("demo"))

    let history = World().open()
    history.commit(["workouts": .array([DemoData.workout("old")]), "routines": .array([])])
    #expect(throws: (any Error).self) { try history.loadDemo() }
    #expect(throws: (any Error).self) { try history.importBackup(backup) }
    #expect(Self.keys(history.doc.raw) == ["old"])
    try history.importBackup(backup, replace: true)      // asked for in so many words (the menu's confirmation)
    #expect(history.routines.first?["id"] == .string("imp"))

    let running = World().open()
    running.commit(["workouts": .array([]), "routines": .array([]), "active": DemoData.active])
    #expect(throws: (any Error).self) { try running.loadDemo() }
    #expect(throws: (any Error).self) { try running.importBackup(backup, replace: true) }
    #expect(running.active != nil)

    let w = World()
    w.server.setDoc(S.A, ["_rev": .num(1), "workouts": .array([]), "routines": .array([])])
    let paired = try await w.paired(S.A)
    #expect(throws: (any Error).self) { try paired.loadDemo() }
    #expect(throws: (any Error).self) { try paired.importBackup(backup, replace: true) }
    #expect(paired.routines.isEmpty)
  }

  // MARK: 13. demo mode never pairs

  @Test func bug13_demoModeNeverReachesTheServerNorTheKeychain() async throws {
    let w = World()
    w.demo = true
    let s = w.open()
    await #expect(throws: GymStore.PairError.demo) { try await s.pair(address: w.address, code: w.server.code(for: S.A)) }
    #expect(w.server.log.isEmpty && w.tokens.writes == 0)
    await s.syncNow()
    #expect(w.server.log.isEmpty)
  }

  // MARK: gzipped pushes (myGym's sync gateway)

  /// The config requests a sync made (GET /api/config).
  static func configAsks(_ w: World) -> Int { w.server.log.filter { $0 == "GET /api/config" }.count }

  @Test func theStoreAsksTheServerOnceAndPushesGzipped() async throws {
    let w = World()
    w.server.gateway = true
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])   // asked while offline: no answer, nothing learnt
    await s.syncNow()
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(120))])
    await s.syncNow()
    #expect(Self.configAsks(w) == 1, "\(w.server.log)")
    #expect(w.server.encodings == [SyncServerTests.packed, SyncServerTests.packed])
    #expect(w.server.doc(S.A)["restSec"] == .num(120) && s.waiting == 0)
  }

  @Test func aServerWithoutTheGatewayGetsPlainPushes() async throws {
    let w = World()
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    await s.syncNow()
    #expect(w.server.encodings == ["identity"])
    #expect(w.server.doc(S.A)["restSec"] == .num(150) && s.waiting == 0)
  }

  @Test func nothingToSendAsksNothing() async throws {
    let w = World()
    w.server.gateway = true
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await s.syncNow()
    #expect(Self.configAsks(w) == 0)
  }

  @Test func pairingAgainAsksAgain() async throws {
    let w = World()
    w.server.gateway = true
    w.server.setDoc(S.A, Self.doc(rev: 3))
    let s = try await w.paired(S.A)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(150))])
    await s.syncNow()
    s.disconnect()
    w.server.gateway = false                                          // the server's gateway switched off meanwhile
    #expect(try await s.pair(address: w.address, code: w.server.code(for: S.A)) == .done)
    await Self.editOffline(s, w, [Sync.setOp("restSec", .num(120))])
    await s.syncNow()
    #expect(Self.configAsks(w) == 2, "\(w.server.log)")
    #expect(w.server.encodings == [SyncServerTests.packed, "identity"])
    #expect(w.server.doc(S.A)["restSec"] == .num(120))
  }
}
