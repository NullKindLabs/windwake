import Foundation
import OpenfallCore

struct ToolTests {
  func all() {
    detectsUnfilledPlaceholders()
    escapesHTMLAndAppleScriptInjection()
    preservesLineBreaksAndReadableLinks()
    strictlyMatchesNormalizedNoteLines()
    validatesWebAddresses()
    buildsGregorianReminderComponentsAcrossCalendars()
    checksReminderAlarmEffectiveFireDateAndPastDates()
    handlesAllDayAndTimedEventsAcrossDST()
    normalizesTitlesAndSplitsLongOnes()
    formatsSpokenDoneAndPermissionTexts()
  }

  private func normalizesTitlesAndSplitsLongOnes() {
    let long = String(repeating: "word ", count: 130)
    let split = ToolText.splitTitle(long, body: "extra")
    expect(split.title.count <= ToolText.maxTitleLength)
    expect(split.body.contains(ToolText.normalizeBody(long)))
    expect(split.body.contains("extra"))
    expect(split.extraNotes == ToolText.normalizeBody(long))
  }

  private func detectsUnfilledPlaceholders() {
    expect(ToolText.hasUnfilledPlaceholder("Flight {{1}}"))
    expect(ToolText.hasUnfilledPlaceholder("{{0}}"))
    expect(!ToolText.hasUnfilledPlaceholder("Literal {1} or {{abc}} or {}"))
    // Verify integration with JobWords.substitute (single-pass lives only in JobWords).
    let filled = JobWords.substitute(
      "Summary: {{1}}", with: [1: JobWords.sanitizeResult("Price {{2}}", limit: 100)])
    expect(filled == "Summary: Price { {2} }")
    expect(!ToolText.hasUnfilledPlaceholder(filled))
  }

  private func escapesHTMLAndAppleScriptInjection() {
    let title = "Plan \"x\" \\ y <script>alert(1)</script> 'z'\nend tell\ndo shell script \"id\""
    let body = "Line \"1\" & <img src=x onerror=alert(1)>\n\\ return \"pwned\"\nend tell"
    let html = ToolText.notesHTML(title: title, body: body)
    expect(!html.contains("<script>"))
    expect(!html.contains("<img "))
    expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
    expect(html.contains("&lt;img src=x onerror=alert(1)&gt;"))
    expect(html.contains("&quot;x&quot;"))
    expect(html.contains("&#39;z&#39;"))
    expect(html.contains("\\ return &quot;pwned&quot;"))
    expect(html.contains("&amp;"))
  }

  private func preservesLineBreaksAndReadableLinks() {
    let body = "First line\r\nSecond line\n\nhttps://example.com/path?a=1&b=2#top\n\n"
    let html = ToolText.notesHTML(title: "Trip", body: body)
    expect(html.contains("<div><h1>Trip</h1></div>"))
    expect(html.contains("<div>First line</div>"))
    expect(html.contains("<div>Second line</div>"))
    expect(html.contains("<div><br></div>"))
    expect(html.contains("<div>https://example.com/path?a=1&amp;b=2#top</div>"))
    expect(!html.contains("<a href="))
  }

  private func strictlyMatchesNormalizedNoteLines() {
    // NFC, NBSP, whitespace runs, and trailing blank lines match.
    expect(
      ToolText.noteMatches(
        expectedTitle: "Cafe\u{0301}",
        expectedBody: "Line\u{00A0}  one\n\nLine two\n\n",
        actualTitle: "Café",
        actualPlaintext: "Café\nLine one\nLine two\n"))
    // Substring must NOT match: "Pay $10" != "Pay $100".
    expect(
      !ToolText.noteMatches(
        expectedTitle: "Bills", expectedBody: "Pay $10",
        actualTitle: "Bills", actualPlaintext: "Bills\nPay $100"))
    // Extra line fails.
    expect(
      !ToolText.noteMatches(
        expectedTitle: "Trip", expectedBody: "Line A",
        actualTitle: "Trip", actualPlaintext: "Trip\nLine A\nUnexpected"))
    // Doubled title fails.
    expect(
      !ToolText.noteMatches(
        expectedTitle: "Trip", expectedBody: "",
        actualTitle: "Trip", actualPlaintext: "Trip\nTrip"))
    // Dropped body matching title fails.
    expect(
      !ToolText.noteMatches(
        expectedTitle: "Trip", expectedBody: "Trip",
        actualTitle: "Trip", actualPlaintext: "Trip"))
  }

  private func validatesWebAddresses() {
    expect(
      ToolText.validateWebURL(URL(string: "https://example.com/page")!)
        == .success(URL(string: "https://example.com/page")!))
    expect(
      ToolText.validateWebURL(URL(string: "http://localhost:8080/app")!)
        == .success(URL(string: "http://localhost:8080/app")!))
    for bad in [
      "file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi",
      "http://example.com/insecure", "https://user:pass@example.com/", "https:///no-host",
    ] {
      if case .failure(.invalidAddress) = ToolText.validateWebURL(URL(string: bad)!) {
      } else { expect(false, "Expected invalidAddress for \(bad)") }
    }
  }

