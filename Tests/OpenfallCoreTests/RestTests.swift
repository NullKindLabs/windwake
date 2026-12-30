import Foundation
import OpenfallCore

struct RestTests {
  func all() {
    #if DEBUG
      legacyTableMatchesOriginalObserve()
      improvedStaticUnchangedClickIsFastWhenPlannedAndTargetProven()
      improvedStaticUnchangedClickKeepsFullPatienceWhenUnplannedOrUnproven()
      improvedDialogAfter600msPlannedWithoutProvenTarget()
      improvedChangedClickOverlapsReadWithSettle()
      improvedFixedProgressBarAddsZeroDelay()
      improvedExistingSpinnerAddsZeroDelay()
      improvedNeverEndingSpinnerCapsAround1200ms()
      improvedNeverLoadedPageCapsAndRespectsIsThere()
      improvedSlowNavigationOldPageUnchanged1400ms()
      improvedSlowPageNeverReadyEarly()
      improvedSpinnerNeverReadyEarly()
      improvedClockPageSettlesFaster()
      improvedLateMenuAlwaysCaught()
      improvedDialogAfter600msCaughtWhenUnsureOrBusy()
      improvedPlannedTargetReadyRespectsUnloadedAndAddress()
      improvedFinishCheckReturnsImmediately()
      improvedEventsDuringReadAreNotTrusted()
      improvedFreshReadBeforeUnchangedFast()
      improvedNeverDropsBelowOriginalCorrectness()
    #else
      releaseModeDefaultsToImproved()
    #endif
    print("PASS RestTests")
  }

