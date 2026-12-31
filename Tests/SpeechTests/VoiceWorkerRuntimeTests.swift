#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif
import Foundation

final class WorkerTestRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [String] = []

  func append(_ entry: String) {
    lock.withLock { entries.append(entry) }
  }

  func snapshot() -> [String] {
    lock.withLock { entries }
  }

  func contains(_ entry: String) -> Bool {
    lock.withLock { entries.contains(entry) }
  }
}

final class WorkerTestLatch: @unchecked Sendable {
  private let lock = NSLock()
  private var opened = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    await withCheckedContinuation { continuation in
      let resumeNow: Bool = lock.withLock {
        if opened { return true }
        waiters.append(continuation)
        return false
      }
      if resumeNow { continuation.resume() }
    }
  }

  func open() {
    let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
      opened = true
      let current = waiters
      waiters.removeAll()
      return current
    }
    for continuation in pending { continuation.resume() }
  }
}

final class WorkerTestModelManager: SpeechModelManaging, @unchecked Sendable {
  func listModels() async throws -> SpeechCatalogSnapshot {
    SpeechCatalogSnapshot(catalogModels: [], installedModels: [], dataRoot: "")
  }
  func installModel(id: String, onProgress: @escaping @Sendable (String) -> Void) async throws {}
  func importModel(from fileURL: URL, displayName: String?) async throws {}
  func verifyModel(id: String) async throws -> String { "Verified \(id)" }
  func removeModel(id: String) async throws {}
}

@MainActor
@main
struct VoiceWorkerRuntimeTests {
  static var failures = 0

  static func check(_ ok: Bool, _ label: String, _ detail: String = "") {
    if ok {
      print("PASS \(label)")
    } else {
      let suffix = detail.isEmpty ? "" : " (\(detail))"
      print("FAIL \(label)\(suffix)")
      failures += 1
    }
  }

  static func waitUntil(_ seconds: Double, _ predicate: @MainActor () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !predicate() {
      if Date() >= end { return false }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return true
  }

  static func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  static func makeWAV(samples: Int = 3_200) -> Data {
    let dataBytes = UInt32(samples * 2)
    var payload = Data()
    func add<T: FixedWidthInteger>(_ value: T, to out: inout Data) {
      withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }
    payload.append(contentsOf: "WAVE".utf8)
    payload.append(contentsOf: "fmt ".utf8)
    add(UInt32(16), to: &payload)
    add(UInt16(1), to: &payload)
    add(UInt16(1), to: &payload)
    add(UInt32(16_000), to: &payload)
    add(UInt32(32_000), to: &payload)
    add(UInt16(2), to: &payload)
    add(UInt16(16), to: &payload)
    payload.append(contentsOf: "data".utf8)
    add(dataBytes, to: &payload)
    payload.append(Data(count: Int(dataBytes)))
    var riff = Data()
    riff.append(contentsOf: "RIFF".utf8)
    add(UInt32(payload.count), to: &riff)
    riff.append(payload)
    return riff
  }

  static func makeWhisperGGMLBin(minBytes: Int = 4_096) -> Data {
    var fields: [Int32] = [
      51_865, 1_500, 384, 6, 4, 448, 384, 6, 4, 80, 2_009,
    ]
    while fields.count < 15 { fields.append(0) }
    var out = Data("lmgg".utf8)
    for field in fields {
      var value = field.littleEndian
      withUnsafeBytes(of: &value) { out.append(contentsOf: $0) }
    }
    if out.count < minBytes {
      out.append(Data(count: minBytes - out.count))
    }
    return out
  }

  static func makeParakeetTDTGGMLBin(minBytes: Int = 4_096) -> Data {
    let fields: [Int32] = [
      8_192, 5_000, 1_024, 8, 24, 128, 2_007, 512, 8, 256, 9, 640, 2, 5, 10,
    ]
    var out = Data("lmgg".utf8)
    for field in fields {
      var value = field.littleEndian
      withUnsafeBytes(of: &value) { out.append(contentsOf: $0) }
    }
    if out.count < minBytes {
      out.append(Data(count: minBytes - out.count))
    }
    return out
  }

  static func writeExecutable(_ contents: String, to url: URL) throws {
    try Data(contents.utf8).write(to: url)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
  }

  struct Fixture {
    let root: URL
    let speechDir: URL
    let dataDir: URL
    let cacheDir: URL
    let modelURL: URL
    let wavURL: URL
    let helperLog: URL
    let cliLog: URL
    let runtimePaths: SpeechRuntimePaths
  }

  static func makeFixture(helperScript: String?) throws -> Fixture {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("WindwakeWorkerRuntime-\(UUID().uuidString)", isDirectory: true)
    let speechDir = root.appendingPathComponent("speech", isDirectory: true)
    let dataDir = root.appendingPathComponent("data", isDirectory: true)
    let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
    for dir in [speechDir, dataDir, cacheDir] {
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    }
    let modelURL = root.appendingPathComponent("ggml-tiny.bin")
    try makeWhisperGGMLBin().write(to: modelURL)
    let wavURL = root.appendingPathComponent("phrase.wav")
    try makeWAV().write(to: wavURL)
    let helperLog = root.appendingPathComponent("helper.log")
    let cliLog = root.appendingPathComponent("cli.log")
    let cliScript = """
      #!/bin/sh
      printf 'cli %s %s\\n' "$$" "$*" >> \(shellQuote(cliLog.path(percentEncoded: false)))
      printf '%s\\n' 'whisper_full_with_state: auto-detected language: en (p = 0.99)' >&2
      printf '%s\\n' 'whisper_print_timings:    load time =    123.45 ms' >&2
      printf '%s\\n' 'whisper_print_timings:    total time =   42.10 ms' >&2
      printf '%s\\n' 'Open Calculator'
      exit 0
      """
    try writeExecutable(cliScript, to: speechDir.appendingPathComponent("whisper-cli"))
    if let helperScript {
      let script = helperScript.replacingOccurrences(
        of: "__LOG__", with: shellQuote(helperLog.path(percentEncoded: false)))
      try writeExecutable(script, to: speechDir.appendingPathComponent("hewn-whisper-helper"))
    }
    return Fixture(
      root: root,
      speechDir: speechDir,
      dataDir: dataDir,
      cacheDir: cacheDir,
      modelURL: modelURL,
      wavURL: wavURL,
      helperLog: helperLog,
      cliLog: cliLog,
      runtimePaths: SpeechRuntimePaths.resolve(in: speechDir)
    )
  }

  static func cleanup(_ fixture: Fixture) {
    try? FileManager.default.removeItem(at: fixture.root)
  }

  static func readLog(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
  }

  static func countLines(_ log: URL, prefix: String) -> Int {
    readLog(log).split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }.count
  }

