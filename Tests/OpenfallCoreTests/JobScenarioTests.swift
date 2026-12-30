import Foundation
import OpenfallCore

/// Tests validator faults 1–9, real-world repair rules, and risk scheduling.
@MainActor struct JobScenarioTests {
  private let tz = TimeZone(secondsFromGMT: 0)!
  private var now: Date {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
    return cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 10, minute: 0))!
  }
  private let noDates: JobDateDetector = { _, _, _ in nil }

  func all() async {
    gapAbsorptionAndLongGapWhole()
    leftoverWordsActionAndConditions()
    duplicateToolMerging()
    lookupTokenAndSensitiveRules()
    openAppAliasesAndBlockedResolved()
    writeToolLocalProvenance()
    injectableDateChecks()
    validateAnswerChecksFinishedJob()
    realModelPlansStayQuick()
    wordsAreCountedInEveryScript()
    await riskSchedulingSkipsWriteTools()
  }

  /// What GPT-6.2 Sol really answered: each of these was once sent to the slow screen loop.
  private func realModelPlansStayQuick() {
    func jobs(_ request: String, _ lines: String, detector: JobDateDetector? = nil) -> [PlannedJob] {
      guard case .jobs(let jobs) = split(request, lines, detector: detector) else { fatalError("Expected jobs: \(request)") }
      return jobs
    }
    // Words the model adds to a search are fine; a stranger's words from a message are not.
    var plan = jobs("weather in Lisbon on February first and open Notes", """
      {"id":1,"w":"1-6","q":"Lisbon weather forecast February 1, 2027"}
      {"id":2,"w":"8-9","t":"openApp","app":"Notes"}
      """)
    expect(plan[0].job.work == .lookup(query: "Lisbon weather forecast February 1, 2027"))
    plan = jobs("how much is a dollar in rupees and message Marta that I am in the office", """
      {"id":1,"w":"1-7","q":"current US dollar to Indian rupee exchange rate in India"}
      {"id":2,"w":"9-16","k":"screen"}
      """)
    expect(plan[0].job.work == .lookup(query: "current US dollar to Indian rupee exchange rate in India"))
    plan = jobs("weather in Rome and message Marta that I am ill", """
      {"id":1,"w":"1-3","q":"weather Rome Marta ill"}
      {"id":2,"w":"5-10","k":"screen"}
      """)
    expect(plan[0].job.work == .screen, "Words of an unrelated message must not reach a search")

    // A title may use the words of the job it builds on.
    plan = jobs("find a table for two in Rome and put it in my calendar tomorrow at eight", """
      {"id":1,"w":"1-7","k":"page"}
      {"id":2,"w":"9-16","n":[1],"t":"event","title":"Table for two","start":"2026-12-30T20:00","end":"2026-12-30T21:00"}
      """)
    if case .tool(.event) = plan[1].job.work {} else { fatalError("Event must stay quick, got \(plan[1])") }

    // A limit belongs to the looking; a condition does not.
    plan = jobs("compare iPhone 17 and Pixel 10 and write it in a note but no prices", """
      {"id":1,"w":"1-6","q":"iPhone 17 vs Pixel 10"}
      {"id":2,"w":"8-15","n":[1],"c":"but no prices","t":"note","title":"iPhone 17 vs Pixel 10","body":"{{1}}"}
      """)
    expect(plan[0].job.goal.contains("no prices") && plan[1].condition == nil)
    if case .tool(.note) = plan[1].job.work {} else { fatalError("Note must stay quick, got \(plan[1])") }

    // "Next Friday" is one of two Fridays; only another weekday or hour is worth a question.
    var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
    let friday = cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 9))!
    let detector: JobDateDetector = { text, _, _ in text.contains("Friday") ? (friday, true, "next Friday at 9") : nil }
    for (due, asks) in [("2027-01-08T09:00", false), ("2027-01-07T09:00", true), ("2027-01-08T11:00", true)] {
      plan = jobs("remind me next Friday at 9 to call and open Notes", """
        {"id":1,"w":"1-8","t":"reminder","title":"call","due":"\(due)"}
        {"id":2,"w":"10-11","t":"openApp","app":"Notes"}
        """, detector: detector)
      expect((plan[0].ask != nil) == asks, "\(due) asks: \(plan[0].ask ?? "nothing")")
    }
  }

  private func wordsAreCountedInEveryScript() {
    func words(_ text: String) -> [String] { JobWords(text).tokens.map(\.text) }
    expect(words("Mail anna@example.com at 3:30, pay $50 or 30% (C++)!")
      == ["Mail", "anna@example.com", "at", "3:30", "pay", "$50", "or", "30%", "C++"])
    expect(words("東京の天気を調べてメモに書いて").count >= 7)
    expect(words("東京の天気を調べてメモに書いて").joined() == "東京の天気を調べてメモに書いて")
    expect(words("查一下东京的天气然后打开备忘录").count >= 6)
    expect(words("เปิดปฏิทินและดูสภาพอากาศ").count >= 4)
    expect(words("मौसम देखो और नोट लिखो") == ["मौसम", "देखो", "और", "नोट", "लिखो"])
  }

  private func split(
    _ req: String, _ ndjson: String, apps: [String] = ["Calendar", "Notes", "Safari"],
    aliases: [String: String] = [:], done: Set<Int> = [],
    detector: JobDateDetector? = nil
  ) -> JobPlanOutcome {
    var p = JobLineParser(request: req, timeZone: tz)
    _ = p.feed(ndjson + "\n{\"end\":true}\n")
    guard case .valid(let jobs) = p.finish() else { fatalError("Parse failed for \(req)") }
    return JobPlanValidator.validate(
      jobs, request: req, now: now, timeZone: tz, installedApps: apps, appAliases: aliases,
      done: done, dateDetector: detector ?? noDates)
  }

  private func gapAbsorptionAndLongGapWhole() {
    // Fault 1: short gap (<=4 words) attaches to job AFTER it; long gap (>4) -> .whole.
    let req = "Open Calendar and then please open Notes"
    guard case .jobs(let jobs) = split(req, """
      {"id":1,"w":"1-2","t":"openApp","app":"Calendar"}
      {"id":2,"w":"6-7","t":"openApp","app":"Notes"}
      """) else { fatalError("Short gap should absorb") }
    expect(jobs[1].job.words == "and then please open Notes")

    let big = "Open Calendar one two three four five open Notes"
    guard case .whole = split(big, """
      {"id":1,"w":"1-2","t":"openApp","app":"Calendar"}
      {"id":2,"w":"8-9","t":"openApp","app":"Notes"}
      """) else { fatalError("Gap > 4 must become .whole") }
  }

  private func leftoverWordsActionAndConditions() {
    // Fault 2: "open Notes and delete the draft" -> leftover has "delete" -> screen (single screen -> .whole).
    guard case .whole = split("open Notes and delete the draft", """
      {"id":1,"w":"1-6","t":"openApp","app":"Notes"}
      """) else { fatalError("Single repaired screen job should become .whole") }
    guard case .jobs(let j2) = split("open Notes and delete the draft and open Calendar", """
      {"id":1,"w":"1-6","t":"openApp","app":"Notes"}
      {"id":2,"w":"8-9","t":"openApp","app":"Calendar"}
      """) else { fatalError("Expected 2 jobs") }
    expect(j2[0].job.work == .screen && j2[1].job.work == .tool(.openApp("Calendar")))

    // Fault 2: "remind me to pay the rent" stays reminder because "pay the rent" is in its title.
    guard case .jobs(let j3) = split("remind me to pay the rent and open Notes", """
      {"id":1,"w":"1-6","t":"reminder","title":"pay the rent","due":"2026-12-30T09:00"}
      {"id":2,"w":"8-9","t":"openApp","app":"Notes"}
      """), case .tool(.reminder(let title, _, _)) = j3[0].job.work else { fatalError("Reminder must stay tool") }
    expect(title == "pay the rent")

    // Fault 3: test 10 MUST demand .screen for condition inside a job (both via "c" and leftover net).
    guard case .jobs(let j4) = split("only if it rains tomorrow remind me to take an umbrella and open Notes", """
      {"id":1,"w":"1-11","c":"only if it rains tomorrow","t":"reminder","title":"take an umbrella","due":"2026-12-30"}
      {"id":2,"w":"13-14","t":"openApp","app":"Notes"}
      """) else { fatalError("Expected 2 jobs") }
    expect(j4[0].job.work == .screen)
    guard case .jobs(let j5) = split("only if it rains tomorrow remind me to take an umbrella and open Notes", """
      {"id":1,"w":"1-11","t":"reminder","title":"take an umbrella","due":"2026-12-30"}
      {"id":2,"w":"13-14","t":"openApp","app":"Notes"}
      """) else { fatalError("Expected 2 jobs") }
    expect(j5[0].job.work == .screen, "Condition word net must force screen even without 'c'")
  }

  private func duplicateToolMerging() {
    // Fault 4: equal tool call twice merges into first and remaps dependents.
    guard case .jobs(let jobs) = split("open Notes and open Notes and weather Rome", """
      {"id":1,"w":"1-2","t":"openApp","app":"Notes"}
      {"id":2,"w":"4-5","t":"openApp","app":"Notes"}
      {"id":3,"w":"7-8","a":[2],"q":"weather Rome"}
      """) else { fatalError("Expected merged jobs") }
    expect(jobs.count == 2 && jobs[0].id == 1 && jobs[1].job.after == [1])
  }

  private func lookupTokenAndSensitiveRules() {
    // Fault 5: early lookup tokens must come from job's OWN words or year/date.
    let good = PlannedJob(Job(id: 1, words: "weather in Rome", goal: "weather in Rome", work: .lookup(query: "weather Rome 2027")))
    let bad = PlannedJob(Job(id: 1, words: "weather there", goal: "weather in Rome", work: .lookup(query: "weather Rome")))
    expect(JobPlanValidator.isEarlyLookupSafe(good, dateDetector: noDates, now: now, timeZone: tz))
    expect(!JobPlanValidator.isEarlyLookupSafe(bad, dateDetector: noDates, now: now, timeZone: tz))

    // Post-validation: "@" or 4+ non-year digits from another job -> screen.
    guard case .jobs(let jobs) = split("email anna@example.com about 98765 and look up weather", """
      {"id":1,"w":"1-4","k":"screen"}
      {"id":2,"w":"6-8","q":"weather anna@example.com"}
      """) else { fatalError("Expected 2 jobs") }
    expect(jobs[1].job.work == .screen, "Sensitive @ token from another job must become screen")
  }

  private func openAppAliasesAndBlockedResolved() {
    // Fault 6: localized app alias resolves to installed app; blocked check uses RESOLVED name.
    guard case .jobs(let ok) = split("Abre Calendario y busca tiempo", """
      {"id":1,"w":"1-2","t":"openApp","app":"Calendario"}
      {"id":2,"w":"4-5","q":"tiempo"}
      """, apps: ["Calendar"], aliases: ["Calendario": "Calendar"]) else { fatalError("Alias should resolve") }
    expect(ok[0].job.work == .tool(.openApp("Calendar")))

    guard case .jobs(let blocked) = split("Open Konsolen and open Notes", """
      {"id":1,"w":"1-2","t":"openApp","app":"Konsolen"}
      {"id":2,"w":"4-5","t":"openApp","app":"Notes"}
      """, apps: ["Notes", "Terminal"], aliases: ["Konsolen": "Terminal"]) else { fatalError("Expected 2 jobs") }
    expect(blocked[0].preFailed != nil && blocked[1].preFailed == nil)
  }

  private func writeToolLocalProvenance() {
    // Fault 7: name/number standing only in another job's words is rejected (repaired to screen).
    guard case .jobs(let jobs) = split("weather in Berlin and write a note", """
      {"id":1,"w":"1-3","q":"weather Berlin"}
      {"id":2,"w":"5-7","t":"note","title":"Berlin","body":"Berlin"}
      """) else { fatalError("Expected 2 jobs") }
    expect(jobs[1].job.work == .screen, "Title token only in another job must repair to screen")
  }

  private func injectableDateChecks() {
    // Fault 8: past time today -> ask; 12h diff without am/pm tolerated; missing due adopts detector.
    var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
    let tomorrowNine = cal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 9, minute: 0))!
    let tomorrowTen = cal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 10, minute: 0))!
    let fixedDetector: JobDateDetector = { text, _, _ in
      text.contains("tomorrow") ? (tomorrowNine, true, "tomorrow at 9") : nil
    }

    // Past today ("08:00" when now is 10:00) -> ask!
    guard case .jobs(let past) = split("remind me at 08:00 to stretch and open Notes", """
      {"id":1,"w":"1-6","t":"reminder","title":"stretch","due":"2026-12-29T08:00"}
      {"id":2,"w":"8-9","t":"openApp","app":"Notes"}
      """) else { fatalError("Expected 2 jobs") }
    expect(past[0].ask?.contains("already passed today") == true)

    // Detector disagrees (10:00 vs 09:00) -> ask!
    guard case .jobs(let diff) = split("remind me tomorrow at 9 to call and open Notes", """
      {"id":1,"w":"1-7","t":"reminder","title":"call","due":"2026-12-30T10:00"}
      {"id":2,"w":"9-10","t":"openApp","app":"Notes"}
      """, detector: fixedDetector) else { fatalError("Expected 2 jobs") }
    expect(diff[0].ask?.contains("Which date and time") == true)
    _ = tomorrowTen

    // 12h diff without am/pm -> accepted (no question).
    guard case .jobs(let twelve) = split("remind me tomorrow at 9 to call and open Notes", """
      {"id":1,"w":"1-7","t":"reminder","title":"call","due":"2026-12-30T21:00"}
      {"id":2,"w":"9-10","t":"openApp","app":"Notes"}
      """, detector: fixedDetector) else { fatalError("Expected 2 jobs") }
    expect(twelve[0].ask == nil && twelve[0].note == "2026-12-30 21:00")

    // Model omitted due date -> adopts detector's date!
    guard case .jobs(let adopted) = split("remind me tomorrow at 9 to call and open Notes", """
      {"id":1,"w":"1-7","t":"reminder","title":"call"}
      {"id":2,"w":"9-10","t":"openApp","app":"Notes"}
      """, detector: fixedDetector) else { fatalError("Expected 2 jobs") }
    if case .tool(.reminder(_, let d, let hasTime)) = adopted[0].job.work {
      expect(d == tomorrowNine && hasTime)
    } else { fatalError("Should adopt detector date") }
  }

  private func validateAnswerChecksFinishedJob() {
    // Fault 9: note with missing {{2}} after answer must repair to screen, never keep dangling need.
    let orig = PlannedJob(Job(id: 3, words: "write note", goal: "write note", needs: [2], work: .screen), ask: "Title?")
    let res = JobPlanValidator.validateAnswer(
      "{\"id\":3,\"w\":\"1-3\",\"t\":\"note\",\"title\":\"Trip\",\"body\":\"no placeholder\"}",
      for: orig, answer: "Trip", now: now, timeZone: tz, dateDetector: noDates)
    guard case .success(let finished) = res else { fatalError("Expected validated answer") }
    expect(finished.job.needs == [2] && finished.job.work == .screen)
  }

  private func riskSchedulingSkipsWriteTools() async {
    // Fault 21: "remind me to pay rent" is a write tool, NOT a risky screen job -> starts immediately!
    let tool = FakeJobLane("tool"), lookup = FakeJobLane("lookup"), page = FakeJobLane("page"), screen = FakeJobLane("screen")
    let conductor = Conductor(toolLane: tool, lookupLane: lookup, pageLane: page, screenLane: screen)
    let task = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "find flight", goal: "find flight", work: .lookup(query: "flight"))),
        PlannedJob(Job(id: 2, words: "remind me to pay rent", goal: "remind me to pay rent", work: .tool(.reminder(title: "pay rent", due: nil, hasTime: false)))),
      ])
    }
    await lookup.waitForStart(1)
    await tool.waitForStart(2)
    lookup.finish(1, with: .done(text: "EUR 99", proof: "api"))
    tool.finish(2, with: .done(text: "saved", proof: "read back"))
    let snap = await task.value
    expect(snap.isFinished)
  }
}
