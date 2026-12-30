import Foundation
import Observation
import OpenfallCore

/// One request with several things in it, from the split to the last job.
///
/// The task begins as always, but held: it looks and thinks while one more request finds the jobs. If
/// there is only one job, the task goes on with what it has. If there are more, it steps back and each
/// job goes where it is quickest: straight to the system, to a web search, to a hidden page, or to the
/// screen, which only one job uses at a time.
@MainActor @Observable final class ChainRun {
  struct Request {
    var text: String
    /// Words that were done before the task began.
    var done: Set<Int> = []
    /// The same in words, for whoever goes on from there.
    var already: [String] = []
    var installedApps: [String] = []
  }
  @MainActor struct Tools {
    /// Finds the jobs. It has a session of its own, so that its long instructions stay in the cache.
    var splitter: any AgentBrain
    /// The answer comes in pieces, so silence means that something is wrong.
    var isStreaming = true
    var brain: any AgentBrain
    var search: any WebSearchClient
    var approvals: @MainActor () -> Approvals = { Approvals() }
    var reminders: any ReminderStore = SharedEventStore.shared
    var events: any EventStore = SharedEventStore.sharedEvents
    var notes: any NoteWriter = AppleNotesWriter.shared
    var opener: any Opener = LiveOpener.shared
    var makePage: @MainActor () -> any PageWorker = { WebPageWorker() }
    /// What a job on the screen may use, from everything the user has said.
    var context: @MainActor (_ job: Job, _ said: String) -> ScreenJobContext = { _, _ in ScreenJobContext() }
    /// Called right before a job gets the screen.
    var prepare: @MainActor (_ part: ChainPart) -> Void = { _ in }
    /// Seconds since the user last clicked, scrolled or typed.
    var quiet: @MainActor () -> Double = { .infinity }
    var now: @MainActor () -> Date = { Date() }
    var clock: any ConductorClock = SystemConductorClock()
  }

  /// The jobs, in the order they were said. Empty until it is certain that there are several.
  var jobs: [JobLedgerEntry] { isChain ? conductor?.snapshot.entries ?? [] : [] }
  private(set) var isChain = false
  /// Set when everything is over, or when one task does it all.
  private(set) var isOver = false
  /// For the checks.
  @ObservationIgnored private(set) var wholeReason: String?

  @ObservationIgnored private let loop: AgentLoop
  @ObservationIgnored private let tools: Tools
  @ObservationIgnored private var request: Request
  private var conductor: Conductor?
  @ObservationIgnored private var planned: [Int: PlannedJob] = [:]
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var splitting: Task<Void, Never>?
  /// Said while the jobs were still being found.
  @ObservationIgnored private var early: [(text: String, id: UUID, isCorrection: Bool)] = []
  @ObservationIgnored private var isPutRight = true
  @ObservationIgnored private var takenBack: Set<Int> = []
  @ObservationIgnored private var followUps: Task<Void, Never>?
  @ObservationIgnored private var openFollowUps = 0
  @ObservationIgnored private var asking: Task<Void, Never>?
  @ObservationIgnored private var unanswered: Task<Void, Never>?
  @ObservationIgnored private let stage = Stage()
  /// The question between two parts that the user sees right now.
  @ObservationIgnored private var shown: ConductorQuestion?
  /// What the user is asked to allow right now.
  @ObservationIgnored private var approving: ToolKind?
  @ObservationIgnored private var toolLane: ToolLane?
  @ObservationIgnored private var heard: Set<UUID> = []
  /// What the task had done by itself before the jobs were known.
  @ObservationIgnored private var before: [String] = []
  @ObservationIgnored private var addressesBefore: [URL] = []
  @ObservationIgnored private var wentOnScreen = false
  /// Input from before is only how the request was given.
  @ObservationIgnored private let began = ContinuousClock.now

  init(_ request: Request, loop: AgentLoop, tools: Tools) {
    (self.request, self.loop, self.tools) = (request, loop, tools)
  }

  /// True when a request is long enough to hold more than one thing. Whether it does, the split says;
  /// asking for less would only slow short requests down.
  static func mayBe(_ text: String, done: Set<Int> = []) -> Bool {
    let words = JobWords(text)
    let left = words.tokens.filter { !done.contains($0.index) }
    guard let first = left.first, let last = left.last else { return false }
    let rest = text[first.range.lowerBound..<last.range.upperBound]
    return left.count >= 8 || left.count >= 6 && rest.contains { ",;:،、，；".contains($0) }
  }

