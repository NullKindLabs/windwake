import Foundation

#if DEBUG
  /// Chooses between today's exact resting rules (tests/smoke only) and the improved ones.
  public enum ScreenRestPolicy: String, Sendable, Equatable {
    case legacy
    case improved
  }
#endif

/// What happened right before this screen observation.
public enum ScreenRestTrigger: Sendable, Equatable {
  /// First look at an app that was already in front before any step ran.
  case untouched
  /// A plain click or action (legacy patience: 650 ms).
  case click
  /// Opening a menu or choosing a menu command (may open late).
  case menu
  /// A non-enter key press (legacy patience: 350 ms).
  case keyPress
  /// Navigation, submit, enter, or default step (legacy patience: 900 ms).
  case navigationOrDefault
  /// Checking whether a planned finish proof text has appeared.
  case finishCheck
}

/// Fixed settings for one `observe()` cycle. All times are milliseconds.
public struct ScreenRestConfig: Sendable, Equatable {
  public var trigger: ScreenRestTrigger
  public var isFirstActivation: Bool
  public var expectsWebContent: Bool
  public var embeddedWebApp: Bool
  public var hasObserver: Bool
  /// True when this app has already emitted AX change notifications.
  public var reportsChangesWell: Bool
  public var expectsNewPage: Bool
  /// True when the screen before the step already had an indeterminate spinner in view.
  public var wasBusyBefore: Bool
  /// True when the screen before the step already had a page that did not report loaded.
  public var wasUnloadedBefore: Bool
  /// True only when the next step is already planned (allows shorter unchanged-click patience).
  public var nextIsPlanned: Bool
  public var heardBeforeStep: Int
  public var isUntouched: Bool
  public var patienceMs: Int
  public var deadlineMs: Int
  public var restMs: Int
  public var pauseMs: Int
  /// Wait threshold for an unchanged plain click when the next step is planned.
  public var unchangedClickPatienceMs: Int
  /// Wait threshold for a loaded page whose controls stopped changing while live text ticks.
  public var liveStableAgeMs: Int
  /// Maximum extra time to wait for a new spinner or unloaded page once content has been still.
  public var maxLoadingStillWaitMs: Int

  public init(
    trigger: ScreenRestTrigger = .navigationOrDefault,
    isFirstActivation: Bool = false,
    expectsWebContent: Bool = false,
    embeddedWebApp: Bool = false,
    hasObserver: Bool = true,
    reportsChangesWell: Bool = false,
    expectsNewPage: Bool = false,
    wasBusyBefore: Bool = false,
    wasUnloadedBefore: Bool = false,
    nextIsPlanned: Bool = false,
    heardBeforeStep: Int = 0,
    isUntouched: Bool = false,
    patienceMs: Int? = nil,
    deadlineMs: Int? = nil,
    restMs: Int? = nil,
    pauseMs: Int? = nil,
    unchangedClickPatienceMs: Int = 200,
    liveStableAgeMs: Int = 250,
    maxLoadingStillWaitMs: Int = 1_200
  ) {
    self.trigger = trigger
    self.isFirstActivation = isFirstActivation
    self.expectsWebContent = expectsWebContent
    self.embeddedWebApp = embeddedWebApp
    self.hasObserver = hasObserver
    self.reportsChangesWell = reportsChangesWell
    self.expectsNewPage = expectsNewPage
    self.wasBusyBefore = wasBusyBefore
    self.wasUnloadedBefore = wasUnloadedBefore
    self.nextIsPlanned = nextIsPlanned
    self.heardBeforeStep = heardBeforeStep
    self.isUntouched = isUntouched
    self.patienceMs =
      patienceMs
      ?? {
        switch trigger {
        case .click, .menu: 650
        case .keyPress: 350
        case .untouched, .navigationOrDefault, .finishCheck: 900
        }
      }()
    self.deadlineMs = deadlineMs ?? (isFirstActivation ? 12_000 : expectsWebContent ? 5_000 : 1_500)
    self.restMs = restMs ?? (expectsNewPage ? 350 : expectsWebContent ? 120 : 60)
    self.pauseMs = pauseMs ?? (expectsWebContent ? 250 : 120)
    self.unchangedClickPatienceMs = max(60, unchangedClickPatienceMs)
    self.liveStableAgeMs = max(100, liveStableAgeMs)
    self.maxLoadingStillWaitMs = max(0, maxLoadingStillWaitMs)
  }
}

