import AppKit
import Carbon
import Foundation
import OpenfallCore
import os

struct SavedNote: Equatable, Sendable {
  let identifier: String
  let title: String
  let plaintext: String
}

enum NoteWriteError: Error, Equatable, Sendable {
  case permissionDenied
  case unavailable(String)
  case failedBeforeSave(String)
  case unsure(String)
}

enum NoteCreateOutcome: Equatable, Sendable {
  case verified(SavedNote)
  case unsure(String)
  case stopped
  case failed(NoteWriteError)
}

@MainActor protocol NoteWriter: AnyObject {
  var isPermissionDialogOpen: Bool { get }
  func isAppAvailable() -> Bool
  func isAppRunning() -> Bool
  func launchHidden() async -> Bool
  func checkPermission() async -> ToolPermission
  func requestPermission() async -> ToolPermission
  /// Serializes prepare -> final expired check -> create -> read-back on one queue.
  /// `timeout` covers the total wait from enqueueing (including waiting behind another note).
  func createAndVerifyNote(
    title: String,
    bodyHTML: String,
    timeout: Duration,
    sleep: @escaping @MainActor (Duration) async -> Bool,
    onLateOutcome: @escaping @MainActor (NoteCreateOutcome) -> Void
  ) async -> NoteCreateOutcome
}

private enum NoteScriptResult: Sendable {
  case list([String])
  case failure(code: Int, message: String)
}

/// Fixed AppleScript runtime compiled once lazily and confined to one serial queue.
/// Apple's DTS supports using `NSAppleScript` from a single dedicated serial queue.
private final class NotesScriptRunner: Sendable {
  private static let scriptSource = """
    on prepare_notes()
      with timeout of 8 seconds
        tell application id "com.apple.Notes"
          set target_folder to default folder of default account
          return {name of target_folder as text}
        end tell
      end timeout
    end prepare_notes

    on make_note(note_body_html)
      with timeout of 8 seconds
        tell application id "com.apple.Notes"
          try
            set created_note to make new note at default folder of default account with properties {body:note_body_html}
          on error err_msg number err_num
            return {"PRE_ERR", err_num as text, err_msg as text}
          end try
          set note_id to ""
          try
            set note_id to id of created_note as text
          end try
          return {"OK", note_id}
        end tell
      end timeout
    end make_note

    on read_note(note_id)
      with timeout of 8 seconds
        tell application id "com.apple.Notes"
          set found_note to note id note_id
          return {id of found_note as text, name of found_note as text, plaintext of found_note as text}
        end tell
      end timeout
    end read_note
    """

  // NSAppleScript is not Sendable; every access is serialized behind this lock on one queue.
  private let scriptLock = OSAllocatedUnfairLock<NSAppleScript?>(uncheckedState: nil)

  func call(handler: String, parameters: [String]) -> NoteScriptResult {
    scriptLock.withLock { existing in
      let compiled: NSAppleScript
      if let existing {
        compiled = existing
      } else {
        guard let script = NSAppleScript(source: Self.scriptSource) else {
          return .failure(code: -1, message: "Could not prepare the Notes script.")
        }
        var compileError: NSDictionary?
        guard script.compileAndReturnError(&compileError) else {
          let code = compileError?[NSAppleScript.errorNumber] as? Int ?? -1
          let message = compileError?[NSAppleScript.errorMessage] as? String ?? "Could not compile the Notes script."
          return .failure(code: code, message: message)
        }
        existing = script
        compiled = script
      }
      var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
      let target = NSAppleEventDescriptor(
        descriptorType: typeProcessSerialNumber, bytes: &psn, length: MemoryLayout<ProcessSerialNumber>.size)
      let event = NSAppleEventDescriptor.appleEvent(
        withEventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
        targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
      event.setDescriptor(NSAppleEventDescriptor(string: handler), forKeyword: AEKeyword(keyASSubroutineName))
      let args = NSAppleEventDescriptor.list()
      for (offset, value) in parameters.enumerated() {
        args.insert(NSAppleEventDescriptor(string: value), at: offset + 1)
      }
      event.setDescriptor(args, forKeyword: AEKeyword(keyDirectObject))
      var errorInfo: NSDictionary?
      let descriptor = compiled.executeAppleEvent(event, error: &errorInfo)
      if let errorInfo {
        let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? -1
        let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "Notes returned an error."
        return .failure(code: code, message: message)
      }
      let count = descriptor.numberOfItems
      if count > 0 { return .list((1...count).map { descriptor.atIndex($0)?.stringValue ?? "" }) }
      if let single = descriptor.stringValue { return .list([single]) }
      return .failure(code: -1, message: "Notes returned an unexpected answer.")
    }
  }
}

/// Real Apple Notes writer shared across requests (holds only the serial queue and open-dialog flag).
@MainActor final class AppleNotesWriter: NoteWriter {
  static let shared = AppleNotesWriter()
  nonisolated static let notesBundleID = "com.apple.Notes"
  /// Prepares (compiles & resolves default folder) without creating, then creates if not expired.
  typealias PreparedWork = @Sendable (_ bodyHTML: String, _ canStartCreate: @Sendable () -> Bool) -> NoteCreateOutcome

