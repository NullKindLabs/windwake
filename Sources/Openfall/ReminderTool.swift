import EventKit
import Foundation
import OpenfallCore

struct SavedReminder: Equatable, Sendable {
  let identifier: String
  let title: String
  let notes: String?
  let due: DateComponents?
  let alarmDates: [Date]
}

struct SavedEvent: Equatable, Sendable {
  let identifier: String
  let title: String
  let notes: String?
  let start: Date
  let end: Date
  let isAllDay: Bool
}

enum StoreSaveResult: Equatable, Sendable {
  case saved(identifier: String)
  /// `save(commit:)` threw; verify against a fresh `EKEventStore`.
  case uncertainAfterError(identifier: String?, message: String)
  case stopped
  case failedBeforeSave(String)
}

@MainActor protocol ReminderStore: AnyObject {
  func authorizationStatus() -> ToolPermission
  func requestFullAccess() async -> ToolPermission
  func createReminder(
    title: String, notes: String?, due: Date?, hasTime: Bool, calendar: Calendar,
    isCancelled: @escaping @Sendable () -> Bool
  ) async -> StoreSaveResult
  func fetchReminder(identifier: String, freshStore: Bool) async -> SavedReminder?
}

@MainActor protocol EventStore: AnyObject {
  func authorizationStatus() -> ToolPermission
  func requestFullAccess() async -> ToolPermission
  func createEvent(
    title: String, notes: String?, start: Date, end: Date, isAllDay: Bool, calendar: Calendar,
    isCancelled: @escaping @Sendable () -> Bool
  ) async -> StoreSaveResult
  func fetchEvent(identifier: String, freshStore: Bool) async -> SavedEvent?
}

func mapEKAuthorization(_ status: EKAuthorizationStatus) -> ToolPermission {
  switch status {
  case .fullAccess: .fullAccess
  case .writeOnly: .writeOnly
  case .notDetermined: .notDetermined
  case .denied: .denied
  case .restricted: .restricted
  @unknown default: .unavailable
  }
}

/// Owns one lazily created `EKEventStore` and releases it after an idle window.
private actor EventKitHost {
  private var store: EKEventStore?
  private var inFlight = 0
  private var idleTask: Task<Void, Never>?
  private let idleTimeout: Duration

  init(idleTimeout: Duration = .seconds(60)) { self.idleTimeout = idleTimeout }

  private func acquire() -> EKEventStore {
    idleTask?.cancel(); idleTask = nil; inFlight += 1
    if let existing = store { return existing }
    let created = EKEventStore()
    store = created
    return created
  }

  private func release() {
    inFlight = max(0, inFlight - 1)
    guard inFlight == 0 else { return }
    idleTask?.cancel()
    let timeout = idleTimeout
    idleTask = Task {
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      self.dropIfIdle()
    }
  }

  private func dropIfIdle() { if inFlight == 0 { store = nil; idleTask = nil } }

  func requestRemindersAccess() async -> ToolPermission {
    let ek = acquire(); defer { release() }
    do {
      return try await ek.requestFullAccessToReminders()
        ? .fullAccess : mapEKAuthorization(EKEventStore.authorizationStatus(for: .reminder))
    } catch { return mapEKAuthorization(EKEventStore.authorizationStatus(for: .reminder)) }
  }

  func requestEventsAccess() async -> ToolPermission {
    let ek = acquire(); defer { release() }
    do {
      return try await ek.requestFullAccessToEvents()
        ? .fullAccess : mapEKAuthorization(EKEventStore.authorizationStatus(for: .event))
    } catch { return mapEKAuthorization(EKEventStore.authorizationStatus(for: .event)) }
  }

  func createReminder(
    title: String, notes: String?, due: Date?, hasTime: Bool, calendar: Calendar,
    isCancelled: @Sendable () -> Bool
  ) -> StoreSaveResult {
    let ek = acquire(); defer { release() }
    guard let list = ek.defaultCalendarForNewReminders() else {
      return .failedBeforeSave("No default Reminders list is set up.")
    }
    let reminder = EKReminder(eventStore: ek)
    reminder.title = title
    reminder.notes = notes
    reminder.calendar = list
    if let due {
      reminder.dueDateComponents = ToolText.reminderDueComponents(for: due, hasTime: hasTime, calendar: calendar)
      if hasTime { reminder.addAlarm(EKAlarm(absoluteDate: due)) }
    }
    if isCancelled() || Task.isCancelled { return .stopped }
    do {
      try ek.save(reminder, commit: true)
    } catch {
      let id = reminder.calendarItemIdentifier
      return .uncertainAfterError(
        identifier: id.isEmpty ? nil : id,
        message: "This reminder may have been saved, but Reminders reported an error: \(error.localizedDescription)")
    }
    let id = reminder.calendarItemIdentifier
    return id.isEmpty
      ? .uncertainAfterError(identifier: nil, message: "Reminders saved without returning an identifier.")
      : .saved(identifier: id)
  }

  func fetchReminder(identifier: String, freshStore: Bool) -> SavedReminder? {
    guard !identifier.isEmpty else { return nil }
    // A fresh store cannot return an unsaved in-memory object from the store whose save() threw.
    let ek = freshStore ? EKEventStore() : acquire()
    defer { if !freshStore { release() } }
    guard let reminder = ek.calendarItem(withIdentifier: identifier) as? EKReminder else { return nil }
    let dueDate = reminder.dueDateComponents.flatMap { ($0.calendar ?? ToolText.gregorian).date(from: $0) }
    let alarmDates = (reminder.alarms ?? []).compactMap { alarm -> Date? in
      if let abs = alarm.absoluteDate { return abs }
      return dueDate?.addingTimeInterval(alarm.relativeOffset)
    }
    return SavedReminder(
      identifier: reminder.calendarItemIdentifier, title: reminder.title ?? "",
      notes: reminder.notes, due: reminder.dueDateComponents, alarmDates: alarmDates)
  }

  func createEvent(
    title: String, notes: String?, start: Date, end: Date, isAllDay: Bool, calendar: Calendar,
    isCancelled: @Sendable () -> Bool
  ) -> StoreSaveResult {
    let ek = acquire(); defer { release() }
    guard let target = ek.defaultCalendarForNewEvents else {
      return .failedBeforeSave("No default calendar is set up.")
    }
    let event = EKEvent(eventStore: ek)
    event.title = title; event.notes = notes; event.calendar = target
    event.isAllDay = isAllDay; event.startDate = start; event.endDate = end
    event.timeZone = isAllDay ? nil : calendar.timeZone
    if isCancelled() || Task.isCancelled { return .stopped }
    do {
      try ek.save(event, span: .thisEvent, commit: true)
    } catch {
      let id = event.eventIdentifier ?? ""
      return .uncertainAfterError(
        identifier: id.isEmpty ? nil : id,
        message: "This event may have been saved, but Calendar reported an error: \(error.localizedDescription)")
    }
    let id = event.eventIdentifier ?? ""
    return id.isEmpty
      ? .uncertainAfterError(identifier: nil, message: "Calendar saved without returning an identifier.")
      : .saved(identifier: id)
  }

  func fetchEvent(identifier: String, freshStore: Bool) -> SavedEvent? {
    guard !identifier.isEmpty else { return nil }
    let ek = freshStore ? EKEventStore() : acquire()
    defer { if !freshStore { release() } }
    guard let event = ek.event(withIdentifier: identifier),
      let start = event.startDate, let end = event.endDate
    else { return nil }
    return SavedEvent(
      identifier: event.eventIdentifier ?? identifier, title: event.title ?? "",
      notes: event.notes, start: start, end: end, isAllDay: event.isAllDay)
  }
}

