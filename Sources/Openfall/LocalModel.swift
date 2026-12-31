import CryptoKit
import Foundation
import Observation
import OpenfallCore
import SwiftUI

/// The small model on this Mac: its file, how much of the work it does, and when it is in memory. The file is only ever loaded from the network when the user asks for it.
@MainActor @Observable final class LocalModel {
  enum Phase: Equatable {
    case missing
    case downloading(Double)
    case checking
    case ready
  }

  static let name = "Gemma 4 E2B"
  private static let bytes: Int64 = 2_841_481_184
  private static let checksum = "8e30dff3ac4c8434c49a7036fa15564bdbb6044e42bf04550bf1a096ad7e6a52"
  private static let source = URL(
    string: "https://huggingface.co/ggml-org/gemma-4-E2B-it-GGUF/resolve/main/gemma-4-E2B-it-Q4_0.gguf")!
  static var folder: URL {
    URL.applicationSupportDirectory.appending(path: "app.openfall.desktop").appending(path: "local-ai")
  }
  private static var file: URL { folder.appending(path: "gemma-4-E2B-it-Q4_0.gguf") }
  private static let runtime = Bundle.main.resourceURL?.appending(path: "local-ai")

  private(set) var phase = Phase.missing
  private(set) var problem = ""
  var mode: AIMode {
    didSet {
      guard mode != oldValue else { return }
      UserDefaults.standard.set(mode.rawValue, forKey: "aiMode")
      // First of all, so that nothing slips out.
      CloudGate.shared.set(isClosed: mode == .local)
      if mode == .cloud { release() }
      onModeChange()
    }
  }
  @ObservationIgnored var onModeChange: () -> Void = {}
  /// The model takes about 3 GB while it is loaded.
  let fits = ProcessInfo.processInfo.physicalMemory >= 16 << 30
  var hasRuntime: Bool {
    Self.runtime.map { FileManager.default.isExecutableFile(atPath: $0.appending(path: "llama-server").path) } ?? false
  }

  @ObservationIgnored private var server: LlamaServer?
  @ObservationIgnored private var download: Task<Void, Never>?
  @ObservationIgnored private var pressure: (any DispatchSourceMemoryPressure)?
  @ObservationIgnored private var restsUntil = ContinuousClock.now
  @ObservationIgnored private var lastWake: ContinuousClock.Instant?

