import OpenfallCore
import SwiftUI

@main enum Start {
  static func main() {
    // What a coding agent starts is no app: no window, no keychain and next to no memory.
    if CommandLine.arguments.dropFirst().first == "--mcp" { AgentBridge.run() }
    #if DEBUG
      if ToolSmoke.isAsked { return ToolSmoke.run() }
      if LanesSmoke.isAsked { return LanesSmoke.run() }
      if ChainSmoke.isAsked { return ChainSmoke.run() }
      if SketchSmoke.isAsked { return SketchSmoke.run() }
      if WaitSmoke.isAsked { return WaitSmoke.run() }
      if ScreenSwitchSmoke.isAsked { return ScreenSwitchSmoke.run() }
      if WindowSmoke.isAsked { return WindowSmoke.run() }
      if HomeSmoke.isUnseen { return HomeSmoke.runUnseen() }
      if UpdateSmoke.isAsked { return UpdateSmoke.run() }
    #endif
    Openfall.main()
  }
}

struct Openfall: App {
  @NSApplicationDelegateAdaptor private var delegate: AppDelegate
  @State private var model: AppModel
  @State private var appearance = AppearanceStore.shared

  /// Self-tests drive the step by step view in the main window.
  private static let isCheck = CommandLine.arguments.dropFirst().contains {
    $0.hasPrefix("--check") || $0.hasPrefix("--sample") || $0 == "--read-app" || $0 == "--find-sites"
  }

  init() {
    let model = AppModel()
    _model = State(wrappedValue: model)
    #if DEBUG
      // Neither may touch the keychain, the microphone or anyone's files.
      if HomeSmoke.isAsked {
        AppDelegate.onDidFinishLaunching = {
          Task {
            await WebSmoke.runIfAsked()
            await EarlySmoke.runIfAsked()
            await DoorSmoke.runIfAsked()
            await VoiceOrderSmoke.runIfAsked()
            await LiveSmoke.runIfAsked()
            AgentPointer.savePictureIfAsked()
            Marks.savePictureIfAsked()
            await HomeSmoke.runIfAsked(model)
          }
        }
        return
      }
    #endif
    if !Self.isCheck {
      AppDelegate.onDidFinishLaunching = { model.start() }
    }
  }

  var body: some Scene {
    Window("Windwake", id: "main") {
      if Self.isCheck { Panel().onAppear { NSApp.activate() } } else {
        HomeWindow(model: model)
          .task {
            #if DEBUG
              guard !HomeSmoke.isAsked else { return }
            #endif
            model.start()
            guard !AppDelegate.didRunHomeTask else { return }
            AppDelegate.didRunHomeTask = true
            // After an update it comes back the way it was, and in front of nobody.
            if let restart = Updater.restart {
              if !restart.hadWindow { AppDelegate.hide() }
            } else {
              NSApp.activate()
            }
            #if DEBUG
              await HomeSmoke.runIfAsked(model)
            #endif
          }
      }
    }
    .windowResizability(Self.isCheck ? .contentSize : .contentMinSize)
    .defaultSize(width: 660, height: 640)
    .windowStyle(.hiddenTitleBar)
    .windowBackgroundDragBehavior(.enabled)
    .commands {
      // The window only hides, so that the bar goes on working.
      CommandGroup(replacing: .saveItem) {
        Button("Close") {
          if let panel = NSApp.keyWindow as? KeyPanel {
            panel.onClose?()
          } else {
            NSApp.keyWindow === AppDelegate.window ? AppDelegate.hide() : NSApp.keyWindow?.close()
          }
        }
        .keyboardShortcut("w")
      }
    }

    Window("Step by step", id: "steps") { StepsWindow(model: model) }
      .windowResizability(.contentSize)
      .windowStyle(.hiddenTitleBar)
      .windowBackgroundDragBehavior(.enabled)
      .defaultLaunchBehavior(.suppressed)
      .restorationBehavior(.disabled)

    Settings { SettingsView(model: model) }
      .windowResizability(.contentMinSize)
      .defaultSize(SettingsView.size)

    MenuBarExtra {
      MenuBarContents(model: model, appearance: appearance)
    } label: {
      MenuBarMark(phase: model.bar.phase)
    }
  }
}

/// Builds the step by step view only once its window is open. Built in the scene itself, its
/// controllers were made again on every pass, asked macOS for permissions each time and, by
/// changing while they were being read, called for the next pass at once.
private struct StepsWindow: View {
  let model: AppModel

  var body: some View { Panel(model: model) }
}

private struct MenuBarMark: View {
  let phase: TaskPhase

  var body: some View {
    let indicator = MenuBarTemplateIcon.indicator(for: phase)
    Image(nsImage: MenuBarTemplateIcon.image(for: indicator))
      .accessibilityLabel("Windwake, \(phase.badgeText)")
      .accessibilityValue(phase.source.shortLabel)
  }
}

private struct MenuBarContents: View {
  @Bindable var model: AppModel
  @Bindable var appearance: AppearanceStore

  var body: some View {
    let phase = model.bar.phase
    Text("Windwake · \(phase.badgeText)")
    if let line = model.updater.phase.line {
      if model.updater.phase.mayStart {
        Button("\(line) · Update…") { model.openSettings(page: .general) }
      } else {
        Text(line)
      }
    }
    Divider()
    Button("Request bar  ⌥Space") { AppDelegate.toggleBar?() }
    Button("Show Windwake") { AppDelegate.show() }
    Menu("Appearance") {
      ForEach(AppearancePreference.allCases) { option in
        Button {
          appearance.current = option
        } label: {
          if appearance.current == option {
            Label(option.title, systemImage: "checkmark")
          } else {
            Text(option.title)
          }
        }
      }
    }
    SettingsLink { Text("Settings…") }
    Divider()
    Button("Quit Windwake") { NSApp.terminate(nil) }
  }
}

/// Keeps Windwake running for its bar and wake phrase while the window is hidden.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
  static var toggleBar: (() -> Void)?
  static var onDidFinishLaunching: (@MainActor () -> Void)?
  static var didRunHomeTask = false
  static var window: NSWindow? {
    NSApp.windows.first { $0.title.hasPrefix("Windwake") }
  }
  static func hide() { window?.orderOut(nil) }
  static func show() {
    NSApp.activate()
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
  }
  /// The close button hides too: closing would end the session with its key and running task.
  static func keepWindow() {
    let button = window?.standardWindowButton(.closeButton)
    button?.target = NSApp.delegate
    button?.action = #selector(hideWindow)
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    AppearancePreference.applyStored(to: NSApp)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let start = Self.onDidFinishLaunching
    Self.onDidFinishLaunching = nil
    start?()
  }

  @objc func hideWindow() { Self.hide() }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    Self.show()
    return false
  }
}