@MainActor final class SharedEventStore: ReminderStore {
  fileprivate static let sharedHost = EventKitHost()
  static let shared = SharedEventStore(host: sharedHost)
  static let sharedEvents = SharedCalendarStore(host: sharedHost)
  private let host: EventKitHost
  fileprivate init(host: EventKitHost) { self.host = host }
  init(idleTimeout: Duration = .seconds(60)) { self.host = EventKitHost(idleTimeout: idleTimeout) }

  func authorizationStatus() -> ToolPermission {
    mapEKAuthorization(EKEventStore.authorizationStatus(for: .reminder))
  }
  func requestFullAccess() async -> ToolPermission { await host.requestRemindersAccess() }
  func createReminder(
    title: String, notes: String?, due: Date?, hasTime: Bool, calendar: Calendar,
    isCancelled: @escaping @Sendable () -> Bool
  ) async -> StoreSaveResult {
    await host.createReminder(title: title, notes: notes, due: due, hasTime: hasTime, calendar: calendar, isCancelled: isCancelled)
  }
  func fetchReminder(identifier: String, freshStore: Bool) async -> SavedReminder? {
    await host.fetchReminder(identifier: identifier, freshStore: freshStore)
  }
}

@MainActor final class SharedCalendarStore: EventStore {
  private let host: EventKitHost
  fileprivate init(host: EventKitHost) { self.host = host }

  func authorizationStatus() -> ToolPermission {
    mapEKAuthorization(EKEventStore.authorizationStatus(for: .event))
  }
  func requestFullAccess() async -> ToolPermission { await host.requestEventsAccess() }
  func createEvent(
    title: String, notes: String?, start: Date, end: Date, isAllDay: Bool, calendar: Calendar,
    isCancelled: @escaping @Sendable () -> Bool
  ) async -> StoreSaveResult {
    await host.createEvent(
      title: title, notes: notes, start: start, end: end, isAllDay: isAllDay,
      calendar: calendar, isCancelled: isCancelled)
  }
  func fetchEvent(identifier: String, freshStore: Bool) async -> SavedEvent? {
    await host.fetchEvent(identifier: identifier, freshStore: freshStore)
  }
}
