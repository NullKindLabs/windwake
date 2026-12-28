import AppKit
import OpenfallCore
import QuartzCore

/// Rings with a few words, drawn over every app to show the user a place. Like the pointer it takes no
/// clicks, and Core Animation moves it, so that standing there costs nothing.
@MainActor final class Marks {
  static let shared = Marks()

  private var panels: [NSPanel] = []
  private var layers: [MarkLayer] = []
  private var leaving: Task<Void, Never>?
  /// Ends marks that wait for nobody, once the user goes on.
  private var watcher: Any?
  var isVisible: Bool { panels.contains(where: \.isVisible) }

  /// Draws a ring around `rect`, which is in Accessibility coordinates. `isNew` draws the eye to it;
  /// without that it only follows something that moved. False when it is on no screen.
  @discardableResult
  func show(at rect: CGRect, saying text: String, isNew: Bool = true, keepsOthers: Bool = false) -> Bool {
    guard rect.width > 0, rect.height > 0, let main = NSScreen.screens.first else { return false }
    let target = CGRect(x: rect.minX, y: main.frame.height - rect.maxY, width: rect.width, height: rect.height)
    guard let screen = Self.screen(for: target) else { return false }
    leaving?.cancel()
    leaving = nil
    if !keepsOthers { forgetWatcher() }
    let panel = panel(on: screen)
    let layer: MarkLayer
    if !keepsOthers, let first = layers.first {
      layers.dropFirst().forEach { $0.removeFromSuperlayer() }
      layers = [first]
      layer = first
    } else {
      layer = MarkLayer(scale: screen.backingScaleFactor)
      layers.append(layer)
    }
    if layer.superlayer !== panel.contentView?.layer { panel.contentView?.layer?.addSublayer(layer) }
    let origin = screen.frame.origin
    let visible = screen.visibleFrame.offsetBy(dx: -origin.x, dy: -origin.y)
    // The menu bar may be what is pointed at.
    let whole = CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: screen.frame.height - visible.minY)
    layer.draw(
      around: target.offsetBy(dx: -origin.x, dy: -origin.y), saying: text, in: whole,
      scale: screen.backingScaleFactor, isNew: isNew,
      isStill: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    for panel in panels where panel.contentView?.layer?.sublayers?.isEmpty == false { panel.orderFrontRegardless() }
    return true
  }

  /// Lets go of what was pointed out: after `time`, or as soon as the user clicks, scrolls or types.
  func leave(after time: Duration) {
    guard !layers.isEmpty else { return }
    if watcher == nil {
      watcher = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) {
        [weak self] event in
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != DesktopWorld.eventTag else { return }
        MainActor.assumeIsolated { self?.leave(after: .zero) }
      }
    }
    leaving?.cancel()
    leaving = Task { [weak self] in
      if time > .zero { try? await Task.sleep(for: time) }
      guard !Task.isCancelled, let self else { return }
      self.layers.forEach { $0.fade() }
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled else { return }
      self.remove()
    }
  }

  /// A moment's ring: this is what was meant.
  func flash(_ rect: CGRect) {
    guard layers.isEmpty, show(at: rect, saying: "") else { return }
    leave(after: .milliseconds(850))
  }

  /// Out of sight at once, but ready to come back: what it was around is moving.
  func hide() { layers.forEach { $0.vanish() } }

  func remove() {
    leaving?.cancel()
    leaving = nil
    forgetWatcher()
    layers = []
    panels.forEach { $0.orderOut(nil) }
    panels = []
  }

  private func forgetWatcher() {
    if let watcher { NSEvent.removeMonitor(watcher) }
    watcher = nil
  }

  private static func screen(for rect: CGRect) -> NSScreen? {
    func shared(_ screen: NSScreen) -> CGFloat {
      let both = screen.frame.intersection(rect)
      return both.isNull ? 0 : both.width * both.height
    }
    return NSScreen.screens.filter { shared($0) > 0 }.max { shared($0) < shared($1) }
  }

  private func panel(on screen: NSScreen) -> NSPanel {
    if let panel = panels.first(where: { $0.frame == screen.frame }) { return panel }
    let panel = AgentPointer.overlay(on: screen)
    panels.append(panel)
    return panel
  }
}

