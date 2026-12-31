#if DEBUG
  import AppKit
  import OpenfallCore
  import SwiftUI

  /// For scripts/check-update.py, which puts this build into a made-up app with a key, an identity and a
  /// server of its own. It runs the real updater and nothing else of Windwake: no window, microphone or
  /// keychain. Opened again by the update it gets no arguments, so what to do stands in its Info.plist.
  @MainActor enum UpdateSmoke {
    private static let log = ProcessInfo.processInfo.environment["WINDWAKE_CHECK_UPDATE"]
    /// `--update-pictures FOLDER`: every state in Settings and in the drawer, drawn behind all windows.
    private static let pictures = CommandLine.arguments.firstIndex(of: "--update-pictures")
      .flatMap { CommandLine.arguments.dropFirst($0 + 1).first }.map { URL(fileURLWithPath: $0) }
    static var isAsked: Bool { log != nil || pictures != nil }

    private static func say(_ what: String, _ text: String = "") {
      guard let log, let file = FileHandle(forWritingAtPath: log) else { return }
      file.seekToEndOfFile()
      file.write(Data("\(Updater.version)\t\(getpid())\t\(Date.now.timeIntervalSince1970)\t\(what)\t\(text)\n".utf8))
      try? file.close()
    }

    static func run() {
      let app = NSApplication.shared
      app.setActivationPolicy(.accessory)
      Task { if let pictures { await draw(pictures) } else { await steps() } }
      app.run()
    }

    private static let updater = Updater()

    private static func steps() async {
      let hold = (log ?? "") + ".hold"
      updater.holds = { FileManager.default.fileExists(atPath: hold) ? [.task] : [] }
      updater.endHelpers = { say("phase", name(updater.phase)) }
      updater.tell = {
        say("told", $0)
        say("front", "\(NSApp.isActive)")
        exit(0)
      }
      say("start", Updater.restart == nil ? "opened" : "restarted")
      updater.start()
      if case .failed = updater.phase { say("phase", name(updater.phase)) }
      // It greets by itself after an update.
      if Updater.version == ProcessInfo.processInfo.environment["WINDWAKE_CHECK_NEW"] { return }
      for _ in 0..<2 { say("found", name(await updater.check())) }
      guard updater.phase.mayStart else { exit(0) }
      updater.install()
      var last = ""
      while true {
        let now = name(updater.phase)
        if now != last { say("phase", now) }
        last = now
        if case .failed = updater.phase { exit(0) }
        try? await Task.sleep(for: .milliseconds(20))
      }
    }

    private static func draw(_ folder: URL) async {
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let version = AppVersion("9.8.0")!
      let update = AppUpdate(
        version: version, notes: ["Starts faster after the Mac wakes", "Reads long tables in Numbers"], size: 48_000_000, system: version)
      let phases: [UpdatePhase] = [
        .unknown, .checking, .current(.now), .available(update), .downloading(update), .waiting(update, .task),
        .failed(.refused, update), .failed(.diskFull(384_000_000), update), .failed(.offline, nil),
      ]
      let updaters = phases.map { phase in
        let updater = Updater()
        updater.pretend(phase)
        return updater
      }
      let bars = updaters.filter { $0.quietLine != nil }.map { updater in
        let bar = QuickBar(isCheck: true)
        bar.updater = updater
        return (bar, updater)
      }
      for look in [NSAppearance.Name.darkAqua, .aqua] {
        NSApp.appearance = NSAppearance(named: look)
        let name = look == .aqua ? "light" : "dark"
        let settings = Form { ForEach(updaters.indices, id: \.self) { UpdateSection(updater: updaters[$0]) } }.formStyle(.grouped)
        await HomeSmoke.draw(settings, CGSize(width: 560, height: 1100), folder, "updates-settings-\(name)", isBehind: true)
        let drawers = VStack(spacing: 14) { ForEach(bars.indices, id: \.self) { RailDrawerView(bar: bars[$0].0, open: .compose) } }
        await HomeSmoke.draw(drawers.padding(30), nil, folder, "updates-drawer-\(name)", isBehind: true)
      }
      exit(0)
    }

    private static func name(_ phase: UpdatePhase) -> String {
      switch phase {
      case .unknown: "unknown"
      case .checking: "checking"
      case .current: "current"
      case .available(let update): "available \(update.version)"
      case .downloading: "downloading"
      case .checkingDownload: "checkingDownload"
      case .waiting(_, let hold): "waiting \(hold.map { "\($0)" } ?? "")"
      case .restarting: "restarting"
      case .failed(let problem, _): "failed \(problem)"
      }
    }
  }
#endif
