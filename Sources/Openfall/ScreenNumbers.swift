import AppKit
import OpenfallCore
import QuartzCore

/// A number on everything that can be clicked in the app in front. "Click 12" then takes the way of
/// every other click, with the same checks, only that nobody has to think about what was meant.
/// The numbers stay for the next click, and leave as soon as the user takes the mouse or the keys.
@MainActor final class ScreenNumbers {
  static let shared = ScreenNumbers()

  private var world: DesktopWorld?
  private var screen: ScreenState?
  private var controls: [ScreenControl] = []
  private var panels: [NSPanel] = []
  private var input: Any?
  private var appChange: (any NSObjectProtocol)?
  private var refreshing: Task<Void, Never>?
  /// A click that may be hard to undo waits to be asked for a second time.
  private var warned: (number: Int, at: ContinuousClock.Instant)?
  /// Another order came meanwhile; what is still being read must not appear any more.
  private var turn = 0

  /// The highest number that may be said. While they are being read anew any may come.
  var count: Int { world == nil ? 0 : controls.isEmpty ? NumberPlaces.most : controls.count }

  func show() async -> ScreenToolResult {
    guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier
    else { return ScreenToolResult(isDone: false, text: "Bring the app you want to click in to the front first.") }
    hide()
    let world = DesktopWorld()
    self.world = world
    world.begin(in: app)
    return await number(world)
  }

  func hide() {
    turn += 1
    refreshing?.cancel()
    refreshing = nil
    if let input { NSEvent.removeMonitor(input) }
    if let appChange { NSWorkspace.shared.notificationCenter.removeObserver(appChange) }
    (input, appChange) = (nil, nil)
    clear()
    world?.end()
    world = nil
  }

  func click(_ number: Int, opens: Bool) async -> ScreenToolResult {
    await refreshing?.value
    guard let world, let screen, controls.indices.contains(number - 1) else {
      return ScreenToolResult(isDone: false, text: "That number is not on screen any more. Say “show numbers”.")
    }
    let control = controls[number - 1]
    let step: AgentStep = opens && control.kind == .item ? .openItem(control.id) : .click(control.id)
    let name = control.label.isEmpty ? "number \(number)" : "“\(control.label.prefix(60))”"
    switch AgentPolicy.judge(step, on: screen, goal: "", granted: [screen.app]) {
    case .allow: break
    case .refuse(let reason): return ScreenToolResult(isDone: false, text: reason)
    // Without a name nobody but the user can know what it is, and the user chose it.
    case .confirm where control.label.trimmingCharacters(in: .whitespaces).isEmpty: break
    case .confirm(let reason):
      let isRepeated = warned.map { $0.number == number && $0.at.duration(to: .now) < .seconds(12) } ?? false
      warned = isRepeated ? nil : (number, .now)
      guard isRepeated else { return ScreenToolResult(isDone: false, text: "\(name): \(reason) Say it once more to go on.") }
    }
    turn += 1
    let mine = turn
    panels.forEach { $0.orderOut(nil) }
    do {
      try await world.perform(step, on: screen)
    } catch {
      guard turn == mine else { return ScreenToolResult(isDone: false, text: "Stopped.") }
      // Numbers that are right again are worth more than an excuse.
      _ = await self.number(world)
      return ScreenToolResult(isDone: false, text: error.localizedDescription)
    }
    if turn == mine { refresh(after: .zero) }
    return ScreenToolResult(isDone: true, text: "Clicked \(name)")
  }

  private func number(_ world: DesktopWorld) async -> ScreenToolResult {
    turn += 1
    let mine = turn
    do {
      let screen = try await world.observe()
      let places = await world.places()
      guard turn == mine else { return ScreenToolResult(isDone: false, text: "Stopped.") }
      clear()
      guard !AgentPolicy.isBlocked(app: screen.app) else {
        hide()
        return ScreenToolResult(isDone: false, text: "\(screen.app) is off limits.")
      }
      let usable = places.items.filter { !$0.control.isSecure }
      let chosen = NumberPlaces.chosen(usable.map(\.frame), in: places.window).map { usable[$0] }
      guard !chosen.isEmpty else {
        hide()
        return ScreenToolResult(isDone: false, text: "There is nothing to click in \(screen.app).")
      }
      self.screen = screen
      controls = chosen.map(\.control)
      draw(chosen.map(\.frame))
      watch()
      return ScreenToolResult(isDone: true, text: "Say “click” and a number.")
    } catch is CancellationError {
      return ScreenToolResult(isDone: false, text: "Stopped.")
    } catch {
      if turn == mine { hide() }
      return ScreenToolResult(isDone: false, text: error.localizedDescription)
    }
  }

  private func refresh(after time: Duration) {
    refreshing?.cancel()
    // Never a number on something that has gone.
    clear()
    refreshing = Task { [weak self] in
      if time > .zero { try? await Task.sleep(for: time) }
      guard !Task.isCancelled, let self, let world = self.world else { return }
      _ = await self.number(world)
      if !Task.isCancelled { self.refreshing = nil }
    }
  }

  private func clear() {
    screen = nil
    controls = []
    panels.forEach { $0.orderOut(nil) }
    panels = []
  }