/// One ring and its words.
@MainActor final class MarkLayer: CALayer {
  private let glow = CAShapeLayer()
  private let line = CAShapeLayer()
  private let chip = CALayer()
  private let tail = CAShapeLayer()
  private let words = CATextLayer()
  private static let blue = NSColor(srgbRed: 0.13, green: 0.40, blue: 0.94, alpha: 1)
  private static let light = NSColor(srgbRed: 0.39, green: 0.80, blue: 1, alpha: 1)
  private static let night = NSColor(srgbRed: 0.05, green: 0.13, blue: 0.25, alpha: 0.95)
  static let font = NSFont.systemFont(ofSize: 13, weight: .semibold)

  init(scale: CGFloat) {
    super.init()
    contentsScale = scale
    // White under blue is seen on every background.
    glow.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
    glow.lineWidth = 6
    glow.fillColor = Self.light.withAlphaComponent(0.10).cgColor
    glow.shadowColor = Self.blue.cgColor
    glow.shadowOpacity = 0.6
    glow.shadowRadius = 9
    glow.shadowOffset = .zero
    line.strokeColor = Self.blue.cgColor
    line.lineWidth = 3
    line.fillColor = nil
    chip.backgroundColor = Self.night.cgColor
    chip.cornerRadius = 11
    chip.cornerCurve = .continuous
    chip.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
    chip.borderWidth = 0.5
    tail.fillColor = Self.night.cgColor
    words.font = Self.font
    words.fontSize = Self.font.pointSize
    words.foregroundColor = NSColor.white.cgColor
    words.isWrapped = true
    words.truncationMode = .end
    chip.addSublayer(words)
    for layer in [glow, line, tail, chip] { addSublayer(layer) }
  }
  override init(layer: Any) { super.init(layer: layer) }
  required init?(coder: NSCoder) { nil }