/// Action to take before the first screen read.
public struct ScreenRestStart: Sendable, Equatable {
  /// When true, begin the first read immediately so it overlaps with the quiet window.
  public var startReadImmediately: Bool
  /// Optional settle duration to wait before the first read (used in legacy mode or without observer).
  public var settleForMs: Int?
  /// Optional upper bound for that pre-read settle wait.
  public var untilMs: Int?
  public var reason: ScreenRestReason

  public init(
    startReadImmediately: Bool,
    settleForMs: Int? = nil,
    untilMs: Int? = nil,
    reason: ScreenRestReason
  ) {
    self.startReadImmediately = startReadImmediately
    self.settleForMs = settleForMs
    self.untilMs = untilMs
    self.reason = reason
  }
}

/// One screen read fed into `ScreenRest`.
public struct ScreenRestRead: Sendable, Equatable {
  /// Time (ms since observation start) when the read finished.
  public var atMs: Int
  /// Duration of the read itself in ms.
  public var readDurationMs: Int
  /// Observer change count just before the read began (nil when there is no observer).
  public var markBeforeRead: Int?
  /// Observer change count just after the read finished (nil when there is no observer).
  public var markAfterRead: Int?
  /// Time (ms since observation start) of the most recent AX event, if any.
  public var lastEventMs: Int?
  public var matchesBefore: Bool
  public var matchesPrevious: Bool
  public var matchesPreviousShape: Bool
  public var matchesPreviousAddress: Bool
  public var hasPage: Bool
  public var hasSearchField: Bool
  public var isLoaded: Bool
  public var isBusy: Bool
  public var isGone: Bool
  public var hasArrived: Bool
  public var isPageTrackerExhausted: Bool
  /// True when a planned next target is already present, enabled, non-secure, and unchanged in place.
  public var plannedTargetStable: Bool
  /// True when a planned finish proof text is newly present and valid on this read.
  public var finishTextSeen: Bool

  public init(
    atMs: Int,
    readDurationMs: Int = 0,
    markBeforeRead: Int? = nil,
    markAfterRead: Int? = nil,
    lastEventMs: Int? = nil,
    matchesBefore: Bool = false,
    matchesPrevious: Bool = false,
    matchesPreviousShape: Bool = false,
    matchesPreviousAddress: Bool = true,
    hasPage: Bool = false,
    hasSearchField: Bool = false,
    isLoaded: Bool = false,
    isBusy: Bool = false,
    isGone: Bool = false,
    hasArrived: Bool = true,
    isPageTrackerExhausted: Bool = false,
    plannedTargetStable: Bool = false,
    finishTextSeen: Bool = false
  ) {
    self.atMs = max(0, atMs)
    self.readDurationMs = max(0, readDurationMs)
    self.markBeforeRead = markBeforeRead
    self.markAfterRead = markAfterRead
    self.lastEventMs = lastEventMs
    self.matchesBefore = matchesBefore
    self.matchesPrevious = matchesPrevious
    self.matchesPreviousShape = matchesPreviousShape
    self.matchesPreviousAddress = matchesPreviousAddress
    self.hasPage = hasPage
    self.hasSearchField = hasSearchField
    self.isLoaded = isLoaded
    self.isBusy = isBusy
    self.isGone = isGone
    self.hasArrived = hasArrived
    self.isPageTrackerExhausted = isPageTrackerExhausted
    self.plannedTargetStable = plannedTargetStable
    self.finishTextSeen = finishTextSeen
  }
}

/// Coarse reason explaining a `ScreenRestDecision`.
public enum ScreenRestReason: String, Sendable, Equatable {
  case untouched
  case settled
  case liveStable
  case plannedTargetReady
  case finishTextSeen
  case pageTrackerExhausted
  case loadingCapped
  case loadedTimeout
  case unchangedFast
  case deadline
  case waitForSettle
  case waitForChange
  case waitForLoading
  case waitForPageArrival
  case waitForPatience
  case retryPoll
}

