#if DEBUG
  import AppKit
  import Foundation
  import OpenfallCore
  import os

  /// `--check-tools`: deterministic fake-only checks with `CancellableWait`, injected clock, and gates.
  @MainActor enum ToolSmoke {
    static let isAsked = CommandLine.arguments.contains("--check-tools")
    static func run() {
      let app = NSApplication.shared
      app.setActivationPolicy(.prohibited)
      Task { @MainActor in await runIfAsked() }
      app.run()
    }

    private final class FakeClock: Sendable {
      let pendingLock = OSAllocatedUnfairLock<[(id: UUID, gate: OnceResume<Bool>)]>(initialState: [])
      var pendingCount: Int { pendingLock.withLock { $0.count } }
      func sleep(_ duration: Duration) async -> Bool {
        let id = UUID()
        let holder = OSAllocatedUnfairLock<OnceResume<Bool>?>(initialState: nil)
        return await withTaskCancellationHandler {
          await withCheckedContinuation { cont in
            let gate = OnceResume<Bool>(cont)
            holder.withLock { $0 = gate }
            if Task.isCancelled { gate.resume(false); return }
            pendingLock.withLock { $0.append((id, gate)) }
          }
        } onCancel: {
          holder.withLock { $0 }?.resume(false)
          pendingLock.withLock { list in list.removeAll { $0.id == id } }
        }
      }
      func fireNext() {
        let first = pendingLock.withLock { list -> OnceResume<Bool>? in
          list.isEmpty ? nil : list.removeFirst().gate
        }
        first?.resume(true)
      }
    }

    @MainActor private final class Gate<T: Sendable> {
      private var waiters: [CheckedContinuation<T, Never>] = []
      var isWaiting: Bool { !waiters.isEmpty }
      func wait() async -> T { await withCheckedContinuation { waiters.append($0) } }
      func release(_ value: T) {
        let copy = waiters; waiters.removeAll()
        for w in copy { w.resume(returning: value) }
      }
    }

    final class FakeReminders: ReminderStore {
      var status: ToolPermission = .fullAccess
      var saveCalls = 0
      var saveHook: ((String, String?, Date?, Bool, Calendar, @escaping @Sendable () -> Bool) -> StoreSaveResult)?
      var saved: SavedReminder?
      var freshSaved: SavedReminder?
      var sawFreshFlag = false
      func authorizationStatus() -> ToolPermission { status }
      func requestFullAccess() async -> ToolPermission { status }
      func createReminder(title: String, notes: String?, due: Date?, hasTime: Bool, calendar: Calendar, isCancelled: @escaping @Sendable () -> Bool) async -> StoreSaveResult {
        saveCalls += 1
        if let saveHook { return saveHook(title, notes, due, hasTime, calendar, isCancelled) }
        let id = "rem-\(saveCalls)"
        saved = SavedReminder(identifier: id, title: title, notes: notes, due: due.map { ToolText.reminderDueComponents(for: $0, hasTime: hasTime, calendar: calendar) }, alarmDates: hasTime ? (due.map { [$0] } ?? []) : [])
        return .saved(identifier: id)
      }
      func fetchReminder(identifier: String, freshStore: Bool) async -> SavedReminder? {
        if freshStore { sawFreshFlag = true; return freshSaved }
        return saved
      }
    }

    final class FakeEvents: EventStore {
      var status: ToolPermission = .fullAccess
      var saveCalls = 0
      var saved: SavedEvent?
      func authorizationStatus() -> ToolPermission { status }
      func requestFullAccess() async -> ToolPermission { status }
      func createEvent(title: String, notes: String?, start: Date, end: Date, isAllDay: Bool, calendar: Calendar, isCancelled: @escaping @Sendable () -> Bool) async -> StoreSaveResult {
        saveCalls += 1
        let id = "evt-\(saveCalls)"
        saved = SavedEvent(identifier: id, title: title, notes: notes, start: start, end: end, isAllDay: isAllDay)
        return .saved(identifier: id)
      }
      func fetchEvent(identifier: String, freshStore: Bool) async -> SavedEvent? { saved }
    }

    final class FakeNotes: NoteWriter {
      var isPermissionDialogOpen = false
      var available = true
      var running = true
      var permStatus: ToolPermission = .fullAccess
      var checkCalls = 0
      var createCalls = 0
      var createHook: (@MainActor (String, String, Duration, @escaping @MainActor (Duration) async -> Bool, @escaping @MainActor (NoteCreateOutcome) -> Void) async -> NoteCreateOutcome)?
      func isAppAvailable() -> Bool { available }
      func isAppRunning() -> Bool { running }
      func launchHidden() async -> Bool { running = true; return true }
      func checkPermission() async -> ToolPermission { checkCalls += 1; return permStatus }
      func requestPermission() async -> ToolPermission { permStatus }
      func createAndVerifyNote(
        title: String, bodyHTML: String, timeout: Duration,
        sleep: @escaping @MainActor (Duration) async -> Bool,
        onLateOutcome: @escaping @MainActor (NoteCreateOutcome) -> Void
      ) async -> NoteCreateOutcome {
        createCalls += 1
        if let createHook { return await createHook(title, bodyHTML, timeout, sleep, onLateOutcome) }
        return .verified(SavedNote(identifier: "n-\(createCalls)", title: title, plaintext: title))
      }
    }

    final class FakeOpener: Opener {
      var apps = ["Notes": "com.apple.Notes", "Safari": "com.apple.Safari", "Terminal": "com.apple.Terminal"]
      var handler: (name: String, bundleID: String?, url: URL) = ("Safari", "com.apple.Safari", URL(fileURLWithPath: "/System/Applications/Safari.app"))
      var isRunningAfterOpen = true
      var openAppCalls = 0
      func resolveApp(_ name: String) -> String? { apps.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame } }
      func bundleID(for appName: String) -> String? { apps[appName] }
      func handlerApp(for url: URL) -> (name: String, bundleID: String?, url: URL)? { handler }
      func openApp(_ name: String) async throws -> OpenedAppInfo {
        openAppCalls += 1
        return OpenedAppInfo(name: name, bundleID: apps[name], isRunning: isRunningAfterOpen, isFrontmost: isRunningAfterOpen)
      }
      var openAddressCalls = 0
      func openAddress(_ url: URL, handler: (name: String, bundleID: String?, url: URL)) async throws -> OpenedAppInfo {
        openAddressCalls += 1
        return OpenedAppInfo(name: handler.name, bundleID: handler.bundleID, isRunning: isRunningAfterOpen, isFrontmost: false)
      }
      func activate(bundleID: String?, name: String) async {}
    }

    static func runIfAsked() async {
      setvbuf(stdout, nil, _IOLBF, 0)
      var failed = false
      func check(_ ok: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
        print(ok ? "PASS" : "FAIL", label, ok ? "" : detail())
        if !ok { failed = true }
      }
      func yieldUntil(_ cond: () -> Bool) async {
        for _ in 0..<200 where !cond() { await Task.yield() }
      }
      var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/New_York")!
      let now = cal.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12, minute: 0))!

      // 1. CancellableWait: cancel before start never runs operation; timeout cancels loser; once-only.
      do {
        let clock = FakeClock()
        var ran = false
        let pre = Task { await CancellableWait.race(timeout: .seconds(5), sleep: { await clock.sleep($0) }) { ran = true; return 1 } }
        pre.cancel()
        check(await pre.value == .cancelled && !ran, "CancellableWait pre-cancel never runs operation")

        let clock2 = FakeClock()
        let gate = Gate<Int>()
        let opCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let racing = Task {
          await CancellableWait.race(timeout: .seconds(5), sleep: { await clock2.sleep($0) }) {
            let v = await withTaskCancellationHandler { await gate.wait() } onCancel: { opCancelled.withLock { $0 = true } }
            return v
          }
        }
        await yieldUntil { gate.isWaiting && clock2.pendingCount == 1 }
        clock2.fireNext()
        let timed = await racing.value
        gate.release(99)
        await yieldUntil { opCancelled.withLock { $0 } }
        check(timed == .timedOut && opCancelled.withLock { $0 } && clock2.pendingCount == 0, "CancellableWait timeout cancels loser")
      }

      // 2. Notes prepare -> final expired check -> create: expired/cancelled during prepare makes nothing.
      do {
        let clock = FakeClock()
        let prepareSem = DispatchSemaphore(value: 0)
        let created = OSAllocatedUnfairLock<Int>(initialState: 0)
        let writer = AppleNotesWriter(
          appAvailable: { true }, appRunning: { true }, permission: { _ in .fullAccess },
          preparedWork: { _, canStartCreate in
            prepareSem.wait()
            guard canStartCreate() else { return .stopped }
            created.withLock { $0 += 1 }
            return .verified(SavedNote(identifier: "n-1", title: "T", plaintext: "T"))
          })
        let t = Task {
          await writer.createAndVerifyNote(
            title: "T", bodyHTML: "<h1>T</h1>", timeout: .seconds(20),
            sleep: { await clock.sleep($0) }, onLateOutcome: { _ in })
        }
        await yieldUntil { clock.pendingCount == 1 }
        clock.fireNext()
        let outcome = await t.value
        prepareSem.signal()
        await Task.yield()
        if case .failed(.failedBeforeSave) = outcome {
          check(created.withLock { $0 } == 0, "note expired during prepare creates nothing")
        } else { check(false, "note expired during prepare", "\(outcome)") }
      }

      // 3. Approval timeout dismisses UI via cancelApproval too.
      do {
        let clock = FakeClock()
        let gate = Gate<Bool>()
        var dismissed: [ToolKind] = []
        let lane = ToolLane(
          approvals: { Approvals(everyday: true) },
          askApproval: { _, _ in await gate.wait() },
          cancelApproval: { dismissed.append($0) },
          reminderStore: FakeReminders(), eventStore: FakeEvents(), noteWriter: FakeNotes(), opener: FakeOpener(),
          now: { now }, calendar: { cal }, sleep: { await clock.sleep($0) })
        let t = Task { await lane.run(Job(id: 1, words: "r", goal: "r", work: .tool(.reminder(title: "A", due: nil, hasTime: false))), results: [:]) }
        await yieldUntil { gate.isWaiting && clock.pendingCount == 1 }
        clock.fireNext()
        let res = await t.value
        check(res == .declined && dismissed == [.reminder] && clock.pendingCount == 0, "approval timeout takes question away")
      }

      // 4. openAddress: not running -> unsure; running -> "Opened <host> in <browser>."
      do {
        let opener = FakeOpener()
        opener.isRunningAfterOpen = false
        let lane = ToolLane(reminderStore: FakeReminders(), eventStore: FakeEvents(), noteWriter: FakeNotes(), opener: opener, now: { now }, calendar: { cal })
        let urlJob = Job(id: 2, words: "u", goal: "u", work: .tool(.openAddress(URL(string: "https://example.com")!)))
        if case .unsure = await lane.run(urlJob, results: [:]) { check(true, "openAddress handler not running -> unsure") }
        else { check(false, "openAddress not running") }
        opener.isRunningAfterOpen = true
        if case .done(let text, _) = await lane.run(urlJob, results: [:]) {
          check(text == "Opened example.com in Safari.", "openAddress text names browser", text)
        } else { check(false, "openAddress text") }
      }

      // 5. Long title moved into reminder notes is verified on read-back; mismatched item after save error -> "may have been saved".
      do {
        let longTitle = String(repeating: "very long task ", count: 45)
        let r = FakeReminders()
        r.saveHook = { title, _, _, _, _, _ in
          r.saved = SavedReminder(identifier: "rem-long", title: title, notes: "wrong notes", due: nil, alarmDates: [])
          return .saved(identifier: "rem-long")
        }
        let lane = ToolLane(reminderStore: r, eventStore: FakeEvents(), noteWriter: FakeNotes(), opener: FakeOpener(), now: { now }, calendar: { cal })
        if case .unsure = await lane.run(Job(id: 3, words: "r", goal: "r", work: .tool(.reminder(title: longTitle, due: nil, hasTime: false))), results: [:]) {
          check(true, "mismatched overflow notes -> unsure")
        } else { check(false, "overflow notes mismatch") }

        let r2 = FakeReminders()
        r2.freshSaved = SavedReminder(identifier: "rem-diff", title: "Other", notes: nil, due: nil, alarmDates: [])
        r2.saveHook = { _, _, _, _, _, _ in .uncertainAfterError(identifier: "rem-diff", message: "err") }
        let lane2 = ToolLane(reminderStore: r2, eventStore: FakeEvents(), noteWriter: FakeNotes(), opener: FakeOpener(), now: { now }, calendar: { cal })
        if case .unsure(let msg) = await lane2.run(Job(id: 4, words: "r", goal: "r", work: .tool(.reminder(title: "Wanted", due: nil, hasTime: false))), results: [:]) {
          check(msg.contains("may have been saved") && !msg.contains("was saved"), "different item after save error says may have been saved", msg)
        } else { check(false, "different item after save error") }
      }

      // 6. Warm openApp overhead printed (< 20 ms).
      do {
        let lane = ToolLane(reminderStore: FakeReminders(), eventStore: FakeEvents(), noteWriter: FakeNotes(), opener: FakeOpener(), now: { now }, calendar: { cal })
        let start = ContinuousClock.now
        _ = await lane.run(Job(id: 5, words: "open notes", goal: "open notes", work: .tool(.openApp("Notes"))), results: [:])
        let e = ContinuousClock.now - start
        let ms = Double(e.components.seconds) * 1000 + Double(e.components.attoseconds) / 1e15
        print(String(format: "INFO warm openApp overhead: %.2f ms", ms))
        check(ms < 20, "warm openApp under 20 ms")
      }

      print(failed ? "FAIL tools smoke" : "PASS tools smoke")
      exit(failed ? 1 : 0)
    }
  }
#endif
