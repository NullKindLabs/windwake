import AppKit
import ApplicationServices
import OpenfallCore
import QuartzCore

/// Windwake's own pointer. It shows where the task clicks, types and scrolls, over every app, while
/// the user's pointer stays where it is. It takes no clicks, never becomes active, and no action
/// waits for it.
@MainActor final class AgentPointer {
  static let shared = AgentPointer()
  private static let key = "showsAgentPointer"

  var isOn = UserDefaults.standard.object(forKey: AgentPointer.key) as? Bool ?? true {
    didSet {
      UserDefaults.standard.set(isOn, forKey: Self.key)
      if !isOn { remove() }
    }
  }

  /// Told where the next step happens, before it does, in AppKit's global coordinates.
  var onTarget: ((CGPoint) -> Void)?

  private var panel: NSPanel?
  private var arrow: PointerLayer?
  /// Where it is, in AppKit's global coordinates.
  private var place: CGPoint?
  private var leaving: Task<Void, Never>?
  private var showing: Task<Void, Never>?

  /// Goes to a control given in Accessibility coordinates.
  func point(at rect: CGRect?, doing label: String, presses: Bool = false) {
    guard let rect, rect.width > 0, rect.height > 0 else { return }
    point(at: PointerPath.aim(in: rect), doing: label, presses: presses)
  }

  /// Goes to a point given in Accessibility coordinates; with `presses` it shows a click there.
  func point(at spot: CGPoint, doing label: String, presses: Bool = false) {
    guard let main = NSScreen.screens.first else { return }
    let target = PointerPath.flipped(spot, mainHeight: main.frame.height)
    onTarget?(target)
    guard isOn else { return }
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(target) }) else { return }
    leaving?.cancel()
    leaving = nil
    let arrow = show(on: screen)
    let start = place.map { arrow.isShown && screen.frame.contains($0) ? $0 : nil } ?? nil
    // The first time it comes from the user's own pointer, where the user probably looks.
    let own = NSEvent.mouseLocation
    let from = start ?? (screen.frame.contains(own) ? own : target)
    let isStill = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let origin = screen.frame.origin
    func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - origin.x, y: point.y - origin.y) }
    arrow.fly(
      from: local(from), to: local(target),
      duration: PointerPath.duration(from: from, to: target, isStill: isStill),
      label: PointerPath.label(label), presses: presses, isStill: isStill,
      width: screen.frame.width)
    place = target
    // Nothing more to show for long: the task thinks, waits for the user, or is over.
    leave(after: .seconds(12))
  }

  /// Shows that an app came to the front, on its window; for a page, at the place of the address.
  func arrive(in app: NSRunningApplication, doing label: String, atAddress: Bool = false) {
    guard isOn, AXIsProcessTrusted(), let window = ScreenReader.window(of: app.processIdentifier),
      let rect = ScreenReader.frame(
        ScreenReader.attribute(window, kAXPositionAttribute),
        ScreenReader.attribute(window, kAXSizeAttribute)), rect.width > 0, rect.height > 0
    else { return }
    let spot = CGPoint(
      x: rect.minX + rect.width * (atAddress ? 0.35 : 0.5),
      y: atAddress ? rect.minY + min(56, rect.height / 2) : rect.midY)
    point(at: spot, doing: label, presses: true)
  }

  /// The same for something the bar opened by itself. A fresh app needs a moment for its window, and
  /// nothing waits for that.
  func show(_ name: String, doing label: String) {
    guard isOn, let app = Desktop.running(name) else { return }
    show(app, doing: label)
  }
  func show(_ app: NSRunningApplication, doing label: String, atAddress: Bool = false) {
    guard isOn else { return }
    showing?.cancel()
    showing = Task { [weak self] in
      for _ in 0..<30 {
        guard !Task.isCancelled, let self else { return }
        if app.isActive, ScreenReader.window(of: app.processIdentifier) != nil {
          self.arrive(in: app, doing: label, atAddress: atAddress)
          self.leave(after: .seconds(3))
          return
        }
        try? await Task.sleep(for: .milliseconds(60))
      }
    }
  }

  /// The task is over: it stays a moment, so that the last thing it did can be seen.
  func finish() { if panel != nil { leave(after: .milliseconds(900)) } }

  /// The user took over, or stopped the task: it is gone at once.
  func remove() {
    showing?.cancel()
    leaving?.cancel()
    leaving = nil
    place = nil
    arrow = nil
    panel?.orderOut(nil)
    panel = nil
  }

  private func leave(after time: Duration) {
    leaving?.cancel()
    leaving = Task { [weak self] in
      try? await Task.sleep(for: time)
      guard !Task.isCancelled else { return }
      self?.arrow?.fade()
      try? await Task.sleep(for: .milliseconds(260))
      guard !Task.isCancelled else { return }
      self?.remove()
    }
  }

  /// Out of the way for one look at what is under it.
  func whileHidden<T>(_ look: () throws -> T) rethrows -> T {
    guard let panel, panel.isVisible else { return try look() }
    panel.orderOut(nil)
    defer { panel.orderFrontRegardless() }
    return try look()
  }
  var isVisible: Bool { panel?.isVisible == true }

  private func show(on screen: NSScreen) -> PointerLayer {
    if let panel, let arrow {
      if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false) }
      panel.orderFrontRegardless()
      arrow.contentsScale = screen.backingScaleFactor
      return arrow
    }
    let panel = Self.overlay(on: screen)
    let arrow = PointerLayer(scale: screen.backingScaleFactor)
    panel.contentView?.layer?.addSublayer(arrow)
    panel.orderFrontRegardless()
    self.panel = panel
    self.arrow = arrow
    return arrow
  }

  /// A window over everything on `screen` that only shows: it takes no click and no focus.
  static func overlay(on screen: NSScreen) -> NSPanel {
    let panel = NSPanel(
      contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.level = .screenSaver
    // Pictures for the model leave out all of Windwake's windows, so this one never confuses it. The
    // user's own recordings keep it.
    panel.collectionBehavior = [
      .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
    ]
    panel.setAccessibilityElement(false)
    panel.setAccessibilityHidden(true)
    let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
    view.wantsLayer = true
    view.setAccessibilityElement(false)
    panel.contentView = view
    panel.setFrame(screen.frame, display: false)
    return panel
  }
}