  /// The words that were done while the user spoke, given what is left of the request. nil when that
  /// cannot be told, and then nothing may be split: it could be done twice.
  static func done(in text: String, left: String?) -> Set<Int>? {
    guard let left else { return [] }
    let all = JobWords(text).tokens.map(\.normalized), rest = JobWords(left).tokens.map(\.normalized)
    guard rest.count <= all.count, Array(all.suffix(rest.count)) == rest else { return nil }
    return Set(0..<(all.count - rest.count)).reduce(into: []) { $0.insert($1 + 1) }
  }

  func start() {
    work = Task { [weak self] in await self?.run() }
  }

  /// The task ended, for whatever reason.
  func loopEnded() {
    guard !isOver else { return }
    isOver = true
    conductor?.stop()
    for task in [work, splitting, followUps, asking, unanswered] { task?.cancel() }
    stage.close()
  }

  // MARK: From words to jobs

  private func run() async {
    guard !isOver, !Task.isCancelled else { return }
    let conductor = makeConductor()
    self.conductor = conductor
    let (stream, feed) = AsyncThrowingStream<Data, Error>.makeStream()
    updateHolding()
    let splitting = Task { await split(into: feed) }
    self.splitting = splitting
    defer { splitting.cancel() }
    // What the task is doing right now it finishes first; the lines wait in the stream.
    let isSettled = await loop.actionsSettled()
    guard !isOver else { return }
    // Then nothing else can be done with it either.
    guard isSettled else { return loop.stop(Self.lostStep) }
    let result = await conductor.runStreaming(
      request: request.text, stream: stream, now: tools.now(), installedApps: request.installedApps,
      region: Locale.current.region?.identifier, done: request.done)
    guard !isOver else { return }
    switch result {
    case .whole(let reason, let results, let opened, _):
      loop.earlyResults(results.sorted { $0.key < $1.key }.map(\.value))
      loop.noteAlreadyDone(opened.map { "Opened \($0)" })
      stayWhole(reason)
    case .completed(let snapshot):
      isOver = true
      unanswered?.cancel()
      guard loop.isInChain else { return }
      loop.endChain(snapshot.report(without: takenBack), isDone: snapshot.hasDone)
    }
  }

  private static let lostStep = "The last step did not come back. Please look whether it was done."

  /// One task does it all.
  private func stayWhole(_ reason: String) {
    (wholeReason, isOver) = (reason, true)
    for more in early { _ = loop.steer(more.text, kind: more.isCorrection ? .correction : .appendClause, id: more.id) }
    loop.releaseActions()
  }

  private func split(into feed: AsyncThrowingStream<Data, Error>.Continuation) async {
    let began = ContinuousClock.now
    let seen = Streamed(feed)
    let user = JobPrompt.user(text: request, now: tools.now()), isStreaming = tools.isStreaming
    // One task that waits for its split for long is worse than one without.
    let limit = Task {
      try? await Task.sleep(for: .seconds(10))
      if !Task.isCancelled, isStreaming, !seen.hasBegun { feed.finish(throwing: Problem("The split took too long.")) }
      try? await Task.sleep(for: .seconds(10))
      if !Task.isCancelled { feed.finish(throwing: Problem("The split took too long.")) }
    }
    defer { limit.cancel() }
    do {
      let (text, tokens) = try await ResponseTimingHook.$onTextDelta.withValue({ seen.take($0) }) {
        try await tools.splitter.reply(system: JobPrompt.system, user: user)
      }
      loop.noteModelCall(.split, seconds: Self.seconds(since: began), tokens: tokens)
      seen.finish(with: text)
    } catch {
      feed.finish(throwing: error)
    }
  }

  /// Passes the reply on in pieces, and at the end what did not come in pieces.
  private final class Streamed: Sendable {
    private let feed: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    nonisolated(unsafe) private var text = ""
    init(_ feed: AsyncThrowingStream<Data, Error>.Continuation) { self.feed = feed }
    var hasBegun: Bool { lock.withLock { !text.isEmpty } }
    func take(_ piece: String) {
      lock.withLock { text += piece }
      feed.yield(Data(piece.utf8))
    }
    func finish(with whole: String) {
      let had = lock.withLock { text }
      if had.isEmpty { feed.yield(Data(whole.utf8)) } else if whole.hasPrefix(had) {
        feed.yield(Data(whole.dropFirst(had.count).utf8))
      }
      feed.finish()
    }
  }