  static func processExists(_ pid: Int32) -> Bool {
    pid > 0 && kill(pid, 0) == 0
  }

  static func logPIDs(_ url: URL, prefix: String) -> [Int32] {
    readLog(url).split(whereSeparator: \.isNewline).compactMap { line -> Int32? in
      guard line.hasPrefix(prefix) else { return nil }
      let remainder = line.dropFirst(prefix.count)
      return Int32(remainder.split(whereSeparator: \.isWhitespace).first ?? "")
    }
  }

  static func makeTranscriber(
    fixture: Fixture,
    pool: SpeechWarmWorkerPool,
    metrics: SpeechWorkerMetrics
  ) -> WhisperDirectTranscriber {
    WhisperDirectTranscriber(
      runtimePaths: fixture.runtimePaths,
      modelURL: fixture.modelURL,
      modelID: "local-whisper-tiny",
      requireSandbox: false,
      busyGate: SpeechBusyGate(),
      minModelBytes: 1_024,
      warmWorkerPool: pool,
      metrics: metrics
    )
  }

  static func main() async {
    await testWarmHelperReuseAndMetrics()
    await testWarmHelperGetsTheMappedCopy()
    await testWarmHelperNoSpeechKeepsWorker()
    await testWarmHelperFailureFallsBackToCLI()
    await testWarmHelperCancellationKillsProcessGroup()
    await testCancelledPartialKeepsTheModelLoaded()
    await testPrewarmAndRelease()
    await testWarmHelperTimeoutSkipsFallback()
    await testSchedulerCoalescesPartialsAndPrioritizesFinal()
    await testServiceReusesWarmWorkerAndRecordsEngineMetrics()
    await testServiceCancellationStopsWarmWorker()
    await testServicePartialCoalescingAndFinalPriority()
    await testLegacyParakeetGGMLRejected()
    await testRefreshMigratesStaleSelection()
    await testParakeetGGMLUsesWarmHelper()
    await testParakeetGGMLLeavesOtherLanguagesToWhisper()
    testCatalogParakeetKeepsItsEngine()

    if failures > 0 {
      print("\(failures) voice worker runtime check(s) failed")
      exit(1)
    }
    print("All voice worker runtime checks passed")
  }