  init() {
    let defaults = UserDefaults.standard
    // Before there were modes it could only be switched off.
    let before: AIMode = defaults.object(forKey: "usesLocalModel") as? Bool == false ? .cloud : .adaptive
    mode = defaults.string(forKey: "aiMode").flatMap(AIMode.init) ?? before
    CloudGate.shared.set(isClosed: mode == .local)
    let size = (try? FileManager.default.attributesOfItem(atPath: Self.file.path)[.size]) as? Int64
    if size == Self.bytes { phase = .ready }
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        // The other apps come first, but nobody else could go on with a task.
        if self.mode == .local, self.pressure?.data.contains(.critical) != true { return }
        self.restsUntil = .now + .seconds(180)
        self.release()
      }
    }
    source.activate()
    pressure = source
  }

  /// Nil when requests go to the provider only.
  fileprivate func model() -> LlamaServer? {
    guard mode != .cloud, blocker == nil, mode == .local || ContinuousClock.now >= restsUntil, let runtime = Self.runtime
    else { return nil }
    if server == nil { server = LlamaServer(runtime: runtime, model: Self.file) }
    return server
  }

  /// Why it cannot be used at all, for the user.
  var blocker: String? {
    if !hasRuntime { return "This build has no local AI. Choose Adaptive or Cloud only in Settings → AI." }
    if !fits { return "The model on this Mac needs 16 GB of memory. Choose Adaptive or Cloud only in Settings → AI." }
    if phase != .ready { return "“This Mac only” needs the model. Download it in Settings → AI." }
    return nil
  }

  /// Stands for it wherever a task wants to know who does it. It gets no pictures.
  static let selection = ModelSelection(
    account: .openCodeDefault(provider: .go),
    model: ModelDescriptor(
      id: "gemma-4-e2b-on-this-mac", displayName: name + " on this Mac", provider: .go, capabilities: ModelCapabilities()))

  /// Does whole requests and has no provider behind it. Nil unless the mode is `local`.
  func onlyBrain() -> (any AgentBrain)? {
    guard mode == .local, let server = model() else { return nil }
    let apps = Desktop.apps
    let browsers = Set(apps.filter { ScreenReader.isBrowser($0.value) }.keys)
    let names = Array(apps.keys)
    return LocalOnlyBrain(
      local: server,
      apps: { AgentPolicy.appsNamed(in: $0, installed: names).filter { !browsers.contains($0) } })
  }

  /// One reply outside of any task.
  func ask(_ system: String, _ user: String, isLong: Bool) async throws -> String {
    guard let server = model() else { throw Problem(blocker ?? CloudGate.explanation) }
    // Both together have to fit into what it can read at once.
    return try await server.reply(
      system: system, user: String(user.prefix(isLong ? 24_000 : 30_000)), schema: nil, tokens: isLong ? 7_000 : 800).text
  }

  /// The user begins to speak or type: loading takes about as long as saying a request.
  func wake() {
    if let lastWake, ContinuousClock.now - lastWake < .seconds(5) { return }
    guard let server = model() else { return }
    lastWake = .now
    Task { await server.prepare() }
  }

  func brain(for cloud: ProviderBrain) -> any AgentBrain {
    if mode == .local { return onlyBrain() ?? cloud }
    guard let server = model() else { return cloud }
    return LocalFirstBrain(cloud: cloud, local: server)
  }

  /// Ends the program that has the model in memory. The next request starts it again.
  func release() {
    guard let server else { return }
    self.server = nil
    Task { await server.stop() }
  }

  func install() {
    guard download == nil, phase != .ready else { return }
    problem = ""
    let free = (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
      .volumeAvailableCapacityForImportantUsage ?? .max
    guard free > Self.bytes + 2_000_000_000 else { return problem = "It needs 5 GB of free disk space." }
    phase = .downloading(0)
    download = Task {
      defer { download = nil }
      do {
        let part = try await fetch()
        defer { try? FileManager.default.removeItem(at: part) }
        phase = .checking
        guard try await Self.sum(of: part) == Self.checksum else { throw Problem("The file is not the expected one.") }
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: Self.file)
        try FileManager.default.moveItem(at: part, to: Self.file)
        phase = .ready
      } catch {
        phase = .missing
        if !Task.isCancelled { problem = "It could not be downloaded. " + error.localizedDescription }
      }
    }
  }

  func cancelInstall() { download?.cancel() }
  var isInstalling: Bool { phase != .missing && phase != .ready }

  func remove() {
    release()
    do { try FileManager.default.removeItem(at: Self.file) } catch { return problem = error.localizedDescription }
    phase = .missing
  }

  private func fetch() async throws -> URL {
    try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    let part = Self.folder.appending(path: "download.part")
    let progress = DownloadProgress { [weak self] share in
      Task { @MainActor in if case .downloading = self?.phase { self?.phase = .downloading(share) } }
    }
    let (file, response) = try await URLSession.shared.download(from: Self.source, delegate: progress)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem("The server refused it.") }
    try? FileManager.default.removeItem(at: part)
    try FileManager.default.moveItem(at: file, to: part)
    return part
  }

  @concurrent private static func sum(of file: URL) async throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let data = try handle.read(upToCount: 8 << 20), !data.isEmpty {
      try Task.checkCancellation()
      hash.update(data: data)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

#if DEBUG
  extension LocalModel {
    /// `--local-model-check`: the installed model, run by this app, on a made-up screen. No other app is
    /// read or used, and nothing is sent anywhere.
    static func checkIfAsked() async {
      guard CommandLine.arguments.contains("--local-model-check") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      let local = LocalModel()
      // Kept as the user has it once this is over.
      let own = UserDefaults.standard.string(forKey: "aiMode")
      local.mode = CommandLine.arguments.contains("--only") ? .local : .adaptive
      if let own { UserDefaults.standard.set(own, forKey: "aiMode") } else { UserDefaults.standard.removeObject(forKey: "aiMode") }
      print("phase", local.phase, "runtime", local.hasRuntime, "fits", local.fits)
      guard let server = local.model() else { exit(1) }
      let began = ContinuousClock.now
      local.wake()
      guard await server.load() else { print("FAIL it did not load"); exit(1) }
      print("loaded in", ContinuousClock.now - began)
      let brain = local.brain(
        for: ProviderBrain(selection: Planner.legacyDefaultSelection(for: .go)) { throw Problem("asked the provider") })
      let screen = "SCREEN of Mail, window \"Inbox\":\n[8] row \"Inbox\" selected\n[9] row \"Drafts\"\n(end of SCREEN)"
      for goal in ["Open the drafts.", "Write a poem"] {
        let asked = ContinuousClock.now
        do {
          let reply = try await brain.reply(system: "", user: "GOAL: \(goal)\n\n\(screen)\n\nReply with the next step or steps as one JSON object.")
          print(goal, "→", reply.0, ContinuousClock.now - asked)
        } catch { print(goal, "→", error.localizedDescription) }
      }
      print("server", await server.processID ?? 0)
      // Leaves without letting go of it, as a crash would: the server has to go by itself.
      exit(0)
    }
  }
#endif

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, Sendable {
  private let tell: @Sendable (Double) -> Void
  init(_ tell: @escaping @Sendable (Double) -> Void) { self.tell = tell }
  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    // Lives as long as the task that it watches.
    let tell = tell
    let watch = task.progress.observe(\.fractionCompleted) { progress, _ in tell(progress.fractionCompleted) }
    objc_setAssociatedObject(task, "windwake.progress", watch, .OBJC_ASSOCIATION_RETAIN)
  }
}