  private func draw(_ frames: [CGRect]) {
    guard let main = NSScreen.screens.first else { return }
    let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    for screen in NSScreen.screens {
      let area = CGRect(
        x: screen.frame.minX, y: main.frame.height - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
      let badges = NumberPlaces.badges(for: frames, in: area)
      let mine = frames.indices.filter { area.contains(CGPoint(x: frames[$0].midX, y: frames[$0].midY)) }
      guard !mine.isEmpty else { continue }
      let panel = AgentPointer.overlay(on: screen)
      for index in mine {
        let badge = badges[index]
        panel.contentView?.layer?.addSublayer(
          NumberBadge(
            index + 1, scale: screen.backingScaleFactor, isDark: isDark,
            frame: CGRect(x: badge.minX - area.minX, y: area.maxY - badge.maxY, width: badge.width, height: badge.height)))
      }
      panel.orderFrontRegardless()
      panels.append(panel)
    }
  }

  private func watch() {
    guard input == nil else { return }
    input = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown],
      handler: { [weak self] event in
        let isOwn = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DesktopWorld.eventTag
        MainActor.assumeIsolated {
          // After "scroll down" they belong elsewhere.
          if isOwn { self?.refresh(after: .milliseconds(300)) } else { self?.hide() }
        }
      })
    appChange = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      let isWindwake = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier
      MainActor.assumeIsolated { if !isWindwake { self?.appCame() } }
    }
  }

  /// A click may bring another app forward; numbers follow only where they were asked for.
  private func appCame() {
    guard let world, !world.isInFront else { return }
    hide()
  }
}

/// White on ink or ink on white, with a thin edge, so that it is read on every background.
@MainActor final class NumberBadge: CALayer {
  private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)

  init(_ number: Int, scale: CGFloat, isDark: Bool, frame: CGRect) {
    super.init()
    let ink = NSColor(srgbRed: 0.05, green: 0.13, blue: 0.25, alpha: 0.96).cgColor
    let paper = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.97).cgColor
    self.frame = frame
    contentsScale = scale
    backgroundColor = isDark ? paper : ink
    cornerRadius = 5
    cornerCurve = .continuous
    borderWidth = 1
    borderColor = isDark ? ink : paper
    let text = CATextLayer()
    text.contentsScale = scale
    text.font = Self.font
    text.fontSize = Self.font.pointSize
    text.alignmentMode = .center
    text.foregroundColor = isDark ? ink : paper
    text.string = String(number)
    let height = ceil(Self.font.ascender - Self.font.descender)
    text.frame = CGRect(x: 0, y: (frame.height - height) / 2, width: frame.width, height: height)
    addSublayer(text)
  }
  override init(layer: Any) { super.init(layer: layer) }
  required init?(coder: NSCoder) { nil }
}

#if DEBUG
  extension ScreenNumbers {
    /// `--numbers-front`: reads the app in front and says how much would get a number, and how fast.
    /// Nothing is drawn, and nothing of the app is printed.
    static func checkFrontIfAsked() async {
      guard CommandLine.arguments.contains("--numbers-front") else { return }
      guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else {
        print("SKIP numbers: no Accessibility access here")
        exit(0)
      }
      let world = DesktopWorld(), clock = ContinuousClock()
      world.begin(in: app)
      do {
        let start = clock.now
        let screen = try await world.observe()
        let read = clock.now
        let places = await world.places()
        let frames = places.items.map(\.frame)
        let chosen = NumberPlaces.chosen(frames, in: places.window)
        print(
          "PASS numbers: \(screen.controls.count) controls, \(frames.count) places, \(chosen.count) numbers; read \(read - start), places \(clock.now - read)")
        world.end()
        exit(0)
      } catch {
        print("FAIL numbers: \(error.localizedDescription)")
        exit(1)
      }
    }

    /// `--numbers-picture FILE`: draws numbers on a light and a dark ground, without showing anything.
    static func savePictureIfAsked() {
      guard let flag = CommandLine.arguments.firstIndex(of: "--numbers-picture"), CommandLine.arguments.count > flag + 1
      else { return }
      let area = CGRect(x: 0, y: 0, width: 420, height: 200), scale = 2.0
      let context = CGContext(
        data: nil, width: 1680, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.scaleBy(x: scale, y: scale)
      let frames: [CGRect] = (0..<40).map { (index: Int) -> CGRect in
        CGRect(x: 14 + (index % 8) * 50, y: 14 + (index / 8) * 36, width: 40, height: 22)
      }
      for (side, gray) in [0.97, 0.13].enumerated() {
        context.saveGState()
        context.translateBy(x: area.width * Double(side), y: 0)
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(area)
        for (index, badge) in NumberPlaces.badges(for: frames, in: area).enumerated() {
          let place = frames[index]
          context.setFillColor(gray: side == 0 ? 0.85 : 0.3, alpha: 1)
          context.fill(CGRect(x: place.minX, y: area.maxY - place.maxY, width: place.width, height: place.height))
          let root = CALayer()
          root.frame = area
          root.addSublayer(
            NumberBadge(
              index + 61, scale: scale, isDark: side == 1,
              frame: CGRect(x: badge.minX, y: area.maxY - badge.maxY, width: badge.width, height: badge.height)))
          root.render(in: context)
        }
        context.restoreGState()
      }
      try? NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])?
        .write(to: URL(filePath: CommandLine.arguments[flag + 1]))
      exit(0)
    }
  }
#endif
