import Foundation

func expect(_ condition: Bool, file: StaticString = #file, line: UInt = #line) {
  if !condition { fatalError("Expectation failed", file: file, line: line) }
}
func expect(
  _ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line
) {
  if !condition { fatalError("Expectation failed: \(message)", file: file, line: line) }
}
func expect<E: Error>(
  throws type: E.Type, file: StaticString = #file, line: UInt = #line,
  _ operation: () throws -> Void
) {
  do { try operation() } catch is E { return } catch {
    fatalError("Unexpected error: \(error)", file: file, line: line)
  }
  fatalError("Expected error", file: file, line: line)
}
func require<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) throws -> T {
  guard let value else { fatalError("Missing value", file: file, line: line) }
  return value
}
/// `OpenfallChecks JobTests ChainLoopTests` runs only those suites (plus the quick checks below).
setvbuf(stdout, nil, _IOLBF, 0)
let chosenSuites = Set(CommandLine.arguments.dropFirst().filter { $0.hasSuffix("Tests") })
func wants(_ suite: String) -> Bool { chosenSuites.isEmpty || chosenSuites.contains(suite) }

if CommandLine.arguments.contains("--live-agent") {
  let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    .trimmingCharacters(in: .whitespacesAndNewlines)
  await liveAgentCheck(key: key)
}
if let flag = CommandLine.arguments.firstIndex(of: "--local-steps"), CommandLine.arguments.count > flag + 2 {
  await localStepsCheck(
    runtime: URL(fileURLWithPath: CommandLine.arguments[flag + 1]),
    model: URL(fileURLWithPath: CommandLine.arguments[flag + 2]))
}
if wants("LocalBrainTests") { try await LocalBrainTests().all(); try await LocalBrainTests().wholeTasks()
  try await LocalBrainTests().onlyThisMac(); try await LocalBrainTests().gate() }
