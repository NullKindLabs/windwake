import AppKit
import Foundation
import OpenfallCore
import os

struct OpenedAppInfo: Equatable, Sendable {
  let name: String
  let bundleID: String?
  let isRunning: Bool
  let isFrontmost: Bool
}

@MainActor protocol Opener: AnyObject {
  func resolveApp(_ name: String) -> String?
  func bundleID(for appName: String) -> String?
  func handlerApp(for url: URL) -> (name: String, bundleID: String?, url: URL)?
  func openApp(_ name: String) async throws -> OpenedAppInfo
  func openAddress(_ url: URL, handler: (name: String, bundleID: String?, url: URL)) async throws -> OpenedAppInfo
  func activate(bundleID: String?, name: String) async
}

/// Reuses `Desktop`, `InstalledApps`, `AppNames`, and `DesktopWorld.bringForward`.
@MainActor final class LiveOpener: Opener {
  static let shared = LiveOpener()

  func resolveApp(_ name: String) -> String? {
    if let running = NSWorkspace.shared.runningApplications.first(where: {
      $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame
    }), let localized = running.localizedName {
      return localized
    }
    func found() -> String? {
      Desktop.apps[name] != nil
        ? name : AppNames.openTarget(name, installedApps: Array(Desktop.apps.keys))
    }
    return found() ?? (InstalledApps.refresh() ? found() : nil)
  }

  func bundleID(for appName: String) -> String? {
    if let running = NSWorkspace.shared.runningApplications.first(where: {
      $0.localizedName?.caseInsensitiveCompare(appName) == .orderedSame
    }) { return running.bundleIdentifier }
    return InstalledApps.builtinBundleIDs[appName] ?? Desktop.apps[appName]
  }

  func handlerApp(for url: URL) -> (name: String, bundleID: String?, url: URL)? {
    guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
    let bundle = Bundle(url: appURL)
    let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
      ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
      ?? appURL.deletingPathExtension().lastPathComponent
    return (name, bundle?.bundleIdentifier, appURL)
  }

  func openApp(_ name: String) async throws -> OpenedAppInfo {
    let app = try await Desktop.openApp(name)
    return OpenedAppInfo(name: name, bundleID: app.bundleIdentifier, isRunning: !app.isTerminated, isFrontmost: app.isActive)
  }

  func openAddress(_ url: URL, handler: (name: String, bundleID: String?, url: URL)) async throws -> OpenedAppInfo {
    let config = NSWorkspace.OpenConfiguration(); config.activates = true
    let opened = try await NSWorkspace.shared.open([url], withApplicationAt: handler.url, configuration: config)
    // After a cancel, do not bring the browser forward.
    if !Task.isCancelled { DesktopWorld.bringForward(opened) }
    return OpenedAppInfo(
      name: handler.name, bundleID: opened.bundleIdentifier ?? handler.bundleID,
      isRunning: !opened.isTerminated, isFrontmost: opened.isActive)
  }

  func activate(bundleID: String?, name: String) async {
    if let bundleID,
      let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
      !app.isTerminated
    { DesktopWorld.bringForward(app); return }
    if let app = Desktop.running(name), !app.isTerminated { DesktopWorld.bringForward(app) }
  }
}

/// Runs `JobWork.tool` calls directly for ONE request. Create a fresh `ToolLane` per request.
@MainActor final class ToolLane: JobLane {
  static let dialogTimeout: Duration = .seconds(60)
  static let permissionCheckTimeout: Duration = .seconds(2)
  static let noteTotalTimeout: Duration = .seconds(20)
  static let launchTimeout: Duration = .seconds(10)

  private final class SharedApproval {
    let id = UUID()
    var waiters: [UUID: CancellableWait.Ticket<Bool>] = [:]
    var timer: Task<Void, Never>?
    var work: Task<Void, Never>?
  }

