import AppKit
import QuartzCore
import SwiftUI

/// The strip itself: a thread that shows the state by its shape, and a notch for every finished step.
/// Core Animation moves it by itself, so a running task costs no work per frame.
struct RailStrip: NSViewRepresentable {
  let signal: RailSignal
  let level: Float
  let steps: Int
  var onClick: () -> Void = {}
  var onDrag: (_ by: CGSize, _ isOver: Bool) -> Void = { _, _ in }
  @Environment(\.accessibilityReduceMotion) private var isStill

  func makeNSView(context: Context) -> RailStripView { RailStripView() }
  func updateNSView(_ view: RailStripView, context: Context) {
    view.onClick = onClick
    view.onDrag = onDrag
    view.show(signal, level: level, steps: steps, isStill: isStill)
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: RailStripView, context: Context) -> CGSize? {
    RailPlace.strip
  }
}

@MainActor final class RailStripView: NSView {
  var onClick: () -> Void = {}
  var onDrag: (CGSize, Bool) -> Void = { _, _ in }

  private let ground = CALayer()
  private let thread = CAShapeLayer()
  private let mark = CAShapeLayer()
  private let pulse = CAShapeLayer()
  private let wave = CAShapeLayer()
  private let waveBox = CALayer()
  private let notches = CAShapeLayer()
  private var signal: RailSignal?
  private var isStill = false
  private var steps = 0
  private var level: Float = -1
  private var dragStart: NSPoint?
  private var hasMoved = false

  private static let size = RailPlace.strip
  private static let ends: ClosedRange<CGFloat> = 13...(size.height - 13)
  private static let length: CGFloat = 26

  init() {
    super.init(frame: CGRect(origin: .zero, size: Self.size))
    wantsLayer = true
    layer?.masksToBounds = false
    ground.frame = bounds
    ground.cornerRadius = Self.size.width / 2
    ground.cornerCurve = .continuous
    ground.borderWidth = 0.75
    for line in [thread, mark, pulse, wave, notches] {
      line.frame = bounds
      line.fillColor = nil
      line.lineCap = .round
      line.lineJoin = .round
      line.lineWidth = 2
    }
    notches.lineWidth = 1.25
    waveBox.frame = bounds
    waveBox.masksToBounds = true
    waveBox.cornerRadius = ground.cornerRadius
    waveBox.addSublayer(wave)
    wave.path = Self.swing()
    pulse.path = Self.line()
    for one in [ground, notches, thread, mark, pulse, waveBox] { layer?.addSublayer(one) }
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { nil }
  override var intrinsicContentSize: NSSize { Self.size }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // MARK: Shapes

  private static func line(gap: CGFloat = 0) -> CGPath {
    let path = CGMutablePath()
    let (x, middle) = (size.width / 2, size.height / 2)
    guard gap > 0 else {
      path.addLines(between: [CGPoint(x: x, y: ends.lowerBound), CGPoint(x: x, y: ends.upperBound)])
      return path
    }
    path.addLines(between: [CGPoint(x: x, y: ends.lowerBound), CGPoint(x: x, y: middle - gap)])
    path.addLines(between: [CGPoint(x: x, y: middle + gap), CGPoint(x: x, y: ends.upperBound)])
    return path
  }

  /// One swing longer than the strip at both ends, so that it can run on without a seam.
  private static func swing() -> CGPath {
    let path = CGMutablePath()
    let x = size.width / 2
    for y in stride(from: -length, through: size.height + length, by: 2) {
      let point = CGPoint(x: x + 4 * sin(y / length * 2 * .pi), y: y)
      if y == -length { path.move(to: point) } else { path.addLine(to: point) }
    }
    return path
  }

  private static func sign(_ signal: RailSignal) -> CGPath? {
    let path = CGMutablePath()
    let (x, y) = (size.width / 2, size.height / 2)
    switch signal {
    case .done:
      path.addLines(between: [CGPoint(x: x - 3.4, y: y), CGPoint(x: x - 0.9, y: y - 3), CGPoint(x: x + 3.6, y: y + 3.4)])
    case .stopped: path.addLines(between: [CGPoint(x: x - 3, y: y), CGPoint(x: x + 3, y: y)])
    case .needsYou: path.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
    default: return nil
    }
    return path
  }

  // MARK: State

  func show(_ signal: RailSignal, level: Float, steps: Int, isStill: Bool) {
    if signal != self.signal || steps != self.steps || isStill != self.isStill {
      let isNew = signal != self.signal
      self.signal = signal
      self.steps = steps
      self.isStill = isStill
      draw(isNew: isNew)
    }
    guard signal == .listening, abs(level - self.level) > 0.02 else { return }
    self.level = level
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.12)
    wave.setValue(0.14 + 0.96 * Double(min(1, max(0, level))), forKeyPath: "transform.scale.x")
    CATransaction.commit()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    draw(isNew: false)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let scale = window?.backingScaleFactor ?? 2
    for one in [thread, mark, pulse, wave, notches] { one.contentsScale = scale }
    // Animations end when a layer leaves the screen.
    if window != nil { draw(isNew: false) }
  }