/// Decision returned after each read (or skipped read).
public enum ScreenRestDecision: Sendable, Equatable {
  case takeIt(reason: ScreenRestReason)
  /// Wait until `atMs` (or until `changeCount` passes `waitForEventAfter`).
  /// When `skipReadIfUnchanged` is true and no event arrives, call `evaluateUnchanged`
  /// instead of re-reading the same AX tree.
  case readAgain(
    atMs: Int,
    waitForEventAfter: Int?,
    skipReadIfUnchanged: Bool,
    reason: ScreenRestReason
  )
  case giveUp(reason: ScreenRestReason)
}

/// Pure state machine deciding whether the screen is at rest, needs another read, or timed out.
public struct ScreenRest: Sendable, Equatable {
  public let config: ScreenRestConfig
  #if DEBUG
    public let policy: ScreenRestPolicy
  #endif
  private(set) var readCount = 0
  private(set) var matchingShapeCount = 0
  /// When content first became unchanged/quiet while waiting on a new spinner or unloaded page.
  private var stillSinceMs: Int?
  private var lastRead: ScreenRestRead?

  public init(config: ScreenRestConfig) {
    self.config = config
    #if DEBUG
      self.policy = .improved
    #endif
  }

  #if DEBUG
    public init(config: ScreenRestConfig, policy: ScreenRestPolicy) {
      self.config = config
      self.policy = policy
    }
  #endif

  /// What to do before the first read.
  public func startAction() -> ScreenRestStart {
    if config.isUntouched {
      return ScreenRestStart(startReadImmediately: true, reason: .untouched)
    }
    #if DEBUG
      let useImproved = policy == .improved
    #else
      let useImproved = true
    #endif
    if useImproved {
      if config.trigger == .finishCheck {
        return ScreenRestStart(startReadImmediately: true, reason: .finishTextSeen)
      }
      // Overlap the first AX read with the quiet window when we have an observer to tell us
      // if anything changed while the read was in flight.
      if config.hasObserver {
        return ScreenRestStart(startReadImmediately: true, reason: .waitForSettle)
      }
    }
    let until = min(config.deadlineMs, config.pauseMs)
    return ScreenRestStart(
      startReadImmediately: false,
      settleForMs: config.restMs,
      untilMs: until,
      reason: .waitForSettle)
  }

  /// Evaluates a completed screen read.
  public mutating func evaluate(_ read: ScreenRestRead) -> ScreenRestDecision {
    readCount += 1
    if read.matchesPreviousShape && read.matchesPreviousAddress && readCount > 1 {
      matchingShapeCount += 1
    } else {
      matchingShapeCount = 1
    }
    lastRead = read

    #if DEBUG
      if policy == .legacy {
        return evaluateLegacy(read)
      }
    #endif
    return evaluateImproved(read)
  }

  /// Called when `readAgain` asked to skip a redundant read and no AX change event arrived
  /// before the wake time.
  public mutating func evaluateUnchanged(
    atMs: Int,
    mark: Int?,
    lastEventMs: Int?
  ) -> ScreenRestDecision {
    guard var synthetic = lastRead else {
      return .readAgain(
        atMs: min(config.deadlineMs, atMs + config.pauseMs),
        waitForEventAfter: mark,
        skipReadIfUnchanged: false,
        reason: .retryPoll)
    }
    synthetic.atMs = max(synthetic.atMs, atMs)
    synthetic.readDurationMs = 0
    synthetic.markBeforeRead = mark
    synthetic.markAfterRead = mark
    synthetic.lastEventMs = lastEventMs
    synthetic.matchesPrevious = true
    synthetic.matchesPreviousShape = true
    synthetic.matchesPreviousAddress = true
    return evaluate(synthetic)
  }

  #if DEBUG
    // MARK: - Today's exact rules (tests and --check-waits only)