if wants("LocalPredictionTests") { LocalPredictionTests().all() }
SpokenStepsTests().growsWithTheSentence()
SpokenStepsTests().readsNames()
SpokenStepsTests().searches()
SpokenStepsTests().leavesTheRestAlone()
SpokenStepsTests().correctsItself()
SpokenStepsTests().doesNothingTwice()
SpokenStepsTests().remembersTheScene()
SpokenStepsTests().isQuick()
SpokenStepsTests().marksCertainAndGrowingNames()
SpokenStepsTests().ignoresLateMisheardFinal()
SpokenStepsTests().judgesIndirectQuestionsComplete()
PointerPathTests().fliesShortAndStaysOnCourse()
PointerPathTests().aimsAndLabels()
try PlannerTests().requestContract()
PlannerTests().requestRejectsEmptyKey()
try PlannerTests().decodesValidActionsAndTokens()
try PlannerTests().handlesMissingUsageAndLongAsk()
try PlannerTests().rejectsUnknownActions()
try PlannerTests().rejectsInvalidClicks()
try PlannerTests().rejectsMalformedReplies()
LocalActionTests().opensAllowedApps()
LocalActionTests().handlesShortcutsAndScrolling()
LocalActionTests().clicksExactLabel()
LocalActionTests().rejectsUnsafeOrAmbiguousCommands()
try SequenceTests().parsesSupportedSequences()
try SequenceTests().rejectsMalformedAndUnsupportedSequences()
try SequenceTests().advancesOneStepAtATime()
try LaunchBatchTests().singleRemainingLaunchCannotBatch()
try LaunchBatchTests().mixedPlansBatchOnlyRemainingLaunches()
try LaunchBatchTests().searchBlocksLaunchBatchingUntilApproved()
try LaunchBatchTests().rejectsMismatchedLaunch()
try LaunchBatchTests().rejectsNonLaunchActions()
try LaunchBatchTests().rejectsUnsupportedAppLaunches()
try LaunchBatchTests().handlesCompletePlan()
try SuggestionTests().decodesSingleSuggestionsCompatibly()
try SuggestionTests().decodesValidSequencesAndUsage()
try SuggestionTests().rejectsMalformedAndMixedSuggestions()
try SuggestionTests().rejectsInvalidSequenceSteps()
SearchTests().parsesLocalSearchCommands()
try SearchTests().buildsEncodedSearchURLs()
try SearchTests().rejectsInvalidSearchQueries()
try SearchTests().decodesGoalDerivedSearchSuggestions()
try SearchTests().parsesLocalSearchSequences()
SearchTests().rejectsInvalidLocalSearchSequences()
try SearchTests().decodesAISequenceSearchSuggestions()
try SearchTests().rejectsInvalidAISequenceSearchQueries()
try SearchTests().rejectsMalformedSearchSequences()
try WorkflowTests().roundTripsThroughNewStore()
try WorkflowTests().preservesLiteralThenInAISearchQueries()
try WorkflowTests().preservesOrderingAndDeletesByID()
try WorkflowTests().rejectsInvalidAndDuplicateNames()
try WorkflowTests().rejectsBadTargetsAndProgressedPlans()
try WorkflowTests().rejectsCorruptAndInvalidSavedData()
try checkPercentages()
IntakeTests().emitsDraftsForPartialsAndPreviewsForFinals()
IntakeTests().deduplicatesTerminalEventIDs()
IntakeTests().ignoresBusyInputExceptFinalStop()
IntakeTests().recognizesStandaloneStops()
IntakeTests().blocksStandaloneApprovals()
IntakeTests().blocksUnsafeText()
IntakeTests().normalizesSpokenCommands()
IntakeTests().preservesPayloadsUnknownAndNegatedCommands()
InstalledAppTests().opensInstalledAppsLocally()
try InstalledAppTests().parsesInstalledAppSequences()
try InstalledAppTests().reviewsOnlyMentionedLaunchApps()
try InstalledAppTests().decodesOnlyReviewedInstalledApps()
try InstalledAppTests().keepsInstalledAppsOutOfLaunchBatches()
if wants("AgentTests") { try await AgentTests().all() }
if wants("UserControlTests") { try await UserControlTests().all() }
if wants("ApprovalTests") { try await ApprovalTests().all() }
if wants("HearingTests") { try await HearingTests().all() }
if wants("ExploreTests") { try await ExploreTests().all() }
if wants("PlanAheadTests") { try await PlanAheadTests().all() }
if wants("KeptTests") { try await KeptTests().all() }
if wants("PointAndShowTests") { try await PointAndShowTests().all() }
if wants("LimitAndAgentTests") { try await LimitAndAgentTests().all() }
if wants("MappedWeightsTests") { try MappedWeightsTests().all() }
if wants("TransportTests") { try await TransportTests().all() }
if wants("SpeedTests") { try await SpeedTests().all() }
if wants("VoiceTurnBufferTests") { try VoiceTurnBufferTests().all() }
if wants("SpokenNameReconcilerTests") { SpokenNameReconcilerTests().all() }
if wants("VoiceDirectiveIntentTests") { try VoiceDirectiveIntentTests().all() }
if wants("ConversationRegressionTests") { try await ConversationRegressionTests().all() }
BarTests().cutsPhrases()
BarTests().hearsTheName()
BarTests().routesRequests()
BarTests().waitsForTheRest()
BarTests().findsMySites()
BarTests().allowsOnlyMyInsecureSites()
BarTests().closesWhenTold()
BarTests().asksOnlyWhenItMatters()
BarTests().tellsActionsFromTitles()
BarTests().handlesRoomNoiseAndReopen()
BarTests().handlesClicksQuieterVoiceAndSlowSpeaker()
BarTests().gatesHandsFreeRequestsFromChatter()
if wants("ProviderTests") { try await ProviderTests().all() }
if wants("MoreProviderTests") { try await MoreProviderTests().all() }
if wants("OwnWordsTests") { OwnWordsTests().all() }
if wants("OwnFactsTests") { OwnFactsTests().all() }
if wants("NumberOrderTests") { NumberOrderTests().all() }
if wants("ChatGPTTests") { try await ChatGPTTests().all() }
if wants("PrivacyTests") { try await PrivacyTests().all() }
if wants("ScreenCaptureTests") { try await ScreenCaptureTests().all() }
if wants("VisualConsentSessionTests") { try VisualConsentSessionTests().all() }
if wants("VisualSpeedAndTimingTests") { try await VisualSpeedAndTimingTests().all() }
if wants("ChainLoopTests") { try await ChainLoopTests().all() }
if wants("ChainReviewTests") { try await ChainReviewTests().all() }
if wants("JobTests") { await JobTests().all() }
if wants("ToolTests") { ToolTests().all() }
if wants("StreamTests") { try await StreamTests().all() }
if wants("RestTests") { RestTests().all() }
if wants("SketchTests") { SketchTests().all() }
if wants("WindowTests") { WindowTests().all() }
print("Passed 70 offline test groups, agent loop tests, transport tests, provider/ChatGPT tests, privacy tests, screen capture tests, session visual consent tests, and voice conversation regression tests")