  private func draw(isNew: Bool) {
    guard let signal else { return }
    var (paper, edge, ink, accent, onAccent) = (NSColor.black, NSColor.gray, NSColor.white, NSColor.blue, NSColor.white)
    effectiveAppearance.performAsCurrentDrawingAppearance {
      func fixed(_ color: Color) -> NSColor { NSColor(cgColor: NSColor(color).cgColor) ?? .gray }
      paper = fixed(Look.ground)
      edge = fixed(Look.surfaceStroke)
      ink = fixed(Look.ink)
      accent = fixed(Look.falls)
      onAccent = fixed(Look.onFalls)
    }
    let isFilled = signal == .needsYou
    CATransaction.begin()
    CATransaction.setAnimationDuration(isStill ? 0 : 0.22)
    ground.backgroundColor = (isFilled ? accent : paper.withAlphaComponent(0.94)).cgColor
    ground.borderColor = (isFilled ? NSColor.white.withAlphaComponent(0.3) : edge).cgColor
    thread.strokeColor = isFilled
      ? onAccent.cgColor : ink.withAlphaComponent(signal == .working ? 0.24 : 0.62).cgColor
    thread.isHidden = signal == .listening
    thread.lineDashPattern = signal == .muted ? [2, 6] : nil
    let sign = Self.sign(signal)
    thread.path = Self.line(gap: sign == nil ? 0 : signal == .done ? 9 : 8)
    mark.path = sign
    mark.strokeColor = (isFilled ? onAccent : signal == .done ? accent : ink).cgColor
    pulse.strokeColor = accent.cgColor
    pulse.isHidden = signal != .working
    wave.strokeColor = accent.cgColor
    waveBox.isHidden = signal != .listening
    notches.path = Self.wake(steps)
    notches.strokeColor = (isFilled ? onAccent : ink).withAlphaComponent(0.5).cgColor
    CATransaction.commit()
    animate(signal, isNew: isNew)
  }

  /// A notch for every step that is done, from the lower end up. Older ones leave when it is full.
  private static func wake(_ steps: Int) -> CGPath {
    let path = CGMutablePath()
    for index in 0..<min(steps, 16) {
      let y = ends.lowerBound + 2 + CGFloat(index) * 6
      path.addLines(between: [CGPoint(x: 1.8, y: y), CGPoint(x: 3.6, y: y)])
    }
    return path
  }

  private func animate(_ signal: RailSignal, isNew: Bool) {
    if signal == .working, !isStill {
      if pulse.animation(forKey: "run") == nil {
        let (start, end) = (CABasicAnimation(keyPath: "strokeStart"), CABasicAnimation(keyPath: "strokeEnd"))
        (start.fromValue, start.toValue) = (-0.3, 1.0)
        (end.fromValue, end.toValue) = (0.0, 1.3)
        let run = CAAnimationGroup()
        run.animations = [start, end]
        run.duration = 1.5
        run.repeatCount = .infinity
        run.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.add(run, forKey: "run")
      }
    } else {
      pulse.removeAnimation(forKey: "run")
      (pulse.strokeStart, pulse.strokeEnd) = (0.36, 0.64)
    }
    if signal == .listening, !isStill {
      if wave.animation(forKey: "flow") == nil {
        let flow = CABasicAnimation(keyPath: "transform.translation.y")
        (flow.fromValue, flow.toValue) = (0, Self.length)
        flow.duration = 1.1
        flow.repeatCount = .infinity
        wave.add(flow, forKey: "flow")
      }
    } else {
      wave.removeAnimation(forKey: "flow")
    }
    guard isNew, !isStill, signal == .needsYou || signal == .done else { return }
    let hop = CAKeyframeAnimation(keyPath: "transform.scale.x")
    hop.values = signal == .needsYou ? [1, 1.35, 1, 1.25, 1] : [1, 1.2, 1]
    hop.duration = signal == .needsYou ? 0.7 : 0.3
    ground.add(hop, forKey: "hop")
  }

  // MARK: Mouse

  override func mouseDown(with event: NSEvent) {
    dragStart = NSEvent.mouseLocation
    hasMoved = false
  }
  override func mouseDragged(with event: NSEvent) {
    guard let start = dragStart else { return }
    let now = NSEvent.mouseLocation
    let way = CGSize(width: now.x - start.x, height: now.y - start.y)
    guard hasMoved || abs(way.width) + abs(way.height) > 4 else { return }
    hasMoved = true
    dragStart = now
    onDrag(way, false)
  }
  override func mouseUp(with event: NSEvent) {
    defer { dragStart = nil }
    guard dragStart != nil else { return }
    if hasMoved { onDrag(.zero, true) } else { onClick() }
  }
}