#if DEBUG
  extension AgentPointer {
    /// `--pointer-picture FILE`: draws it at the end of a flight, without showing anything.
    static func savePictureIfAsked() {
      guard let flag = CommandLine.arguments.firstIndex(of: "--pointer-picture"),
        CommandLine.arguments.count > flag + 1
      else { return }
      let size = CGSize(width: 520, height: 130)
      let scale = 3.0
      guard
        let context = CGContext(
          data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { exit(1) }
      context.scaleBy(x: scale, y: scale)
      for (index, gray) in [0.97, 0.13].enumerated() {
        let half = CGRect(x: 260 * Double(index), y: 0, width: 260, height: 130)
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(half)
        let layer = PointerLayer(scale: scale)
        layer.fly(
          from: .zero, to: .zero, duration: 0, label: index == 0 ? "Click Send" : "Go to Wikipedia",
          presses: false, isStill: true, width: 2_000)
        context.saveGState()
        context.translateBy(x: half.minX + 50, y: 95)
        layer.render(in: context)
        context.restoreGState()
      }
      let picture = NSBitmapImageRep(cgImage: context.makeImage()!)
      try? picture.representation(using: .png, properties: [:])?
        .write(to: URL(filePath: CommandLine.arguments[flag + 1]))
      exit(0)
    }
  }
#endif

/// Drawn with layers that Core Animation moves by itself, so it costs no work per frame.
@MainActor private final class PointerLayer: CALayer {
  private let shape = CAGradientLayer()
  private let edge = CAShapeLayer()
  private let ring = CAShapeLayer()
  private let chip = CALayer()
  private let words = CATextLayer()
  private(set) var isShown = false
  private static let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
  private static let size = CGSize(width: 21, height: 26)

  init(scale: CGFloat) {
    super.init()
    contentsScale = scale
    opacity = 0
    bounds = .zero
    let path = Self.arrow()
    let glow = NSColor(srgbRed: 0.13, green: 0.40, blue: 0.94, alpha: 1).cgColor
    // The tip is at (0, 0); the rest lies below and to the right of it.
    shape.frame = CGRect(x: 0, y: -Self.size.height, width: Self.size.width, height: Self.size.height)
    shape.colors = [
      NSColor(srgbRed: 0.39, green: 0.80, blue: 1, alpha: 1).cgColor, glow,
      NSColor(srgbRed: 0.22, green: 0.29, blue: 0.88, alpha: 1).cgColor,
    ]
    shape.startPoint = CGPoint(x: 0, y: 1)
    shape.endPoint = CGPoint(x: 1, y: 0)
    let mask = CAShapeLayer()
    mask.path = path
    shape.mask = mask
    edge.frame = shape.frame
    edge.path = path
    edge.fillColor = nil
    edge.strokeColor = NSColor.white.cgColor
    edge.lineWidth = 1.8
    edge.lineJoin = .round
    edge.shadowColor = glow
    edge.shadowOpacity = 0.75
    edge.shadowRadius = 7
    edge.shadowOffset = .zero
    edge.shadowPath = path
    ring.path = CGPath(ellipseIn: CGRect(x: -17, y: -17, width: 34, height: 34), transform: nil)
    ring.fillColor = glow.copy(alpha: 0.18)
    ring.strokeColor = NSColor(srgbRed: 0.39, green: 0.80, blue: 1, alpha: 1).cgColor
    ring.lineWidth = 2
    ring.opacity = 0
    chip.backgroundColor = NSColor(srgbRed: 0.05, green: 0.13, blue: 0.25, alpha: 0.92).cgColor
    chip.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
    chip.borderWidth = 0.5
    chip.cornerRadius = 10
    words.font = Self.font
    words.fontSize = Self.font.pointSize
    words.foregroundColor = NSColor.white.cgColor
    words.contentsScale = scale
    words.truncationMode = .end
    chip.addSublayer(words)
    for layer in [ring, edge, shape, chip] { addSublayer(layer) }
  }
  override init(layer: Any) { super.init(layer: layer) }
  required init?(coder: NSCoder) { nil }

  private static func arrow() -> CGPath {
    let path = CGMutablePath()
    let h = size.height
    path.addLines(between: [
      CGPoint(x: 0.9, y: h - 0.9), CGPoint(x: 0.9, y: h - 21.5), CGPoint(x: 6.2, y: h - 16.6),
      CGPoint(x: 9.7, y: h - 24.6), CGPoint(x: 13.6, y: h - 22.9), CGPoint(x: 10.2, y: h - 15.1),
      CGPoint(x: 17.4, y: h - 15.1),
    ])
    path.closeSubpath()
    return path
  }

  func fly(
    from: CGPoint, to: CGPoint, duration: Double, label: String, presses: Bool, isStill: Bool,
    width: CGFloat
  ) {
    // A flight that is still under way goes on from where it is.
    let start = isShown && !isStill ? presentation()?.position ?? from : from
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    write(label, isAtRightEdge: to.x > width - 260)
    position = to
    opacity = 1
    CATransaction.commit()
    removeAnimation(forKey: "fade")
    if duration > 0, PointerPath.distance(start, to) >= PointerPath.near {
      let path = CGMutablePath()
      path.move(to: start)
      path.addQuadCurve(to: to, control: PointerPath.control(from: start, to: to))
      let flight = CAKeyframeAnimation(keyPath: "position")
      flight.path = path
      flight.duration = duration
      flight.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.25, 1)
      add(flight, forKey: "flight")
    } else {
      removeAnimation(forKey: "flight")
    }
    if !isShown {
      let appear = CABasicAnimation(keyPath: "opacity")
      appear.fromValue = 0
      appear.toValue = 1
      appear.duration = 0.1
      add(appear, forKey: "appear")
    }
    isShown = true
    if presses { ripple(after: duration, isStill: isStill) }
  }

  func fade() {
    isShown = false
    let gone = CABasicAnimation(keyPath: "opacity")
    gone.fromValue = presentation()?.opacity ?? 1
    gone.toValue = 0
    gone.duration = 0.22
    opacity = 0
    add(gone, forKey: "fade")
  }

  private func ripple(after delay: Double, isStill: Bool) {
    let grow = CABasicAnimation(keyPath: "transform.scale")
    grow.fromValue = isStill ? 1 : 0.35
    grow.toValue = isStill ? 1 : 1.5
    let out = CAKeyframeAnimation(keyPath: "opacity")
    out.values = [0.95, 0.8, 0]
    out.keyTimes = [0, 0.45, 1]
    let both = CAAnimationGroup()
    both.animations = [grow, out]
    both.duration = 0.45
    both.beginTime = CACurrentMediaTime() + delay
    both.timingFunction = CAMediaTimingFunction(name: .easeOut)
    ring.add(both, forKey: "ripple")
    guard !isStill else { return }
    let dip = CAKeyframeAnimation(keyPath: "transform.scale")
    dip.values = [1, 0.82, 1]
    dip.duration = 0.2
    dip.beginTime = CACurrentMediaTime() + delay
    add(dip, forKey: "press")
  }

  private func write(_ label: String, isAtRightEdge: Bool) {
    chip.isHidden = label.isEmpty
    guard !label.isEmpty else { return }
    words.string = label
    let size = (label as NSString).size(withAttributes: [.font: Self.font])
    let width = ceil(size.width) + 18
    chip.frame = CGRect(x: isAtRightEdge ? -width - 6 : 17, y: -46, width: width, height: 20)
    words.frame = CGRect(x: 9, y: 2.5, width: ceil(size.width) + 1, height: 15)
  }
}