struct LocalModelSection: View {
  @Bindable var local: LocalModel

  var body: some View {
    Section {
      Picker(selection: $local.mode) {
        Text("This Mac only").tag(AIMode.local)
        Text("Adaptive").tag(AIMode.adaptive)
        Text("Cloud only").tag(AIMode.cloud)
      } label: {
        Text("Think with")
        Text(explanation)
      }
      .pickerStyle(.segmented)
      if local.mode == .local, let blocker = local.blocker {
        Label(blocker, systemImage: "exclamationmark.triangle").foregroundStyle(Look.amber)
      }
      if local.mode != .cloud || local.phase != .missing { LabeledContent {
        switch local.phase {
        case .missing: Button("Download") { local.install() }.disabled(!local.fits || !local.hasRuntime)
        case .downloading(let share):
          HStack(spacing: 8) {
            ProgressView(value: share).frame(width: 90)
            Text(share.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
            Button("Cancel") { local.cancelInstall() }
          }
        case .checking: Text("Checking…")
        case .ready: Button("Remove") { local.remove() }
        }
      } label: {
        Text(LocalModel.name)
        Text(detail)
      } }
    } header: {
      Text("Mode")
    } footer: {
      if !local.problem.isEmpty { Text(local.problem).foregroundStyle(Look.amber) }
    }
  }

  private var explanation: String {
    switch local.mode {
    case .local:
      "Everything is done by the model on this Mac. Nothing is sent to an AI provider and no key is needed. Long or tricky requests may fail."
    case .adaptive:
      "Simple requests are done on this Mac in a fraction of a second and are not sent anywhere. Harder ones go to your AI provider."
    case .cloud: "Every request that needs AI goes to your AI provider."
    }
  }

  private var detail: String {
    if !local.hasRuntime { return "This build has no local AI." }
    if !local.fits { return "It needs a Mac with at least 16 GB of memory." }
    return local.phase == .ready
      ? "Uses about 3 GB of memory while you use Windwake, and none after 5 quiet minutes."
      : "2.8 GB on disk. About 3 GB of memory while you use Windwake, and none after 5 quiet minutes."
  }
}
