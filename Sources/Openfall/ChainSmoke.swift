#if DEBUG
  import AppKit
  import Foundation
  import OpenfallCore
  import os

  /// `--check-chains`: whole requests with several things in them, from the split to the report, with the
  /// real task loop, conductor and lanes. The model, the apps, the calendar and the web are made up.
  @MainActor enum ChainSmoke {
    static let isAsked = CommandLine.arguments.contains("--check-chains")
    static func run() {
      let app = NSApplication.shared
      app.setActivationPolicy(.prohibited)
      Task { @MainActor in await runAll() }
      app.run()
    }

    /// Answers with what a closure says, a moment later, in pieces when somebody listens.
    private final class Model: AgentBrain {
      let calls = OSAllocatedUnfairLock<[String]>(initialState: [])
      let delay: Duration
      let answer: @Sendable (String) -> String?
      init(_ delay: Duration = .milliseconds(30), _ answer: @escaping @Sendable (String) -> String?) {
        (self.delay, self.answer) = (delay, answer)
      }
      func reply(system: String, user: String) async throws -> (String, tokens: Int) {
        calls.withLock { $0.append(user) }
        guard let text = answer(user) else { throw Problem("No network.") }
        for line in text.split(separator: "\n") {
          try await Task.sleep(for: delay)
          ResponseTimingHook.onTextDelta?(line + "\n")
        }
        return (text, 10)
      }
    }

    /// An app with one button. What is pressed is remembered with the goal of that moment.
    private final class Room: AgentWorld {
      var did: [String] = []
      var slow = Duration.zero
      func resolveApp(_ name: String) -> String? { name }
      func observe() async throws -> ScreenState {
        ScreenState(
          app: "Post", window: "Letters \(did.count)",
          lines: [.control(ScreenControl(id: 1, kind: .button, label: "Next")), .text("Count \(did.count)")])
      }
      func perform(_ step: AgentStep, on screen: ScreenState) async throws {
        try await Task.sleep(for: slow)
        did.append("\(step)")
      }
    }

    private final class Search: WebSearchClient {
      var asked: [(query: String, at: ContinuousClock.Instant)] = []
      var delay = Duration.milliseconds(40)
      var isThere = true
      func isHostedSearchAvailable() -> Bool { isThere }
      func search(instructions: String, user: String) async throws -> WebSearchOutcome {
        asked.append((user, .now))
        try await Task.sleep(for: delay)
        return WebSearchOutcome(
          text: "Found: \(user.split(separator: "\n")[0].dropFirst(7)) (example.com, today)", didCompleteSearch: true, sources: [],
          citations: [WebSearchCitation(title: "Example", url: URL(string: "https://example.com/a")!)], usage: nil,
          diagnostics: ResponsesStreamDiagnostics(statusCode: 200, outcome: .completed, completedMs: 10))
      }
    }

    /// A hidden page that reads what it was opened on.
    private final class Hidden: PageWorker {
      let opened: (URL?) -> Void
      init(_ opened: @escaping (URL?) -> Void) { self.opened = opened }
      func run(goal: String, words: String, opening: KnownSite?, results: [Int: String], brain: any AgentBrain) async -> PageRunResult {
        opened(opening?.url)
        return PageRunResult(ending: .finished("Read \(goal)"), loadedHost: "example.com", hadEffect: false, neededPrompt: nil, requestRecords: [])
      }
      func close() {}
    }

    @MainActor private final class Setup {
      let room = Room(), search = Search()
      let reminders = ToolSmoke.FakeReminders(), events = ToolSmoke.FakeEvents(), notes = ToolSmoke.FakeNotes()
      let opener = ToolSmoke.FakeOpener()
      let loop: AgentLoop
      let splitter: Model, brain: Model
      var made: [String] = []
      var quiet = Double.infinity
      var parts: [ChainPart] = []
      var asksEveryday = false
      var noteDelay = Duration.zero
      var pages: [URL?] = []
      private(set) var run: ChainRun!
      /// A task that presses once and is then done, unless something else is given.
      init(split: @escaping @Sendable (String) -> String?, splitDelay: Duration = .milliseconds(30), brain: Model? = nil) {
        loop = AgentLoop(world: room)
        splitter = Model(splitDelay, split)
        self.brain = brain ?? Model { user in
          user.contains("Click “Next”") ? #"{"do":"answer","text":"Did it on the screen."}"# : #"{"do":"click","id":1}"#
        }
        loop.approvals = { [weak self] in Approvals(everyday: self?.asksEveryday ?? false, serious: true) }
        reminders.saveHook = { [weak self] title, _, due, hasTime, calendar, _ in
          MainActor.assumeIsolated {
            self?.made.append("reminder \(title)")
            self?.reminders.saved = SavedReminder(
              identifier: title, title: title, notes: nil,
              due: due.map { ToolText.reminderDueComponents(for: $0, hasTime: hasTime, calendar: calendar) },
              alarmDates: hasTime ? due.map { [$0] } ?? [] : [])
          }
          return .saved(identifier: title)
        }
        notes.createHook = { [weak self] title, body, _, _, _ in
          let end = ContinuousClock.now + (self?.noteDelay ?? .zero)
          while ContinuousClock.now < end { await Task.yield() }
          self?.made.append("note \(title): \(body)")
          return .verified(SavedNote(identifier: title, title: title, plaintext: title + body))
        }
        loop.onChange = { [weak self] in
          if $0.isActive { self?.run?.loopChanged($0) } else { self?.run?.loopEnded() }
        }
      }
      func begin(_ text: String, done: Set<Int> = [], already: [String] = [], isStarted: Bool = false) {
        run = ChainRun(
          ChainRun.Request(text: text, done: done, already: already, installedApps: ["Notes", "Safari", "Post"]), loop: loop,
          tools: ChainRun.Tools(
            splitter: splitter, brain: brain, search: search,
            approvals: { [weak self] in self?.loop.approvals() ?? .all }, reminders: reminders, events: events, notes: notes,
            opener: opener, makePage: { [weak self] in Hidden { self?.pages.append($0) } }, context: { _, _ in ScreenJobContext(granted: ["Post"]) },
            prepare: { [weak self] in self?.parts.append($0) }, quiet: { [weak self] in self?.quiet ?? 0 }, now: { ChainSmoke.now }))
        if !isStarted { loop.start(goal: text, granted: ["Post"], brain: brain, isHeld: true) }
        run.start()
      }
      func wait(_ seconds: Double = 8, until isTrue: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
          if isTrue() { return true }
          try? await Task.sleep(for: .milliseconds(5))
        }
        return isTrue()
      }
      func over() async -> Bool { await wait { !loop.state.isActive } }
      var report: String {
        switch loop.state {
        case .finished(let text): text
        case .stopped(let reason): "STOPPED " + reason
        default: "\(loop.state)"
        }
      }
      var presses: Int { room.did.count }
    }

    nonisolated static let now = Calendar.current.date(from: DateComponents(year: 2027, month: 3, day: 10, hour: 10))!
    private static var failures = 0
    private static func check(_ isGood: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
      print(isGood ? "  ok   \(what)" : "  FAIL \(what) \(detail())")
      if !isGood { failures += 1 }
    }

    private static func runAll() async {
      setvbuf(stdout, nil, _IOLBF, 0)
      await sixThings()
      await oneThing()
      await question()
      await moreWords()
      await stopping()
      await whileSpeaking()
      await userAtWork()
      await approving()
      await languages()
      print(failures == 0 ? "PASS chains" : "FAIL chains (\(failures))")
      exit(failures == 0 ? 0 : 1)
    }

    nonisolated private static let six =
      "Open Notes and find the weather in Rome and the time in Tokyo then note both and remind me tomorrow at 9 to pack and press next in Post"
    nonisolated private static let sixSplit = """
      {"id":1,"w":"1-2","t":"openApp","app":"Notes"}
      {"id":2,"w":"3-8","q":"weather in Rome"}
      {"id":3,"w":"9-13","g":"find the time in Tokyo","q":"time in Tokyo"}
      {"id":4,"w":"14-16","g":"note the weather in Rome and the time in Tokyo","n":[2,3],"t":"note","title":"Rome and Tokyo","body":"{{2}} {{3}}"}
      {"id":5,"w":"17-24","t":"reminder","title":"pack","due":"2027-03-11T09:00"}
      {"id":6,"w":"25-29","k":"screen"}
      {"end":true}
      """

    private static func sixThings() async {
      print("six things")
      let it = Setup(split: { _ in sixSplit }, splitDelay: .milliseconds(60))
      let began = ContinuousClock.now
      it.begin(six)
      check(await it.over(), "ends", it.report)
      check(it.opener.openAppCalls == 1, "opens Notes once", "\(it.opener.openAppCalls)")
      check(it.made.filter { $0.hasPrefix("reminder") } == ["reminder pack"], "reminds once", "\(it.made)")
      let note = it.made.filter { $0.hasPrefix("note") }
      check(note.count == 1 && note[0].contains("weather in Rome") && note[0].contains("time in Tokyo"), "one note with both", "\(note)")
      check(it.search.asked.count == 2, "looks up twice", "\(it.search.asked.count)")
      check(it.presses == 1, "presses once", "\(it.room.did)")
      check(it.parts.count == 1 && it.parts[0].words.contains("press next in Post"), "one job on the screen")
      check(it.search.asked.first.map { $0.at - began < .milliseconds(300) } == true, "the first lookup does not wait for the whole split")
      check(it.run.jobs.count == 6 && it.report.hasPrefix("STOPPED") == false, "reports", it.report)
      check(it.loop.requestRecords.count <= 6, "few requests", it.loop.timingSummary)
      check(it.loop.tokens > 0 && it.loop.timingSummary.contains("split"), "counts what it used", it.loop.timingSummary)
      print("       " + it.loop.timingSummary)

      let other = Setup(split: { _ in sixSplit })
      other.search.isThere = false
      other.begin(six)
      check(await other.over() && other.search.asked.isEmpty && other.made.count == 2 && other.presses == 1, "without a search of its own", "\(other.made) \(other.report)")
      check(other.pages.compactMap { $0?.absoluteString }.sorted() == ["https://duckduckgo.com/?q=time%20in%20Tokyo", "https://duckduckgo.com/?q=weather%20in%20Rome"], "hidden pages begin with the results", "\(other.pages)")
    }

    private static func oneThing() async {
      print("one thing")
      let text = "Press next in Post and tell me what the letter there says about the garden"
      let it = Setup(split: { _ in #"{"whole":true}"# })
      it.begin(text)
      check(await it.over(), "ends", it.report)
      check(it.presses == 1 && it.report == "Did it on the screen." && it.run.jobs.isEmpty, "the held task does it", it.report)
      check(it.brain.calls.withLock { $0.count } == 2, "with the answer it had already", "\(it.brain.calls.withLock { $0.count })")

      let late = Setup(split: { _ in "{\"id\":1,\"w\":\"1-13\",\"k\":\"screen\"}\nrubbish" })
      late.begin(text)
      check(await late.over() && late.presses == 1, "one line for everything is enough", late.report)
      let broken = Setup(split: { _ in nil })
      broken.begin(text)
      check(await broken.over() && broken.presses == 1, "a split that fails costs nothing", broken.report)
      let wrong = Setup(split: { _ in "{\"id\":1,\"w\":\"1-2\",\"q\":\"next\"}\n{\"end\":true}" })
      wrong.begin(text)
      check(await wrong.over() && wrong.presses == 1, "a split that forgets words is not used", wrong.report)
    }

    private static func question() async {
      print("a question")
      let text = "Remind me to call them back and find the weather in Rome and press next in Post"
      let it = Setup(split: { user in
        user.contains("You asked")
          ? #"{"id":1,"w":"1-9","t":"reminder","title":"call Sam back","due":"2027-03-11T09:00"}"#
          : """
          {"id":1,"w":"1-6","ask":"Who should you call back?"}
          {"id":2,"w":"7-12","q":"weather in Rome"}
          {"id":3,"w":"13-17","k":"screen"}
          {"end":true}
          """
      })
      it.begin(text)
      check(await it.wait { it.loop.pendingQuestionID != nil }, "asks", it.report)
      _ = await it.wait { it.search.asked.count == 1 }
      check(it.search.asked.count == 1, "the rest goes on meanwhile")
      it.loop.answer("Sam, tomorrow at 9")
      check(await it.over(), "ends", it.report)
      check(it.made == ["reminder call Sam back"] && it.presses == 1, "does it with the answer", "\(it.made) \(it.presses)")
    }

    private static func moreWords() async {
      print("more words")
      let text = "Find the weather in Rome and find the time in Tokyo and press next in Post"
      let it = Setup(split: { user in
        guard user.contains("Jobs so far") else {
          return """
            {"id":1,"w":"1-5","q":"weather in Rome"}
            {"id":2,"w":"6-11","q":"time in Tokyo"}
            {"id":3,"w":"12-16","k":"screen"}
            {"end":true}
            """
        }
        return """
          {"drop":[1]}
          {"id":4,"w":"1-4,18","g":"Find the weather in Oslo","q":"weather in Oslo"}
          {"end":true}
          """
      })
      it.search.delay = .milliseconds(400)
      it.room.slow = .milliseconds(100)
      it.begin(text)
      check(await it.wait { it.search.asked.count == 2 && it.run.isChain }, "begins")
      check(it.run.hear("no, Oslo", id: UUID(), isCorrection: true), "listens")
      check(await it.over(), "ends", it.report)
      check(it.search.asked.count == 3 && it.report.contains("Oslo") && it.report.contains("Tokyo"), "changes only what was meant", it.report)
      check(it.presses == 1, "presses once", "\(it.room.did)")

      // Said before the jobs were known.
      let soon = Setup(split: { user in
        user.contains("Jobs so far") ? "{\"gone\":[5]}\n{\"end\":true}" : sixSplit
      }, splitDelay: .milliseconds(60))
      soon.begin(six)
      check(soon.run.hear("no do not remind me", id: UUID(), isCorrection: true), "listens during the split")
      check(await soon.over() && !soon.made.contains("reminder pack") && soon.presses == 1, "and does not do what was taken back", "\(soon.made) \(soon.report)")

      // A correction that nobody understands.
      let unclear = Setup(split: { $0.contains("Jobs so far") ? nil : sixSplit })
      unclear.search.delay = .milliseconds(300)
      unclear.quiet = 0
      unclear.begin(six)
      _ = await unclear.wait { unclear.run.isChain }
      let made = unclear.made
      check(unclear.run.hear("not in Post please", id: UUID(), isCorrection: true), "listens")
      unclear.quiet = 5
      check(await unclear.over(), "ends", unclear.report)
      check(unclear.parts.count == 1 && unclear.parts[0].goal.contains("not in Post please") && unclear.made.count <= made.count + 1, "goes to one task with all the words", "\(unclear.parts.map(\.goal)) \(unclear.made)")

      // The old version is not mentioned: it would be done as well.
      let both = Setup(split: { user in
        guard user.contains("Jobs so far") else { return sixSplit }
        return #"{"id":7,"w":"17-24,30-33","g":"remind me on Friday at 9 to pack","t":"reminder","title":"pack","due":"2027-03-12T09:00"}"# + "\n{\"end\":true}"
      }, splitDelay: .milliseconds(60))
      both.begin(six)
      check(both.run.hear("make that Friday instead", id: UUID(), isCorrection: true), "listens")
      check(await both.over(), "ends", both.report)
      check(!both.made.contains("reminder pack") && both.parts.count == 1 && both.parts[0].goal.contains("Friday"), "never both versions", "\(both.made) \(both.parts.map(\.goal))")

      // The question is about something that is no longer wanted.
      let asked = Setup(split: { user in
        guard user.contains("Jobs so far") else {
          return """
            {"id":1,"w":"1-6","ask":"Who should you call back?"}
            {"id":2,"w":"7-12","q":"weather in Rome"}
            {"id":3,"w":"13-17","k":"screen"}
            {"end":true}
            """
        }
        return "{\"gone\":[1]}\n{\"end\":true}"
      })
      asked.begin("Remind me to call them back and find the weather in Rome and press next in Post")
      check(await asked.wait { asked.loop.pendingQuestionID != nil }, "asks")
      check(asked.run.hear("no do not remind me", id: UUID(), isCorrection: true), "listens")
      check(await asked.wait(4) { !asked.loop.state.isActive } && asked.made.isEmpty && asked.presses == 1, "takes the question away", "\(asked.loop.state)")

      // Half of the answer, twice: the note would be lost.
      let half = Setup(split: { user in
        user.contains("Jobs so far")
          ? #"{"drop":[2,4]}"# + "\n" + #"{"id":7,"w":"3-7,30-31","g":"find the weather in Oslo","q":"weather in Oslo"}"# + "\n{\"end\":true}" : sixSplit
      }, splitDelay: .milliseconds(60))
      half.begin(six)
      check(half.run.hear("no Oslo", id: UUID(), isCorrection: true), "listens")
      check(await half.over() && half.parts.contains { $0.goal.contains("Oslo") && $0.goal.contains("note the weather") }, "loses no job", "\(half.parts.map(\.goal))")

      // Two jobs go and nothing comes for them, twice.
      let nothing = Setup(split: { $0.contains("Jobs so far") ? "{\"drop\":[2,4]}\n{\"end\":true}" : sixSplit }, splitDelay: .milliseconds(60))
      nothing.begin(six)
      check(nothing.run.hear("no Oslo", id: UUID(), isCorrection: true), "listens")
      check(await nothing.over() && nothing.parts.contains { $0.goal.contains("no Oslo") && $0.goal.contains("note the weather") }, "loses no job without a word", "\(nothing.parts.map(\.goal))")
      // The same without knowing that it is a correction.
      let late = Setup(split: { $0.contains("Jobs so far") ? "{\"drop\":[2,4]}\n{\"end\":true}" : sixSplit })
      late.search.delay = .milliseconds(500)
      late.begin(six)
      _ = await late.wait { late.run.isChain }
      check(late.run.hear("rather Oslo", id: UUID(), isCorrection: false), "listens")
      check(await late.over() && late.parts.contains { $0.goal.contains("rather Oslo") && $0.goal.contains("note the weather") }, "nor when it was not known to be a correction", "\(late.parts.map(\.goal))")

      // It forgets first that the note uses what it drops. The note must not be written with Rome.
      let rather = Setup(split: { user in
        guard user.contains("Jobs so far") else { return sixSplit }
        let oslo = #"{"id":7,"w":"3-7,30-31","g":"find the weather in Oslo","q":"weather in Oslo"}"# + "\n"
        guard user.contains("Your first reply left job 4") else { return #"{"drop":[2]}"# + "\n" + oslo + "{\"end\":true}" }
        return #"{"drop":[2,4]}"# + "\n" + oslo
          + #"{"id":8,"w":"14-16","g":"note the weather in Oslo and the time in Tokyo","n":[7,3],"t":"note","title":"Oslo and Tokyo","body":"{{7}} {{3}}"}"#
          + "\n{\"end\":true}"
      })
      rather.search.delay = .milliseconds(400)
      rather.begin(six)
      _ = await rather.wait { rather.run.isChain }
      check(rather.run.hear("rather Oslo", id: UUID(), isCorrection: false), "listens")
      check(await rather.over(), "ends", rather.report)
      check(rather.made.filter { $0.hasPrefix("note") }.map { $0.contains("Oslo") && !$0.contains("Rome") } == [true] && rather.presses == 1, "asks once more and then has it right", "\(rather.made) \(rather.parts.map(\.goal))")

      check(!rather.report.contains("Stopped") && rather.report.contains("Oslo"), "says nothing of what was taken back", rather.report)

      // The same with a note that still names the old search: the reply makes no sense, twice.
      let wrong = Setup(split: { user in
        guard user.contains("Jobs so far") else { return sixSplit }
        return #"{"drop":[2,4]}"# + "\n" + #"{"id":7,"w":"3-7,30-31","g":"find the weather in Oslo","q":"weather in Oslo"}"# + "\n"
          + #"{"id":8,"w":"14-16","n":[2,3],"t":"note","title":"Oslo and Tokyo","body":"{{2}} {{3}}"}"# + "\n{\"end\":true}"
      })
      wrong.search.delay = .milliseconds(400)
      wrong.begin(six)
      _ = await wrong.wait { wrong.run.isChain }
      check(wrong.run.hear("rather Oslo", id: UUID(), isCorrection: false), "listens")
      check(await wrong.over(), "ends", wrong.report)
      check(!wrong.made.contains { $0.hasPrefix("note") } && wrong.parts.last?.goal.contains("rather Oslo") == true, "never goes on with what was dropped", "\(wrong.made) \(wrong.parts.map(\.goal))")

      // The note is being written at that moment, and cannot be stopped any more.
      let writing = Setup(split: { user in
        guard user.contains("Jobs so far") else { return sixSplit }
        return user.contains("4 [done]")
          ? #"{"drop":[]}"# + "\n" + #"{"id":7,"w":"30-34","g":"add Oslo to the note","k":"screen"}"# + "\n{\"end\":true}"
          : #"{"drop":[4]}"# + "\n" + #"{"id":7,"w":"14-16,30-34","g":"note Oslo","t":"note","title":"Oslo","body":"Oslo"}"# + "\n{\"end\":true}"
      })
      writing.noteDelay = .milliseconds(400)
      writing.begin(six)
      _ = await writing.wait { writing.notes.createCalls == 1 }
      check(writing.run.hear("and Oslo in that note", id: UUID(), isCorrection: true), "listens")
      check(await writing.over(), "ends", writing.report)
      check(writing.made.filter { $0.hasPrefix("note") }.count == 1 && writing.parts.contains { $0.goal.contains("Oslo") }, "one note, changed afterwards", "\(writing.made) \(writing.parts.map(\.goal))")

      let lost = Setup(split: { $0.contains("Jobs so far") ? "What?" : sixSplit })
      lost.search.delay = .milliseconds(500)
      lost.begin(six)
      _ = await lost.wait { lost.run.isChain && lost.presses == 1 && !lost.loop.isPartRunning }
      check(lost.run.hear("also press next again", id: UUID(), isCorrection: false), "listens")
      check(await lost.over() && lost.parts.count == 2 && lost.parts.last?.goal == "also press next again", "words it cannot split are done on the screen", lost.report)
    }

    private static func stopping() async {
      print("stopping")
      let it = Setup(split: { _ in sixSplit })
      it.search.delay = .seconds(5)
      it.begin(six)
      _ = await it.wait { it.run.isChain && it.search.asked.count == 2 }
      it.loop.stop("Stopped.")
      let made = it.made.count, pressed = it.presses
      try? await Task.sleep(for: .milliseconds(300))
      check(it.report == "STOPPED Stopped." && it.made.count == made && it.presses == pressed, "nothing happens afterwards", it.report)
      let atOnce = Setup(split: { _ in sixSplit })
      atOnce.begin(six)
      atOnce.loop.stop("Stopped.")
      try? await Task.sleep(for: .milliseconds(400))
      check(atOnce.made.isEmpty && atOnce.opener.openAppCalls == 0 && atOnce.search.asked.isEmpty && atOnce.splitter.calls.withLock { $0.isEmpty }, "nor when it had just begun")
      let early = Setup(split: { _ in sixSplit }, splitDelay: .milliseconds(200))
      early.begin(six)
      try? await Task.sleep(for: .milliseconds(100))
      early.loop.stop("Stopped.")
      try? await Task.sleep(for: .milliseconds(1500))
      check(early.made.isEmpty && early.presses == 0 && early.opener.openAppCalls == 0, "nor when it was still being split")
    }

    private static func whileSpeaking() async {
      print("while the user speaks")
      let text = "Go to example.com and find the weather in Rome and press next in Post"
      let it = Setup(split: { _ in
        """
        {"id":1,"w":"1-3","t":"openAddress","url":"https://example.com"}
        {"id":2,"w":"4-9","q":"weather in Rome"}
        {"id":3,"w":"10-14","k":"screen"}
        {"end":true}
        """
      }, brain: Model { user in
        if user.contains("Click “Next”") { return #"{"do":"answer","text":"Did it."}"# }
        return user.contains("press next") && user.contains("RESULTS") == false && user.contains("Already done")
          ? #"{"do":"click","id":1}"# : #"{"do":"url","text":"https://example.com/"}"#
      })
      it.loop.start(goal: "Go to example.com", granted: ["Post"], brain: it.brain, isHearing: true)
      check(await it.wait(3) { !it.loop.openedAddresses.isEmpty }, "opens the page at once", "\(it.loop.log) \(it.loop.state) \(it.brain.calls.withLock { $0.count })")
      it.loop.holdActions()
      _ = it.loop.hear(text, isComplete: true)
      it.begin(text, isStarted: true)
      check(await it.over(), "ends", it.report)
      check(it.opener.openAddressCalls == 0, "does not open it again", "\(it.opener.openAddressCalls)")
      check(it.room.did.filter { $0.contains("url") }.count == 1 && it.room.did.filter { $0.contains("click") }.count == 1, "each step once", "\(it.room.did)")
      check(it.parts.first?.already.isEmpty == false, "the screen job knows what was done")
    }

    private static func userAtWork() async {
      print("the user is typing")
      let it = Setup(split: { _ in sixSplit })
      it.quiet = 0
      it.begin(six)
      _ = await it.wait(4) { it.made.count == 2 }
      check(it.presses == 0 && it.made.contains("reminder pack"), "only what needs no screen goes on", "\(it.made) \(it.presses)")
      it.quiet = 5
      check(await it.over() && it.presses == 1 && it.made.count == 2, "the rest follows", it.report)
    }

    private static func approving() async {
      print("asked before everyday steps")
      let it = Setup(split: { _ in sixSplit })
      it.asksEveryday = true
      it.begin(six)
      var answered = 0
      for _ in 0..<6 {
        guard await it.wait(3, until: { it.loop.pendingConfirmationID != nil || !it.loop.state.isActive }), it.loop.state.isActive
        else { break }
        answered += 1
        it.loop.respond(answered != 1)
        _ = await it.wait(1) { it.loop.pendingConfirmationID == nil }
      }
      check(await it.over(), "ends", it.report)
      check(answered >= 2 && it.made.count == 1, "does what was allowed and nothing else", "\(answered) \(it.made) \(it.report)")

      // The note waits behind the reminder. Taking it back must leave that question alone.
      let two = Setup(split: { user in
        user.contains("Jobs so far") ? "{\"gone\":[2]}\n{\"end\":true}" : """
          {"id":1,"w":"1-7","t":"reminder","title":"pack","due":"2027-03-11T09:00"}
          {"id":2,"w":"8-11","t":"note","title":"Milk","body":"milk"}
          {"id":3,"w":"12-16","k":"screen"}
          {"end":true}
          """
      })
      two.asksEveryday = true
      two.begin("Remind me tomorrow at 9 to pack and note down milk and press next in Post")
      check(await two.wait { two.loop.pendingConfirmationID != nil }, "asks")
      _ = await two.wait(0.3) { false }
      let first = two.loop.pendingConfirmationID, heard = ContinuousClock.now
      check(two.run.hear("no forget the note", id: UUID(), isCorrection: true), "listens")
      check(await two.wait { two.splitter.calls.withLock { $0.count } == 2 } && ContinuousClock.now - heard < .seconds(1), "does not wait for what only waits for a yes")
      _ = await two.wait(0.5) { false }
      check(first != nil && two.loop.pendingConfirmationID == first, "the first question stays", "\(two.loop.state)")
      for _ in 0..<3 where two.loop.state.isActive {
        guard await two.wait(3, until: { two.loop.pendingConfirmationID != nil || !two.loop.state.isActive }), two.loop.state.isActive else { break }
        two.loop.respond(true)
        _ = await two.wait(1) { two.loop.pendingConfirmationID == nil }
      }
      check(await two.over() && two.made == ["reminder pack"] && two.presses == 1, "and is answered", "\(two.made) \(two.report)")
    }

    private static func languages() async {
      print("languages")
      let cases: [(String, String, String)] = [
        ("Finde das Wetter in Rom und erinnere mich morgen um 9 an die Milch und drücke weiter in Post", """
          {"id":1,"w":"1-5","q":"Wetter in Rom"}
          {"id":2,"w":"6-14","t":"reminder","title":"Milch","due":"2027-03-11T09:00"}
          {"id":3,"w":"15-19","k":"screen"}
          {"end":true}
          """, "reminder Milch"),
        ("Busca el tiempo en Roma y recuérdame mañana a las 9 comprar leche y pulsa siguiente en Post", """
          {"id":1,"w":"1-5","q":"tiempo en Roma"}
          {"id":2,"w":"6-13","t":"reminder","title":"comprar leche","due":"2027-03-11T09:00"}
          {"id":3,"w":"14-18","k":"screen"}
          {"end":true}
          """, "reminder comprar leche"),
      ]
      for (text, split, made) in cases {
        let it = Setup(split: { _ in split })
        it.begin(text)
        check(await it.over() && it.made == [made] && it.search.asked.count == 1 && it.presses == 1, String(text.prefix(24)), "\(it.made) \(it.search.asked.count) \(it.presses) \(it.run.wholeReason ?? "") \(it.report)")
      }
      // The words of these are counted by the tokenizer, so the ranges are too.
      for (parts, title) in [
        (["रोम का मौसम पता करो ", "और कल सुबह 9 बजे दूध लाने की याद दिलाओ ", "और Post में अगला दबाओ"], "दूध लाने"),
        (["ローマの天気を調べて、", "明日9時に牛乳を買うとリマインドして、", "Postで次へを押して"], "牛乳を買う"),
      ] {
        let text = parts.joined()
        var from = 1
        let ranges = parts.indices.map { index -> String in
          let to = JobWords(parts[...index].joined()).tokens.count
          defer { from = to + 1 }
          return "\(from)-\(to)"
        }
        let query = title.hasPrefix("दूध") ? "रोम का मौसम" : "ローマの天気"
        let split = """
          {"id":1,"w":"\(ranges[0])","q":"\(query)"}
          {"id":2,"w":"\(ranges[1])","t":"reminder","title":"\(title)","due":"2027-03-11T09:00"}
          {"id":3,"w":"\(ranges[2])","k":"screen"}
          {"end":true}
          """
        let it = Setup(split: { _ in split })
        it.begin(text)
        check(await it.over() && it.made == ["reminder \(title)"] && it.search.asked.count == 1 && it.presses == 1, String(text.prefix(12)), "\(it.made) \(it.search.asked.count) \(it.presses) \(it.run.wholeReason ?? "") \(it.report)")
      }
    }
  }
#endif