  private func buildsGregorianReminderComponentsAcrossCalendars() {
    let tz = TimeZone(identifier: "Asia/Tokyo")!
    var greg = Calendar(identifier: .gregorian)
    greg.timeZone = tz
    let instant = greg.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 9, minute: 30))!

    for id in [Calendar.Identifier.buddhist, .japanese] {
      var userCal = Calendar(identifier: id)
      userCal.timeZone = tz

      let timed = ToolText.reminderDueComponents(for: instant, hasTime: true, calendar: userCal)
      expect(timed.calendar?.identifier == .gregorian)
      expect(timed.timeZone == tz)
      expect(timed.year == 2026 && timed.month == 3 && timed.day == 11 && timed.hour == 9 && timed.minute == 30)
      expect(ToolText.reminderDueMatches(expected: instant, actual: timed, hasTime: true, calendar: userCal))

      let dateOnly = ToolText.reminderDueComponents(for: instant, hasTime: false, calendar: userCal)
      expect(dateOnly.calendar?.identifier == .gregorian)
      expect(dateOnly.timeZone == nil)
      expect(dateOnly.year == 2026 && dateOnly.month == 3 && dateOnly.day == 11)
      expect(dateOnly.hour == nil && dateOnly.minute == nil)
      expect(ToolText.reminderDueMatches(expected: instant, actual: dateOnly, hasTime: false, calendar: userCal))
    }
  }

  private func checksReminderAlarmEffectiveFireDateAndPastDates() {
    var ny = Calendar(identifier: .gregorian)
    ny.timeZone = TimeZone(identifier: "America/New_York")!
    let now = ny.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12, minute: 0))!
    let pastTime = ny.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 11, minute: 59))!
    let futureTime = ny.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 9, minute: 0))!

    if case .failure(.pastDueDate) = ToolText.checkReminderDueDate(pastTime, hasTime: true, now: now, calendar: ny) {
    } else { expect(false, "Past timed reminder should fail") }
    let todayStart = ny.startOfDay(for: now)
    expect(ToolText.checkReminderDueDate(todayStart, hasTime: false, now: now, calendar: ny) == .success(todayStart))

    expect(ToolText.reminderAlarmMatches(expected: futureTime, alarmDates: [futureTime.addingTimeInterval(0.5)]))
    expect(ToolText.reminderAlarmMatches(expected: futureTime, alarmDates: [futureTime.addingTimeInterval(-1.0)]))
    expect(!ToolText.reminderAlarmMatches(expected: futureTime, alarmDates: [futureTime.addingTimeInterval(2.0)]))
    expect(!ToolText.reminderAlarmMatches(expected: futureTime, alarmDates: []))
  }

  private func handlesAllDayAndTimedEventsAcrossDST() {
    var ny = Calendar(identifier: .gregorian)
    ny.timeZone = TimeZone(identifier: "America/New_York")!
    let springStart = ny.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 0, minute: 0))!
    let springExclusiveEnd = ny.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 0, minute: 0))!
    switch ToolText.normalizeEventDates(start: springStart, end: springExclusiveEnd, isAllDay: true, calendar: ny) {
    case .success(let normalized):
      expect(normalized.end.timeIntervalSince(normalized.start) == 23 * 3600 - 1)
      expect(
        ToolText.eventMatches(
          expectedTitle: "Spring Day", expected: normalized,
          actualTitle: "Spring Day", actualStart: normalized.start, actualEnd: normalized.end,
          actualIsAllDay: true, calendar: ny))
    case .failure: expect(false, "DST spring-forward failed")
    }

    let fallStart = ny.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 0, minute: 0))!
    switch ToolText.normalizeEventDates(start: fallStart, end: fallStart, isAllDay: true, calendar: ny) {
    case .success(let normalized):
      expect(normalized.end.timeIntervalSince(normalized.start) == 25 * 3600 - 1)
    case .failure: expect(false, "DST fall-back failed")
    }

    let t1 = ny.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 15, minute: 0))!
    let t2 = ny.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 14, minute: 0))!
    if case .failure(.invalidEventRange) = ToolText.normalizeEventDates(start: t1, end: t2, isAllDay: false, calendar: ny) {
    } else { expect(false, "Reversed timed event should fail") }
  }

  private func formatsSpokenDoneAndPermissionTexts() {
    var ny = Calendar(identifier: .gregorian)
    ny.timeZone = TimeZone(identifier: "America/New_York")!
    let now = ny.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12, minute: 0))!
    let tomorrow9 = ny.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 9, minute: 0))!
    expect(
      ToolText.reminderDoneText(title: "call the bank", due: tomorrow9, hasTime: true, now: now, calendar: ny)
        == "Reminder for tomorrow at 9:00: call the bank.")
    expect(ToolText.noteDoneText(title: "Trip plan") == "Note saved: Trip plan.")
    expect(
      ToolText.approvalSummary(for: .reminder(title: "call the bank", due: tomorrow9, hasTime: true), now: now, calendar: ny)
        == "Add reminder for tomorrow at 9:00: call the bank.")
    expect(ToolText.permissionMessage(for: .event, permission: .writeOnly).contains("full access"))
    expect(ToolText.permissionMessage(for: .note, permission: .denied).contains("Automation"))
  }
}
