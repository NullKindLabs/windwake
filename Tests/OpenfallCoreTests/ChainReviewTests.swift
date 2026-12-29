import Foundation
@testable import OpenfallCore

/// What a review of the chains found, so that it stays right.
@MainActor struct ChainReviewTests {
  private let zone = TimeZone(identifier: "Europe/Berlin")!
  /// A Wednesday.
  private var now: Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar.date(from: DateComponents(year: 2027, month: 3, day: 10, hour: 10))!
  }
  private func plan(
    _ request: String, _ lines: String, done: Set<Int> = [], existing: [PlannedJob] = [], detector: @escaping JobDateDetector = { _, _, _ in nil }
  ) -> [PlannedJob]? {
    var parser = JobLineParser(request: request, timeZone: zone)
    _ = parser.feed(lines + "\n{\"end\":true}\n")
    guard case .valid(let jobs) = parser.finish(),
      case .jobs(let checked) = JobPlanValidator.validate(
        jobs, request: request, now: now, timeZone: zone, installedApps: ["Notes", "Mail"], done: done, existing: existing,
        dateDetector: detector)
    else { return nil }
    return checked
  }
  private func first(_ request: String, _ line: String) -> PlannedJob? {
    var parser = JobLineParser(request: request, timeZone: zone)
    return parser.feed(line + "\n").jobs.first
  }

  func privateNumbersAreNeverLookedUp() {
    let jobs = plan("note my PIN 4829 and find the weather in Rome", """
      {"id":1,"w":"1-4","q":"PIN 4829"}
      {"id":2,"w":"5-10","q":"weather in Rome"}
      """)
    expect(jobs?[0].job.work == .screen, "\(String(describing: jobs))")
    expect(jobs?[1].job.work == .lookup(query: "weather in Rome"))
    for number in ["4829", "2027", "123"] {
      let words = "my PIN \(number) and find weather in Rome"
      let secret = first(words, #"{"id":1,"w":"1-8","q":"PIN \#(number)"}"#)!
      expect(!JobPlanValidator.isEarlyLookupSafe(secret, now: now, timeZone: zone), number)
      expect(JobPlanValidator.searchableGoal(words, words: words, query: "weather in Rome") == nil, number)
    }
    expect(JobPlanValidator.searchableGoal(
      "find weather in Rome without wind", words: "find weather in Rome without wind", query: "weather in Rome") != nil)
    let early = first("find 48291 and find the weather in Rome", #"{"id":1,"w":"1-2","q":"48291"}"#)!
    expect(!JobPlanValidator.isEarlyLookupSafe(early, now: now, timeZone: zone))
    let year = first("find the weather in Rome in 2027", #"{"id":1,"w":"1-7","q":"weather in Rome 2027"}"#)!
    expect(JobPlanValidator.isEarlyLookupSafe(year, now: now, timeZone: zone))
  }

  /// Said for a note, found in a search: whichever job it turns up in.
  func secretsStayWhereverTheyTurnUp() {
    let pin = "Note my PIN 2027 and find the weather in Rome"
    let year = first(pin, #"{"id":2,"w":"5-10","q":"weather in Rome 2027"}"#)!
    expect(!JobPlanValidator.isEarlyLookupSafe(year, request: pin, now: now, timeZone: zone))
    expect(plan(pin, """
      {"id":1,"w":"1-4","t":"note","title":"PIN","body":"2027"}
      {"id":2,"w":"5-10","q":"weather in Rome 2027"}
      """)?[1].job.work == .screen)
    // Its number came along with the words of the search.
    let along = "Note my PIN 2027 and find the weather in Rome"
    let loose = #"{"id":2,"w":"4-10","q":"weather in Rome"}"#
    expect(!JobPlanValidator.isEarlyLookupSafe(first(along, loose)!, request: along, now: now, timeZone: zone))
    let kept = plan(along, "{\"id\":1,\"w\":\"1-3\",\"t\":\"note\",\"title\":\"PIN\",\"body\":\"PIN\"}\n" + loose)
    expect(kept?[1].job.work == .lookup(query: "weather in Rome") && kept?[1].job.goal == "weather in Rome", "\(String(describing: kept))")
    for request in ["Note my password is banana and find the weather in Rome", "Note banana is my password and find the weather in Rome"] {
      expect(JobPlanValidator.isSecret("weather in Rome banana", in: request), request)
      expect(!JobPlanValidator.isSecret("weather in Rome", in: request), request)
    }
    expect(JobPlanValidator.isSecret("Banane Wetter", in: "Notiere mein Passwort ist Banane und finde das Wetter in Rom"))
    expect(JobPlanValidator.isSecret("banane", in: "Note que mon mot de passe est banane et trouve la météo"))
    expect(!JobPlanValidator.isSecret("area code of Prague", in: "Find the area code of Prague and open Notes"))
    expect(!JobPlanValidator.isSecret("weather in Rome 2027", in: "Find the weather in Rome in 2027 and open Notes"))
  }

  func nothingStartsEarlyUnderACondition() {
    expect(!JobPlanValidator.mayStartEarly("If it rains open Notes and find a museum in Rome"))
    expect(JobPlanValidator.mayStartEarly("Open Notes and find a museum in Rome"))
    let said = first("Open Notes and go on", #"{"id":1,"w":"1-2","t":"openApp","app":"Notes"}"#)!
    expect(JobPlanValidator.isEarlyOpenAppSafe(said, installedApps: ["Notes", "Mail"]) == "Notes")
    let guessed = first("Open it and go on", #"{"id":1,"w":"1-2","t":"openApp","app":"Mail"}"#)!
    expect(JobPlanValidator.isEarlyOpenAppSafe(guessed, installedApps: ["Notes", "Mail"]) == nil)
  }

  func whatIsDoneIsNotDoneAgain() {
    let request = "Open Notes and find the weather in Rome and remind me tomorrow at 9 to pack"
    let jobs = plan(request, """
      {"id":1,"w":"1-2","t":"openApp","app":"Notes"}
      {"id":2,"w":"3-8","q":"weather in Rome"}
      {"id":3,"w":"9-16","a":[1],"t":"reminder","title":"pack","due":"2027-03-11T09:00"}
      """, done: [1, 2])
    expect(jobs?.map(\.id) == [2, 3], "\(String(describing: jobs))")
    expect(jobs?.last?.job.after == [])
    // A word more does not make it new, and new work beside it is not lost.
    let more = plan(request, """
      {"id":1,"w":"1-3","t":"openApp","app":"Notes"}
      {"id":2,"w":"4-8","q":"weather in Rome"}
      {"id":3,"w":"9-16","t":"reminder","title":"pack","due":"2027-03-11T09:00"}
      """, done: [1, 2])
    expect(more?.map(\.id) == [2, 3], "\(String(describing: more))")
    let beside = plan("Open Notes and scroll down and find the weather in Rome", """
      {"id":1,"w":"1-5","t":"openApp","app":"Notes"}
      {"id":2,"w":"6-11","q":"weather in Rome"}
      """, done: [1, 2])
    let screen = plan("Open Notes and make a list and find the weather in Rome", """
      {"id":1,"w":"1-6","k":"screen"}
      {"id":2,"w":"7-12","q":"weather in Rome"}
      """, done: [1, 2])
    expect(screen?.first?.job.words == "and make a list" && screen?.first?.job.goal == "and make a list", "\(String(describing: screen))")
    let now = plan("Open Notes now and find the weather in Rome", """
      {"id":1,"w":"1-3","t":"openApp","app":"Notes"}
      {"id":2,"w":"4-9","q":"weather in Rome"}
      """, done: [1, 2])
    expect(now?.map(\.id) == [2], "\(String(describing: now))")
    expect(beside?.first?.job.work == .screen && beside?.first?.job.goal.contains("scroll down") == true && beside?.first?.job.goal.contains("Notes") == false, "\(String(describing: beside))")
  }

  func forgottenWorkGoesToTheScreen() {
    let request = "Remind me tomorrow at 9 to pack and play music and find the weather in Rome"
    let jobs = plan(request, """
      {"id":1,"w":"1-7","t":"reminder","title":"pack","due":"2027-03-11T09:00"}
      {"id":2,"w":"11-16","q":"weather in Rome"}
      """)
    expect(jobs?.contains { $0.job.work == .screen && $0.job.goal.contains("music") } == true, "\(String(describing: jobs))")
    // The other jobs stay what they were.
    expect(jobs?.count == 3 && jobs?.contains { $0.id == 2 && $0.job.work == .lookup(query: "weather in Rome") } == true, "\(String(describing: jobs))")
    let polite = plan("Remind me tomorrow at 9 to pack and please find the weather in Rome", """
      {"id":1,"w":"1-7","t":"reminder","title":"pack","due":"2027-03-11T09:00"}
      {"id":2,"w":"10-14","q":"weather in Rome"}
      """)
    // Its number is free, also among the jobs that are there already.
    let one = Job(id: 3, words: "Open Mail", goal: "Open Mail", work: .tool(.openApp("Mail")))
    let more = plan("Open Mail and play music and find the weather in Rome", """
      {"id":2,"w":"6-11","q":"weather in Rome"}
      """, done: [1, 2], existing: [PlannedJob(one, wordIndices: [1, 2])])
    expect(more.map { Set($0.map(\.id)) } == [2, 4], "\(String(describing: more))")
    expect(polite?.last?.job.work == .lookup(query: "weather in Rome"), "\(String(describing: polite))")
  }

  func aSaidTimeIsKept() {
    let jobs = plan("Remind me tomorrow at 9 am to pack and find the weather in Rome", """
      {"id":1,"w":"1-8","t":"reminder","title":"pack","due":"2027-03-11"}
      {"id":2,"w":"9-14","q":"weather in Rome"}
      """, detector: { [now] text, _, _ in
        text.contains("9 am") ? (now.addingTimeInterval(23 * 3600), true, "tomorrow at 9 am") : nil
      })
    guard case .tool(.reminder(_, let due?, let hasTime)) = jobs?[0].job.work else { fatalError("\(String(describing: jobs))") }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    expect(hasTime && calendar.component(.hour, from: due) == 9, "\(due)")
  }

  func arrivingNeedsThePlaceItself() {
    func page(_ address: String, title: String) -> ScreenState {
      ScreenState(
        app: "Brave Browser", window: title, isBrowser: true,
        lines: [.control(ScreenControl(id: 1, kind: .field, label: "Address", value: address, isAddressBar: true))])
    }
    let wanted = StepExpectation(app: nil, host: "example.com", control: nil)
    expect(wanted.matchesArrival(on: page("example.com/a", title: "A")))
    expect(wanted.matchesArrival(on: page("https://www.example.com/a", title: "A")))
    expect(!wanted.matchesArrival(on: page("other.org/a", title: "example.com is great")))
    expect(!wanted.matchesArrival(on: page("notexample.com", title: "example.com")))
    expect(!wanted.matchesArrival(on: page("http://localhost/example.com", title: "A")))
    expect(StepExpectation(app: nil, host: nil, control: "Save").isEmpty)
  }

  func whatMayHaveHappenedIsNotTriedAgain() async throws {
    struct Lost: Error, LocalizedError, MayHaveHappened { var errorDescription: String? { "No answer." } }
    let world = AgentTestWorld(app: "Mail", page: "mail")
    world.failure = Lost()
    world.failingStep = .click(10)
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: false) }
    loop.beginChain(goal: "Send")
    let click = #"{"do":"click","id":10}"#
    let ending = await loop.runPart(
      ChainPart(id: 1, goal: "Send email", words: "send email", granted: ["Mail"]),
      brain: AgentScriptedBrain(replies: [click, click, #"{"do":"scroll","direction":"down"}"#, #"{"do":"answer","text":"Sent."}"#]))
    expect(world.attempted.filter { $0 == .click(10) }.count == 1, "\(world.attempted)")
    guard case .unsure = ending else { fatalError("\(ending)") }
    expect(loop.partHadSideEffect)
    loop.endChain("", isDone: false)
  }

  func onePartAtATimeAndQuestionsInBetween() async throws {
    let loop = AgentLoop(world: AgentTestWorld(app: "Notes", page: "notes"))
    loop.beginChain(goal: "Two things")
    let gate = AgentCancelAwareBrain(replies: ["{}"], delay: .seconds(5))
    let running = Task { await loop.runPart(ChainPart(id: 1, goal: "One", granted: ["Notes"]), brain: gate) }
    while !loop.isPartRunning { await Task.yield() }
    let second = await loop.runPart(ChainPart(id: 2, goal: "Two", granted: ["Notes"]), brain: gate)
    expect(second == .stopped && loop.isPartRunning)
    expect(await loop.askBetweenParts("Which?", within: .seconds(5)) == nil, "not while a part runs")
    running.cancel()
    expect(await running.value == .stopped)
    expect(!loop.isPartRunning)
    expect(await loop.askBetweenParts("Which?", within: .milliseconds(20)) == nil)
    expect(loop.state == .thinking && loop.isInChain)
    let asked = Task { await loop.askBetweenParts("Which?", within: .seconds(5)) }
    while loop.pendingQuestionID == nil { await Task.yield() }
    loop.answer("The blue one")
    expect(await asked.value == "The blue one")
    loop.noteModelCall(.split, seconds: 1, tokens: 7)
    let tokens = loop.tokens
    loop.endChain("Done.", isDone: true)
    expect(loop.tokens == tokens && loop.timingSummary.contains("split"))
  }

  func moreWordsChangeOnlyWhatTheyMean() {
    let old = "Find the weather in Rome and find the time in Tokyo"
    let existing = plan(old, """
      {"id":1,"w":"1-5","q":"weather in Rome"}
      {"id":2,"w":"6-11","q":"time in Tokyo"}
      """)!
    let known = Set(1...11), all = old + ". no not Rome but Oslo and note both"
    func follow(_ reply: String) -> JobFollowUp? {
      JobFollowUp(reply, request: all, known: known, existing: existing, now: now, timeZone: zone, installedApps: ["Notes"])
    }
    let change = follow("""
      {"drop":[1]}
      {"id":3,"w":"1-4,16","g":"Find the weather in Oslo","q":"weather in Oslo"}
      {"id":4,"w":"17-19","g":"note the weather in Oslo and the time in Tokyo","n":[2,3],"t":"note","title":"Oslo and Tokyo","body":"{{3}} {{2}}"}
      {"end":true}
      """)
    expect(change?.saysDropped == true && follow("""
      {"id":3,"w":"1-4,16-19","g":"Find the weather in Oslo","q":"weather in Oslo"}
      {"end":true}
      """)?.saysDropped == false)
    expect(change?.dropped == [1] && change?.added.map(\.id) == [3, 4], "\(String(describing: change))")
    expect(change?.added.first?.job.work == .lookup(query: "weather in Oslo"), "\(String(describing: change))")
    expect(change?.added.last?.job.needs == [2, 3])
    // Only the search came back, and not the note that needs it.
    let note = PlannedJob(Job(id: 7, words: "note it", goal: "note it", needs: [1], work: .tool(.note(title: "Rome", body: "{{1}}"))))
    let less = JobFollowUp("""
      {"drop":[1,7]}
      {"id":8,"w":"1-4,16-19","g":"Find the weather in Oslo","q":"weather in Oslo"}
      {"end":true}
      """, request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
    // Two notes went and one came back.
    let twin = PlannedJob(Job(id: 9, words: "note it", goal: "note it too", needs: [1], work: .tool(.note(title: "Rome 2", body: "{{1}}"))))
    let sorted = JobFollowUp("""
      {"drop":[1,7,9]}
      {"id":10,"w":"1-4,16","g":"Find the weather in Oslo","q":"weather in Oslo"}
      {"id":11,"w":"17-19","n":[10],"t":"note","title":"Oslo","body":"{{10}}"}
      {"end":true}
      """, request: all, known: known, existing: existing + [note, twin], now: now, timeZone: zone)
    expect(sorted?.forgotten(of: existing + [note, twin]).map(\.id) == [9], "\(String(describing: sorted))")
    // The note was there before it could be dropped: that one is changed, and the search still runs.
    let changed = sorted?.changing([(note.job, "done")], of: existing + [note], text: "Oslo", words: all, nextID: 12) ?? []
    expect(changed.map(\.id) == [10, 11] && changed[0].job.work == .lookup(query: "weather in Oslo") && changed[1].job.work == .screen
      && changed[1].job.needs == [10] && changed[1].job.goal.contains("note it (done)"), "\(changed)")
    let undone = JobFollowUp("{\"drop\":[7],\"end\":true}", request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
      ?? JobFollowUp("{\"drop\":[7]}\n{\"end\":true}", request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
    expect(undone?.changing([(note.job, "done")], of: existing + [note, twin], text: "no note", words: all, nextID: 12)?.map(\.id) == [12])
    // The rest makes no sense, but that something goes is certain.
    let broken = "{\"drop\":[1,7]}\n{\"id\":8,\"w\":\"17-19\",\"n\":[1],\"t\":\"note\",\"title\":\"Oslo\",\"body\":\"{{1}}\"}\n{\"end\":true}"
    expect(JobFollowUp.takesAway(broken) && !JobFollowUp.takesAway("{\"drop\":[]}\n{\"end\":true}"))
    expect(JobFollowUp(broken, request: all, known: known, existing: existing + [note], now: now, timeZone: zone) == nil)
    // Two go and nothing comes: that has to be said.
    let both = JobFollowUp("{\"drop\":[1,7]}\n{\"end\":true}", request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
    expect(both?.forgotten(of: existing + [note]).map(\.id) == [1, 7], "\(String(describing: both))")
    let none = JobFollowUp("{\"gone\":[1,7]}\n{\"end\":true}", request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
    expect(none?.dropped == [1, 7] && none?.saysDropped == true && none?.forgotten(of: existing + [note]).isEmpty == true, "\(String(describing: none))")
    // Two notes were there already and one comes: nobody knows which of them it is.
    expect(sorted?.changing([(note.job, "done"), (twin.job, "done")], of: existing + [note, twin], text: "Oslo", words: all, nextID: 12) == nil)
    // The note becomes something for the screen, and another note is new.
    let mixed = JobFollowUp("""
      {"drop":[7]}
      {"id":10,"w":"12-16","g":"send the note to all","k":"screen"}
      {"id":11,"w":"17-19","t":"note","title":"Milk","body":"milk"}
      {"end":true}
      """, request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
    expect(mixed?.added.count == 2 && mixed?.changing([(note.job, "done")], of: existing + [note], text: "Oslo", words: all, nextID: 12) == nil, "\(String(describing: mixed))")
    // Unless the other one is not wanted any more.
    let one = JobFollowUp("""
      {"drop":[1,7]}
      {"gone":[9]}
      {"id":10,"w":"1-4,16","g":"Find the weather in Oslo","q":"weather in Oslo"}
      {"id":11,"w":"17-19","n":[10],"t":"note","title":"Oslo","body":"{{10}}"}
      {"end":true}
      """, request: all, known: known, existing: existing + [note, twin], now: now, timeZone: zone)
    let edits = one?.changing([(note.job, "done"), (twin.job, "done")], of: existing + [note, twin], text: "Oslo", words: all, nextID: 12) ?? []
    expect(edits.map(\.id) == [10, 11, 12] && edits[1].job.goal.contains("note it (done)") && edits[2].job.goal.contains("note it too (done)"), "\(edits)")
    let wanted = JobFollowUp("""
      {"drop":[1,7]}
      {"gone":[7]}
      {"id":8,"w":"1-4,16","g":"Find the weather in Oslo","q":"weather in Oslo"}
      {"end":true}
      """, request: all, known: known, existing: existing + [note], now: now, timeZone: zone)
    expect(wanted?.forgotten(of: existing + [note]).isEmpty == true, "\(String(describing: wanted))")
    expect(less?.forgotten(of: existing + [note]).map(\.id) == [7] && change?.forgotten(of: existing + [note]).isEmpty == true, "\(String(describing: less))")
    // The note comes back with the very words it had; a job that stays is not taken twice.
    let again = "Find the weather in Rome and note it and open Mail"
    let had = plan(again, """
      {"id":1,"w":"1-5","q":"weather in Rome"}
      {"id":2,"w":"6-8","g":"note the weather in Rome","n":[1],"t":"note","title":"Rome weather","body":"{{1}}"}
      {"id":3,"w":"9-11","t":"openApp","app":"Mail"}
      """)!
    let back = JobFollowUp("""
      {"drop":[1,2]}
      {"id":4,"w":"12-16","q":"weather in Oslo"}
      {"id":5,"w":"6-8","g":"note the weather in Oslo","n":[4],"t":"note","title":"Oslo weather","body":"{{4}}"}
      {"id":6,"w":"9-11","t":"openApp","app":"Mail"}
      {"end":true}
      """, request: again + ". I meant Oslo not Rome", known: Set(1...11), existing: had, now: now, timeZone: zone,
      installedApps: ["Mail"], dateDetector: { _, _, _ in nil })
    expect(back?.added.map(\.id) == [4, 5] && back?.forgotten(of: had).isEmpty == true, "\(String(describing: back))")
    expect(follow("{\"drop\":[2]}\n{\"end\":true}")?.dropped == [2])
    expect(follow("{\"drop\":[9]}\n{\"end\":true}") == nil, "unknown job")
    expect(follow("{\"id\":2,\"w\":\"12-19\",\"k\":\"screen\"}\n{\"end\":true}") == nil, "taken id")
    expect(follow("Sure!") == nil)
    expect(follow("{\"end\":true}") == nil, "nothing understood")
  }

  func whatStandsBesideAPasswordIsAskedAbout() {
    let page = ScreenState(
      app: "Page", window: "Page", isBrowser: true,
      lines: [.control(ScreenControl(id: 1, kind: .field, label: "Search", isSearch: true)), .control(ScreenControl(id: 2, kind: .field, label: "To"))])
    func asks(_ step: AgentStep, _ request: String, said: [String] = [], everyday: Bool = false) -> Bool {
      if case .confirm = AgentPolicy.decide(
        step, on: page, goal: request, granted: ["Page"], approvals: Approvals(everyday: everyday, serious: true), said: said) { true } else { false }
    }
    let secret = "Check whether my password banana has appeared in a breach"
    for everyday in [true, false] {
      expect(asks(.search("password banana breach"), secret, everyday: everyday))
      expect(asks(.type(id: 1, text: "banana breach", submit: false), secret, everyday: everyday))
      expect(asks(.url(URL(string: "https://www.google.com/search?q=banana+breach")!), secret, everyday: everyday))
    }
    expect(!asks(.search("password breach check"), secret))
    for (password, request) in [
      ("river-cloud-47", "Open Google results for my password river-cloud-47 and remind me tomorrow to change it"),
      ("blue_sky", "look up my password blue_sky"), ("Tr0ub4dor&3", "look up my password Tr0ub4dor&3 please"),
      ("banana", "My password for Gmail is banana, check whether it has leaked and remind me to change it"),
      ("banana", "My password is banana, is it safe? Remind me tomorrow to change it."), ("banana", "My password is banana. Check if it is safe"),
      ("banana", "My password for Gmail is banana, is it safe? Search for banana in leaked passwords"), ("banana", "Is my password banana safe"), ("banana", "My password is is banana. Search for banana in leaked passwords"), ("banana", "look up my password banana, is it safe"),
      ("banana", "Mein Passwort für Gmail ist banana, prüfe ob es sicher ist"), ("banana", "Note my password is banana and search for banana in leaked passwords"),
    ] {
      var address = URLComponents(string: "https://www.google.com/search")!
      address.queryItems = [URLQueryItem(name: "q", value: password)]
      expect(asks(.url(address.url!), request) && asks(.search(password + " leaked"), request), request)
      expect(JobPlanValidator.isSecret(password, in: request), request)
    }
    for (query, request) in [
      ("Gmail password not working", "My password for Gmail is not working, find out why"), ("is my password for Gmail safe", "Find out if my password for Gmail is safe"),
    ] { expect(!asks(.search(query), request), query) }
    // Also when no app is part of the task yet.
    for everyday in [true, false] {
      for step in [AgentStep.search("password banana breach"), .url(URL(string: "https://www.google.com/search?q=banana")!)] {
        guard case .confirm(let why) = AgentPolicy.decide(
          step, on: ScreenState(app: "", window: "", lines: []), goal: secret, granted: [], approvals: Approvals(everyday: everyday, serious: true)),
          why.contains("password")
        else { fatalError("\(step)") }
      }
    }
    for (address, isTool) in [("https://www.google.com/search?q=banana", false), ("https://www.google.com/search?q=results", true)] {
      let jobs = plan("Open Google results for my password banana and remind me tomorrow to change it", """
        {"id":1,"w":"1-7","t":"openAddress","url":"\(address)"}
        {"id":2,"w":"8-14","t":"reminder","title":"change it","due":"2027-03-11"}
        """)
      expect(jobs.map { $0[0].job.work != .screen } == isTool, "\(address) \(String(describing: jobs))")
    }
    expect(asks(.search("banana breach"), "look for banana", said: ["My password is banana. look for it"]), "said in another part")
    expect(asks(.search("4821 meaning"), "my PIN is 4821, what does it mean"))
    expect(asks(.search("banana"), "banana is my password, is that good"))
    for (query, request) in [
      ("reset password example.com", "How do I reset my password for example.com"), ("wifi password change", "What is my wifi password and how do I change it"),
      ("password reset github", "Find how a password reset works on GitHub"), ("flights 14 March", "Change my password and find flights on 14 March to Lisbon and back again"),
      ("weather Rome", "Find the code of conduct and the weather in Rome"), ("best password manager 2027", "Find the best password manager"),
    ] { expect(!asks(.search(query), request), query) }
  }

  func hiddenPagesOnlyRead() {
    var rules = Approvals(everyday: false, serious: true)
    rules.onlyReads = true
    func asks(_ step: AgentStep, _ kind: ScreenControl.Kind, _ label: String, text: String = "") -> Bool {
      let screen = ScreenState(
        app: "Page", window: "Page", isBrowser: true, lines: [.control(ScreenControl(id: 1, kind: kind, label: label)), .text(text)])
      if case .confirm = AgentPolicy.decide(step, on: screen, goal: "find a train", granted: ["Page"], approvals: rules) { return true }
      return false
    }
    for label in ["Save", "Accept", "Agree", "Subscribe", "Book now", "Follow"] { expect(asks(.click(1), .button, label), label) }
    for label in ["Next page", "Show more", "1 February", "Clear", "Economy"] { expect(!asks(.click(1), .button, label), label) }
    expect(!asks(.click(1), .button, "Accept all", text: "We use cookies on this site"))
    expect(!asks(.click(1), .button, "Accept", text: "Before you go on: cookies"))
    expect(asks(.click(1), .link, "Delete all my saved items"))
    for label in ["Subscribe to our weekly newsletter", "Share this report with everyone", "Cancel my booking at once please"] {
      expect(asks(.click(1), .link, label), label)
    }
    for label in ["Click here to unsubscribe from all emails", "Please tap here to delete your account", "Click here to permanently delete your account",
      "If you wish to unsubscribe from these emails"] { expect(asks(.click(1), .link, label), label) }
    for label in ["Click here to read the whole story", "Here to stay: how trains came back"] { expect(!asks(.click(1), .link, label), label) }
    for kind in [ScreenControl.Kind.link, .button] {
      for label in ["Cancel booking", "Revoke access", "Deactivate"] { expect(asks(.click(1), kind, label), label) }
      expect(!asks(.click(1), kind, "Cancel"), "closes only")
    }
    expect(asks(.click(1), .link, "Manage or cancel this reservation"))
    expect(!asks(.click(1), .link, "How to cancel a booking"))
    for (label, isAsked) in [("Cancel booking", true), ("Show more", false)] {
      let focused = ScreenState(
        app: "Page", window: "Page", isBrowser: true, lines: [.control(ScreenControl(id: 1, kind: .button, label: label, isFocused: true))])
      let verdict = AgentPolicy.decide(.press(.enter), on: focused, goal: "find a train", granted: ["Page"], approvals: rules)
      if case .confirm = verdict { expect(isAsked, label) } else { expect(!isAsked, label) }
    }
    for label in ["Book a train to Prague today", "Start of the new season today"] { expect(!asks(.click(1), .link, label), label) }
    expect(!asks(.click(1), .link, "Order of the Phoenix, all you need to know"))
    // The word at the end of the page is not the notice.
    let far = ScreenState(
      app: "Page", window: "Page", isBrowser: true,
      lines: [.control(ScreenControl(id: 1, kind: .button, label: "Accept")), .text("The offer")]
        + (0..<8).map { .text("Line \($0)") } + [.control(ScreenControl(id: 2, kind: .link, label: "Cookie settings")), .text("Cookie settings")])
    // Two of the same name: only the one at the notice is part of it.
    let two = ScreenState(
      app: "Page", window: "Page", isBrowser: true,
      lines: [.control(ScreenControl(id: 1, kind: .button, label: "Accept"))] + (0..<8).map { .text("Line \($0)") }
        + [.text("We use cookies"), .control(ScreenControl(id: 2, kind: .button, label: "Accept"))])
    func verdict(_ id: Int) -> Bool {
      if case .confirm = AgentPolicy.decide(.click(id), on: two, goal: "find a train", granted: ["Page"], approvals: rules) { true } else { false }
    }
    expect(verdict(1) && !verdict(2))
    if case .confirm = AgentPolicy.decide(.click(1), on: far, goal: "find a train", granted: ["Page"], approvals: rules) {} else { fatalError("accepts an offer") }
    expect(asks(.type(id: 1, text: "a", submit: false), .field, "Your email"))
    expect(asks(.type(id: 1, text: "a", submit: false), .area, "Write something"))
    expect(!asks(.type(id: 1, text: "Prague", submit: false), .field, "To"))
  }

  /// A lookup that began early is not taken for the work that the checked plan has under its number.
  func earlyWorkCountsOnlyForItself() {
    let lookup = PlannedJob(Job(id: 1, words: "a", goal: "a", work: .lookup(query: "a")))
    var early = JobLedger([lookup])
    _ = early.markRunning(1)
    _ = early.markDone(1, text: "x", proof: "p")
    let screen = PlannedJob(Job(id: 1, words: "a b", goal: "a b", work: .screen))
    expect(ConductorRules.rebuildValidatedLedger([screen], from: early).state(for: 1) == .waiting)
    if case .done = ConductorRules.rebuildValidatedLedger([lookup], from: early).state(for: 1) {} else { fatalError("lost") }
    func state(_ goal: String) -> JobState? {
      ConductorRules.rebuildValidatedLedger([PlannedJob(Job(id: 1, words: goal, goal: goal, work: .lookup(query: "a")))], from: early).state(for: 1)
    }
    expect(state("a (leave out prices)") == .waiting, "a limit that came later")
    expect(state("a (now)") == .waiting && state("a (without a)") == .waiting)
    if case .done = state("and a please") {} else { fatalError("looked up again for nothing") }
  }

  /// "No, not that one" while the page still waited to be opened.
  func aCorrectionStopsTheFirstPage() async {
    let world = AgentTestWorld(app: "Notes", page: "notes")
    let loop = AgentLoop(world: world)
    loop.start(
      goal: "Open example.com", granted: ["Notes"], brain: AgentScriptedBrain(replies: [#"{"do":"answer","text":"Fine."}"#, #"{"do":"answer","text":"Fine."}"#]),
      opening: KnownSite(url: URL(string: "https://example.com/")!, title: "Example", visits: 3), isHeld: true)
    try? await Task.sleep(for: .milliseconds(20))
    _ = loop.steer("No, do not open that", kind: .correction, id: UUID())
    loop.releaseActions()
    while loop.state.isActive { try? await Task.sleep(for: .milliseconds(2)) }
    expect(world.attempted.isEmpty && loop.openedAddresses.isEmpty, "\(world.attempted)")
  }

  /// Cancelled before it had begun: what comes under its number afterwards is a job like any other.
  func aTakenNumberCountsForItsNewJob() async {
    let search = FakeJobLane("lookup"), screen = FakeJobLane("screen"), other = FakeJobLane("other")
    let conductor = Conductor(toolLane: other, lookupLane: search, pageLane: other, screenLane: screen)
    let (stream, feed) = AsyncThrowingStream<Data, Error>.makeStream()
    let request = "find the weather in Rome and buy a ticket to Rome and find the time in Tokyo"
    // The first line and the rest come in one piece, so the early search has had no turn yet.
    feed.yield(Data("""
      {"id":1,"w":"1-5","q":"weather in Rome"}
      {"id":2,"w":"6-11","k":"screen"}
      {"id":3,"w":"12-17","q":"time in Tokyo"}
      {"end":true}

      """.utf8))
    feed.finish()
    conductor.onSplit = { _ in true }
    let run = Task { await conductor.runStreaming(request: request, stream: stream, now: self.now, timeZone: self.zone, dateDetector: { _, _, _ in nil }) }
    for id in [1, 3] { await search.waitForStart(id); search.finish(id, with: .done(text: "x", proof: "p")) }
    await screen.waitForStart(2)
    screen.finish(2, with: .done(text: "x", proof: "p"))
    guard case .completed(let end) = await run.value else { fatalError() }
    expect(end.isFinished && end.hasDone, "\(end.report)")
    expect(conductor.writing.isEmpty)
  }

  func whatNeedsADroppedJobIsNamed() async {
    let lane = FakeJobLane("all")
    let conductor = Conductor(toolLane: lane, lookupLane: lane, pageLane: lane, screenLane: lane)
    let run = Task {
      await conductor.run([
        PlannedJob(Job(id: 1, words: "a", goal: "a", work: .lookup(query: "a"))),
        PlannedJob(Job(id: 2, words: "b", goal: "b", needs: [1], work: .tool(.note(title: "b", body: "{{1}}")))),
        PlannedJob(Job(id: 3, words: "c", goal: "c", needs: [2], work: .screen)),
      ])
    }
    await lane.waitForStart(1)
    expect(conductor.dependents(of: [1]) == [2, 3] && conductor.dependents(of: [1, 2, 3]).isEmpty)
    _ = conductor.correct(jobIDs: [1])
    let settling = Task { await conductor.settled([1]) }
    lane.finish(1, with: .done(text: "x", proof: "p"))
    await settling.value
    if case .done = conductor.snapshot.entries[0].state {} else { fatalError("what it did is lost") }
    _ = await run.value
  }

  func pauseOutlivesTheHandover() async {
    let loop = AgentLoop(world: AgentTestWorld(app: "Notes", page: "notes"))
    loop.start(goal: "Two things", granted: ["Notes"], brain: AgentCancelAwareBrain(replies: ["{}"], delay: .seconds(5)), isHeld: true)
    loop.pause("Paused by user.")
    loop.continueAsChain(goal: "Two things")
    expect(loop.isPaused && loop.isInChain)
    let part = Task { await loop.runPart(ChainPart(id: 1, goal: "One", granted: ["Notes"]), brain: AgentScriptedBrain(replies: [#"{"do":"ask","text":"Which?"}"#, #"{"do":"answer","text":"Done."}"#])) }
    for _ in 0..<50 { await Task.yield() }
    expect(loop.pendingQuestionID == nil)
    loop.resume()
    while loop.pendingQuestionID == nil { try? await Task.sleep(for: .milliseconds(2)) }
    expect(loop.leaveUnanswered(id: loop.pendingQuestionID!))
    // What nobody told it is missing, whatever it says.
    expect(await part.value == .unsure("Done."))
    loop.endChain("", isDone: true)
  }

  /// Something was pressed and seen to work, and then the job is taken back.
  func aStoppedPartSaysWhatItMayHaveDone() async {
    let world = AgentTestWorld(app: "Mail", page: "mail")
    let loop = AgentLoop(world: world)
    loop.approvals = { Approvals(everyday: false, serious: false) }
    loop.beginChain(goal: "Send")
    let part = Task {
      await loop.runPart(
        ChainPart(id: 1, goal: "Send email", words: "send email", granted: ["Mail"]),
        brain: SlowSecond(first: #"{"do":"click","id":10}"#))
    }
    while world.performed.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
    try? await Task.sleep(for: .milliseconds(500))
    part.cancel()
    guard case .unsure = await part.value else { fatalError("it was pressed") }
    loop.endChain("", isDone: false)
    // Many apps keep what is typed at once.
    let notes = AgentTestWorld(app: "Notes", page: "notes")
    let writer = AgentLoop(world: notes)
    writer.approvals = { Approvals(everyday: false, serious: false) }
    writer.beginChain(goal: "Write")
    let typing = Task {
      await writer.runPart(
        ChainPart(id: 1, goal: "Write hello in the note", words: "write hello in the note", granted: ["Notes"]),
        brain: SlowSecond(first: #"{"do":"type","name":"Note body","text":"hello"}"#))
    }
    while notes.performed.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
    try? await Task.sleep(for: .milliseconds(500))
    typing.cancel()
    guard case .unsure = await typing.value else { fatalError("it was typed") }
    writer.endChain("", isDone: false)
  }
  private actor SlowSecond: AgentBrain {
    let first: String
    var isFirst = true
    init(first: String) { self.first = first }
    func reply(system: String, user: String) async throws -> (String, tokens: Int) {
      if !isFirst { try await Task.sleep(for: .seconds(30)) }
      isFirst = false
      return (first, 1)
    }
  }

  func theReportBeginsWithWhatFailed() {
    var ledger = JobLedger([
      PlannedJob(Job(id: 1, words: "a", goal: "find a", work: .lookup(query: "a"))),
      PlannedJob(Job(id: 2, words: "b", goal: "send b", work: .screen)),
    ])
    _ = ledger.markRunning(1)
    _ = ledger.markDone(1, text: String(repeating: "long ", count: 60), proof: "p")
    _ = ledger.markFailed(2, reason: "No network.")
    let lines = ledger.snapshot().report.split(separator: "\n")
    expect(lines.count == 2 && lines[0].hasPrefix("Could not send b") && lines[1].count > 250, "\(lines)")
    expect(ledger.snapshot().hasDone)
  }

  func all() async throws {
    privateNumbersAreNeverLookedUp()
    secretsStayWhereverTheyTurnUp()
    nothingStartsEarlyUnderACondition()
    whatIsDoneIsNotDoneAgain()
    forgottenWorkGoesToTheScreen()
    aSaidTimeIsKept()
    arrivingNeedsThePlaceItself()
    try await whatMayHaveHappenedIsNotTriedAgain()
    try await onePartAtATimeAndQuestionsInBetween()
    moreWordsChangeOnlyWhatTheyMean()
    theReportBeginsWithWhatFailed()
    hiddenPagesOnlyRead()
    whatStandsBesideAPasswordIsAskedAbout()
    earlyWorkCountsOnlyForItself()
    await pauseOutlivesTheHandover()
    await aCorrectionStopsTheFirstPage()
    await aStoppedPartSaysWhatItMayHaveDone()
    await aTakenNumberCountsForItsNewJob()
    await whatNeedsADroppedJobIsNamed()
  }
}