  private func makeConductor() -> Conductor {
    let count: (AgentRequestReason) -> ModelCallReport = { [weak self] reason in
      { [weak self] _, seconds, tokens in self?.loop.noteModelCall(reason, seconds: seconds, tokens: tokens ?? 0) }
    }
    let tool = ToolLane(
      approvals: tools.approvals,
      askApproval: { [weak self] kind, summary in await self?.approve(kind, summary) ?? false },
      // One that still waits for its turn must not take away the question of another job.
      cancelApproval: { [weak self] in if self?.approving == $0 { self?.loop.withdrawQuestion() } },
      reminderStore: tools.reminders, eventStore: tools.events, noteWriter: tools.notes,
      opener: PoliteOpener(tools.opener, waits: { [weak self] in await self?.userIsDone() ?? false }) { [weak self] in
        self?.addressesBefore ?? []
      },
      approvalTimeout: .seconds(900), now: tools.now)
    toolLane = tool
    let screen = ScreenLane(
      worker: ScreenTurn(self), brain: { [tools] in tools.brain },
      context: { [weak self] in self?.context(for: $0) ?? ScreenJobContext() })
    let lookup = LookupLane(client: tools.search, onModelCall: count(.lookup))
    let conductor = Conductor(
      toolLane: tool,
      lookupLane: lookup,
      pageLane: PageLane(
        brain: { [tools] in tools.brain }, makeWorker: tools.makePage, opening: { lookup.results(for: $0) },
        onModelCall: count(.page)),
      screenLane: screen,
      // Questions are timed here, from when they are really shown.
      limits: ConductorLimits(maxPages: PageLane.maxPages, questionTimeout: .seconds(3600)), clock: tools.clock,
      onQuestion: { [weak self] in self?.ask($0) })
    conductor.onSplit = { [weak self] in await self?.take($0) ?? false }
    return conductor
  }

  /// The split is good. Several jobs, or one that needs no screen, are worth it.
  private func take(_ jobs: [PlannedJob]) async -> Bool {
    guard jobs.count > 2 || jobs.contains(where: { $0.job.work != .screen }) else { return false }
    guard await loop.actionsSettled() else {
      loop.stop(Self.lostStep)
      return false
    }
    guard !isOver, loop.state.isActive else { return false }
    for job in jobs { planned[job.id] = job }
    before = request.already + loop.log.compactMap { $0.outcome == .done ? $0.text : nil }
    addressesBefore = loop.openedAddresses
    loop.continueAsChain(goal: request.text)
    isChain = true
    // Before anything begins: it may be about what is to begin.
    let said = early
    early = []
    for more in said { follow(more.text, id: more.id, isCorrection: more.isCorrection) }
    return true
  }

  private func context(for job: Job) -> ScreenJobContext {
    var context = tools.context(job, request.text)
    context.already = before
    if !wentOnScreen {
      // It is there already.
      if !before.isEmpty { context.opening = nil }
    }
    wentOnScreen = true
    return context
  }

  // MARK: The screen

  /// One job at a time, never while a question is open or the user is busy.
  private final class ScreenTurn: ScreenWorker {
    private weak var run: ChainRun?
    init(_ run: ChainRun) { self.run = run }
    var requestRecords: [AgentRequestRecord] { [] }
    func runPart(_ part: ChainPart, brain: any AgentBrain) async -> PartEnding {
      guard let run, await run.stage.enter(.work) else { return .stopped }
      defer { run.stage.leave() }
      guard await run.userIsDone(), !run.isOver else { return .stopped }
      // A step of the job before may still be on its way.
      guard await run.loop.actionsSettled() else { return .failed("The step before it did not come back.") }
      guard !run.isOver, !Task.isCancelled else { return .stopped }
      run.tools.prepare(part)
      return await run.loop.runPart(part, brain: brain)
    }
  }