    private func evaluateLegacy(_ read: ScreenRestRead) -> ScreenRestDecision {
      let age = read.atMs
      let mark = read.markBeforeRead
      let isStill =
        mark != nil
        && read.markAfterRead == mark
        && (mark! > config.heardBeforeStep || config.isUntouched)
      let isSame = readCount > 1 && read.matchesPrevious
      let isLive =
        read.isLoaded
        && age > 600
        && readCount > 1
        && read.matchesPreviousShape
      let pageReady =
        !config.expectsWebContent
        || read.hasPage
        || (config.embeddedWebApp && read.hasSearchField)
      let isSettled = (isStill || isSame || isLive) && pageReady
      let isThere = config.expectsNewPage ? (age > 1_500 || read.hasArrived) : true

      if config.embeddedWebApp && read.isPageTrackerExhausted && !read.hasPage && !read.hasSearchField {
        return .takeIt(reason: .pageTrackerExhausted)
      }
      if isSettled && isThere && (!read.matchesBefore || age > config.patienceMs) {
        return .takeIt(
          reason: config.isUntouched ? .untouched : (isLive && !isStill && !isSame ? .liveStable : .settled))
      }
      if read.isLoaded && age > 2_500 {
        return .takeIt(reason: .loadedTimeout)
      }
      if age >= config.deadlineMs {
        return .giveUp(reason: .deadline)
      }
      let again = min(config.deadlineMs, age + config.pauseMs)
      let reason: ScreenRestReason =
        !pageReady ? .waitForLoading : !isThere ? .waitForPageArrival : !isSettled ? .waitForSettle : .waitForPatience
      return .readAgain(
        atMs: again,
        waitForEventAfter: mark,
        skipReadIfUnchanged: false,
        reason: reason)
    }
  #endif

  // MARK: - Improved rules