  func draw(
    around rect: CGRect, saying text: String, in area: CGRect, scale: CGFloat, isNew: Bool, isStill: Bool
  ) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    opacity = 1
    removeAnimation(forKey: "fade")
    frame = superlayer?.bounds ?? .zero
    let ring = MarkPlace.ring(around: rect, in: area)
    let radius = min(10, ring.height / 2, ring.width / 2)
    let place = CGRect(origin: .zero, size: ring.size)
    let path = CGPath(roundedRect: place, cornerWidth: radius, cornerHeight: radius, transform: nil)
    for layer in [glow, line] {
      layer.frame = ring
      layer.path = path
      layer.contentsScale = scale
    }
    for layer in [chip, tail] { layer.isHidden = text.isEmpty }
    if !text.isEmpty {
      let bounds = (text as NSString).boundingRect(
        with: CGSize(width: 280, height: 60), options: [.usesLineFragmentOrigin], attributes: [.font: Self.font])
      let inner = CGSize(width: ceil(bounds.width) + 2, height: ceil(bounds.height))
      let label = MarkPlace.label(CGSize(width: inner.width + 24, height: inner.height + 14), at: ring, in: area)
      chip.frame = label
      words.contentsScale = scale
      words.string = text
      words.frame = CGRect(x: 12, y: 7, width: inner.width, height: inner.height)
      tail.path = Self.tail(from: label, to: ring)
    }
    CATransaction.commit()
    guard isNew else { return }
    let appear = CABasicAnimation(keyPath: "opacity")
    appear.fromValue = 0
    appear.toValue = 1
    appear.duration = 0.14
    add(appear, forKey: "appear")
    guard !isStill else { return }
    // It closes in on the place, and then beats three times. After that it stands still.
    let close = CABasicAnimation(keyPath: "transform.scale")
    close.fromValue = ring.width > 400 ? 1.04 : 1.35
    close.toValue = 1
    close.duration = 0.26
    close.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.25, 1)
    for layer in [glow, line] { layer.add(close, forKey: "close") }
    guard !text.isEmpty else { return }
    let beat = CABasicAnimation(keyPath: "shadowOpacity")
    beat.fromValue = 0.6
    beat.toValue = 1
    beat.duration = 0.45
    beat.autoreverses = true
    beat.repeatCount = 3
    beat.beginTime = CACurrentMediaTime() + 0.3
    glow.add(beat, forKey: "beat")
  }

  /// A small tip on the side of the words that looks at the ring.
  private static func tail(from label: CGRect, to ring: CGRect) -> CGPath {
    let path = CGMutablePath()
    guard !label.intersects(ring) else { return path }
    let x = min(max(ring.midX, label.minX + 16), label.maxX - 16), y = min(max(ring.midY, label.minY + 10), label.maxY - 10)
    let points: [CGPoint] =
      if label.maxY <= ring.minY {
        [CGPoint(x: x - 7, y: label.maxY - 0.5), CGPoint(x: x, y: label.maxY + 7), CGPoint(x: x + 7, y: label.maxY - 0.5)]
      } else if label.minY >= ring.maxY {
        [CGPoint(x: x - 7, y: label.minY + 0.5), CGPoint(x: x, y: label.minY - 7), CGPoint(x: x + 7, y: label.minY + 0.5)]
      } else if label.minX >= ring.maxX {
        [CGPoint(x: label.minX + 0.5, y: y - 7), CGPoint(x: label.minX - 7, y: y), CGPoint(x: label.minX + 0.5, y: y + 7)]
      } else {
        [CGPoint(x: label.maxX - 0.5, y: y - 7), CGPoint(x: label.maxX + 7, y: y), CGPoint(x: label.maxX - 0.5, y: y + 7)]
      }
    path.addLines(between: points)
    path.closeSubpath()
    return path
  }

  func vanish() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    opacity = 0
    CATransaction.commit()
  }

  func fade() {
    let gone = CABasicAnimation(keyPath: "opacity")
    gone.fromValue = presentation()?.opacity ?? opacity
    gone.toValue = 0
    gone.duration = 0.18
    opacity = 0
    add(gone, forKey: "fade")
  }
}

#if DEBUG
  extension Marks {
    /// `--marks-picture FILE`: draws rings with words on a light and a dark ground, without showing anything.
    static func savePictureIfAsked() {
      guard let flag = CommandLine.arguments.firstIndex(of: "--marks-picture"), CommandLine.arguments.count > flag + 1
      else { return }
      let half = CGSize(width: 420, height: 220), scale = 2.0
      guard
        let context = CGContext(
          data: nil, width: Int(half.width * 2 * scale), height: Int(half.height * scale), bitsPerComponent: 8,
          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { exit(1) }
      context.scaleBy(x: scale, y: scale)
      let area = CGRect(origin: .zero, size: half)
      for (index, gray) in [0.97, 0.13].enumerated() {
        context.saveGState()
        context.translateBy(x: half.width * Double(index), y: 0)
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(area)
        let marks: [(CGRect, String)] =
          index == 0
          ? [(CGRect(x: 40, y: 150, width: 90, height: 26), "Click Export"), (CGRect(x: 330, y: 20, width: 70, height: 24), "Then choose PDF here")]
          : [(CGRect(x: 30, y: 60, width: 220, height: 28), "Type the name of the project and press Return, then go on"), (CGRect(x: 320, y: 170, width: 24, height: 24), "This one")]
        for (rect, text) in marks {
          let root = CALayer()
          root.frame = area
          let layer = MarkLayer(scale: scale)
          root.addSublayer(layer)
          layer.draw(around: rect, saying: text, in: area, scale: scale, isNew: false, isStill: true)
          root.render(in: context)
        }
        context.restoreGState()
      }
      let picture = NSBitmapImageRep(cgImage: context.makeImage()!)
      try? picture.representation(using: .png, properties: [:])?
        .write(to: URL(filePath: CommandLine.arguments[flag + 1]))
      exit(0)
    }
  }
#endif