  private let approvals: @MainActor () -> Approvals
  private let askApproval: (@MainActor (_ kind: ToolKind, _ summary: String) async -> Bool)?
  private let cancelApproval: (@MainActor (_ kind: ToolKind) -> Void)?
  private let onNotice: @MainActor (String) -> Void
  private let reminderStore: any ReminderStore
  private let eventStore: any EventStore
  private let noteWriter: any NoteWriter
  private let opener: any Opener
  /// How long an approval may stay open. It counts from the asking, so whoever shows them one after
  /// the other keeps the time and gives more here.
  private let approvalTimeout: Duration
  private let now: () -> Date
  private let calendar: () -> Calendar
  private let sleep: @MainActor (Duration) async -> Bool

  private var approvalDecisions: [ToolKind: Bool] = [:]
  private var sharedApprovals: [ToolKind: SharedApproval] = [:]
  private var deniedPermissions: [ToolKind: JobResult] = [:]
  private var reservedWriteIDs: Set<Int> = []
  private var openedTargets: [Int: (bundleID: String?, name: String)] = [:]
  private(set) var lateNoteOutcomes: [Int: NoteCreateOutcome] = [:]

  init(
    approvals: @escaping @MainActor () -> Approvals = { Approvals() },
    askApproval: (@MainActor (_ kind: ToolKind, _ summary: String) async -> Bool)? = nil,
    cancelApproval: (@MainActor (_ kind: ToolKind) -> Void)? = nil,
    onNotice: @escaping @MainActor (String) -> Void = { _ in },
    reminderStore: any ReminderStore = SharedEventStore.shared,
    eventStore: any EventStore = SharedEventStore.sharedEvents,
    noteWriter: any NoteWriter = AppleNotesWriter.shared,
    opener: any Opener = LiveOpener.shared,
    approvalTimeout: Duration = dialogTimeout,
    now: @escaping () -> Date = Date.init,
    calendar: @escaping () -> Calendar = { Calendar.autoupdatingCurrent },
    sleep: @escaping @MainActor (Duration) async -> Bool = { duration in
      do { try await Task.sleep(for: duration); return true } catch { return false }
    }
  ) {
    self.approvals = approvals; self.askApproval = askApproval; self.cancelApproval = cancelApproval
    self.onNotice = onNotice; self.reminderStore = reminderStore; self.eventStore = eventStore
    self.noteWriter = noteWriter; self.opener = opener; self.now = now
    self.approvalTimeout = approvalTimeout
    self.calendar = calendar; self.sleep = sleep
  }

  func resources(for job: Job) -> Set<JobResource> {
    guard case .tool(let call) = job.work else { return [] }
    switch call {
    case .openApp(let name):
      let key = opener.bundleID(for: opener.resolveApp(name) ?? name) ?? name
      return [.screen, .app(key)]
    case .openAddress: return [.screen]
    case .note: return [.app(AppleNotesWriter.notesBundleID)]
    case .reminder, .event: return []
    }
  }

  func show(_ job: Job) async {
    guard case .tool(let call) = job.work else { return }
    switch call {
    case .openApp(let name):
      let saved = openedTargets[job.id]
      let target = saved?.name ?? opener.resolveApp(name) ?? name
      await opener.activate(bundleID: saved?.bundleID ?? opener.bundleID(for: target), name: target)
    case .openAddress:
      guard let saved = openedTargets[job.id] else { return }
      await opener.activate(bundleID: saved.bundleID, name: saved.name)
    case .reminder, .event, .note: break
    }
  }

  func run(_ job: Job, results: [Int: String]) async -> JobResult {
    guard case .tool(let call) = job.work else { return .failed("This lane only handles direct tool jobs.") }
    if Task.isCancelled { return .stopped }
    switch call {
    case .openApp(let name): return await runOpenApp(jobID: job.id, rawName: name)
    case .openAddress(let url): return await runOpenAddress(jobID: job.id, url: url)
    case .reminder(let title, let due, let hasTime):
      return await runWrite(jobID: job.id) { await self.runReminder(title: title, due: due, hasTime: hasTime) }
    case .event(let title, let start, let end, let isAllDay):
      return await runWrite(jobID: job.id) { await self.runEvent(title: title, start: start, end: end, isAllDay: isAllDay) }
    case .note(let title, let body):
      return await runWrite(jobID: job.id) { await self.runNote(jobID: job.id, title: title, body: body) }
    }
  }