  private mutating func evaluateImproved(_ read: ScreenRestRead) -> ScreenRestDecision {
    let age = read.atMs
    let markBefore = read.markBeforeRead
    let markAfter = read.markAfterRead ?? markBefore
    let eventsChangedDuringRead =
      markBefore != nil && markAfter != nil && markAfter != markBefore
    let pageReady =
      !config.expectsWebContent
      || read.hasPage
      || (config.embeddedWebApp && read.hasSearchField)

    // Busy or "not loaded" delays only when it is new since the step (or a new page is expected).
    let busyIsNew = read.isBusy && (config.expectsNewPage || !config.wasBusyBefore)
    let unloadedIsNew =
      config.expectsWebContent && read.hasPage && !read.isLoaded
      && (config.expectsNewPage || !config.wasUnloadedBefore)
    let rawLoading = busyIsNew || unloadedIsNew

    // Track how long content has stayed still so a never-ending spinner or a page that never
    // reports loaded waits at most `maxLoadingStillWaitMs` extra once content stops changing.
    if eventsChangedDuringRead || (readCount > 1 && !read.matchesPrevious) {
      stillSinceMs = nil
    } else if stillSinceMs == nil {
      stillSinceMs = read.lastEventMs ?? age
    }
    let loadingStillElapsed = stillSinceMs.map { max(0, age - $0) } ?? 0
    let isLoadingCapped = rawLoading && loadingStillElapsed >= config.maxLoadingStillWaitMs
    let isLoading = rawLoading && !isLoadingCapped

    // Arrival wait keeps the old rule: a page that has not arrived is never "arrived" because of
    // the spinner cap.
    let isThere = config.expectsNewPage ? (age > 1_500 || read.hasArrived) : true

    // 1. Finish proof text wins immediately once visible and valid (even before the rest settles).
    if config.trigger == .finishCheck && read.finishTextSeen && !read.isGone {
      return .takeIt(reason: .finishTextSeen)
    }

    // 2. Embedded WebView tracker exhausted: stop waiting honestly.
    if config.embeddedWebApp && read.isPageTrackerExhausted && !read.hasPage && !read.hasSearchField {
      return .takeIt(reason: .pageTrackerExhausted)
    }

    // 3. Untouched first look with no new loading returns immediately.
    if config.isUntouched && !eventsChangedDuringRead && pageReady && !isLoading {
      return .takeIt(reason: .untouched)
    }

    // 4. Planned next target already present and unchanged in place: use it immediately
    //    without waiting for unrelated parts of the page, unless navigating, changing address,
    //    still on the unchanged pre-click screen, or showing a new spinner/unloaded page.
    if !config.expectsNewPage
      && read.plannedTargetStable
      && !read.matchesBefore
      && read.matchesPreviousAddress
      && !read.isGone
      && !busyIsNew
      && !unloadedIsNew
      && !eventsChangedDuringRead
      && pageReady
    {
      return .takeIt(reason: .plannedTargetReady)
    }

    // 5. Overall deadline reached: stop honestly and return the latest read.
    if age >= config.deadlineMs {
      return .giveUp(reason: .deadline)
    }

    // 6. Wait while a page is missing its web area, has a new spinner, is newly unloaded,
    //    or has not yet arrived at the requested page.
    if !pageReady || isLoading || !isThere {
      var again = min(config.deadlineMs, age + config.pauseMs)
      if eventsChangedDuringRead, let lastEv = read.lastEventMs {
        again = min(again, lastEv + config.restMs)
      }
      if let stillStart = stillSinceMs, rawLoading && !isLoadingCapped {
        again = min(again, stillStart + config.maxLoadingStillWaitMs)
      }
      let reason: ScreenRestReason = !pageReady || isLoading ? .waitForLoading : .waitForPageArrival
      // Poll even without events while loading/busy, because some apps hide spinners without notifying.
      return .readAgain(
        atMs: max(age + 1, again),
        waitForEventAfter: markAfter,
        skipReadIfUnchanged: false,
        reason: reason)
    }

    // 7. Compute quiet/settle flags before live-page fallback so settled pages report `.settled`.
    let quietMs: Int =
      if let lastEvent = read.lastEventMs {
        max(0, age - lastEvent)
      } else {
        age
      }
    let hasQuietWindow = quietMs >= config.restMs
    let sawNewEvent = markAfter.map { $0 > config.heardBeforeStep } ?? false
    // Shorten unchanged-click patience only when the next step is already planned and its target
    // is proven present, enabled, and unchanged in place across two reads.
    let canShortenUnchanged =
      config.nextIsPlanned
      && read.plannedTargetStable
      && config.hasObserver
      && config.reportsChangesWell
      && !config.expectsNewPage
      && (config.trigger == .click || config.trigger == .keyPress)
    let effectivePatience =
      canShortenUnchanged ? min(config.patienceMs, config.unchangedClickPatienceMs) : config.patienceMs
    let isStill =
      markAfter != nil
      && !eventsChangedDuringRead
      && (sawNewEvent || config.isUntouched)
      && hasQuietWindow
    let isSame = readCount > 1 && read.matchesPrevious && !eventsChangedDuringRead
    let isSettled = (isStill || isSame) && pageReady

    if isSettled && (!read.matchesBefore || age >= effectivePatience) {
      if isLoadingCapped {
        return .takeIt(reason: .loadingCapped)
      }
      if read.matchesBefore && canShortenUnchanged && !sawNewEvent {
        return .takeIt(reason: .unchangedFast)
      }
      return .takeIt(reason: config.isUntouched ? .untouched : .settled)
    }

    // 8. Check whether a loaded, non-busy web page is only ticking live text (clocks, counters)
    //    with unchanged controls. Handled BEFORE rejecting mid-read events so a fast ticker
    //    never spins until the deadline.
    let isLive =
      config.expectsWebContent
      && read.hasPage
      && read.isLoaded
      && !busyIsNew
      && age >= config.liveStableAgeMs
      && matchingShapeCount >= 2
      && read.matchesPreviousShape
      && read.matchesPreviousAddress
    if isLive && (!read.matchesBefore || age >= effectivePatience) {
      return .takeIt(reason: .liveStable)
    }

    // 9. If an AX event fired during the read, the snapshot may be mid-update: wait for quiet.
    if eventsChangedDuringRead, let markAfter {
      let target = min(config.deadlineMs, (read.lastEventMs ?? age) + config.restMs)
      let wakeAt = max(age + 1, target)
      let watchMark: Int? =
        (config.expectsWebContent && read.hasPage && read.isLoaded && read.matchesPreviousShape)
        ? nil : markAfter
      return .readAgain(
        atMs: wakeAt,
        waitForEventAfter: watchMark,
        skipReadIfUnchanged: false,
        reason: .waitForSettle)
    }

    // 10. Loaded page that keeps churning unrelated controls past the cap.
    if read.isLoaded && !busyIsNew && isThere && age > 2_500 {
      return .takeIt(reason: .loadedTimeout)
    }

    // 11. Planned next step with a proven stable target and no change yet after a plain click:
    //     wait to the fast patience cutoff (waking on any event), then take one fresh read
    //     before returning so a silent change cannot be missed.
    if canShortenUnchanged && read.matchesBefore && !sawNewEvent && age < effectivePatience {
      return .readAgain(
        atMs: min(config.deadlineMs, effectivePatience),
        waitForEventAfter: markAfter,
        skipReadIfUnchanged: false,
        reason: .waitForPatience)
    }

    // 12. Saw a change event, read captured it, just waiting for the remainder of the quiet window.
    if sawNewEvent && !hasQuietWindow, let lastEvent = read.lastEventMs {
      let quietDone = min(config.deadlineMs, lastEvent + config.restMs)
      if quietDone > age {
        return .readAgain(
          atMs: quietDone,
          waitForEventAfter: markAfter,
          skipReadIfUnchanged: true,
          reason: .waitForSettle)
      }
    }

    // 13. Full patience or unsure/silent app: keep polling on pause interval.
    let again: Int
    if read.matchesBefore && age < effectivePatience {
      again = min(config.deadlineMs, min(age + config.pauseMs, effectivePatience))
    } else {
      again = min(config.deadlineMs, age + config.pauseMs)
    }
    let reason: ScreenRestReason = !isSettled ? .waitForSettle : .waitForPatience
    let maySkip =
      config.hasObserver
      && config.reportsChangesWell
      && sawNewEvent
      && hasQuietWindow
      && !isLoading
    return .readAgain(
      atMs: max(age + 1, again),
      waitForEventAfter: markAfter,
      skipReadIfUnchanged: maySkip,
      reason: reason)
  }
}