  #if !DEBUG
    private func releaseModeDefaultsToImproved() {
      var rest = ScreenRest(
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: true, heardBeforeStep: 4))
      let d1 = rest.evaluate(
        ScreenRestRead(
          atMs: 25, readDurationMs: 25, markBeforeRead: 4, markAfterRead: 4,
          matchesBefore: true, plannedTargetStable: true))
      guard case .readAgain(let atMs, _, let canSkip, _) = d1 else {
        expect(false, "expected readAgain")
        return
      }
      expect(atMs == 200 && !canSkip, "release mode should use improved rules with fresh read")
    }
  #endif

  #if DEBUG
    /// Table locking down today's exact `DesktopWorld.observe()` behavior before improvements.
    private func legacyTableMatchesOriginalObserve() {
      struct Row {
        let name: String
        let scenario: ScreenRestScenario
        let expectedMinMs: Int
        let expectedMaxMs: Int
        let expectedFinalID: Int
        let expectedReason: ScreenRestReason
      }

      let rows: [Row] = [
        Row(
          name: "legacy untouched native app",
          scenario: ScreenRestScenario(
            name: "untouched",
            config: ScreenRestConfig(
              trigger: .untouched, hasObserver: true, isUntouched: true),
            readDurationMs: 25,
            frames: [.init(fromMs: 0, id: 1)]),
          expectedMinMs: 25, expectedMaxMs: 25, expectedFinalID: 1, expectedReason: .untouched),
        Row(
          name: "legacy unchanged click native (well-reporting)",
          scenario: ScreenRestScenario(
            name: "static-click",
            config: ScreenRestConfig(
              trigger: .click, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 3),
            beforeID: 1,
            readDurationMs: 25,
            frames: [.init(fromMs: 0, id: 1)]),
          expectedMinMs: 650, expectedMaxMs: 900, expectedFinalID: 1, expectedReason: .settled),
        Row(
          name: "legacy unchanged click web (well-reporting)",
          scenario: ScreenRestScenario(
            name: "static-web-click",
            config: ScreenRestConfig(
              trigger: .click, expectsWebContent: true, hasObserver: true,
              reportsChangesWell: true, heardBeforeStep: 5),
            beforeID: 1,
            readDurationMs: 30,
            frames: [.init(fromMs: 0, id: 1, hasPage: true, isLoaded: true)]),
          expectedMinMs: 650, expectedMaxMs: 1100, expectedFinalID: 1, expectedReason: .settled),
        Row(
          name: "legacy slow page waits until loaded",
          scenario: ScreenRestScenario(
            name: "slow-page",
            config: ScreenRestConfig(
              trigger: .navigationOrDefault, expectsWebContent: true, hasObserver: true,
              reportsChangesWell: true, expectsNewPage: true, heardBeforeStep: 1),
            beforeID: 1,
            readDurationMs: 30,
            events: [.init(atMs: 200), .init(atMs: 800), .init(atMs: 1200)],
            frames: [
              .init(fromMs: 0, id: 1, address: 1, hasPage: true, isLoaded: false, hasArrived: false),
              .init(fromMs: 800, id: 2, address: 2, hasPage: true, isLoaded: false, hasArrived: false),
              .init(fromMs: 1200, id: 3, address: 2, hasPage: true, isLoaded: true, hasArrived: true),
            ]),
          expectedMinMs: 1200, expectedMaxMs: 2000, expectedFinalID: 3, expectedReason: .settled),
        Row(
          name: "legacy page with clock waits past 600ms",
          scenario: ScreenRestScenario(
            name: "clock-page",
            config: ScreenRestConfig(
              trigger: .click, expectsWebContent: true, hasObserver: true,
              reportsChangesWell: true, heardBeforeStep: 2),
            beforeID: 1,
            readDurationMs: 30,
            events: (1...40).map { .init(atMs: $0 * 25) },
            frames: (0...40).map { .init(fromMs: $0 * 25, id: 10 + $0, shape: 1, hasPage: true, isLoaded: true) }),
          expectedMinMs: 600, expectedMaxMs: 1200, expectedFinalID: 34, expectedReason: .liveStable),
      ]

      for row in rows {
        let out = row.scenario.run(policy: .legacy)
        expect(
          out.elapsedMs >= row.expectedMinMs && out.elapsedMs <= row.expectedMaxMs,
          "\(row.name): elapsed \(out.elapsedMs)ms outside \(row.expectedMinMs)...\(row.expectedMaxMs)")
        expect(out.finalFrameID == row.expectedFinalID, "\(row.name): final frame \(out.finalFrameID) != \(row.expectedFinalID)")
        expect(out.reason == row.expectedReason, "\(row.name): reason \(out.reason) != \(row.expectedReason)")
      }
    }

    private func improvedStaticUnchangedClickIsFastWhenPlannedAndTargetProven() {
      let scenario = ScreenRestScenario(
        name: "static-native-click-planned-proven",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: true, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        frames: [.init(fromMs: 0, id: 1, plannedTargetStable: true)])
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(before.elapsedMs >= 650, "legacy should be slow: \(before.elapsedMs)")
      expect(after.elapsedMs == 225, "planned+proven unchanged click should wait 200ms then do 1 fresh read (225ms), got \(after.elapsedMs)")
      expect(after.reads == 2, "must do one fresh read before returning, got \(after.reads)")
      expect(after.skippedReads == 0, "must not skip the confirming fresh read")
      expect(after.reason == .unchangedFast, "reason should be unchangedFast, got \(after.reason)")
      expect(after.finalFrameID == 1, "should keep unchanged frame")
    }

    private func improvedStaticUnchangedClickKeepsFullPatienceWhenUnplannedOrUnproven() {
      let click = ScreenRestScenario(
        name: "static-native-click-unplanned",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: false, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        frames: [.init(fromMs: 0, id: 1, plannedTargetStable: true)])
      let clickOut = click.run(policy: .improved)
      expect(clickOut.elapsedMs >= 650, "unplanned unchanged click must keep 650ms patience, got \(clickOut.elapsedMs)")
      expect(clickOut.reason != .unchangedFast, "unplanned click must not use unchangedFast")

      let unproven = ScreenRestScenario(
        name: "static-native-click-planned-unproven",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: true, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        frames: [.init(fromMs: 0, id: 1, plannedTargetStable: false)])
      let unprovenOut = unproven.run(policy: .improved)
      expect(unprovenOut.elapsedMs >= 650, "planned click without proven target must keep 650ms patience, got \(unprovenOut.elapsedMs)")
      expect(unprovenOut.reason != .unchangedFast, "unproven target must not use unchangedFast")

      let key = ScreenRestScenario(
        name: "static-native-key-unplanned",
        config: ScreenRestConfig(
          trigger: .keyPress, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: false, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        frames: [.init(fromMs: 0, id: 1)])
      let keyOut = key.run(policy: .improved)
      expect(keyOut.elapsedMs >= 350, "unplanned unchanged key must keep 350ms patience, got \(keyOut.elapsedMs)")

      // A real change still ends the wait immediately even when nextIsPlanned is false.
      let changed = ScreenRestScenario(
        name: "changed-click-unplanned",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: false, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 10)],
        frames: [.init(fromMs: 0, id: 1), .init(fromMs: 10, id: 2)])
      let changedOut = changed.run(policy: .improved)
      expect(changedOut.finalFrameID == 2 && changedOut.elapsedMs <= 100, "real change should end wait at once, got \(changedOut.elapsedMs)")
    }

    private func improvedDialogAfter600msPlannedWithoutProvenTarget() {
      let unproven = ScreenRestScenario(
        name: "dialog-600ms-planned-unproven",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: true, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 600)],
        frames: [
          .init(fromMs: 0, id: 1, plannedTargetStable: false),
          .init(fromMs: 600, id: 2, plannedTargetStable: false),
        ])
      let unprovenOut = unproven.run(policy: .improved)
      expect(unprovenOut.sawFinalFrame && unprovenOut.finalFrameID == 2, "must catch 600ms dialog when target is not proven")
      expect(unprovenOut.reason != .unchangedFast, "must not take 200ms shortcut without proven target")

      let proven = ScreenRestScenario(
        name: "static-planned-proven-stays-fast",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: true, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        frames: [.init(fromMs: 0, id: 1, plannedTargetStable: true)])
      let provenOut = proven.run(policy: .improved)
      expect(provenOut.reason == .unchangedFast && provenOut.elapsedMs == 225, "proven target keeps fast path (225ms with fresh read), got \(provenOut.elapsedMs)")
    }

    private func improvedChangedClickOverlapsReadWithSettle() {
      let scenario = ScreenRestScenario(
        name: "changed-click-overlap",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 2),
        beforeID: 1,
        readDurationMs: 80,
        events: [.init(atMs: 0)],
        frames: [.init(fromMs: 0, id: 2)])
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(before.elapsedMs == 140, "legacy sleeps then reads: \(before.elapsedMs)")
      expect(after.elapsedMs == 80, "improved overlaps read with rest window: \(after.elapsedMs)")
      expect(after.reads == 1, "single read suffices when no events fired during it")
      expect(after.finalFrameID == 2, "must return new frame")
    }

    private func improvedFixedProgressBarAddsZeroDelay() {
      let scenario = ScreenRestScenario(
        name: "fixed-progress-bar",
        config: ScreenRestConfig(
          trigger: .click, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, heardBeforeStep: 3),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 15)],
        frames: [
          .init(fromMs: 0, id: 1, hasPage: true, isLoaded: true, isBusy: false),
          .init(fromMs: 15, id: 2, hasPage: true, isLoaded: true, isBusy: false),
        ])
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(after.sawFinalFrame, "must see updated frame")
      expect(after.elapsedMs <= before.elapsedMs, "fixed progress bar must add zero delay: \(after.elapsedMs) > \(before.elapsedMs)")
    }

    private func improvedExistingSpinnerAddsZeroDelay() {
      let scenario = ScreenRestScenario(
        name: "existing-spinner",
        config: ScreenRestConfig(
          trigger: .click, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, wasBusyBefore: true, heardBeforeStep: 3),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 15)],
        frames: [
          .init(fromMs: 0, id: 1, hasPage: true, isLoaded: true, isBusy: true),
          .init(fromMs: 15, id: 2, hasPage: true, isLoaded: true, isBusy: true),
        ])
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(after.sawFinalFrame, "must see updated frame")
      expect(after.elapsedMs <= before.elapsedMs, "spinner present before step must delay nothing: \(after.elapsedMs) > \(before.elapsedMs)")
    }

    private func improvedNeverEndingSpinnerCapsAround1200ms() {
      let scenario = ScreenRestScenario(
        name: "never-ending-spinner",
        config: ScreenRestConfig(
          trigger: .click, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, heardBeforeStep: 3),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 10)],
        frames: [
          .init(fromMs: 0, id: 2, hasPage: true, isLoaded: true, isBusy: true),
        ])
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(after.reason == .loadingCapped, "never-ending spinner must cap with loadingCapped, got \(after.reason)")
      expect(after.elapsedMs <= before.elapsedMs + 1_200, "must not exceed legacy + 1200ms: after=\(after.elapsedMs) before=\(before.elapsedMs)")
      expect(after.elapsedMs < 2_000, "must not stall to 5000ms web deadline, got \(after.elapsedMs)")
    }

    private func improvedNeverLoadedPageCapsAndRespectsIsThere() {
      let scenario = ScreenRestScenario(
        name: "never-loaded-page",
        config: ScreenRestConfig(
          trigger: .navigationOrDefault, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, expectsNewPage: true, heardBeforeStep: 1),
        beforeID: 1,
        readDurationMs: 30,
        events: [.init(atMs: 20)],
        frames: [
          .init(fromMs: 0, id: 2, address: 2, hasPage: true, isLoaded: false, hasArrived: false),
        ])
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(after.reason == .loadingCapped, "never-loaded page must cap with loadingCapped, got \(after.reason)")
      expect(after.elapsedMs > 1_500, "isThere must not treat unarrived page as arrived before 1500ms, got \(after.elapsedMs)")
      expect(after.elapsedMs <= before.elapsedMs + 1_200, "must not exceed legacy + 1200ms: after=\(after.elapsedMs) before=\(before.elapsedMs)")
      expect(after.elapsedMs < 2_000, "must not stall to 5000ms web deadline, got \(after.elapsedMs)")
    }

    private func improvedSlowNavigationOldPageUnchanged1400ms() {
      let scenario = ScreenRestScenario(
        name: "slow-nav-old-page-1400ms",
        config: ScreenRestConfig(
          trigger: .navigationOrDefault, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, expectsNewPage: true, heardBeforeStep: 1),
        beforeID: 1,
        readDurationMs: 30,
        events: [.init(atMs: 1_400)],
        frames: [
          .init(fromMs: 0, id: 1, address: 1, hasPage: true, isLoaded: false, hasArrived: false),
          .init(fromMs: 1_400, id: 2, address: 2, hasPage: true, isLoaded: true, hasArrived: true),
        ])
      let after = scenario.run(policy: .improved)
      expect(after.sawFinalFrame && after.finalFrameID == 2, "must not treat old page as arrived before 1400ms navigation lands")
      expect(after.elapsedMs >= 1_400, "must wait for arrival at 1400ms, got \(after.elapsedMs)")
    }

    private func improvedSlowPageNeverReadyEarly() {
      let scenario = ScreenRestScenario(
        name: "slow-page",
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
        ])
      let after = scenario.run(policy: .improved)
      expect(!after.returnedWhileLoading, "slow page must never return while loading")
      expect(after.sawFinalFrame, "slow page must wait for final loaded frame")
    }

    private func improvedSpinnerNeverReadyEarly() {
      let scenario = ScreenRestScenario(
        name: "spinner",
        config: ScreenRestConfig(
          trigger: .click, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, heardBeforeStep: 3),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 10)],
        frames: [
          .init(fromMs: 0, id: 2, hasPage: true, isLoaded: true, isBusy: true),
          .init(fromMs: 1100, id: 3, hasPage: true, isLoaded: true, isBusy: false),
        ])
      let after = scenario.run(policy: .improved)
      expect(!after.returnedWhileLoading, "spinning page must never be taken for ready")
      expect(after.finalFrameID == 3, "must wait until spinner disappears, got frame \(after.finalFrameID)")
      expect(after.elapsedMs >= 1100, "must not finish before spinner ends at 1100ms, got \(after.elapsedMs)")
    }

    private func improvedClockPageSettlesFaster() {
      let scenario = ScreenRestScenario(
        name: "clock-page",
        config: ScreenRestConfig(
          trigger: .click, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, heardBeforeStep: 2),
        beforeID: 1,
        readDurationMs: 30,
        events: (1...40).map { .init(atMs: $0 * 25) },
        frames: (0...40).map { .init(fromMs: $0 * 25, id: 10 + $0, shape: 1, hasPage: true, isLoaded: true) })
      let before = scenario.run(policy: .legacy)
      let after = scenario.run(policy: .improved)
      expect(after.elapsedMs < before.elapsedMs, "clock page should settle faster: \(after.elapsedMs) vs \(before.elapsedMs)")
      expect(after.elapsedMs <= 400, "clock page should settle quickly (~250-400ms), got \(after.elapsedMs)")
      expect(after.reads < before.reads, "clock page should use fewer reads: \(after.reads) vs \(before.reads)")
      expect(after.reason == .liveStable, "expected liveStable, got \(after.reason)")
    }

    private func improvedLateMenuAlwaysCaught() {
      let scenario = ScreenRestScenario(
        name: "late-menu",
        config: ScreenRestConfig(
          trigger: .menu, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 5),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 280)],
        frames: [
          .init(fromMs: 0, id: 1),
          .init(fromMs: 280, id: 2),
        ])
      let after = scenario.run(policy: .improved)
      expect(after.sawFinalFrame && after.finalFrameID == 2, "menu trigger must wait and catch late menu at 280ms")
      expect(after.elapsedMs < 650, "once menu fires at 280ms it should settle soon after: \(after.elapsedMs)")
    }

    private func improvedDialogAfter600msCaughtWhenUnsureOrBusy() {
      let silent = ScreenRestScenario(
        name: "dialog-600ms-silent",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: false, heardBeforeStep: 0),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 600)],
        frames: [
          .init(fromMs: 0, id: 1),
          .init(fromMs: 600, id: 2),
        ])
      let silentAfter = silent.run(policy: .improved)
      expect(silentAfter.sawFinalFrame && silentAfter.finalFrameID == 2, "unsure app must catch 600ms dialog")

      let busy = ScreenRestScenario(
        name: "dialog-600ms-busy",
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 4),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 10), .init(atMs: 600)],
        frames: [
          .init(fromMs: 0, id: 1, isBusy: true),
          .init(fromMs: 600, id: 2, isBusy: false),
        ])
      let busyAfter = busy.run(policy: .improved)
      expect(busyAfter.sawFinalFrame && busyAfter.finalFrameID == 2, "busy app must catch 600ms dialog")
    }

    private func improvedPlannedTargetReadyRespectsUnloadedAndAddress() {
      let scenario = ScreenRestScenario(
        name: "planned-target-ready",
        config: ScreenRestConfig(
          trigger: .click, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, expectsNewPage: false, heardBeforeStep: 2),
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 100), .init(atMs: 200), .init(atMs: 300)],
        frames: [
          .init(fromMs: 0, id: 2, hasPage: true, isLoaded: true, isBusy: false, plannedTargetStable: true),
        ])
      let after = scenario.run(policy: .improved)
      expect(after.reason == .plannedTargetReady, "should use stable planned target at once when loaded, got \(after.reason)")
      expect(after.elapsedMs == 25, "should take immediately after first read, got \(after.elapsedMs)")
      expect(after.reads == 1, "should take only 1 read")

      // A newly unloaded page must NOT trigger plannedTargetReady.
      let unloaded = ScreenRestScenario(
        name: "planned-target-unloaded",
        config: scenario.config,
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 120)],
        frames: [
          .init(fromMs: 0, id: 2, hasPage: true, isLoaded: false, isBusy: false, plannedTargetStable: true),
          .init(fromMs: 120, id: 3, hasPage: true, isLoaded: true, isBusy: false, plannedTargetStable: false),
        ])
      let unloadedOut = unloaded.run(policy: .improved)
      expect(unloadedOut.reason != .plannedTargetReady, "must not return early on newly unloaded page")
      expect(unloadedOut.finalFrameID == 3, "must wait for loaded frame 3")

      // An address change must NOT trigger plannedTargetReady.
      var rest = ScreenRest(config: scenario.config)
      _ = rest.evaluate(
        ScreenRestRead(
          atMs: 25, readDurationMs: 25, markBeforeRead: 2, markAfterRead: 2,
          matchesBefore: false, matchesPreviousAddress: false,
          hasPage: true, isLoaded: true, isBusy: false, plannedTargetStable: true))
      // Check explicitly that mismatched address is rejected.
      let dAddr = rest.evaluate(
        ScreenRestRead(
          atMs: 50, readDurationMs: 25, markBeforeRead: 2, markAfterRead: 2,
          matchesBefore: false, matchesPreviousAddress: false,
          hasPage: true, isLoaded: true, isBusy: false, plannedTargetStable: true))
      if case .takeIt(.plannedTargetReady) = dAddr {
        expect(false, "must not return plannedTargetReady when address changed")
      }

      var navCfg = scenario.config
      navCfg.expectsNewPage = true
      let navScenario = ScreenRestScenario(
        name: "planned-target-new-page",
        config: navCfg,
        beforeID: 1,
        readDurationMs: 25,
        frames: [
          .init(fromMs: 0, id: 2, hasPage: true, isLoaded: false, isBusy: false, hasArrived: false, plannedTargetStable: true),
          .init(fromMs: 500, id: 3, hasPage: true, isLoaded: true, isBusy: false, hasArrived: true, plannedTargetStable: false),
        ])
      let navOut = navScenario.run(policy: .improved)
      expect(navOut.reason != .plannedTargetReady, "must not bypass new-page arrival check")
      expect(navOut.finalFrameID == 3, "must wait for arrived loaded page")

      let stalePreClick = ScreenRestScenario(
        name: "planned-target-preclick-stale",
        config: scenario.config,
        beforeID: 1,
        readDurationMs: 25,
        events: [.init(atMs: 80)],
        frames: [
          .init(fromMs: 0, id: 1, hasPage: true, isLoaded: true, isBusy: false, plannedTargetStable: true),
          .init(fromMs: 80, id: 2, hasPage: true, isLoaded: true, isBusy: false, plannedTargetStable: false),
        ])
      let staleOut = stalePreClick.run(policy: .improved)
      expect(staleOut.reason != .plannedTargetReady, "must not return on unchanged pre-click screen")
      expect(staleOut.finalFrameID == 2, "must see post-click frame 2")
    }

    private func improvedFinishCheckReturnsImmediately() {
      let scenario = ScreenRestScenario(
        name: "finish-check",
        config: ScreenRestConfig(
          trigger: .finishCheck, expectsWebContent: true, hasObserver: true,
          reportsChangesWell: true, heardBeforeStep: 2),
        beforeID: 1,
        readDurationMs: 20,
        events: [.init(atMs: 150)],
        frames: [
          .init(fromMs: 0, id: 1, hasPage: true, isLoaded: false, finishTextSeen: false),
          .init(fromMs: 150, id: 2, hasPage: true, isLoaded: false, finishTextSeen: true),
        ])
      let after = scenario.run(policy: .improved)
      expect(after.reason == .finishTextSeen, "finish check must return immediately when proof text appears")
      expect(after.finalFrameID == 2, "must see finish frame")
      expect(after.elapsedMs == 170, "should return right after the 150ms event + 20ms read, got \(after.elapsedMs)")
    }

    private func improvedEventsDuringReadAreNotTrusted() {
      var rest = ScreenRest(
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true,
          reportsChangesWell: true, heardBeforeStep: 1))
      let d = rest.evaluate(
        ScreenRestRead(
          atMs: 40,
          readDurationMs: 40,
          markBeforeRead: 1,
          markAfterRead: 2,
          lastEventMs: 30,
          matchesBefore: false))
      if case .readAgain(let atMs, let waitMark, let canSkip, let reason) = d {
        expect(reason == .waitForSettle, "event during read must wait for settle")
        expect(waitMark == 2, "must watch after mark 2")
        expect(!canSkip, "cannot skip after a mid-read event")
        expect(atMs == 90, "should wake at lastEventMs (30) + restMs (60) = 90, got \(atMs)")
      } else {
        expect(false, "expected readAgain after mid-read event, got \(d)")
      }
    }

    private func improvedFreshReadBeforeUnchangedFast() {
      var rest = ScreenRest(
        config: ScreenRestConfig(
          trigger: .click, hasObserver: true, reportsChangesWell: true,
          nextIsPlanned: true, heardBeforeStep: 5))
      let d1 = rest.evaluate(
        ScreenRestRead(
          atMs: 25,
          readDurationMs: 25,
          markBeforeRead: 5,
          markAfterRead: 5,
          lastEventMs: nil,
          matchesBefore: true,
          plannedTargetStable: true))
      guard case .readAgain(let atMs, let waitMark, let canSkip, _) = d1 else {
        expect(false, "expected readAgain")
        return
      }
      expect(atMs == 200 && waitMark == 5 && !canSkip, "must wait to 200ms and require a fresh read")
      let d2 = rest.evaluate(
        ScreenRestRead(
          atMs: 225,
          readDurationMs: 25,
          markBeforeRead: 5,
          markAfterRead: 5,
          lastEventMs: nil,
          matchesBefore: true,
          matchesPrevious: true,
          matchesPreviousShape: true,
          plannedTargetStable: true))
      expect(d2 == .takeIt(reason: .unchangedFast), "expected unchangedFast after fresh read, got \(d2)")
    }

    private func improvedNeverDropsBelowOriginalCorrectness() {
      let scenarios: [ScreenRestScenario] = [
        ScreenRestScenario(
          name: "instant-native-change",
          config: ScreenRestConfig(trigger: .click, hasObserver: true, reportsChangesWell: true, heardBeforeStep: 1),
          beforeID: 1, readDurationMs: 25, events: [.init(atMs: 15)],
          frames: [.init(fromMs: 0, id: 1), .init(fromMs: 15, id: 2)]),
        ScreenRestScenario(
          name: "silent-app-change",
          config: ScreenRestConfig(trigger: .click, hasObserver: false),
          beforeID: 1, readDurationMs: 25,
          frames: [.init(fromMs: 0, id: 1), .init(fromMs: 200, id: 2)]),
      ]
      for s in scenarios {
        let before = s.run(policy: .legacy)
        let after = s.run(policy: .improved)
        if before.sawFinalFrame {
          expect(after.sawFinalFrame, "\(s.name): improved missed final frame that legacy saw")
        }
        expect(after.elapsedMs <= before.elapsedMs, "\(s.name): improved slower than legacy (\(after.elapsedMs) > \(before.elapsedMs))")
      }
    }
  #endif
}
