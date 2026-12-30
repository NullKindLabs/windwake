import Foundation

/// Identifies the direct system tool used by a `ToolCall`.
public enum ToolKind: String, Hashable, CaseIterable, Sendable {
  case openApp, openAddress, reminder, event, note

  public var displayName: String {
    switch self {
    case .openApp: "Open app"
    case .openAddress: "Open web address"
    case .reminder: "Reminders"
    case .event: "Calendar"
    case .note: "Notes"
    }
  }
}

extension ToolCall {
  public var kind: ToolKind {
    switch self {
    case .openApp: .openApp
    case .openAddress: .openAddress
    case .reminder: .reminder
    case .event: .event
    case .note: .note
    }
  }
}

/// Permission state mapped from EventKit or Automation without importing system frameworks in core.
public enum ToolPermission: Equatable, Sendable {
  case fullAccess, writeOnly, notDetermined, denied, restricted, unavailable
}

public struct NormalizedEventDates: Equatable, Sendable {
  public let start: Date
  public let end: Date
  public let isAllDay: Bool
  public init(start: Date, end: Date, isAllDay: Bool) {
    self.start = start
    self.end = end
    self.isAllDay = isAllDay
  }
}

/// Pure text, escaping, URL, date, and read-back helpers for direct tool calls.
public enum ToolText {
  public enum TextError: Error, Equatable, Sendable {
    case pastDueDate(String)
    case invalidEventRange(String)
    case invalidAddress(String)
  }

  public static let maxTitleLength = 500
  public static let gregorian = Calendar(identifier: .gregorian)
  private static let bidiControls: Set<UInt32> = [
    0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
    0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF,
  ]

  /// True if an unfilled `{{n}}` remains. Substitution lives solely in `JobWords.substitute`.
  public static func hasUnfilledPlaceholder(_ text: String) -> Bool {
    text.contains(/\{\{\d+\}\}/)
  }

  /// Strips control/bidi chars (NFC) and collapses whitespace runs (including NBSP) to single spaces.
  public static func normalizeLine(_ raw: String) -> String {
    let nfc = raw.precomposedStringWithCanonicalMapping
    var out = ""
    out.reserveCapacity(nfc.utf8.count)
    var sawSpace = true
    for scalar in nfc.unicodeScalars {
      if bidiControls.contains(scalar.value) { continue }
      if scalar.value == 0x00A0 || CharacterSet.whitespacesAndNewlines.contains(scalar) {
        if !sawSpace { out.append(" "); sawSpace = true }
        continue
      }
      if scalar.properties.generalCategory == .control { continue }
      out.unicodeScalars.append(scalar)
      sawSpace = false
    }
    if out.last == " " { out.removeLast() }
    return out
  }

  /// Normalizes plain-text body lines, keeping `\n`, `\t`, ZWJ, and ZWNJ.
  public static func normalizeBody(_ raw: String) -> String {
    let unified = raw.precomposedStringWithCanonicalMapping
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    var out = ""
    out.reserveCapacity(unified.utf8.count)
    for scalar in unified.unicodeScalars {
      if bidiControls.contains(scalar.value) { continue }
      if scalar.properties.generalCategory == .control, scalar.value != 0x0A, scalar.value != 0x09 {
        continue
      }
      out.unicodeScalars.append(scalar)
    }
    return out
  }

  /// Splits an overlong title into a short title (first line/sentence that fits, else word cut)
  /// and preserves the FULL original text in `extra` (notes/body) so nothing is lost silently.
  public static func splitTitle(_ rawTitle: String, body: String = "", limit: Int = maxTitleLength)
    -> (title: String, body: String, extraNotes: String?)
  {
    let full = normalizeBody(rawTitle)
    let flat = normalizeLine(full)
    let cleanBody = normalizeBody(body)
    guard flat.count > limit else {
      return (flat, cleanBody, nil)
    }
    // Prefer the first line, then first sentence, then a word boundary.
    let firstLine = full.split(separator: "\n", omittingEmptySubsequences: true)
      .map { normalizeLine(String($0)) }.first ?? flat
    let candidate: String
    if firstLine.count <= limit, !firstLine.isEmpty {
      candidate = firstLine
    } else if let end = firstLine.firstIndex(where: { ".!?".contains($0) }),
      let sentence = Optional(normalizeLine(String(firstLine[...end]))),
      !sentence.isEmpty, sentence.count <= limit
    {
      candidate = sentence
    } else {
      let prefix = flat.prefix(limit)
      if let space = prefix.lastIndex(of: " "), space > flat.startIndex {
        candidate = String(prefix[..<space])
      } else {
        candidate = String(prefix)
      }
    }
    let merged = cleanBody.isEmpty ? full : "\(full)\n\n\(cleanBody)"
    return (candidate, merged, full)
  }