  static let normalHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    printf 'spawn %s\n' "$$" >> "$log"
    printf 'mapped %s\n' "$WINDWAKE_MAPPED_MODEL" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          printf 'load %s\n' "$$" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":17}\n' "$id"
          ;;
        *'"type":"transcribe"'*)
          printf 'transcribe %s\n' "$$" >> "$log"
          printf '{"type":"result","id":%s,"ok":true,"text":"Open Calculator","detectedLanguage":"en","timings":{"inferenceMs":9}}\n' "$id"
          ;;
      esac
    done
    """#

  static let noSpeechHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    printf 'spawn %s\n' "$$" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          printf 'load %s\n' "$$" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":17}\n' "$id"
          ;;
        *'"type":"transcribe"'*)
          printf 'transcribe %s\n' "$$" >> "$log"
          printf '{"type":"result","id":%s,"ok":true,"text":"[BLANK_AUDIO]","detectedLanguage":null,"timings":{"inferenceMs":4}}\n' "$id"
          ;;
      esac
    done
    """#

  static let failingHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    printf 'spawn %s\n' "$$" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          printf 'load %s\n' "$$" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":17}\n' "$id"
          ;;
        *'"type":"transcribe"'*)
          printf 'transcribe %s\n' "$$" >> "$log"
          printf '{"type":"error","id":%s,"ok":false,"code":"inference_failed","message":"failed"}\n' "$id"
          exit 1
          ;;
      esac
    done
    """#

  static let hangingHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    printf 'spawn %s\n' "$$" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          printf 'load %s\n' "$$" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":17}\n' "$id"
          ;;
        *'"type":"transcribe"'*)
          printf 'started %s\n' "$$" >> "$log"
          /bin/sleep 30 &
          child=$!
          printf 'child %s\n' "$child" >> "$log"
          wait "$child"
          ;;
      esac
    done
    """#

  static func testWarmHelperReuseAndMetrics() async {
    guard let fixture = try? makeFixture(helperScript: normalHelperScript) else {
      check(false, "warm helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    defer { Task { await pool.shutdown() } }
    let metrics = SpeechWorkerMetrics()
    let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)

    do {
      var texts: [String] = []
      for _ in 0..<3 {
        let transcript = try await transcriber.transcribe(
          wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
        texts.append(transcript.text)
        check(
          transcript.text == "Open Calculator" && transcript.detectedLanguage == "en"
            && transcript.workerElapsedMs == 9 && transcript.totalElapsedMs != nil,
          "warm helper parses result and timings", transcript.text
        )
      }
      check(texts.count == 3, "warm helper serves all requests")
      check(
        countLines(fixture.helperLog, prefix: "spawn ") == 1
          && countLines(fixture.helperLog, prefix: "load ") == 1
          && countLines(fixture.helperLog, prefix: "transcribe ") == 3,
        "warm helper process and model load are reused across requests",
        readLog(fixture.helperLog)
      )
      check(!FileManager.default.fileExists(atPath: fixture.cliLog.path), "warm path does not spawn whisper-cli")
      let snapshot = metrics.snapshot()
      check(
        snapshot.warmHelperSpawns == 1 && snapshot.warmHelperReuses == 2
          && snapshot.modelLoads == 1 && snapshot.modelLoadLatencyTotalMs == 17
          && snapshot.workerLatencySamples == 3 && snapshot.warmWorkerLatencySamples == 3,
        "warm helper emits monotonic load/reuse/latency counters",
        "\(snapshot)"
      )
      let encoded = String(
        data: try JSONEncoder().encode(snapshot), encoding: .utf8) ?? ""
      check(
        !encoded.contains(fixture.root.path(percentEncoded: false))
          && !encoded.contains("Open Calculator")
          && !encoded.contains("local-whisper-tiny"),
        "worker metrics snapshot is redacted"
      )
    } catch {
      check(false, "warm helper reuse succeeds", "\(error)")
    }
    await pool.shutdown()
  }

  /// The helper is told about the prepared weights of this very model, and about nothing else.
  static func testWarmHelperGetsTheMappedCopy() async {
    guard let fixture = try? makeFixture(helperScript: normalHelperScript) else {
      check(false, "mapped copy fixture created")
      return
    }
    defer { cleanup(fixture) }
    func mapped(_ copies: URL?) async -> String? {
      try? FileManager.default.removeItem(at: fixture.helperLog)
      let pool = SpeechWarmWorkerPool(idleTimeout: nil, copies: copies)
      let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: SpeechWorkerMetrics())
      let text = try? await transcriber.transcribe(
        wavURL: fixture.wavURL, modelID: "local-whisper-tiny"
      ).text
      await pool.shutdown()
      check(text == "Open Calculator", "speech works with or without a mapped copy", text ?? "nil")
      return readLog(fixture.helperLog).split(separator: "\n").first { $0.hasPrefix("mapped ") }
        .map { String($0.dropFirst(7)) }
    }
    let folder = fixture.root.appendingPathComponent("copies", isDirectory: true)
    check(await mapped(nil) == "" , "no copy without a folder for it")
    check(await mapped(folder) == "", "no copy until it is prepared")
    guard let name = MappedWeights.name(for: fixture.modelURL.resolvingSymlinksInPath()) else {
      check(false, "copy has a name")
      return
    }
    let copy = folder.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? Data([1]).write(to: copy)
    let told = await mapped(folder)
    check(told == copy.path(percentEncoded: false), "helper is told about the prepared copy", told ?? "nil")
    // The model was replaced: the copy of the old one must not be used.
    try? FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
      ofItemAtPath: fixture.modelURL.path(percentEncoded: false))
    check(await mapped(folder) == "", "copy of another model is ignored")
  }

  static func testWarmHelperNoSpeechKeepsWorker() async {
    guard let fixture = try? makeFixture(helperScript: noSpeechHelperScript) else {
      check(false, "no-speech helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
    for _ in 0..<2 {
      do {
        _ = try await transcriber.transcribe(wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
        check(false, "empty helper result throws noSpeech")
      } catch SpeechError.noSpeech {
        check(true, "empty helper result throws noSpeech")
      } catch {
        check(false, "empty helper result throws noSpeech", "\(error)")
      }
    }
    check(
      countLines(fixture.helperLog, prefix: "spawn ") == 1
        && countLines(fixture.helperLog, prefix: "transcribe ") == 2,
      "noSpeech keeps the warm helper loaded for the next request",
      readLog(fixture.helperLog)
    )
    check(!FileManager.default.fileExists(atPath: fixture.cliLog.path), "noSpeech does not fall back to CLI")
    check(
      metrics.snapshot().warmHelperReuses == 1
        && metrics.snapshot().warmHelperFallbacks == 0,
      "noSpeech is not counted as a helper fallback",
      "\(metrics.snapshot())"
    )
    await pool.shutdown()
  }

  static func testWarmHelperFailureFallsBackToCLI() async {
    guard let fixture = try? makeFixture(helperScript: failingHelperScript) else {
      check(false, "failing helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
    do {
      let transcript = try await transcriber.transcribe(
        wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
      check(
        transcript.text == "Open Calculator" && transcript.workerElapsedMs == 42,
        "helper failure falls back once to whisper-cli",
        transcript.text
      )
      check(
        countLines(fixture.helperLog, prefix: "spawn ") == 1
          && countLines(fixture.cliLog, prefix: "cli ") == 1,
        "fallback invokes CLI once after one helper failure",
        "helper=\(readLog(fixture.helperLog)) cli=\(readLog(fixture.cliLog))"
      )
      let snapshot = metrics.snapshot()
      check(
        snapshot.warmHelperSpawns == 1 && snapshot.warmHelperFallbacks == 1
          && snapshot.modelLoads == 2 && snapshot.workerLatencySamples >= 2,
        "helper fallback and CLI load counters stay monotonic",
        "\(snapshot)"
      )
    } catch {
      check(false, "helper failure falls back once to whisper-cli", "\(error)")
    }
    await pool.shutdown()
  }

  static func testWarmHelperCancellationKillsProcessGroup() async {
    guard let fixture = try? makeFixture(helperScript: hangingHelperScript) else {
      check(false, "hanging helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
    let startsBefore = Date()
    let task = Task {
      try await transcriber.transcribe(wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
    }
    // The helper writes "started" first and "child" a moment later: both are needed.
    let started = await waitUntil(4) {
      readLog(fixture.helperLog).contains("child ")
    }
    let helperPID = logPIDs(fixture.helperLog, prefix: "started ").first
    let childPID = logPIDs(fixture.helperLog, prefix: "child ").first
    check(started && helperPID != nil && childPID != nil, "hanging helper started with child")
    task.cancel()
    let result: Result<SpeechTranscript, Error>
    do {
      result = .success(try await task.value)
    } catch {
      result = .failure(error)
    }
    switch result {
    case .success:
      check(false, "cancellation propagates instead of returning transcript")
    case .failure(let error):
      let wasCancelled = error is CancellationError || (error as? SpeechError) == .cancelled
      check(wasCancelled, "cancellation throws cancellation error", "\(error)")
    }
    let elapsed = Date().timeIntervalSince(startsBefore)
    check(elapsed < 3.0, "helper cancellation is prompt", "\(elapsed)")
    let helperGone = await waitUntil(3) { !(helperPID.map(processExists) ?? false) }
    let childGone = await waitUntil(3) { !(childPID.map(processExists) ?? false) }
    check(helperGone && childGone, "helper cancellation kills the helper process group")
    check(!FileManager.default.fileExists(atPath: fixture.cliLog.path), "cancellation never falls back to CLI")
    if let helperPID, processExists(helperPID) { _ = kill(helperPID, SIGKILL) }
    if let childPID, processExists(childPID) { _ = kill(childPID, SIGKILL) }
    check(
      metrics.snapshot().warmWorkerLatencySamples >= 1
        && metrics.snapshot().warmHelperFallbacks == 0,
      "cancellation is measured without counting a helper fallback",
      "\(metrics.snapshot())"
    )
    await pool.shutdown()
  }

  /// Loads for longer than it transcribes, as a large model does.
  static let steadyHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    printf 'spawn %s\n' "$$" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          /bin/sleep 0.8
          printf 'load %s\n' "$$" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":800}\n' "$id"
          ;;
        *'"type":"transcribe"'*)
          printf 'started %s\n' "$$" >> "$log"
          /bin/sleep 0.3
          printf '{"type":"result","id":%s,"ok":true,"text":"Answer %s","detectedLanguage":"en","timings":{"inferenceMs":300}}\n' "$id" "$id"
          ;;
      esac
    done
    """#

  static func testCancelledPartialKeepsTheModelLoaded() async {
    guard let fixture = try? makeFixture(helperScript: steadyHelperScript) else {
      check(false, "steady helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    // One earlier transcription tells how long they take.
    _ = try? await makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
      .transcribe(wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
    let partial = Task {
      try await makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
        .transcribe(wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
    }
    _ = await waitUntil(4) { countLines(fixture.helperLog, prefix: "started ") == 2 }
    partial.cancel()
    var wasCancelled = false
    do { _ = try await partial.value } catch { wasCancelled = error is CancellationError }
    check(wasCancelled, "a cancelled partial reports it")
    let began = Date()
    let final = try? await makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
      .transcribe(wavURL: fixture.wavURL, modelID: "local-whisper-tiny")
    let elapsed = Date().timeIntervalSince(began)
    // Request 1 loads and 3 is the partial: its late answer must never be taken for this one.
    check(final?.text == "Answer 4", "the final gets its own answer", final?.text ?? "none")
    check(elapsed < 0.75, "the final does not load the model again", "\(elapsed)")
    check(
      countLines(fixture.helperLog, prefix: "spawn ") == 1, "one helper serves both",
      readLog(fixture.helperLog))
    await pool.shutdown()
  }

  static func testPrewarmAndRelease() async {
    guard let fixture = try? makeFixture(helperScript: steadyHelperScript) else {
      check(false, "prewarm helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
    await transcriber.prewarm()
    await transcriber.prewarm()
    check(
      countLines(fixture.helperLog, prefix: "load ") == 1, "prewarming twice loads once",
      readLog(fixture.helperLog))
    let pid = logPIDs(fixture.helperLog, prefix: "spawn ").first
    // Used again in time: it stays, even when the release falls due during the request.
    pool.release(after: .milliseconds(150))
    let text = try? await transcriber.transcribe(
      wavURL: fixture.wavURL, modelID: "local-whisper-tiny").text
    check(text == "Answer 2", "a prewarmed model answers", text ?? "none")
    check(pid.map(processExists) == true, "a helper in use is not released")
    pool.release(after: .milliseconds(50))
    let isGone = await waitUntil(4) { !(pid.map(processExists) ?? true) }
    check(isGone, "an unused model gives its memory back")
    let again = try? await transcriber.transcribe(
      wavURL: fixture.wavURL, modelID: "local-whisper-tiny").text
    check(again == "Answer 2", "and is loaded again when needed", again ?? "none")
    await pool.shutdown()
  }

  static func testWarmHelperTimeoutSkipsFallback() async {
    guard let fixture = try? makeFixture(helperScript: hangingHelperScript) else {
      check(false, "timeout helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let transcriber = makeTranscriber(fixture: fixture, pool: pool, metrics: metrics)
    let start = Date()
    do {
      _ = try await transcriber.transcribe(
        wavURL: fixture.wavURL, modelID: "local-whisper-tiny", timeout: .milliseconds(250))
      check(false, "helper timeout throws timedOut")
    } catch SpeechError.timedOut {
      check(true, "helper timeout throws timedOut")
    } catch {
      check(false, "helper timeout throws timedOut", "\(error)")
    }
    let elapsed = Date().timeIntervalSince(start)
    check(elapsed < 2.5, "helper timeout respects timeout budget", "\(elapsed)")
    check(!FileManager.default.fileExists(atPath: fixture.cliLog.path), "exhausted timeout skips CLI fallback")
    await pool.shutdown()
  }

  static func testSchedulerCoalescesPartialsAndPrioritizesFinal() async {
    let metrics = SpeechWorkerMetrics()
    let scheduler = SpeechWorkerScheduler(metrics: metrics)
    let recorder = WorkerTestRecorder()
    let latch = WorkerTestLatch()
    let transcript = SpeechTranscript(
      text: "Open Notes", modelID: "model", requestedLanguage: "auto", detectedLanguage: "en",
      workerElapsedMs: 1, totalElapsedMs: 1, isUncertain: false, uncertaintyReasons: [])

    let activeFinal = Task {
      try await scheduler.submit(priority: .final) {
        recorder.append("final-start")
        await latch.wait()
        recorder.append("final-end")
        return transcript
      }
    }
    let finalStarted = await waitUntil(2) { recorder.contains("final-start") }
    check(finalStarted, "scheduler starts active final job")

    let partialA = Task { () -> String in
      do {
        _ = try await scheduler.submit(priority: .partial) {
          recorder.append("partial-A")
          return transcript
        }
        return "ok"
      } catch is CancellationError {
        return "cancelled"
      } catch {
        return "error"
      }
    }
    let partialB = Task { () -> String in
      do {
        _ = try await scheduler.submit(priority: .partial) {
          recorder.append("partial-B")
          return transcript
        }
        return "ok"
      } catch is CancellationError {
        return "cancelled"
      } catch {
        return "error"
      }
    }
    let partialC = Task { () -> String in
      do {
        _ = try await scheduler.submit(priority: .partial) {
          recorder.append("partial-C")
          return transcript
        }
        return "ok"
      } catch is CancellationError {
        return "cancelled"
      } catch {
        return "error"
      }
    }
    let coalesced = await waitUntil(2) { metrics.snapshot().partialsCoalesced >= 2 }
    check(coalesced, "scheduler coalesces obsolete pending partials")
    latch.open()
    _ = try? await activeFinal.value
    let results = await [partialA.value, partialB.value, partialC.value]
    check(results[0] == "cancelled" && results[1] == "cancelled", "obsolete partials are cancelled")
    check(results[2] == "ok", "newest pending partial runs once")
    let entries = recorder.snapshot()
    check(!entries.contains("partial-A") && !entries.contains("partial-B"), "obsolete partials never execute")
    check(entries.contains("partial-C"), "newest partial still executes after active final")

    // Final preempts an active partial and receives priority over queued partial work.
    let preemptMetrics = SpeechWorkerMetrics()
    let preemptScheduler = SpeechWorkerScheduler(metrics: preemptMetrics)
    let preemptLog = WorkerTestRecorder()
    let slowPartial = Task { () -> String in
      do {
        _ = try await preemptScheduler.submit(priority: .partial) {
          preemptLog.append("slow-start")
          try await Task.sleep(for: .seconds(5))
          preemptLog.append("slow-end")
          return transcript
        }
        return "ok"
      } catch is CancellationError {
        return "cancelled"
      } catch {
        return "error"
      }
    }
    let slowStarted = await waitUntil(2) { preemptLog.contains("slow-start") }
    let finalStart = Date()
    let finalResult = Task {
      try await preemptScheduler.submit(priority: .final) {
        preemptLog.append("urgent-final")
        return transcript
      }
    }
    let finalTranscript = try? await finalResult.value
    let finalElapsed = Date().timeIntervalSince(finalStart)
    let slowResult = await slowPartial.value
    check(slowStarted && finalTranscript?.text == "Open Notes", "final preempts active partial")
    check(finalElapsed < 1.0, "final completes promptly instead of waiting for partial", "\(finalElapsed)")
    check(slowResult == "cancelled", "preempted partial reports cancellation")
    check(preemptMetrics.snapshot().finalsPrioritized >= 1, "final priority metric increments")
  }

  static func makeDiscoveredModelService(
    fixture: Fixture,
    pool: SpeechWarmWorkerPool,
    metrics: SpeechWorkerMetrics,
    defaults: UserDefaults
  ) throws -> LocalSpeechService {
    let discoveredModel = fixture.cacheDir.appendingPathComponent("ggml-tiny.bin")
    try makeWhisperGGMLBin().write(to: discoveredModel)
    return LocalSpeechService(
      runtimePaths: fixture.runtimePaths,
      dataDirectory: fixture.dataDir,
      userDefaults: defaults,
      modelManager: WorkerTestModelManager(),
      requireSandbox: false,
      knownCacheRoots: [
        SpeechCacheRoot(
          url: fixture.cacheDir, origin: .knownCache(label: "Fixture"), folderAuthorizationID: nil)
      ],
      minDiscoveredModelBytes: 1_024,
      warmWorkerPool: pool,
      workerMetrics: metrics
    )
  }

  static func testServiceReusesWarmWorkerAndRecordsEngineMetrics() async {
    guard let fixture = try? makeFixture(helperScript: normalHelperScript) else {
      check(false, "service warm helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let suite = "windwake.worker.service.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    do {
      let service = try makeDiscoveredModelService(
        fixture: fixture, pool: pool, metrics: metrics, defaults: defaults)
      await service.refresh()
      check(service.isReady && service.selectedModelID != nil, "service discovers runnable Whisper model")
      let first = try await service.transcribe(fixture.wavURL)
      let second = try await service.transcribe(fixture.wavURL)
      check(
        first.text == "Open Calculator" && second.text == "Open Calculator",
        "service transcribes through warm helper"
      )
      check(
        countLines(fixture.helperLog, prefix: "spawn ") == 1
          && countLines(fixture.helperLog, prefix: "load ") == 1
          && countLines(fixture.helperLog, prefix: "transcribe ") == 2,
        "service keeps one warm helper across separately constructed transcriber runs",
        readLog(fixture.helperLog)
      )
      check(!FileManager.default.fileExists(atPath: fixture.cliLog.path), "service warm path never spawns CLI")
      let snapshot = service.workerMetricsSnapshot
      check(
        snapshot.engineRequestsWhisper == 2 && snapshot.finalRequests == 2
          && snapshot.successes == 2 && snapshot.latencySamples == 2
          && snapshot.warmHelperSpawns == 1 && snapshot.warmHelperReuses == 1
          && snapshot.modelLoads == 1,
        "service records monotonic engine/load/latency counters",
        "\(snapshot)"
      )
      check(snapshot == metrics.snapshot(), "service exposes its injected redacted metrics")
      await service.releaseWarmWorkers()
    } catch {
      check(false, "service warm helper integration succeeds", "\(error)")
    }
    await pool.shutdown()
  }

  static func testServiceCancellationStopsWarmWorker() async {
    guard let fixture = try? makeFixture(helperScript: hangingHelperScript) else {
      check(false, "service cancellation fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let suite = "windwake.worker.cancel.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    do {
      let service = try makeDiscoveredModelService(
        fixture: fixture, pool: pool, metrics: metrics, defaults: defaults)
      await service.refresh()
      let task = Task { try await service.transcribe(fixture.wavURL) }
      let started = await waitUntil(4) {
        readLog(fixture.helperLog).contains("child ")
      }
      let helperPID = logPIDs(fixture.helperLog, prefix: "started ").first
      let childPID = logPIDs(fixture.helperLog, prefix: "child ").first
      check(started && helperPID != nil && childPID != nil, "service starts helper for cancellation test")
      service.cancelTranscription()
      let result: Result<SpeechTranscript, Error>
      do {
        result = .success(try await task.value)
      } catch {
        result = .failure(error)
      }
      if case .failure(let error) = result {
        check(
          error is CancellationError || (error as? SpeechError) == .cancelled,
          "service cancel throws cancellation error", "\(error)")
      } else {
        check(false, "service cancel throws cancellation error")
      }
      check(!service.isTranscribing, "service clears isTranscribing on cancel")
      let helperGone = await waitUntil(3) { !(helperPID.map(processExists) ?? false) }
      let childGone = await waitUntil(3) { !(childPID.map(processExists) ?? false) }
      check(helperGone && childGone, "service cancel kills helper process group")
      check(!FileManager.default.fileExists(atPath: fixture.cliLog.path), "service cancel skips CLI fallback")
      check(
        metrics.snapshot().cancellations >= 1 && metrics.snapshot().warmHelperFallbacks == 0,
        "service cancel records cancellation without fallback",
        "\(metrics.snapshot())"
      )
      if let helperPID, processExists(helperPID) { _ = kill(helperPID, SIGKILL) }
      if let childPID, processExists(childPID) { _ = kill(childPID, SIGKILL) }
      await service.releaseWarmWorkers()
    } catch {
      check(false, "service cancellation integration succeeds", "\(error)")
    }
    await pool.shutdown()
  }

  static let slowFirstHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    countfile=__COUNT__
    printf 'spawn %s\n' "$$" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          printf 'load %s\n' "$$" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":11}\n' "$id"
          ;;
        *'"type":"transcribe"'*)
          n=$(cat "$countfile" 2>/dev/null || echo 0)
          n=$((n + 1))
          printf '%s\n' "$n" > "$countfile"
          if [ "$n" = "1" ]; then
            printf 'started %s\n' "$$" >> "$log"
            /bin/sleep 30 &
            child=$!
            printf 'child %s\n' "$child" >> "$log"
            wait "$child"
          else
            printf 'transcribe %s\n' "$$" >> "$log"
            printf '{"type":"result","id":%s,"ok":true,"text":"Final answer","detectedLanguage":"en","timings":{"inferenceMs":5}}\n' "$id"
          fi
          ;;
      esac
    done
    """#

  static func testServicePartialCoalescingAndFinalPriority() async {
    let countFile = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("WindwakeWorkerCount-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: countFile) }
    let script = slowFirstHelperScript.replacingOccurrences(
      of: "__COUNT__", with: shellQuote(countFile.path(percentEncoded: false)))
    guard let fixture = try? makeFixture(helperScript: script) else {
      check(false, "service priority helper fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let metrics = SpeechWorkerMetrics()
    let suite = "windwake.worker.priority.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    do {
      let service = try makeDiscoveredModelService(
        fixture: fixture, pool: pool, metrics: metrics, defaults: defaults)
      await service.refresh()
      let partialTask = Task {
        try await service.transcribePartial(fixture.wavURL, timeout: .seconds(5))
      }
      let partialStarted = await waitUntil(4) {
        readLog(fixture.helperLog).contains("started ")
      }
      let helperPID = logPIDs(fixture.helperLog, prefix: "started ").first
      check(partialStarted && helperPID != nil, "partial request reaches helper")
      check(!service.isTranscribing, "partial request does not toggle final isTranscribing")
      let finalStarted = Date()
      let finalTask = Task { try await service.transcribe(fixture.wavURL) }
      let finalTranscript = try? await finalTask.value
      let finalElapsed = Date().timeIntervalSince(finalStarted)
      var partialCancelled = false
      do {
        _ = try await partialTask.value
      } catch is CancellationError {
        partialCancelled = true
      } catch SpeechError.cancelled {
        partialCancelled = true
      } catch {
        partialCancelled = false
      }
      check(
        finalTranscript?.text == "Final answer" && finalElapsed < 2.0,
        "final request preempts active partial and completes promptly", "\(finalElapsed)")
      check(partialCancelled, "preempted partial reports cancellation")
      check(!service.isTranscribing, "service clears isTranscribing after final priority run")
      check(
        countLines(fixture.helperLog, prefix: "spawn ") == 2
          && countLines(fixture.helperLog, prefix: "load ") == 2
          && countLines(fixture.helperLog, prefix: "transcribe ") == 1,
        "preemption kills partial helper and reloads once for final",
        readLog(fixture.helperLog)
      )
      check(
        !FileManager.default.fileExists(atPath: fixture.cliLog.path),
        "partial-to-final preemption never falls back to CLI")
      let snapshot = metrics.snapshot()
      check(
        snapshot.finalsPrioritized >= 1 && snapshot.cancellations >= 1
          && snapshot.successes >= 1 && snapshot.finalRequests == 1
          && snapshot.partialRequests >= 1,
        "priority path records monotonic scheduling and outcome counters", "\(snapshot)")
      if let helperPID, processExists(helperPID) { _ = kill(helperPID, SIGKILL) }
      await service.releaseWarmWorkers()
    } catch {
      check(false, "service partial/final priority integration succeeds", "\(error)")
    }
    await pool.shutdown()
  }

  static func testLegacyParakeetGGMLRejected() async {
    guard let fixture = try? makeFixture(helperScript: nil) else {
      check(false, "legacy ggml fixture created")
      return
    }
    defer { cleanup(fixture) }
    let parakeetURL = fixture.root.appendingPathComponent("parakeet-tdt-v3-q8_0.bin")
    try? makeParakeetTDTGGMLBin().write(to: parakeetURL)
    let parakeetBin = fixture.speechDir.appendingPathComponent("parakeet-cli")
    try? writeExecutable("#!/bin/sh\nexit 0\n", to: parakeetBin)
    let paths = SpeechRuntimePaths.resolve(in: fixture.speechDir)
    let model = DiscoveredSpeechModel(
      id: "legacy-parakeet-bin",
      displayName: "Parakeet TDT ggml",
      engine: .parakeet,
      runtime: .parakeetGGUF,
      format: .parakeetGGUF,
      locationURL: parakeetURL,
      onnxFiles: nil,
      sizeBytes: 4_096,
      fileSHA256: nil,
      matchedCuratedID: nil,
      origin: .managedStore,
      languages: [],
      licenseName: "Test",
      isVerified: true,
      statusNote: nil,
      folderAuthorizationID: nil
    )
    let transcriber = ParakeetTranscriber(
      runtimePaths: paths, model: model, requireSandbox: false,
      busyGate: SpeechBusyGate(), minModelBytes: 1_024)
    do {
      _ = try await transcriber.transcribe(wavURL: fixture.wavURL, modelID: model.id)
      check(false, "legacy Parakeet ggml rejected by GGUF transcriber")
    } catch SpeechError.modelUnavailable {
      check(true, "legacy Parakeet ggml rejected by GGUF transcriber")
    } catch {
      check(false, "legacy Parakeet ggml rejected by GGUF transcriber", "\(error)")
    }
    let mismatched = DiscoveredSpeechModel(
      id: "mismatch",
      displayName: "Mismatch",
      engine: .parakeet,
      runtime: .parakeetGGUF,
      format: .whisperGGMLBin,
      locationURL: fixture.modelURL,
      onnxFiles: nil,
      sizeBytes: 4_096,
      fileSHA256: nil,
      matchedCuratedID: nil,
      origin: .managedStore,
      languages: [],
      licenseName: "Test",
      isVerified: true,
      statusNote: nil,
      folderAuthorizationID: nil
    )
    check(SpeechModelRuntimeValidator.validate(mismatched) != nil, "runtime validator rejects mismatched model")
    do {
      let bad = ParakeetTranscriber(
        runtimePaths: paths, model: mismatched, requireSandbox: false,
        busyGate: SpeechBusyGate(), minModelBytes: 1_024)
      _ = try await bad.transcribe(wavURL: fixture.wavURL, modelID: mismatched.id)
      check(false, "mismatched model rejected before launching runtime")
    } catch SpeechError.runtimeUnavailable(let detail) {
      let lowered = detail.lowercased()
      check(
        lowered.contains("requires") || lowered.contains("mismatch")
          || lowered.contains("belongs to"),
        "mismatched model explains runtime requirement", detail)
    } catch {
      check(false, "mismatched model rejected before launching runtime", "\(error)")
    }
  }

  static func testRefreshMigratesStaleSelection() async {
    guard let fixture = try? makeFixture(helperScript: normalHelperScript) else {
      check(false, "migration fixture created")
      return
    }
    defer { cleanup(fixture) }
    let parakeetURL = fixture.cacheDir.appendingPathComponent("ggml-parakeet-tdt-0.6b-v3-q8_0.bin")
    try? makeParakeetTDTGGMLBin().write(to: parakeetURL)
    let legacyID = SpeechSelectionMigration.legacyWhisperModelID(for: parakeetURL)
    let suite = "windwake.worker.migration.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(legacyID, forKey: SpeechPreferencesMigration.selectedModelKey)
    let service = makeCacheService(
      fixture: fixture, pool: SpeechWarmWorkerPool(idleTimeout: nil), defaults: defaults)
    await service.refresh()
    let model = service.selectedModel
    check(
      model?.id.hasPrefix("local-parakeet-ggml-") == true && model?.engine == .parakeet && service.isReady,
      "refresh moves a stale Whisper selection to the Parakeet ggml model", "\(service.readiness)")
    check(
      defaults.string(forKey: SpeechPreferencesMigration.selectedModelKey) == model?.id,
      "migrated selection is stored")
    check(
      model?.displayName.hasPrefix("Parakeet") == true, "Parakeet ggml file isn’t named Whisper",
      model?.displayName ?? "none")
    await service.releaseWarmWorkers()
  }

  /// Logs each request and, like the real helper, answers a Parakeet model's words only in English
  /// and without a detected language.
  static let parakeetHelperScript = #"""
    #!/bin/sh
    log=__LOG__
    printf 'spawn %s\n' "$$" >> "$log"
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"type":"load"'*)
          printf 'load %s\n' "$line" >> "$log"
          printf '{"type":"ready","id":%s,"ok":true,"modelLoadMs":17}\n' "$id"
          ;;
        *'"type":"transcribe"'*'"language":"en"'* | *'"language":"en"'*'"type":"transcribe"'*)
          printf 'transcribe %s\n' "$line" >> "$log"
          printf '{"type":"result","id":%s,"ok":true,"text":" Open Calculator.","detectedLanguage":null,"timings":{"inferenceMs":9}}\n' "$id"
          ;;
        *)
          printf 'refused %s\n' "$line" >> "$log"
          printf '{"type":"error","id":%s,"ok":false,"code":"english_only","message":"this speech model only transcribes English"}\n' "$id"
          ;;
      esac
    done
    """#

  static func makeCacheService(
    fixture: Fixture, pool: SpeechWarmWorkerPool, defaults: UserDefaults
  ) -> LocalSpeechService {
    LocalSpeechService(
      runtimePaths: fixture.runtimePaths,
      dataDirectory: fixture.dataDir,
      userDefaults: defaults,
      modelManager: WorkerTestModelManager(),
      requireSandbox: false,
      knownCacheRoots: [
        SpeechCacheRoot(
          url: fixture.cacheDir, origin: .knownCache(label: "Fixture"), folderAuthorizationID: nil)
      ],
      minDiscoveredModelBytes: 1_024,
      warmWorkerPool: pool,
      workerMetrics: SpeechWorkerMetrics()
    )
  }

  /// Afterquill keeps a model in a file named after its digest and describes it in a record.
  static func storeParakeetBlob(in fixture: Fixture) throws -> URL {
    let data = makeParakeetTDTGGMLBin()
    let digest = SpeechSHA256.hashData(data)
    let blobs = fixture.cacheDir.appendingPathComponent("blobs/sha256", isDirectory: true)
    let installed = fixture.cacheDir.appendingPathComponent("installed", isDirectory: true)
    for folder in [blobs, installed] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let blob = blobs.appendingPathComponent(digest)
    try data.write(to: blob)
    try Data(
      """
      {"id":"parakeet-tdt-0.6b-v3-q8_0","kind":"speech","runtime":"parakeet",
       "displayName":"Parakeet TDT 0.6B v3 (English, q8_0)",
       "files":[{"blobSha256":"\(digest)","sizeBytes":\(data.count)}]}
      """.utf8
    ).write(to: installed.appendingPathComponent("parakeet-tdt-0.6b-v3-q8_0.json"))
    return blob
  }

  static func testParakeetGGMLUsesWarmHelper() async {
    guard let fixture = try? makeFixture(helperScript: parakeetHelperScript),
      let blob = try? storeParakeetBlob(in: fixture)
    else {
      check(false, "Parakeet ggml fixture created")
      return
    }
    defer { cleanup(fixture) }
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let suite = "windwake.worker.parakeet.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = makeCacheService(fixture: fixture, pool: pool, defaults: defaults)
    await service.refresh()
    let model = service.selectedModel
    check(
      model?.engine == .parakeet && model?.runtimeName == "hewn-whisper-helper"
        && model?.languages == ["en"]
        && model?.localPath == SpeechModelFormatValidator.canonicalPath(blob),
      "Parakeet ggml digest blob is found and ready", "\(service.readiness)")
    check(
      service.runtimeCapabilities.parakeetGGMLAvailable, "warm helper is the Parakeet ggml runtime")

    service.prewarm()
    let isLoaded = await waitUntil(4) { countLines(fixture.helperLog, prefix: "load ") == 1 }
    check(isLoaded, "prewarming loads the Parakeet ggml model", readLog(fixture.helperLog))
    do {
      let partial = try await service.transcribePartial(fixture.wavURL)
      let final = try await service.transcribe(fixture.wavURL)
      check(
        partial.text == "Open Calculator." && final.text == "Open Calculator."
          && final.modelID == model?.id && !final.isUncertain && final.workerElapsedMs == 9,
        "partial and final words come from the Parakeet ggml model", "\(final)")
    } catch {
      check(false, "partial and final words come from the Parakeet ggml model", "\(error)")
    }
    let log = readLog(fixture.helperLog)
    check(
      countLines(fixture.helperLog, prefix: "spawn ") == 1
        && countLines(fixture.helperLog, prefix: "load ") == 1
        && countLines(fixture.helperLog, prefix: "transcribe ") == 2
        && countLines(fixture.helperLog, prefix: "refused ") == 0,
      "prewarm, partial and final share one loaded helper and ask for English", log)
    check(
      !FileManager.default.fileExists(atPath: fixture.cliLog.path),
      "whisper-cli never gets a Parakeet ggml model")
    let metrics = service.workerMetricsSnapshot
    check(
      metrics.parakeetModelLoads == 1 && metrics.whisperModelLoads == 0
        && metrics.engineRequestsParakeet == 2 && metrics.warmWorkerLatencySamples == 2,
      "warm Parakeet work is counted as Parakeet", "\(metrics)")
    let verified = await service.verifyModel(model?.id ?? "")
    check(verified != nil, "Parakeet ggml model verifies", service.lastError ?? "")

    service.setLanguage("hi")
    do {
      _ = try await service.transcribe(fixture.wavURL)
      check(false, "another language isn’t written as wrong English")
    } catch SpeechError.runtimeUnavailable(let detail) {
      check(detail.contains("only English"), "another language isn’t written as wrong English", detail)
    } catch {
      check(false, "another language isn’t written as wrong English", "\(error)")
    }
    await pool.shutdown()
  }

  static func testParakeetGGMLLeavesOtherLanguagesToWhisper() async {
    guard let fixture = try? makeFixture(helperScript: nil), (try? storeParakeetBlob(in: fixture)) != nil
    else {
      check(false, "Parakeet and Whisper fixture created")
      return
    }
    defer { cleanup(fixture) }
    try? writeExecutable(
      normalHelperScript.replacingOccurrences(
        of: "__LOG__", with: shellQuote(fixture.helperLog.path(percentEncoded: false))),
      to: fixture.speechDir.appendingPathComponent("hewn-whisper-helper"))
    try? makeWhisperGGMLBin().write(to: fixture.cacheDir.appendingPathComponent("ggml-tiny.bin"))
    let paths = SpeechRuntimePaths.resolve(in: fixture.speechDir)
    let both = Fixture(
      root: fixture.root, speechDir: fixture.speechDir, dataDir: fixture.dataDir,
      cacheDir: fixture.cacheDir, modelURL: fixture.modelURL, wavURL: fixture.wavURL,
      helperLog: fixture.helperLog, cliLog: fixture.cliLog, runtimePaths: paths)
    let pool = SpeechWarmWorkerPool(idleTimeout: nil)
    let suite = "windwake.worker.both.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = makeCacheService(fixture: both, pool: pool, defaults: defaults)
    await service.refresh()
    check(
      service.selectedModel?.engine == .whisper,
      "an English-only model isn’t chosen over Whisper unasked", service.selectedModelID ?? "none")
    let parakeet = service.compatibleInstalledModels.first { $0.engine == .parakeet }
    check(service.selectModel(parakeet?.id ?? ""), "Parakeet ggml model can be chosen")
    service.setLanguage("hi")
    let transcript = try? await service.transcribe(fixture.wavURL)
    check(
      transcript?.fallbackFromModelID == parakeet?.id && transcript?.requestedLanguage == "hi",
      "Whisper takes over a language that Parakeet can’t write", "\(String(describing: transcript))")
    await pool.shutdown()
  }

  static func testCatalogParakeetKeepsItsEngine() {
    let json = """
      {"dataRoot":"/tmp","installed":[
        {"id":"parakeet-tdt-0.6b-v3-q8_0","kind":"speech","runtime":"parakeet","source":"curated","files":[]},
        {"id":"tinyasr-ar","kind":"speech","runtime":"tinyasr","source":"curated","files":[]}],
       "catalog":{"models":[
        {"id":"parakeet-tdt-0.6b-v3-q8_0","kind":"speech","runtime":"parakeet","languages":["en"],"files":[]},
        {"id":"whisper-small-q5_1","kind":"speech","runtime":"whisper-cli","files":[]}]}}
      """
    let list = try? AfterquillModelManager.parseModelsList(stdout: Data(json.utf8))
    let parakeet = list?.installedModels.first { $0.id == "parakeet-tdt-0.6b-v3-q8_0" }
    check(
      parakeet?.engine == .parakeet && parakeet?.isCompatible == true
        && parakeet?.runtimeName == "hewn-whisper-helper"
        && list?.catalogModels.first { $0.id == parakeet?.id }?.engine == .parakeet,
      "catalog Parakeet runs in the warm helper", "\(String(describing: parakeet))")
    check(
      list?.catalogModels.first { $0.id == "whisper-small-q5_1" }?.engine == .whisper,
      "catalog Whisper stays Whisper")
    check(
      list?.installedModels.first { $0.id == "tinyasr-ar" }?.isCompatible == false,
      "a runtime that Windwake doesn’t know stays incompatible")
  }
}