  /// False when it was cancelled.
  private func userIsDone() async -> Bool {
    while !Task.isCancelled {
      let quiet = tools.quiet(), age = Self.seconds(since: began)
      if !loop.isPaused, quiet >= 1.2 || quiet >= age { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  /// Opens nothing in front of a user who is typing, and nothing twice.
  private final class PoliteOpener: Opener {
    private let opener: any Opener
    private let waits: () async -> Bool
    private let opened: () -> [URL]
    init(_ opener: any Opener, waits: @escaping () async -> Bool, opened: @escaping () -> [URL]) {
      (self.opener, self.waits, self.opened) = (opener, waits, opened)
    }
    func resolveApp(_ name: String) -> String? { opener.resolveApp(name) }
    func bundleID(for appName: String) -> String? { opener.bundleID(for: appName) }
    func handlerApp(for url: URL) -> (name: String, bundleID: String?, url: URL)? { opener.handlerApp(for: url) }
    func openApp(_ name: String) async throws -> OpenedAppInfo {
      guard await waits() else { throw CancellationError() }
      return try await opener.openApp(name)
    }
    func openAddress(_ url: URL, handler: (name: String, bundleID: String?, url: URL)) async throws -> OpenedAppInfo {
      guard await waits() else { throw CancellationError() }
      func place(_ url: URL) -> String {
        let shown = url.absoluteString
        return url.path().isEmpty && url.query() == nil && url.fragment() == nil ? shown + "/" : shown
      }
      // It was seen to open; only its browser has to be in front.
      if opened().contains(where: { place($0) == place(url) }) { return try await opener.openApp(handler.name) }
      return try await opener.openAddress(url, handler: handler)
    }
    func activate(bundleID: String?, name: String) async {
      guard await waits() else { return }
      await opener.activate(bundleID: bundleID, name: name)
    }
  }

  // MARK: Questions

  private func approve(_ kind: ToolKind, _ summary: String) async -> Bool {
    guard await stage.enter(.work) else { return false }
    defer { stage.leave() }
    guard !Task.isCancelled else { return false }
    approving = kind
    defer { approving = nil }
    return await loop.confirmBetweenParts(summary, reason: "You are asked before everyday steps such as this one.")
  }

  private func ask(_ question: ConductorQuestion) {
    asking = Task { [weak self] in
      guard let self, await stage.enter(.question) else { return }
      var answer: String?
      if conductor?.activeQuestion == question {
        shown = question
        answer = await loop.askBetweenParts(question.question)
        shown = nil
      }
      stage.leave()
      guard !isOver, conductor?.activeQuestion == question else { return }
      guard let answer, let job = planned[question.jobID] else { conductor?.failQuestion(jobID: question.jobID); return }
      let resolved = await resolve(job, question: question.question, answer: answer)
      guard !isOver else { return }
      planned[job.id] = resolved
      conductor?.answerQuestion(jobID: job.id, with: resolved)
    }
  }

  private func resolve(_ job: PlannedJob, question: String, answer: String) async -> PlannedJob {
    let began = ContinuousClock.now
    let user = JobPrompt.answer(answer, to: question, job: job, now: tools.now(), apps: request.installedApps)
    if let (text, tokens) = try? await tools.splitter.reply(system: JobPrompt.system, user: user) {
      loop.noteModelCall(.split, seconds: Self.seconds(since: began), tokens: tokens)
      let line = text.split(whereSeparator: \.isNewline).first { $0.contains("\"id\"") }
      if let line,
        case .success(let done) = JobPlanValidator.validateAnswer(
          String(line), for: job, answer: answer, said: request.text, now: tools.now(), installedApps: request.installedApps),
        done.ask == nil
      {
        return done
      }
    }
    // The screen can work with it as it was said.
    let words = job.job.words + " " + answer
    return PlannedJob(
      Job(id: job.id, words: words, goal: "\(job.job.goal) (\(question) \(answer))", needs: job.job.needs,
          after: job.job.after, work: .screen), wordIndices: job.wordIndices)
  }

  /// Nobody has to rescue it: a question that stays open does not hold up the rest for good.
  func loopChanged(_ state: AgentLoop.State) {
    unanswered?.cancel()
    unanswered = nil
    guard isChain, !isOver, loop.isPartRunning else { return }
    let ids = (loop.pendingQuestionID, loop.pendingConfirmationID)
    guard ids.0 != nil || ids.1 != nil else { return }
    unanswered = Task { [weak self] in
      try? await self?.tools.clock.sleep(for: .seconds(60))
      guard !Task.isCancelled, let self, !isOver else { return }
      if let id = ids.0, loop.pendingQuestionID == id {
        _ = loop.leaveUnanswered(id: id)
      } else if let id = ids.1, loop.pendingConfirmationID == id {
        // Longer when nothing else has to wait for it, but not for good.
        if !jobs.contains(where: { $0.state == .waiting && $0.work == .screen }) {
          try? await tools.clock.sleep(for: .seconds(120))
        }
        guard !Task.isCancelled, !isOver, loop.pendingConfirmationID == id else { return }
        _ = loop.respond(id: id, approved: false)
      }
    }
  }

  // MARK: More words

  /// Something else was said while the jobs run. False: whoever asked should do as with any other task.
  func hear(_ text: String, id: UUID, isCorrection: Bool) -> Bool {
    guard !isOver, !isChain || conductor?.isRunning == true else { return false }
    // The job that asks is the one that is spoken to.
    if loop.isPartRunning, loop.pendingQuestionID != nil || loop.pendingConfirmationID != nil { return false }
    guard heard.insert(id).inserted else { return true }
    if isChain { follow(text, id: id, isCorrection: isCorrection) } else {
      early.append((text, id, isCorrection))
      updateHolding()
    }
    return true
  }

  /// Nothing new begins while a correction is being understood, or while the user has said "pause".
  func updateHolding() {
    conductor?.isHolding = !isPutRight || early.contains { $0.isCorrection } || loop.isPaused && !loop.isUserInControl
  }

  private func follow(_ text: String, id: UUID, isCorrection: Bool) {
    let known = Set(1...max(1, JobWords(request.text).tokens.count))
    let all = request.text + ". " + text
    request.text = all
    openFollowUps += 1
    conductor?.isExpectingMore = true
    if isCorrection { hold() }
    let last = followUps
    followUps = Task { [weak self] in
      await last?.value
      await self?.follow(text, all: all, known: known, isCorrection: isCorrection, id: id)
      self?.followUpEnded()
    }
  }

  /// Nothing may go on with what is perhaps wrong.
  private func hold() {
    isPutRight = false
    updateHolding()
    if loop.isPartRunning { loop.holdActions() }
  }

  private func followUpEnded() {
    openFollowUps -= 1
    guard openFollowUps == 0, !isOver else { return }
    loop.releaseActions()
    isPutRight = true
    updateHolding()
    conductor?.isExpectingMore = false
  }

  private func follow(_ text: String, all: String, known: Set<Int>, isCorrection: Bool, id: UUID) async {
    guard !isOver, let conductor else { return }
    if isCorrection {
      // What is being written at this moment is there in a second, and then it is known.
      let end = ContinuousClock.now + .seconds(3)
      while conductor.writing.count > toolLane?.waitingForUser ?? 0, ContinuousClock.now < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
      guard !isOver else { return }
    }
    var user = JobPrompt.more(
      request: all, jobs: conductor.snapshot.entries, now: tools.now(), apps: request.installedApps, done: known)
    var change: JobFollowUp?
    // Also when more words turn out to take something away.
    var isCorrection = isCorrection
    // A correction is worth a second try.
    for isLast in [false, true] where !isLast || isCorrection {
      let began = ContinuousClock.now
      let reply = try? await tools.splitter.reply(system: JobPrompt.system, user: user)
      guard !isOver else { return }
      if let reply { loop.noteModelCall(.split, seconds: Self.seconds(since: began), tokens: reply.tokens) }
      let existing = conductor.snapshot.entries.compactMap { planned[$0.id] }
      let found = reply.flatMap {
        JobFollowUp(
          $0.0, request: all, known: known, existing: existing, now: tools.now(),
          installedApps: request.installedApps, region: Locale.current.region?.identifier)
      }
      if let reply, !isCorrection, JobFollowUp.takesAway(reply.0) {
        // It is one after all.
        isCorrection = true
        hold()
      }
      // It has to say what becomes of the old jobs, or both versions would be done.
      guard let found, found.saysDropped || !isCorrection else { continue }
      let left = conductor.dependents(of: found.dropped)
      guard left.isEmpty else {
        user += JobPrompt.left(left)
        continue
      }
      let forgotten = found.forgotten(of: existing)
      guard forgotten.isEmpty else {
        // When it is no better the second time, one task sorts it out with all the words.
        user += JobPrompt.again(forgotten)
        continue
      }
      change = found
      break
    }
    let next = (conductor.snapshot.entries.map(\.id).max() ?? 0) + 1
    if let change {
      guard await drop(change.dropped) else { return }
      // It was too late to stop these.
      let made: [(Job, String)] = conductor.snapshot.entries.filter {
        change.dropped.contains($0.id) && $0.state.mayHaveHappened && $0.work.changesSomething
      }.compactMap { entry in planned[entry.id].map { ($0.job, entry.state.short) } }
      if let jobs = change.changing(made, of: Array(planned.values), text: text, words: all, nextID: next) { return add(jobs) }
      isCorrection = true
    }
    if isCorrection {
      // Which job it means is not clear, so none of them goes on as it was. One task does the rest, with
      // all the words before it.
      let open = Set(conductor.snapshot.entries.filter { !$0.state.isFinished }.map(\.id))
      guard await drop(open) else { return }
      add([PlannedJob(Job(
        id: next, words: all,
        goal: "\(all)\nThe last sentence corrects the ones before it. So far:\n\(Self.list(conductor.snapshot.entries))\nDo what is still wanted, and nothing twice.",
        work: .screen))])
    } else if loop.isPartRunning {
      // As with any other task: it hears it itself.
      _ = loop.steer(text, kind: .appendClause, id: id)
    } else {
      add([PlannedJob(Job(id: next, words: text, goal: text, work: .screen))])
    }
  }

  /// Takes jobs back and waits until it is known what each of them did. False when all is over.
  private func drop(_ ids: Set<Int>) async -> Bool {
    guard let conductor else { return false }
    takenBack.formUnion(ids)
    _ = conductor.correct(jobIDs: ids)
    // Nobody needs that answer any more.
    if let shown, conductor.activeQuestion != shown { loop.withdrawQuestion() }
    await conductor.settled(ids)
    let isSettled = await loop.actionsSettled()
    guard !isOver else { return false }
    // It may still happen, so nothing can be put in its place.
    if !isSettled { loop.stop(Self.lostStep) }
    return isSettled
  }

  private static func list(_ entries: [JobLedgerEntry]) -> String {
    entries.map { "\($0.goal): \($0.state.short)" }.joined(separator: "\n")
  }

  private func add(_ jobs: [PlannedJob]) {
    for job in jobs { planned[job.id] = job }
    conductor?.append(jobs)
  }

  private static func seconds(since start: ContinuousClock.Instant) -> Double {
    (ContinuousClock.now - start) / .seconds(1)
  }
}

extension JobState {
  fileprivate var short: String {
    switch self {
    case .done: "done"
    case .unsure: "perhaps done, look before you do it"
    default: "not done"
    }
  }
  fileprivate var mayHaveHappened: Bool {
    switch self { case .done, .unsure: true; default: false }
  }
}

extension JobPrompt {
  fileprivate static func user(text request: ChainRun.Request, now: Date) -> String {
    user(request: request.text, now: now, apps: request.installedApps, done: request.done)
  }
}

/// Who may use the one place where the user is asked and the one screen: one at a time, work before
/// questions, because the user can wait for a question but not for the work.
@MainActor final class Stage {
  enum Turn { case work, question }
  private var isTaken = false
  private var isClosed = false
  private var waiting: [(id: UUID, turn: Turn, wake: CheckedContinuation<Bool, Never>)] = []

  /// False when it was cancelled or closed while it waited.
  func enter(_ turn: Turn) async -> Bool {
    if Task.isCancelled || isClosed { return false }
    if !isTaken {
      isTaken = true
      return true
    }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { wake in
        if Task.isCancelled || isClosed { wake.resume(returning: false) } else { waiting.append((id, turn, wake)) }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.giveUp(id) }
    }
  }

  func leave() {
    guard !waiting.isEmpty else { return isTaken = false }
    let next = waiting.firstIndex { $0.turn == .work } ?? 0
    waiting.remove(at: next).wake.resume(returning: true)
  }

  func close() {
    isClosed = true
    let all = waiting
    waiting = []
    for one in all { one.wake.resume(returning: false) }
  }

  private func giveUp(_ id: UUID) {
    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
    waiting.remove(at: index).wake.resume(returning: false)
  }
}
