#if DEBUG
  import AppKit
  import Foundation
  import OpenfallCore

  /// `--check-waits`: fake screens on a virtual clock comparing today's wait rules with `ScreenRest`.
  @MainActor enum WaitSmoke {
    static let isAsked = CommandLine.arguments.contains("--check-waits")

    static func run() {
      let app = NSApplication.shared
      app.setActivationPolicy(.prohibited)
      Task { @MainActor in await runIfAsked() }
      app.run()
    }

    static func runIfAsked() async {
      setvbuf(stdout, nil, _IOLBF, 0)
      var failed = false
      func check(_ ok: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
        print(ok ? "PASS" : "FAIL", label, ok ? "" : detail())
        if !ok { failed = true }
      }

      let scenarios: [ScreenRestScenario] = [
        ScreenRestScenario(
          name: "static app (planned + proven target)",
          config: ScreenRestConfig(
            trigger: .click, hasObserver: true, reportsChangesWell: true,
            nextIsPlanned: true, heardBeforeStep: 4),
          beforeID: 1,
          readDurationMs: 25,
          frames: [.init(fromMs: 0, id: 1, plannedTargetStable: true)]),
        ScreenRestScenario(
          name: "static app (no planned next -> full patience)",
          config: ScreenRestConfig(
            trigger: .click, hasObserver: true, reportsChangesWell: true,
            nextIsPlanned: false, heardBeforeStep: 4),
          beforeID: 1,
          readDurationMs: 25,
          frames: [.init(fromMs: 0, id: 1, plannedTargetStable: true)]),
        ScreenRestScenario(
          name: "dialog 600 ms (planned, target NOT proven)",
          config: ScreenRestConfig(
            trigger: .click, hasObserver: true, reportsChangesWell: true,
            nextIsPlanned: true, heardBeforeStep: 4),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 600)],
          frames: [
            .init(fromMs: 0, id: 1, plannedTargetStable: false),
            .init(fromMs: 600, id: 2, plannedTargetStable: false),
          ]),
        ScreenRestScenario(
          name: "static web app (planned + proven target)",
          config: ScreenRestConfig(
            trigger: .click, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, nextIsPlanned: true, heardBeforeStep: 6),
          beforeID: 1,
          readDurationMs: 30,
          frames: [.init(fromMs: 0, id: 1, hasPage: true, isLoaded: true, plannedTargetStable: true)]),
        ScreenRestScenario(
          name: "page with fixed progress bar (determinate)",
          config: ScreenRestConfig(
            trigger: .click, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, heardBeforeStep: 3),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 15)],
          frames: [
            .init(fromMs: 0, id: 1, hasPage: true, isLoaded: true, isBusy: false),
            .init(fromMs: 15, id: 2, hasPage: true, isLoaded: true, isBusy: false),
          ]),
        ScreenRestScenario(
          name: "existing spinner before step (delays nothing)",
          config: ScreenRestConfig(
            trigger: .click, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, wasBusyBefore: true, heardBeforeStep: 3),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 15)],
          frames: [
            .init(fromMs: 0, id: 1, hasPage: true, isLoaded: true, isBusy: true),
            .init(fromMs: 15, id: 2, hasPage: true, isLoaded: true, isBusy: true),
          ]),
        ScreenRestScenario(
          name: "never-ending spinner (new, capped ~1200 ms)",
          config: ScreenRestConfig(
            trigger: .click, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, heardBeforeStep: 3),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 10)],
          frames: [
            .init(fromMs: 0, id: 2, hasPage: true, isLoaded: true, isBusy: true),
          ]),
        ScreenRestScenario(
          name: "page that never says loaded (capped ~1200 ms)",
          config: ScreenRestConfig(
            trigger: .navigationOrDefault, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, expectsNewPage: true, heardBeforeStep: 1),
          beforeID: 1,
          readDurationMs: 30,
          events: [.init(atMs: 20)],
          frames: [
            .init(fromMs: 0, id: 2, address: 2, hasPage: true, isLoaded: false, hasArrived: false),
          ]),
        ScreenRestScenario(
          name: "slow nav (old page unchanged 1.4 s)",
          config: ScreenRestConfig(
            trigger: .navigationOrDefault, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, expectsNewPage: true, heardBeforeStep: 1),
          beforeID: 1,
          readDurationMs: 30,
          events: [.init(atMs: 1_400)],
          frames: [
            .init(fromMs: 0, id: 1, address: 1, hasPage: true, isLoaded: false, hasArrived: false),
            .init(fromMs: 1_400, id: 2, address: 2, hasPage: true, isLoaded: true, hasArrived: true),
          ]),
        ScreenRestScenario(
          name: "slow page (loads at 1400 ms)",
          config: ScreenRestConfig(
            trigger: .navigationOrDefault, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, expectsNewPage: true, heardBeforeStep: 1),
          beforeID: 1,
          readDurationMs: 30,
          events: [.init(atMs: 100), .init(atMs: 900), .init(atMs: 1400)],
          frames: [
            .init(fromMs: 0, id: 1, address: 1, hasPage: true, isLoaded: false, hasArrived: false),
            .init(fromMs: 900, id: 2, address: 2, hasPage: true, isLoaded: false, hasArrived: false),
            .init(fromMs: 1400, id: 3, address: 2, hasPage: true, isLoaded: true, hasArrived: true),
          ]),
        ScreenRestScenario(
          name: "page with a clock (ticks every 25 ms)",
          config: ScreenRestConfig(
            trigger: .click, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, heardBeforeStep: 2),
          beforeID: 1,
          readDurationMs: 30,
          events: (1...40).map { .init(atMs: $0 * 25) },
          frames: (0...40).map {
            .init(fromMs: $0 * 25, id: 10 + $0, shape: 1, hasPage: true, isLoaded: true)
          }),
        ScreenRestScenario(
          name: "spinner (busy until 1100 ms)",
          config: ScreenRestConfig(
            trigger: .click, expectsWebContent: true, hasObserver: true,
            reportsChangesWell: true, heardBeforeStep: 3),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 10)],
          frames: [
            .init(fromMs: 0, id: 2, hasPage: true, isLoaded: true, isBusy: true),
            .init(fromMs: 1100, id: 3, hasPage: true, isLoaded: true, isBusy: false),
          ]),
        ScreenRestScenario(
          name: "menu that opens late (280 ms)",
          config: ScreenRestConfig(
            trigger: .menu, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 5),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 280)],
          frames: [
            .init(fromMs: 0, id: 1),
            .init(fromMs: 280, id: 2),
          ]),
        ScreenRestScenario(
          name: "dialog after 600 ms (unsure/silent app)",
          config: ScreenRestConfig(
            trigger: .click, hasObserver: true, reportsChangesWell: false, heardBeforeStep: 0),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 600)],
          frames: [
            .init(fromMs: 0, id: 1),
            .init(fromMs: 600, id: 2),
          ]),
        ScreenRestScenario(
          name: "dialog after 600 ms (busy spinner)",
          config: ScreenRestConfig(
            trigger: .click, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 4),
          beforeID: 1,
          readDurationMs: 25,
          events: [.init(atMs: 10), .init(atMs: 600)],
          frames: [
            .init(fromMs: 0, id: 1, isBusy: true),
            .init(fromMs: 600, id: 2, isBusy: false),
          ]),
      ]

      let header =
        "scenario".padding(toLength: 50, withPad: " ", startingAt: 0)
        + "  before     after   reads(b/a)  status"
      print(header)
      print(String(repeating: "-", count: 104))
      for s in scenarios {
        let before = s.run(policy: .legacy)
        let after = s.run(policy: .improved)
        let isClock = s.name.hasPrefix("page with a clock")
        let isUnplanned = s.name.contains("no planned next")
        let isFixedBar = s.name.contains("fixed progress bar")
        let isExistingSpinner = s.name.contains("existing spinner")
        let isNeverSpinner = s.name.contains("never-ending spinner")
        let isNeverLoaded = s.name.contains("never says loaded")
        let isSlowNav = s.name.contains("slow nav")
        let isUnprovenDialog = s.name.contains("target NOT proven")
        let ok: Bool
        if isClock {
          ok = !after.returnedWhileLoading && after.reason == .liveStable && after.elapsedMs < before.elapsedMs
        } else if isUnplanned {
          ok = after.sawFinalFrame && after.elapsedMs >= 650 && after.reason != .unchangedFast
        } else if isUnprovenDialog {
          ok = after.sawFinalFrame && after.reason != .unchangedFast
        } else if isSlowNav {
          ok = after.sawFinalFrame && after.elapsedMs >= 1_400
        } else if isFixedBar || isExistingSpinner {
          ok = after.sawFinalFrame && after.elapsedMs <= before.elapsedMs
        } else if isNeverSpinner {
          ok = after.sawFinalFrame && after.reason == .loadingCapped && after.elapsedMs <= before.elapsedMs + 1_200
        } else if isNeverLoaded {
          ok = after.sawFinalFrame && after.reason == .loadingCapped && after.elapsedMs > 1_500 && after.elapsedMs <= before.elapsedMs + 1_200
        } else {
          ok = after.sawFinalFrame && !after.returnedWhileLoading
        }
        let name = s.name.padding(toLength: 50, withPad: " ", startingAt: 0)
        print(
          "\(name) \(String(format: "%5d ms", before.elapsedMs))  \(String(format: "%5d ms", after.elapsedMs))   "
            + "\(String(format: "%2d/%-2d", before.reads, after.reads)) (skip \(after.skippedReads))  "
            + (ok ? "OK (\(after.reason.rawValue))" : "FAIL (\(after.reason.rawValue))"))
        check(ok, s.name, "before=\(before.elapsedMs)ms after=\(after.elapsedMs)ms reason=\(after.reason.rawValue)")
      }

      // Check DesktopWorld.isBusyIndicator distinguishes indeterminate spinners from determinate bars.
      check(
        ScreenReader.isBusyIndicator(role: kAXBusyIndicatorRole, subrole: "", value: nil),
        "AXBusyIndicator counts as busy")
      check(
        ScreenReader.isBusyIndicator(role: kAXProgressIndicatorRole, subrole: "", value: nil),
        "indeterminate AXProgressIndicator (nil) counts as busy")
      check(
        ScreenReader.isBusyIndicator(role: kAXProgressIndicatorRole, subrole: "", value: NSNull()),
        "indeterminate AXProgressIndicator (NSNull) counts as busy")
      check(
        !ScreenReader.isBusyIndicator(role: kAXProgressIndicatorRole, subrole: "", value: NSNumber(value: 42)),
        "determinate AXProgressIndicator (numeric value) does not count as busy")
      check(
        !ScreenReader.isBusyIndicator(role: kAXProgressIndicatorRole, subrole: "AXRelevanceIndicator", value: nil),
        "AXRelevanceIndicator does not count as busy")

      // Sanity check StepClock formatting contains no user content and handles milestones cleanly.
      let clock = StepClock()
      let base = ContinuousClock.now
      clock.reset(at: base)
      clock.markLastWordHeard(at: base)
      clock.markRequestSent(at: base + .milliseconds(40))
      clock.markFirstWordOfReply(at: base + .milliseconds(340))
      clock.markFirstVisibleAction(at: base + .milliseconds(390))
      clock.recordRead(kind: .settle, durationMs: 25, isSameAsPrevious: false, isSettled: true, at: base + .milliseconds(120))
      clock.recordWait(reason: .postClick, durationMs: 175, endedByEvent: false, at: base + .milliseconds(200))
      clock.recordSkippedRead(kind: .poll, at: base + .milliseconds(200))
      clock.markEnd(kind: .done, at: base + .milliseconds(500))
      let summary = clock.summary()
      check(summary.wordsToRequestMs == 40, "StepClock wordsToRequest")
      check(summary.requestToFirstWordMs == 300, "StepClock requestToFirstWord")
      check(summary.wordsToFirstActionMs == 390, "StepClock wordsToFirstAction")
      check(summary.wordsToEndMs == 500, "StepClock wordsToEnd")
      check(summary.readCount == 1 && summary.skippedReadCount == 1, "StepClock read/skip counts")
      check(!summary.performanceLine.isEmpty, "StepClock performanceLine non-empty")

      print(failed ? "FAIL waits smoke" : "PASS waits smoke")
      exit(failed ? 1 : 0)
    }
  }
#endif