  private enum EntryState { case waiting, started, expired }

  private let work: PreparedWork
  private let appAvailable: () -> Bool
  private let appRunning: () -> Bool
  private let launchHiddenImpl: () async -> Bool
  private let permissionImpl: @Sendable (_ prompt: Bool) -> ToolPermission
  /// Apple's DTS supports using `NSAppleScript` from a single dedicated serial queue.
  private let queue = DispatchQueue(label: "app.openfall.desktop.notes", qos: .userInitiated)
  private let permissionQueue = DispatchQueue(label: "app.openfall.desktop.notes.perm", qos: .userInitiated)
  private let dialogOpen = OSAllocatedUnfairLock<Bool>(initialState: false)

  var isPermissionDialogOpen: Bool { dialogOpen.withLock { $0 } }

  init(
    appAvailable: @escaping () -> Bool = {
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppleNotesWriter.notesBundleID) != nil
    },
    appRunning: @escaping () -> Bool = {
      !NSRunningApplication.runningApplications(withBundleIdentifier: AppleNotesWriter.notesBundleID).isEmpty
    },
    launchHidden: @escaping () async -> Bool = AppleNotesWriter.defaultLaunchHidden,
    permission: @escaping @Sendable (_ prompt: Bool) -> ToolPermission = AppleNotesWriter.defaultPermission,
    preparedWork: PreparedWork? = nil
  ) {
    self.appAvailable = appAvailable
    self.appRunning = appRunning
    self.launchHiddenImpl = launchHidden
    self.permissionImpl = permission
    if let preparedWork {
      self.work = preparedWork
    } else {
      let runner = NotesScriptRunner()
      self.work = { bodyHTML, canStartCreate in
        Self.runScriptStep(runner: runner, bodyHTML: bodyHTML, canStartCreate: canStartCreate)
      }
    }
  }

  func isAppAvailable() -> Bool { appAvailable() }
  func isAppRunning() -> Bool { appRunning() }
  func launchHidden() async -> Bool { await launchHiddenImpl() }

  func checkPermission() async -> ToolPermission {
    if dialogOpen.withLock({ $0 }) { return .unavailable }
    return await runPermission(prompt: false)
  }

  func requestPermission() async -> ToolPermission {
    let acquired = dialogOpen.withLock { open -> Bool in
      if open { return false }; open = true; return true
    }
    guard acquired else { return .unavailable }
    let result = await runPermission(prompt: true)
    dialogOpen.withLock { $0 = false }
    return result
  }

  private func runPermission(prompt: Bool) async -> ToolPermission {
    let impl = permissionImpl, q = permissionQueue
    return await withCheckedContinuation { cont in
      q.async { cont.resume(returning: impl(prompt)) }
    }
  }