#if DEBUG
  // MARK: - Virtual-clock simulation (used by both RestTests and --check-waits)

  /// Deterministic script of fake AX events and screen snapshots on a virtual millisecond clock.
  public struct ScreenRestScenario: Sendable {
    public struct Event: Sendable, Equatable {
      public var atMs: Int
      public init(atMs: Int) { self.atMs = atMs }
    }

    public struct StateFrame: Sendable, Equatable {
      public var fromMs: Int
      public var id: Int
      public var shape: Int
      public var address: Int
      public var hasPage: Bool
      public var hasSearchField: Bool
      public var isLoaded: Bool
      public var isBusy: Bool
      public var isGone: Bool
      public var hasArrived: Bool
      public var plannedTargetStable: Bool
      public var finishTextSeen: Bool

      public init(
        fromMs: Int,
        id: Int,
        shape: Int = 1,
        address: Int = 1,
        hasPage: Bool = false,
        hasSearchField: Bool = false,
        isLoaded: Bool = true,
        isBusy: Bool = false,
        isGone: Bool = false,
        hasArrived: Bool = true,
        plannedTargetStable: Bool = false,
        finishTextSeen: Bool = false
      ) {
        self.fromMs = fromMs
        self.id = id
        self.shape = shape
        self.address = address
        self.hasPage = hasPage
        self.hasSearchField = hasSearchField
        self.isLoaded = isLoaded
        self.isBusy = isBusy
        self.isGone = isGone
        self.hasArrived = hasArrived
        self.plannedTargetStable = plannedTargetStable
        self.finishTextSeen = finishTextSeen
      }
    }

    public var name: String
    public var config: ScreenRestConfig
    public var beforeID: Int?
    public var readDurationMs: Int
    public var events: [Event]
    public var frames: [StateFrame]

    public init(
      name: String,
      config: ScreenRestConfig,
      beforeID: Int? = nil,
      readDurationMs: Int = 25,
      events: [Event] = [],
      frames: [StateFrame]
    ) {
      self.name = name
      self.config = config
      self.beforeID = beforeID
      self.readDurationMs = readDurationMs
      self.events = events.sorted { $0.atMs < $1.atMs }
      self.frames = frames.sorted { $0.fromMs < $1.fromMs }
    }

    public struct Outcome: Sendable, Equatable {
      public var elapsedMs: Int
      public var reads: Int
      public var skippedReads: Int
      public var finalFrameID: Int
      public var reason: ScreenRestReason
      public var sawFinalFrame: Bool
      public var returnedWhileLoading: Bool
    }

    /// Runs the scenario deterministically on a virtual millisecond clock with zero real sleeping.
    public func run(policy: ScreenRestPolicy) -> Outcome {
      let cfg = config
      var machine = ScreenRest(config: cfg, policy: policy)
      var now = 0
      var reads = 0
      var skipped = 0
      var previous: StateFrame?
      var lastFinal = frames.last!

      func eventState(at t: Int) -> (count: Int, lastMs: Int?) {
        guard cfg.hasObserver else { return (0, nil) }
        var count = cfg.heardBeforeStep
        var last: Int?
        for ev in events where ev.atMs <= t {
          count += 1
          last = ev.atMs
        }
        return (count, last)
      }

      func nextEventAfter(count mark: Int, from start: Int, upTo end: Int) -> Int? {
        guard cfg.hasObserver else { return nil }
        let targetIndex = mark - cfg.heardBeforeStep
        guard targetIndex >= 0 && targetIndex < events.count else { return nil }
        let evTime = events[targetIndex].atMs
        if evTime <= start { return start }
        return evTime <= end ? evTime : nil
      }

      func frame(at t: Int) -> StateFrame {
        var chosen = frames[0]
        for f in frames where f.fromMs <= t { chosen = f }
        return chosen
      }

      let start = machine.startAction()
      if !start.startReadImmediately, let settle = start.settleForMs {
        let limit = min(cfg.deadlineMs, start.untilMs ?? cfg.deadlineMs)
        while now < limit {
          let ev = eventState(at: now)
          let ready = min(limit, (ev.lastMs ?? 0) + settle)
          if now >= ready { break }
          if let nextEv = nextEventAfter(count: ev.count, from: now, upTo: ready) {
            now = max(now + 1, nextEv)
          } else {
            now = ready
          }
        }
      }

      let finalFrameID = frames.last!.id
      var guardSteps = 0
      while guardSteps < 500 {
        guardSteps += 1
        let markBefore = cfg.hasObserver ? eventState(at: now).count : nil
        let readStart = now
        now += readDurationMs
        reads += 1
        let f = frame(at: now)
        let after = eventState(at: now)
        let markAfter = cfg.hasObserver ? after.count : nil
        let read = ScreenRestRead(
          atMs: now,
          readDurationMs: now - readStart,
          markBeforeRead: markBefore,
          markAfterRead: markAfter,
          lastEventMs: after.lastMs,
          matchesBefore: beforeID == f.id,
          matchesPrevious: previous?.id == f.id,
          matchesPreviousShape: previous?.shape == f.shape,
          matchesPreviousAddress: previous.map { $0.address == f.address } ?? true,
          hasPage: f.hasPage,
          hasSearchField: f.hasSearchField,
          isLoaded: f.isLoaded,
          isBusy: f.isBusy,
          isGone: f.isGone,
          hasArrived: f.hasArrived,
          plannedTargetStable: f.plannedTargetStable,
          finishTextSeen: f.finishTextSeen)
        previous = f
        lastFinal = f

        var decision = machine.evaluate(read)
        while true {
          switch decision {
          case .takeIt(let reason), .giveUp(let reason):
            let loading = (cfg.expectsWebContent && f.hasPage && !f.isLoaded) || f.isBusy
            return Outcome(
              elapsedMs: now,
              reads: reads,
              skippedReads: skipped,
              finalFrameID: f.id,
              reason: reason,
              sawFinalFrame: f.id == finalFrameID,
              returnedWhileLoading: loading && reason != .deadline && reason != .loadingCapped)
          case .readAgain(let atMs, let waitMark, let canSkip, _):
            let limit = max(now, atMs)
            let wakeEv = waitMark.flatMap { nextEventAfter(count: $0, from: now, upTo: limit) }
            if let wakeEv {
              now = max(now, wakeEv)
              break
            }
            now = limit
            if canSkip {
              skipped += 1
              let evNow = eventState(at: now)
              decision = machine.evaluateUnchanged(
                atMs: now,
                mark: cfg.hasObserver ? evNow.count : nil,
                lastEventMs: evNow.lastMs)
              continue
            }
            break
          }
          break
        }
      }
      return Outcome(
        elapsedMs: now,
        reads: reads,
        skippedReads: skipped,
        finalFrameID: lastFinal.id,
        reason: .deadline,
        sawFinalFrame: lastFinal.id == finalFrameID,
        returnedWhileLoading: false)
    }
  }
#endif