  public static func normalizeTitle(_ raw: String) -> String {
    splitTitle(raw).title
  }

  public static func escapeHTML(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.utf8.count)
    for char in text {
      switch char {
      case "&": out.append("&amp;")
      case "<": out.append("&lt;")
      case ">": out.append("&gt;")
      case "\"": out.append("&quot;")
      case "'": out.append("&#39;")
      default: out.append(char)
      }
    }
    return out
  }

  /// Builds Apple Notes HTML with the title once as `<h1>` and escaped plain-text body lines.
  public static func notesHTML(title: String, body: String) -> String {
    let cleanTitle = normalizeLine(title)
    var lines = ["<div><h1>\(escapeHTML(cleanTitle))</h1></div>"]
    let bodyLines = dropTrailingEmpty(
      normalizeBody(body).split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
    if !bodyLines.isEmpty {
      lines.append("<div><br></div>")
      for line in bodyLines {
        lines.append(normalizeLine(line).isEmpty ? "<div><br></div>" : "<div>\(escapeHTML(line))</div>")
      }
    }
    return lines.joined(separator: "\n")
  }

  private static func dropTrailingEmpty(_ lines: [String]) -> [String] {
    var result = lines
    while let last = result.last, last.isEmpty { result.removeLast() }
    return result
  }

  public static func normalizedLines(_ text: String) -> [String] {
    dropTrailingEmpty(
      normalizeBody(text).split(separator: "\n", omittingEmptySubsequences: false)
        .map { normalizeLine(String($0)) })
  }

  /// Strict read-back check: normalized complete lines must match exactly, with line 1 = title.
  public static func noteMatches(
    expectedTitle: String, expectedBody: String, actualTitle: String, actualPlaintext: String
  ) -> Bool {
    let wantTitle = normalizeLine(expectedTitle)
    guard normalizeLine(actualTitle) == wantTitle else { return false }
    let body = normalizeBody(expectedBody)
    let wantLines = normalizedLines(body.isEmpty ? wantTitle : "\(wantTitle)\n\(body)").filter { !$0.isEmpty }
    let gotLines = normalizedLines(actualPlaintext).filter { !$0.isEmpty }
    return gotLines == wantLines
  }

  public static func validateWebURL(_ url: URL) -> Result<URL, TextError> {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
      return .failure(.invalidAddress("Only http or https web addresses can be opened."))
    }
    guard let host = url.host()?.lowercased(), !host.isEmpty else {
      return .failure(.invalidAddress("That web address has no host."))
    }
    guard url.user() == nil, url.password() == nil else {
      return .failure(.invalidAddress("Web addresses with embedded sign-in details are not allowed."))
    }
    guard scheme == "https" || AgentPolicy.isPrivate(host: host) else {
      return .failure(.invalidAddress("Only https web addresses can be opened, except on your own network."))
    }
    return .success(url)
  }

  public static func checkReminderDueDate(
    _ due: Date?, hasTime: Bool, now: Date, calendar: Calendar
  ) -> Result<Date?, TextError> {
    guard let due else { return .success(nil) }
    var greg = gregorian; greg.timeZone = calendar.timeZone
    if hasTime {
      if due < now {
        return .failure(.pastDueDate("That reminder time is in the past (\(describeDateTime(due, now: now, calendar: greg)))."))
      }
      return .success(due)
    }
    let dueDay = greg.startOfDay(for: due)
    if dueDay < greg.startOfDay(for: now) {
      return .failure(.pastDueDate("That reminder date is in the past (\(describeDate(due, now: now, calendar: greg)))."))
    }
    return .success(dueDay)
  }

  /// Always Gregorian (required by `EKReminder.h`). Timed keeps user TZ; date-only is floating.
  public static func reminderDueComponents(for due: Date, hasTime: Bool, calendar: Calendar) -> DateComponents {
    var greg = gregorian; greg.timeZone = calendar.timeZone
    if hasTime {
      var c = greg.dateComponents([.year, .month, .day, .hour, .minute, .second], from: due)
      c.calendar = greg; c.timeZone = calendar.timeZone
      return c
    }
    let d = greg.dateComponents([.year, .month, .day], from: due)
    var c = DateComponents()
    c.calendar = greg; c.timeZone = nil
    c.year = d.year; c.month = d.month; c.day = d.day
    return c
  }

  public static func reminderDueMatches(
    expected: Date?, actual: DateComponents?, hasTime: Bool, calendar: Calendar
  ) -> Bool {
    guard let expected else { return actual == nil }
    guard let actual else { return false }
    var greg = gregorian; greg.timeZone = calendar.timeZone
    let want = greg.dateComponents([.year, .month, .day], from: expected)
    if !hasTime {
      guard actual.hour == nil, actual.minute == nil else { return false }
      let cal = actual.calendar ?? greg
      if cal.identifier != .gregorian {
        guard let d = cal.date(from: actual) else { return false }
        let got = greg.dateComponents([.year, .month, .day], from: d)
        return got.year == want.year && got.month == want.month && got.day == want.day
      }
      return actual.year == want.year && actual.month == want.month && actual.day == want.day
    }
    var cal = actual.calendar ?? greg; cal.timeZone = actual.timeZone ?? calendar.timeZone
    guard let resolved = cal.date(from: actual) else { return false }
    return abs(resolved.timeIntervalSince(expected)) < 60
  }

  public static func reminderAlarmMatches(expected: Date, alarmDates: [Date]) -> Bool {
    alarmDates.contains { abs($0.timeIntervalSince(expected)) <= 1.0 }
  }

  public static func normalizeEventDates(
    start: Date, end: Date, isAllDay: Bool, calendar: Calendar
  ) -> Result<NormalizedEventDates, TextError> {
    if isAllDay {
      var greg = gregorian; greg.timeZone = calendar.timeZone
      if end < start { return .failure(.invalidEventRange("The event end date must not be before the start date.")) }
      let startDay = greg.startOfDay(for: start), endDay = greg.startOfDay(for: end)
      let lastDay: Date = (endDay > startDay && end == endDay)
        ? greg.startOfDay(for: greg.date(byAdding: .day, value: -1, to: endDay) ?? endDay)
        : endDay
      guard let next = greg.date(byAdding: .day, value: 1, to: lastDay) else {
        return .failure(.invalidEventRange("Could not compute the end of that day."))
      }
      return .success(NormalizedEventDates(start: startDay, end: next.addingTimeInterval(-1), isAllDay: true))
    }
    guard end > start else { return .failure(.invalidEventRange("The event end time must be after the start time.")) }
    return .success(NormalizedEventDates(start: start, end: end, isAllDay: false))
  }

  public static func eventMatches(
    expectedTitle: String, expected: NormalizedEventDates,
    actualTitle: String, actualStart: Date, actualEnd: Date, actualIsAllDay: Bool,
    calendar: Calendar
  ) -> Bool {
    guard normalizeLine(expectedTitle) == normalizeLine(actualTitle), actualIsAllDay == expected.isAllDay else {
      return false
    }
    if expected.isAllDay {
      var greg = gregorian; greg.timeZone = calendar.timeZone
      return greg.dateComponents([.year, .month, .day], from: expected.start)
        == greg.dateComponents([.year, .month, .day], from: actualStart)
        && greg.dateComponents([.year, .month, .day], from: expected.end)
        == greg.dateComponents([.year, .month, .day], from: actualEnd)
    }
    return abs(actualStart.timeIntervalSince(expected.start)) < 1
      && abs(actualEnd.timeIntervalSince(expected.end)) < 1
  }

  public static func permissionMessage(for kind: ToolKind, permission: ToolPermission) -> String {
    switch (kind, permission) {
    case (.reminder, .denied): "Reminders access is turned off. Allow Windwake in System Settings → Privacy & Security → Reminders."
    case (.reminder, .restricted): "Reminders access is restricted by this Mac's settings."
    case (.reminder, .writeOnly): "Reminders needs full access to confirm saved items. Allow it in System Settings → Privacy & Security → Reminders."
    case (.event, .denied): "Calendar access is turned off. Allow Windwake in System Settings → Privacy & Security → Calendars."
    case (.event, .restricted): "Calendar access is restricted by this Mac's settings."
    case (.event, .writeOnly): "Calendar needs full access to confirm saved events. Allow it in System Settings → Privacy & Security → Calendars."
    case (.note, .denied): "Notes access is turned off. Allow Windwake under Automation in System Settings → Privacy & Security → Automation."
    case (.note, .restricted): "Notes access is restricted by this Mac's settings."
    default: "\(kind.displayName) access is unavailable right now."
    }
  }

  public static func reminderDoneText(title: String, due: Date?, hasTime: Bool, now: Date, calendar: Calendar) -> String {
    let clean = normalizeLine(title)
    guard let due else { return "Reminder added: \(clean)." }
    let day = describeDayPhrase(due, now: now, calendar: calendar)
    return hasTime
      ? "Reminder for \(day) at \(formatTime(due, calendar: calendar)): \(clean)."
      : "Reminder for \(day): \(clean)."
  }

  public static func eventDoneText(title: String, normalized: NormalizedEventDates, now: Date, calendar: Calendar) -> String {
    let clean = normalizeLine(title)
    var greg = gregorian; greg.timeZone = calendar.timeZone
    let startDay = greg.startOfDay(for: normalized.start), endDay = greg.startOfDay(for: normalized.end)
    let startLabel = describeDayPhrase(startDay, now: now, calendar: greg)
    if normalized.isAllDay {
      return startDay == endDay
        ? "Event for \(startLabel) (all day): \(clean)."
        : "Event from \(startLabel) to \(describeDayPhrase(endDay, now: now, calendar: greg)) (all day): \(clean)."
    }
    let sTime = formatTime(normalized.start, calendar: greg), eTime = formatTime(normalized.end, calendar: greg)
    return startDay == endDay
      ? "Event for \(startLabel), \(sTime) to \(eTime): \(clean)."
      : "Event from \(startLabel) at \(sTime) to \(describeDayPhrase(normalized.end, now: now, calendar: greg)) at \(eTime): \(clean)."
  }

  public static func noteDoneText(title: String) -> String { "Note saved: \(normalizeLine(title))." }

  public static func approvalSummary(for call: ToolCall, now: Date, calendar: Calendar) -> String {
    switch call {
    case .openApp(let name): return "Open \(name)"
    case .openAddress(let url): return "Open \(url.host() ?? url.absoluteString)"
    case .reminder(let title, let due, let hasTime):
      let text = reminderDoneText(title: title, due: due, hasTime: hasTime, now: now, calendar: calendar)
      return text.hasPrefix("Reminder added: ")
        ? text.replacingOccurrences(of: "Reminder added: ", with: "Add reminder: ")
        : text.replacingOccurrences(of: "Reminder for ", with: "Add reminder for ")
    case .event(let title, let start, let end, let isAllDay):
      let when = isAllDay
        ? "\(describeDayPhrase(start, now: now, calendar: calendar)), all day"
        : "\(describeDateTime(start, now: now, calendar: calendar))–\(formatTime(end, calendar: calendar))"
      return "Add event: \(normalizeLine(title)) (\(when))"
    case .note(let title, _): return "Create note: \(normalizeLine(title))"
    }
  }

  public static func describeDateTime(_ date: Date, now: Date, calendar: Calendar) -> String {
    "\(describeDayPhrase(date, now: now, calendar: calendar)) at \(formatTime(date, calendar: calendar))"
  }

  public static func describeDate(_ date: Date, now: Date, calendar: Calendar) -> String {
    describeDayPhrase(date, now: now, calendar: calendar)
  }

  private static func describeDayPhrase(_ date: Date, now: Date, calendar: Calendar) -> String {
    var greg = gregorian; greg.timeZone = calendar.timeZone
    let targetDay = greg.startOfDay(for: date), today = greg.startOfDay(for: now)
    if targetDay == today { return "today" }
    if let tomorrow = greg.date(byAdding: .day, value: 1, to: today), greg.startOfDay(for: tomorrow) == targetDay { return "tomorrow" }
    if let yesterday = greg.date(byAdding: .day, value: -1, to: today), greg.startOfDay(for: yesterday) == targetDay { return "yesterday" }
    let f = DateFormatter()
    f.calendar = greg; f.timeZone = greg.timeZone; f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = greg.component(.year, from: targetDay) == greg.component(.year, from: today) ? "MMM d" : "MMM d, yyyy"
    return f.string(from: targetDay)
  }

  private static func formatTime(_ date: Date, calendar: Calendar) -> String {
    let f = DateFormatter()
    f.calendar = gregorian; f.timeZone = calendar.timeZone; f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "H:mm"
    return f.string(from: date)
  }
}