  private func runWrite(jobID: Int, body: () async -> (JobResult, didStartWrite: Bool)) async -> JobResult {
    if OwnLimits.shared.looksOnly { return .failed(OwnLimits.looksOnlyNote) }
    if reservedWriteIDs.contains(jobID) {
      return .unsure("This step was already started. Check the app before trying again.")
    }
    reservedWriteIDs.insert(jobID)
    let (result, didStartWrite) = await body()
    if !didStartWrite { reservedWriteIDs.remove(jobID) }
    return result
  }

  /// Jobs that wait for the user's yes, here or from macOS, and so have written nothing.
  private(set) var waitingForUser = 0

  private func ensureApproved(kind: ToolKind, summary: String) async -> JobResult? {
    if Task.isCancelled { return .stopped }
    guard approvals().everyday else { return nil }
    if let decided = approvalDecisions[kind] { return decided ? nil : .declined }
    guard let askApproval else { approvalDecisions[kind] = false; return .declined }

    waitingForUser += 1
    defer { waitingForUser -= 1 }
    let waiterID = UUID()
    let ticket = CancellableWait.Ticket<Bool>()
    let entry: SharedApproval
    if let existing = sharedApprovals[kind] {
      entry = existing
      entry.waiters[waiterID] = ticket
    } else {
      entry = SharedApproval()
      entry.waiters[waiterID] = ticket
      sharedApprovals[kind] = entry
      entry.timer = Task { @MainActor [weak self] in
        guard let self else { return }
        if await self.sleep(self.approvalTimeout), self.sharedApprovals[kind]?.id == entry.id {
          self.finishSharedApproval(kind: kind, result: false, notice: "No answer within 60 seconds, so this was declined.", dismissUI: true)
        }
      }
      entry.work = Task { @MainActor [weak self] in
        if Task.isCancelled { return }
        let allowed = await askApproval(kind, summary)
        guard let self, self.sharedApprovals[kind]?.id == entry.id else { return }
        self.finishSharedApproval(kind: kind, result: allowed, notice: nil, dismissUI: false)
      }
    }
    let entryID = entry.id
    let answer: Bool? = await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        let gate = OnceResume<Bool?>(cont)
        _ = ticket.register(gate, onCancel: {
          Task { @MainActor [weak self] in
            guard let self, let current = self.sharedApprovals[kind], current.id == entryID else { return }
            current.waiters.removeValue(forKey: waiterID)
            if current.waiters.isEmpty {
              current.timer?.cancel(); current.work?.cancel()
              self.sharedApprovals.removeValue(forKey: kind)
              self.cancelApproval?(kind)
            }
          }
        })
        if Task.isCancelled { _ = ticket.cancel() }
      }
    } onCancel: { _ = ticket.cancel() }
    guard let answer else { return .stopped }
    return answer ? nil : .declined
  }

  private func finishSharedApproval(kind: ToolKind, result: Bool, notice: String?, dismissUI: Bool) {
    guard let entry = sharedApprovals.removeValue(forKey: kind) else { return }
    entry.timer?.cancel(); entry.work?.cancel()
    approvalDecisions[kind] = result
    if let notice { onNotice(notice) }
    if dismissUI { cancelApproval?(kind) }
    let waiters = Array(entry.waiters.values)
    entry.waiters.removeAll()
    for w in waiters { _ = w.resolve(result) }
  }

  private func resolvePermission(
    kind: ToolKind, current: ToolPermission, announcement: String? = nil,
    request: @escaping @MainActor () async -> ToolPermission
  ) async -> JobResult? {
    if let prior = deniedPermissions[kind] { return prior }
    let status: ToolPermission
    switch current {
    case .fullAccess: return nil
    case .notDetermined:
      if Task.isCancelled { return .stopped }
      if let announcement { onNotice(announcement) }
      waitingForUser += 1
      defer { waitingForUser -= 1 }
      switch await CancellableWait.race(timeout: Self.dialogTimeout, sleep: sleep, operation: request) {
      case .finished(let result): status = result
      case .timedOut:
        onNotice("No answer to the macOS permission dialog within 60 seconds.")
        deniedPermissions[kind] = .declined
        return .declined
      case .cancelled: return .stopped
      }
    default: status = current
    }
    switch status {
    case .fullAccess: return nil
    case .denied, .restricted, .writeOnly:
      let failure: JobResult = .failed(ToolText.permissionMessage(for: kind, permission: status))
      deniedPermissions[kind] = failure
      return failure
    case .notDetermined, .unavailable:
      return .needsScreen("\(kind.displayName) access is unavailable right now.")
    }
  }

  // MARK: - Open app / address (never ask approval)

  private func runOpenApp(jobID: Int, rawName: String) async -> JobResult {
    let clean = ToolText.normalizeLine(rawName)
    guard !clean.isEmpty else { return .failed("No app name was given.") }
    guard !AgentPolicy.isBlocked(app: clean) else { return .failed("\(clean) is off limits.") }
    guard let resolved = opener.resolveApp(clean) else { return .failed("No installed app is called \"\(clean)\".") }
    guard !AgentPolicy.isBlocked(app: resolved), !AgentPolicy.isBlocked(bundleID: opener.bundleID(for: resolved)) else {
      return .failed("\(resolved) is off limits.")
    }
    if Task.isCancelled { return .stopped }
    do {
      let info = try await opener.openApp(resolved)
      openedTargets[jobID] = (info.bundleID, resolved)
      guard info.isRunning else { return .unsure("Asked macOS to open \(resolved), but it is not running yet.") }
      let proof = info.isFrontmost ? "\(resolved) is running and in front." : "\(resolved) is running."
      return .done(text: "Opened \(resolved).", proof: proof)
    } catch { return .failed(error.localizedDescription) }
  }

  private func runOpenAddress(jobID: Int, url: URL) async -> JobResult {
    let validated: URL
    switch ToolText.validateWebURL(url) {
    case .success(let ok): validated = ok
    case .failure(.invalidAddress(let msg)): return .failed(msg)
    case .failure: return .failed("That web address cannot be opened.")
    }
    guard let handler = opener.handlerApp(for: validated) else { return .failed("No browser is available.") }
    guard !AgentPolicy.isBlocked(app: handler.name), !AgentPolicy.isBlocked(bundleID: handler.bundleID) else {
      return .failed("That address would open in \(handler.name), which is off limits.")
    }
    if Task.isCancelled { return .stopped }
    let label = validated.host() ?? validated.absoluteString
    guard !OwnLimits.shared.blocks(validated) else { return .failed("\(label) is off limits.") }
    do {
      let info = try await opener.openAddress(validated, handler: handler)
      openedTargets[jobID] = (info.bundleID, info.name)
      guard info.isRunning else {
        return .unsure("Asked \(handler.name) to open \(label), but \(handler.name) is not running yet.")
      }
      return .done(text: "Opened \(label) in \(handler.name).", proof: "\(handler.name) is running; asked it to open \(label).")
    } catch { return .failed(error.localizedDescription) }
  }

  // MARK: - Writes

  private func runReminder(title: String, due: Date?, hasTime: Bool) async -> (JobResult, Bool) {
    guard !ToolText.hasUnfilledPlaceholder(title) else { return (.failed("Unfilled placeholder in reminder title."), false) }
    let split = ToolText.splitTitle(title)
    guard !split.title.isEmpty else { return (.failed("The reminder title is empty."), false) }
    let cal = calendar()
    let checkedDue: Date?
    switch ToolText.checkReminderDueDate(due, hasTime: hasTime, now: now(), calendar: cal) {
    case .success(let d): checkedDue = d
    case .failure(.pastDueDate(let m)): return (.failed(m), false)
    case .failure: return (.failed("That reminder date is not valid."), false)
    }
    if let prior = deniedPermissions[.reminder] { return (prior, false) }
    let summary = ToolText.approvalSummary(for: .reminder(title: split.title, due: checkedDue, hasTime: hasTime), now: now(), calendar: cal)
    if let blocked = await ensureApproved(kind: .reminder, summary: summary) { return (blocked, false) }
    if let failure = await resolvePermission(kind: .reminder, current: reminderStore.authorizationStatus(), request: { await self.reminderStore.requestFullAccess() }) {
      return (failure, false)
    }
    let saveNow = now()
    if case .failure(.pastDueDate(let msg)) = ToolText.checkReminderDueDate(checkedDue, hasTime: hasTime, now: saveNow, calendar: cal) {
      return (.failed(msg), false)
    }
    if Task.isCancelled { return (.stopped, false) }

    let outcome = await reminderStore.createReminder(
      title: split.title, notes: split.extraNotes, due: checkedDue, hasTime: hasTime, calendar: cal,
      isCancelled: { Task.isCancelled })
    let id: String, fresh: Bool
    switch outcome {
    case .stopped: return (.stopped, false)
    case .failedBeforeSave(let msg): return (.failed(msg), false)
    case .saved(let savedID): id = savedID; fresh = false
    case .uncertainAfterError(let maybeID, let msg):
      guard let maybeID else { return (.unsure(msg), true) }
      id = maybeID; fresh = true
    }
    guard let saved = await reminderStore.fetchReminder(identifier: id, freshStore: fresh) else {
      return (.unsure(fresh ? "This reminder may have been saved. Check Reminders before trying again." : "The reminder was saved, but Windwake could not read it back to confirm."), true)
    }
    let notesOK = split.extraNotes == nil || ToolText.normalizeBody(saved.notes ?? "") == split.extraNotes!
    guard ToolText.normalizeLine(saved.title) == split.title, notesOK,
      ToolText.reminderDueMatches(expected: checkedDue, actual: saved.due, hasTime: hasTime, calendar: cal),
      !(hasTime && checkedDue != nil && !ToolText.reminderAlarmMatches(expected: checkedDue!, alarmDates: saved.alarmDates))
    else {
      return (.unsure(fresh ? "This reminder may have been saved, but a different item was found. Check Reminders before trying again." : "The reminder was saved, but its details came back differently. Check Reminders."), true)
    }
    return (.done(text: ToolText.reminderDoneText(title: split.title, due: checkedDue, hasTime: hasTime, now: saveNow, calendar: cal), proof: "Read back reminder \(saved.identifier) from Reminders."), true)
  }

  private func runEvent(title: String, start: Date, end: Date, isAllDay: Bool) async -> (JobResult, Bool) {
    guard !ToolText.hasUnfilledPlaceholder(title) else { return (.failed("Unfilled placeholder in event title."), false) }
    let split = ToolText.splitTitle(title)
    guard !split.title.isEmpty else { return (.failed("The event title is empty."), false) }
    let cal = calendar()
    let norm: NormalizedEventDates
    switch ToolText.normalizeEventDates(start: start, end: end, isAllDay: isAllDay, calendar: cal) {
    case .success(let d): norm = d
    case .failure(.invalidEventRange(let m)): return (.failed(m), false)
    case .failure: return (.failed("Those event dates are not valid."), false)
    }
    if let prior = deniedPermissions[.event] { return (prior, false) }
    let summary = ToolText.approvalSummary(for: .event(title: split.title, start: norm.start, end: norm.end, isAllDay: norm.isAllDay), now: now(), calendar: cal)
    if let blocked = await ensureApproved(kind: .event, summary: summary) { return (blocked, false) }
    if let failure = await resolvePermission(kind: .event, current: eventStore.authorizationStatus(), request: { await self.eventStore.requestFullAccess() }) {
      return (failure, false)
    }
    if Task.isCancelled { return (.stopped, false) }

    let outcome = await eventStore.createEvent(
      title: split.title, notes: split.extraNotes, start: norm.start, end: norm.end,
      isAllDay: norm.isAllDay, calendar: cal, isCancelled: { Task.isCancelled })
    let id: String, fresh: Bool
    switch outcome {
    case .stopped: return (.stopped, false)
    case .failedBeforeSave(let msg): return (.failed(msg), false)
    case .saved(let savedID): id = savedID; fresh = false
    case .uncertainAfterError(let maybeID, let msg):
      guard let maybeID else { return (.unsure(msg), true) }
      id = maybeID; fresh = true
    }
    guard let saved = await eventStore.fetchEvent(identifier: id, freshStore: fresh) else {
      return (.unsure(fresh ? "This event may have been saved. Check Calendar before trying again." : "The event was saved, but Windwake could not read it back to confirm."), true)
    }
    let notesOK = split.extraNotes == nil || ToolText.normalizeBody(saved.notes ?? "") == split.extraNotes!
    guard notesOK, ToolText.eventMatches(
      expectedTitle: split.title, expected: norm, actualTitle: saved.title,
      actualStart: saved.start, actualEnd: saved.end, actualIsAllDay: saved.isAllDay, calendar: cal)
    else {
      return (.unsure(fresh ? "This event may have been saved, but a different item was found. Check Calendar before trying again." : "The event was saved, but its details came back differently. Check Calendar."), true)
    }
    return (.done(text: ToolText.eventDoneText(title: split.title, normalized: norm, now: now(), calendar: cal), proof: "Read back event \(saved.identifier) from Calendar."), true)
  }

  private func runNote(jobID: Int, title: String, body: String) async -> (JobResult, Bool) {
    guard !ToolText.hasUnfilledPlaceholder(title), !ToolText.hasUnfilledPlaceholder(body) else {
      return (.failed("Unfilled placeholder in note text."), false)
    }
    let split = ToolText.splitTitle(title, body: body)
    guard !split.title.isEmpty else { return (.failed("The note title is empty."), false) }
    guard noteWriter.isAppAvailable() else { return (.needsScreen("Notes is not installed on this Mac."), false) }
    if let prior = deniedPermissions[.note] { return (prior, false) }
    if noteWriter.isPermissionDialogOpen { return (.failed("macOS still waits for your answer about Notes."), false) }
    if let blocked = await ensureApproved(kind: .note, summary: "Create note: \(split.title)") { return (blocked, false) }
    if Task.isCancelled { return (.stopped, false) }
    if !noteWriter.isAppRunning() {
      switch await CancellableWait.race(timeout: Self.launchTimeout, sleep: sleep, operation: { await self.noteWriter.launchHidden() }) {
      case .finished(true): break
      case .finished(false): return (.needsScreen("Notes could not be started in the background."), false)
      case .timedOut: return (.needsScreen("Notes did not start in time in the background."), false)
      case .cancelled: return (.stopped, false)
      }
    }
    if Task.isCancelled { return (.stopped, false) }
    if noteWriter.isPermissionDialogOpen { return (.failed("macOS still waits for your answer about Notes."), false) }
    let currentPerm: ToolPermission
    switch await CancellableWait.race(timeout: Self.permissionCheckTimeout, sleep: sleep, operation: { await self.noteWriter.checkPermission() }) {
    case .finished(let perm): currentPerm = perm
    case .timedOut: return (.failed("macOS still waits for your answer about Notes."), false)
    case .cancelled: return (.stopped, false)
    }
    if let failure = await resolvePermission(
      kind: .note, current: currentPerm, announcement: "macOS asks whether Windwake may use Notes.",
      request: { await self.noteWriter.requestPermission() }) { return (failure, false) }
    if Task.isCancelled { return (.stopped, false) }

    let outcome = await noteWriter.createAndVerifyNote(
      title: split.title, bodyHTML: ToolText.notesHTML(title: split.title, body: split.body),
      timeout: Self.noteTotalTimeout, sleep: sleep,
      onLateOutcome: { [weak self] late in self?.lateNoteOutcomes[jobID] = late })
    switch outcome {
    case .stopped: return (.stopped, false)
    case .verified(let saved):
      guard ToolText.noteMatches(expectedTitle: split.title, expectedBody: split.body, actualTitle: saved.title, actualPlaintext: saved.plaintext) else {
        return (.unsure("The note was saved, but its content came back differently. Check Notes."), true)
      }
      return (.done(text: ToolText.noteDoneText(title: split.title), proof: "Read back note \(saved.identifier) from Notes."), true)
    case .unsure(let msg): return (.unsure(msg), true)
    case .failed(.permissionDenied):
      let failure: JobResult = .failed(ToolText.permissionMessage(for: .note, permission: .denied))
      deniedPermissions[.note] = failure
      return (failure, false)
    case .failed(.unavailable(let msg)): return (.needsScreen(msg), false)
    case .failed(.failedBeforeSave(let msg)): return (.failed(msg), false)
    case .failed(.unsure(let msg)): return (.unsure(msg), true)
    }
  }
}