  func createAndVerifyNote(
    title: String, bodyHTML: String, timeout: Duration,
    sleep: @escaping @MainActor (Duration) async -> Bool,
    onLateOutcome: @escaping @MainActor (NoteCreateOutcome) -> Void
  ) async -> NoteCreateOutcome {
    if Task.isCancelled { return .stopped }
    let work = self.work, q = self.queue
    let state = OSAllocatedUnfairLock<EntryState>(initialState: .waiting)
    let ticket = CancellableWait.Ticket<NoteCreateOutcome>()
    let timerHolder = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    // Total 20 s limit counts from enqueueing (including waiting behind another note).
    let timer = Task { @MainActor in
      if await sleep(timeout) {
        let expiredBeforeCreate = state.withLock { s -> Bool in
          if s == .waiting { s = .expired; return true }
          return false
        }
        if expiredBeforeCreate {
          _ = ticket.resolve(.failed(.failedBeforeSave("Notes did not get to this in time; nothing was created.")))
        } else {
          _ = ticket.resolve(.unsure("Notes did not answer in time. Check Notes before trying again."))
        }
      }
    }
    timerHolder.withLock { $0 = timer }

    let answer: NoteCreateOutcome? = await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        let gate = OnceResume<NoteCreateOutcome?>(cont)
        guard ticket.register(gate, onCancel: {
          timerHolder.withLock { $0 }?.cancel()
          _ = state.withLock { s in if s == .waiting { s = .expired } }
        }) else { return }
        if Task.isCancelled { _ = ticket.cancel(); return }
        q.async {
          guard state.withLock({ $0 == .waiting }) else { return }
          // Prepare runs first; `canStartCreate` checks expired? and flips waiting -> started atomically.
          let outcome = work(bodyHTML) {
            state.withLock { s -> Bool in
              if s == .waiting { s = .started; return true }
              return false
            }
          }
          timerHolder.withLock { $0 }?.cancel()
          // A failed preparation is an answer too. Only a note that was really begun can end late.
          if !ticket.resolve(outcome), state.withLock({ $0 == .started }) {
            Task { @MainActor in onLateOutcome(outcome) }
          }
        }
      }
    } onCancel: {
      // What has not begun never begins. What has begun is waited for, so the answer is true.
      let expiredBeforeStart = state.withLock { s -> Bool in
        if s == .waiting { s = .expired; return true }
        return false
      }
      if expiredBeforeStart { _ = ticket.cancel() }
    }
    timer.cancel()
    return answer ?? .stopped
  }

  nonisolated private static func runScriptStep(
    runner: NotesScriptRunner, bodyHTML: String, canStartCreate: @Sendable () -> Bool
  ) -> NoteCreateOutcome {
    // Step 1: compile script and resolve default folder (creates nothing).
    switch runner.call(handler: "prepare_notes", parameters: []) {
    case .failure(let code, let message):
      if code == -1743 { return .failed(.permissionDenied) }
      if code == -10814 { return .failed(.unavailable("Notes is not installed on this Mac.")) }
      return .failed(.failedBeforeSave("Could not prepare Notes: \(message)"))
    case .list: break
    }
    // Step 2: last-moment check before sending ONLY the create event.
    guard canStartCreate() else { return .stopped }
    switch runner.call(handler: "make_note", parameters: [bodyHTML]) {
    case .failure(let code, let message):
      // Only explicit permission denied or app missing proves nothing was created.
      if code == -1743 { return .failed(.permissionDenied) }
      if code == -10814 { return .failed(.unavailable("Notes is not installed on this Mac.")) }
      return .unsure("Could not confirm whether the note was created: \(message)")
    case .list(let items):
      if items.first == "PRE_ERR", items.count >= 3, let code = Int(items[1]) {
        if code == -1743 { return .failed(.permissionDenied) }
        if code == -10814 { return .failed(.unavailable("Notes is not installed on this Mac.")) }
        return .unsure("Could not confirm whether the note was created: \(items[2])")
      }
      guard items.first == "OK", items.count >= 2, !items[1].isEmpty else {
        return .unsure("Notes may have created the note, but did not return its identifier.")
      }
      let id = items[1]
      switch runner.call(handler: "read_note", parameters: [id]) {
      case .list(let read) where read.count >= 3:
        return .verified(SavedNote(identifier: read[0], title: read[1], plaintext: read[2]))
      default:
        return .unsure("The note was created, but Windwake could not read it back to confirm.")
      }
    }
  }

  private static func defaultLaunchHidden() async -> Bool {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: notesBundleID) else { return false }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false; config.hides = true; config.addsToRecentItems = false
    do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config); return true }
    catch { return false }
  }

  nonisolated private static func defaultPermission(prompt: Bool) -> ToolPermission {
    let target = NSAppleEventDescriptor(bundleIdentifier: notesBundleID)
    guard let aeDesc = target.aeDesc else { return .unavailable }
    switch AEDeterminePermissionToAutomateTarget(aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), prompt) {
    case noErr: return .fullAccess
    case -1743: return .denied
    case -1744: return .notDetermined
    case -600: return .unavailable
    default: return .unavailable
    }
  }
}
