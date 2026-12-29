#if DEBUG
  import AppKit
  import Foundation
  import OpenfallCore
  import os

  /// `--check-lanes`: deterministic fake-only checks for LookupLane, PageLane, ScreenLane, and web_search SSE.
  @MainActor enum LanesSmoke {
    static let isAsked = CommandLine.arguments.contains("--check-lanes")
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

    private final class FakeSearchClient: WebSearchClient {
      var available = true
      var result: Result<WebSearchOutcome, Error>?
      var hold: CheckedContinuation<WebSearchOutcome, Error>?
      var lastUser = ""
      var cancelled = false
      func isHostedSearchAvailable() -> Bool { available }
      func search(instructions: String, user: String) async throws -> WebSearchOutcome {
        lastUser = user
        if let result { return try result.get() }
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { hold = $0 }
        } onCancel: {
          Task { @MainActor [weak self] in self?.cancelled = true }
        }
      }
    }

    private final class FakePageWorker: PageWorker {
      var closedCount = 0
      var result = PageRunResult(ending: .finished("199 EUR"), loadedHost: "example.com", hadEffect: false, neededPrompt: nil, requestRecords: [])
      var hold: CheckedContinuation<Void, Never>?
      func run(goal: String, words: String, opening: KnownSite?, results: [Int: String], brain: any AgentBrain) async -> PageRunResult {
        await withCheckedContinuation { hold = $0 }
        return result
      }
      func close() { closedCount += 1 }
    }

    private final class FakeScreenWorker: ScreenWorker {
      var requestRecords: [AgentRequestRecord] = []
      var lastPart: ChainPart?
      var ending: PartEnding = .finished("Sent.")
      var blockUntilCancelled = false
      var sawCancel = false
      func runPart(_ part: ChainPart, brain: any AgentBrain) async -> PartEnding {
        lastPart = part
        if blockUntilCancelled {
          return await withTaskCancellationHandler {
            while !Task.isCancelled { await Task.yield() }
            sawCancel = true
            return .stopped
          } onCancel: {
            Task { @MainActor [weak self] in self?.sawCancel = true }
          }
        }
        requestRecords.append(AgentRequestRecord(reason: .firstLook, hadPicture: false, pictureWaitSeconds: nil, firstTextSeconds: nil, totalSeconds: 1.2, tokens: 30))
        requestRecords.append(AgentRequestRecord(reason: .planUsedUp, hadPicture: false, pictureWaitSeconds: nil, firstTextSeconds: nil, totalSeconds: 0.8, tokens: 20))
        return ending
      }
    }

    private final class DummyBrain: AgentBrain, @unchecked Sendable {
      func reply(system: String, user: String) async throws -> (String, tokens: Int) { ("{}", 1) }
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

      // 1. SSE: web_search_call.completed, action.type filtering, annotation.added, http(s)-only citation.
      do {
        var parser = ResponsesSSEParser(secrets: [], contentType: "text/event-stream")
        for line in [
          "event: response.web_search_call.completed",
          #"data: {"type":"response.web_search_call.completed","action":{"type":"open_page"}}"#,
          "",
          "event: response.output_text.annotation.added",
          #"data: {"type":"response.output_text.annotation.added","annotation":{"type":"url_citation","url":"file:///etc/passwd","title":"bad"}}"#,
          "",
          "event: response.output_text.annotation.added",
          #"data: {"type":"response.output_text.annotation.added","annotation":{"type":"url_citation","url":"https://weather.example/paris","title":"Weather"}}"#,
          "",
        ] { _ = try? parser.feed(line: line) }
        check(!parser.completedWebSearchCall && parser.citations.count == 1 && parser.citations[0].url.scheme == "https", "open_page ignored and non-http citation rejected")

        _ = try? parser.feed(line: "event: response.web_search_call.completed")
        _ = try? parser.feed(line: #"data: {"type":"response.web_search_call.completed","action":{"type":"search"}}"#)
        _ = try? parser.feed(line: "")
        check(parser.completedWebSearchCall, "action.type search counts as completed search")
      }

      // 2. WebSearchToolFlag: 404/422 & stream message refusal remembered; generic error ignored.
      do {
        WebSearchToolFlag.resetForTests()
        check(!WebSearchToolFlag.noteRefusal(status: 500, body: Data("web_search".utf8), of: "m1"), "500 not remembered")
        check(WebSearchToolFlag.noteRefusal(status: 422, body: Data("unsupported web_search".utf8), of: "m1"), "422 tool refusal remembered")
        check(WebSearchToolFlag.noteRefusalMessage("unknown tool web_search", of: "m2"), "stream tool error remembered")
        check(!WebSearchToolFlag.isUsable(for: "m1") && !WebSearchToolFlag.isUsable(for: "m2"), "refused models blocked")
        WebSearchToolFlag.resetForTests()
      }

      // 3. LookupLane: tool_choice="required", private goal stripped, NOT_FOUND -> needsPage, proof has URL, 15 s timeout.
      do {
        check(JobPlanValidator.searchableGoal("Paris weather tomorrow", words: "weather in Paris", query: "Paris weather tomorrow") != nil, "safe goal kept")
        check(JobPlanValidator.searchableGoal("weather for secret client trip", words: "weather in Paris", query: "Paris weather") == nil, "private goal stripped")

        let client = FakeSearchClient()
        let lane = LookupLane(client: client)
        let diag = ResponsesStreamDiagnostics(statusCode: 200, outcome: .completed, completedMs: 10)
        let job = Job(id: 1, words: "weather in Paris", goal: "weather in Paris for secret account", work: .lookup(query: "Paris weather"))
        client.result = .success(WebSearchOutcome(
          text: "Sunny 18 C (Weather, Dec 29).", didCompleteSearch: true, sources: [],
          citations: [WebSearchCitation(title: "Weather", url: URL(string: "https://weather.example/p")!)], diagnostics: diag))
        if case .done(_, let proof) = await lane.run(job, results: [:]) {
          check(!client.lastUser.contains("secret") && proof.contains("https://weather.example/p"), "private goal omitted & proof has citation URL", proof)
        } else { check(false, "lookup done") }

        client.result = .success(WebSearchOutcome(
          text: "NOT_FOUND", didCompleteSearch: true, sources: [],
          citations: [WebSearchCitation(title: "Weather", url: URL(string: "https://weather.example/p")!)], diagnostics: diag))
        if case .needsPage = await lane.run(job, results: [:]) { check(true, "NOT_FOUND -> needsPage") }
        else { check(false, "NOT_FOUND") }

        let clock = FakeClock()
        let hanging = FakeSearchClient()
        let timedLane = LookupLane(client: hanging, sleep: { await clock.sleep($0) })
        let t = Task { await timedLane.run(job, results: [:]) }
        await yieldUntil { hanging.hold != nil && clock.pendingCount == 1 }
        clock.fireNext()
        let timedRes = await t.value
        hanging.hold?.resume(throwing: CancellationError())
        if case .needsPage = timedRes { check(true, "15 s lookup timeout -> needsPage") }
        else { check(false, "lookup timeout", "\(timedRes)") }
      }

      // 4. PageLane: blank page -> failed; loaded host in proof; prompt -> needsScreen (or unsure after effect); cancel while waiting; return to normal wakes waiter.
      do {
        var memoryNormal = false
        var workers: [FakePageWorker] = []
        var wake: (@MainActor () -> Void)?
        let lane = PageLane(
          brain: { DummyBrain() },
          makeWorker: { let w = FakePageWorker(); workers.append(w); return w },
          pressureMonitor: nil,
          isMemoryNormal: { memoryNormal })
        wake = { lane.wakeWaiters() }
        let j1 = Job(id: 2, words: "p1", goal: "p1", work: .page)
        let j2 = Job(id: 3, words: "p2", goal: "p2", work: .page)
        let j3 = Job(id: 4, words: "p3", goal: "p3", work: .page)

        let t1 = Task { await lane.run(j1, results: [:]) }
        await yieldUntil { workers.count == 1 && workers[0].hold != nil }
        let tWaitCancel = Task { await lane.run(j3, results: [:]) }
        await Task.yield()
        tWaitCancel.cancel()
        check(await tWaitCancel.value == .stopped, "waiting page job cancels immediately")

        let t2 = Task { await lane.run(j2, results: [:]) }
        await Task.yield()
        check(workers.count == 1, "pressure warning holds second page")
        memoryNormal = true
        wake?()
        await yieldUntil { workers.count == 2 && workers[1].hold != nil }
        check(workers.count == 2, "returning to normal memory wakes waiting page")

        workers[0].result = PageRunResult(ending: .finished("ok"), loadedHost: nil, hadEffect: false, neededPrompt: nil, requestRecords: [])
        workers[1].result = PageRunResult(ending: .stopped, loadedHost: "shop.example", hadEffect: true, neededPrompt: "Pay?", requestRecords: [])
        workers[0].hold?.resume(); workers[1].hold?.resume()
        if case .failed = await t1.value, case .unsure = await t2.value {
          check(workers[0].closedCount >= 1 && workers[1].closedCount >= 1, "blank page fails; prompt after effect -> unsure; pages closed")
        } else { check(false, "page blank / prompt after effect") }
      }

      // 5. ScreenLane: reports each AgentRequestRecord + separate lane time.
      do {
        let worker = FakeScreenWorker()
        var reqReports: [(String, Double, Int)] = []
        var laneReports: [String] = []
        let screen = ScreenLane(
          worker: worker, brain: { DummyBrain() },
          onModelCall: { r, s, t in reqReports.append((r, s, t ?? 0)) },
          onLaneTime: { name, _ in laneReports.append(name) })
        let res = await screen.run(Job(id: 5, words: "s", goal: "s", work: .screen), results: [:])
        if case .done = res {
          check(reqReports.count == 2 && reqReports[0].2 == 30 && reqReports[1].2 == 20 && laneReports == ["screen"], "ScreenLane reports per-request records + lane time")
        } else { check(false, "ScreenLane records", "\(res)") }

        worker.blockUntilCancelled = true
        let cancelTask = Task { await screen.run(Job(id: 6, words: "s", goal: "s", work: .screen), results: [:]) }
        await Task.yield()
        cancelTask.cancel()
        check(await cancelTask.value == .stopped && worker.sawCancel, "cancelling ScreenLane stops running part")
      }

      print(failed ? "FAIL lanes smoke" : "PASS lanes smoke")
      exit(failed ? 1 : 0)
    }
  }
#endif
