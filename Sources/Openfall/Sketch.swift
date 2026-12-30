import AppKit
import CoreGraphics
import OpenfallCore
import QuartzCore

/// Draws over every app without taking a click or reading the screen.
@MainActor final class Sketch {
  static let shared = Sketch()

  /// One overlay surface per screen currently holding drawings.
  private final class Surface {
    let id: String
    let frame: CGRect
    let canvas: CGSize
    let scale: CGFloat
    var panel: NSPanel?

    init(id: String, frame: CGRect, canvas: CGSize, scale: CGFloat, panel: NSPanel?) {
      self.id = id
      self.frame = frame
      self.canvas = canvas
      self.scale = scale
      self.panel = panel
    }
  }

  /// One named drawing bound to the screen it started on.
  private final class Drawing {
    let id: String
    let surfaceID: String
    var shapeCount = 0
    var pointCount = 0
    var droppedCount = 0
    var seenKeys: Set<SketchPlan.ShapeKey> = []
    var endTime: CFTimeInterval = 0
    let layer: SketchDrawingLayer

    init(id: String, surfaceID: String, layer: SketchDrawingLayer) {
      self.id = id
      self.surfaceID = surfaceID
      self.layer = layer
    }
  }

  struct ScreenInfo: Equatable {
    let id: String
    let frame: CGRect
    let scale: CGFloat
  }

  private var surfaces: [String: Surface] = [:]
  private var drawings: [Drawing] = []
  private var escMonitor: Any?
  private var screenObserver: NSObjectProtocol?

  #if DEBUG
    var usesOverlay = true
    var now: () -> CFTimeInterval = { CACurrentMediaTime() }
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var waitUntil: ((CFTimeInterval) async -> Void)?
    var overrideScreens: [ScreenInfo]?
    var overrideTargetScreenID: String?

    var drawingCount: Int { drawings.count }
    var drawingIDs: [String] { drawings.map(\.id) }
    var surfaceCount: Int { surfaces.count }
    var hasLivePanel: Bool { surfaces.values.contains { $0.panel != nil } }
    var hasEscMonitor: Bool { escMonitor != nil }
    var hasScreenObserver: Bool { screenObserver != nil }
    func surfaceID(for drawingID: String) -> String? {
      drawings.first(where: { $0.id == drawingID })?.surfaceID
    }
    func shapeCount(for id: String) -> Int {
      drawings.first(where: { $0.id == id })?.shapeCount ?? 0
    }
    func endTime(for id: String) -> CFTimeInterval? {
      drawings.first(where: { $0.id == id })?.endTime
    }
    func reconcileScreensForCheck() { reconcileScreens() }
  #endif

  /// The size of the canvas for the screen the front window is on now: 1000 wide.
  var canvas: CGSize {
    let size = currentTargetScreenInfo()?.frame.size ?? CGSize(width: 1440, height: 900)
    return SketchPlan.canvasSize(for: size)
  }

  var isEmpty: Bool { drawings.isEmpty }

  /// Adds shapes as they come in. `id` names the drawing: the same shape sent again is not drawn twice.
  func add(_ shapes: [SketchShape], to id: String) {
    guard !shapes.isEmpty else { return }
    reconcileScreens()
    let currentTime = currentNow()
    let drawing: Drawing
    let surface: Surface
    let batch: SketchPlan.CleanBatch

    if let existing = drawings.first(where: { $0.id == id }),
      let existingSurface = surfaces[existing.surfaceID]
    {
      let cleaned = SketchPlan.clean(
        shapes,
        canvas: existingSurface.canvas,
        existingShapes: existing.shapeCount,
        existingPoints: existing.pointCount,
        seenKeys: &existing.seenKeys
      )
      existing.droppedCount += cleaned.droppedCount
      guard !cleaned.shapes.isEmpty else { return }
      drawing = existing
      surface = existingSurface
      batch = cleaned
    } else {
      guard let info = currentTargetScreenInfo() else { return }
      let targetCanvas = SketchPlan.canvasSize(for: info.frame.size)
      var seenKeys: Set<SketchPlan.ShapeKey> = []
      let cleaned = SketchPlan.clean(
        shapes,
        canvas: targetCanvas,
        existingShapes: 0,
        existingPoints: 0,
        seenKeys: &seenKeys
      )
      // Never evict an existing valid drawing or allocate a panel for an invalid batch.
      guard !cleaned.shapes.isEmpty else { return }
      // The oldest make room only once this one is complete (`finish`): it may still be taken back.
      removeOldest(keeping: SketchPlan.maxDrawings * 2 - 1)
      let target = ensureSurface(for: info)
      surface = target
      let area = CGRect(origin: .zero, size: surface.frame.size)
      let layer = SketchDrawingLayer(area: area, canvas: surface.canvas, scale: surface.scale)
      if let root = surface.panel?.contentView?.layer { root.addSublayer(layer) }
      drawing = Drawing(id: id, surfaceID: surface.id, layer: layer)
      drawing.seenKeys = seenKeys
      drawing.droppedCount = cleaned.droppedCount
      drawings.append(drawing)
      batch = cleaned
    }

    // One lag budget per drawing: the pen never trails more than `maxQueueLag` behind the newest shape.
    let queueStart = max(currentTime, drawing.endTime)
    let backlog = max(0, drawing.endTime - currentTime)
    let available = max(0, SketchPlan.maxQueueLag - backlog)
    let isStill = currentReduceMotion() || available < 0.03
    let strokes = SketchPlan.plan(
      batch.shapes,
      startingAt: 0,
      shapeIndexOffset: drawing.shapeCount,
      maxDuration: isStill ? 0 : available
    )
    drawing.shapeCount += batch.shapes.count
    drawing.pointCount += batch.totalPoints

    if isStill {
      drawing.layer.append(strokes, baseTime: currentTime, isStill: true)
      drawing.endTime = max(drawing.endTime, currentTime)
    } else {
      drawing.layer.append(strokes, baseTime: queueStart, isStill: false)
      let span = strokes.map { $0.startTime + $0.duration }.max() ?? 0
      drawing.endTime = min(currentTime + SketchPlan.maxQueueLag, max(drawing.endTime, queueStart + span))
    }

    if shouldUseOverlay {
      surface.panel?.orderFrontRegardless()
      installMonitorsIfNeeded()
    }
  }

  /// Waits until the pen is at rest for `id`.
  func finish(_ id: String) async -> ScreenToolResult {
    guard drawings.contains(where: { $0.id == id }) else {
      return ScreenToolResult(isDone: false, text: "There was nothing to draw.")
    }
    while let drawing = drawings.first(where: { $0.id == id }) {
      let remaining = drawing.endTime - currentNow()
      guard remaining > 0.005 else { break }
      #if DEBUG
        if let waitUntil {
          await waitUntil(drawing.endTime)
        } else {
          let ms = max(1, Int((remaining * 1000.0).rounded(.up)))
          try? await Task.sleep(for: .milliseconds(ms))
        }
      #else
        let ms = max(1, Int((remaining * 1000.0).rounded(.up)))
        try? await Task.sleep(for: .milliseconds(ms))
      #endif
      if Task.isCancelled {
        return ScreenToolResult(isDone: false, text: "Drawing was stopped.")
      }
    }
    guard let drawing = drawings.first(where: { $0.id == id }) else {
      return ScreenToolResult(isDone: false, text: "The drawing was cleared.")
    }
    if drawing.shapeCount == 0 {
      return ScreenToolResult(isDone: false, text: "There was nothing valid to draw.")
    }
    removeOldest(keeping: SketchPlan.maxDrawings)
    let noun = drawing.shapeCount == 1 ? "shape" : "shapes"
    if drawing.droppedCount > 0 {
      return ScreenToolResult(
        isDone: true,
        text: "Drew \(drawing.shapeCount) \(noun); left out \(drawing.droppedCount) past the limit."
      )
    }
    return ScreenToolResult(isDone: true, text: "Drew \(drawing.shapeCount) \(noun).")
  }

  private func removeOldest(keeping count: Int) {
    while drawings.count > count { remove(drawings[0].id) }
  }

  func remove(_ id: String) {
    guard let index = drawings.firstIndex(where: { $0.id == id }) else { return }
    let removed = drawings.remove(at: index)
    removed.layer.clearContents()
    removed.layer.removeFromSuperlayer()
    releaseSurfaceIfUnused(removed.surfaceID)
    removeMonitorsIfEmpty()
  }

  /// Takes back the last drawing.
  @discardableResult func undo() -> Bool {
    guard let last = drawings.popLast() else { return false }
    last.layer.clearContents()
    last.layer.removeFromSuperlayer()
    releaseSurfaceIfUnused(last.surfaceID)
    removeMonitorsIfEmpty()
    return true
  }

  @discardableResult func clear(except id: String? = nil) -> Bool {
    guard !drawings.isEmpty else { return false }
    if let id, drawings.contains(where: { $0.id == id }) {
      for other in drawings.map(\.id) where other != id { remove(other) }
      return true
    }
    for drawing in drawings {
      drawing.layer.clearContents()
      drawing.layer.removeFromSuperlayer()
    }
    drawings.removeAll(keepingCapacity: false)
    for id in Array(surfaces.keys) {
      destroySurface(id)
    }
    removeMonitorsIfEmpty()
    return true
  }

  // MARK: - Clock and settings helpers

  private var shouldUseOverlay: Bool {
    #if DEBUG
      return usesOverlay
    #else
      return true
    #endif
  }

  private func currentNow() -> CFTimeInterval {
    #if DEBUG
      return now()
    #else
      return CACurrentMediaTime()
    #endif
  }

  private func currentReduceMotion() -> Bool {
    #if DEBUG
      return reduceMotion()
    #else
      return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    #endif
  }

  // MARK: - Screen & surface lifecycle

  private func availableScreens() -> [ScreenInfo] {
    #if DEBUG
      if let overrideScreens { return overrideScreens }
    #endif
    return NSScreen.screens.map { screen in
      let id = Self.screenID(for: screen)
      return ScreenInfo(id: id, frame: screen.frame, scale: screen.backingScaleFactor)
    }
  }

  private func currentTargetScreenInfo() -> ScreenInfo? {
    #if DEBUG
      if let overrideScreens {
        if let wanted = overrideTargetScreenID,
          let match = overrideScreens.first(where: { $0.id == wanted })
        {
          return match
        }
        return overrideScreens.first
      }
    #endif
    guard let screen = targetScreen() else { return nil }
    return ScreenInfo(id: Self.screenID(for: screen), frame: screen.frame, scale: screen.backingScaleFactor)
  }

  private func ensureSurface(for info: ScreenInfo) -> Surface {
    if let existing = surfaces[info.id], existing.frame == info.frame {
      return existing
    }
    if surfaces[info.id] != nil {
      removeDrawings(onSurface: info.id)
    }
    let panel: NSPanel?
    if shouldUseOverlay, let nsScreen = NSScreen.screens.first(where: { Self.screenID(for: $0) == info.id }) {
      panel = AgentPointer.overlay(on: nsScreen)
    } else {
      panel = nil
    }
    let surface = Surface(
      id: info.id,
      frame: info.frame,
      canvas: SketchPlan.canvasSize(for: info.frame.size),
      scale: info.scale,
      panel: panel
    )
    surfaces[info.id] = surface
    return surface
  }

  /// Removes drawings whose screen disappeared or changed its size or origin.
  private func reconcileScreens() {
    guard !surfaces.isEmpty else { return }
    let live = Dictionary(uniqueKeysWithValues: availableScreens().map { ($0.id, $0) })
    for (id, surface) in Array(surfaces) {
      guard let current = live[id], current.frame == surface.frame else {
        removeDrawings(onSurface: id)
        continue
      }
    }
    removeMonitorsIfEmpty()
  }

  private func removeDrawings(onSurface surfaceID: String) {
    drawings.removeAll { drawing in
      guard drawing.surfaceID == surfaceID else { return false }
      drawing.layer.clearContents()
      drawing.layer.removeFromSuperlayer()
      return true
    }
    destroySurface(surfaceID)
  }

  private func releaseSurfaceIfUnused(_ surfaceID: String) {
    guard !drawings.contains(where: { $0.surfaceID == surfaceID }) else { return }
    destroySurface(surfaceID)
  }

  private func destroySurface(_ surfaceID: String) {
    guard let surface = surfaces.removeValue(forKey: surfaceID) else { return }
    if let panel = surface.panel {
      panel.contentView?.layer?.sublayers?.forEach {
        $0.removeAllAnimations()
        $0.removeFromSuperlayer()
      }
      panel.orderOut(nil)
      surface.panel = nil
    }
  }

  /// Passive global monitor and screen-change observer live only while drawings exist.
  private func installMonitorsIfNeeded() {
    if escMonitor == nil {
      escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard event.keyCode == 53 else { return }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.isEmpty else { return }
        MainActor.assumeIsolated { _ = self?.clear() }
      }
    }
    if screenObserver == nil {
      screenObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.reconcileScreens() }
      }
    }
  }

  private func removeMonitorsIfEmpty() {
    guard drawings.isEmpty else { return }
    if let escMonitor { NSEvent.removeMonitor(escMonitor) }
    escMonitor = nil
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    screenObserver = nil
  }

  private static func screenID(for screen: NSScreen) -> String {
    if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
      return "display-\(number.uint32Value)"
    }
    return "frame-\(Int(screen.frame.minX))x\(Int(screen.frame.minY))-\(Int(screen.frame.width))x\(Int(screen.frame.height))"
  }

  /// Picks the screen containing the frontmost app's window using WindowServer bounds only (no AX).
  private func targetScreen() -> NSScreen? {
    let fallback = NSScreen.main ?? NSScreen.screens.first
    guard let main = NSScreen.screens.first,
      let front = NSWorkspace.shared.frontmostApplication,
      front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
      !AgentPolicy.isBlocked(bundleID: front.bundleIdentifier),
      !AgentPolicy.isBlocked(app: front.localizedName ?? ""),
      let rawList = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
      ) as? [[String: Any]]
    else { return fallback }

    let ownerPID = front.processIdentifier
    var frontBounds: CGRect?
    for entry in rawList {
      guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
        pid == ownerPID,
        let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
        layer == 0,
        let dict = entry[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: dict),
        rect.width > 0, rect.height > 0
      else { continue }
      frontBounds = rect
      break
    }
    guard let cgRect = frontBounds else { return fallback }

    let appKitRect = CGRect(
      x: cgRect.minX,
      y: main.frame.height - cgRect.maxY,
      width: cgRect.width,
      height: cgRect.height
    )
    func overlap(_ screen: NSScreen) -> CGFloat {
      let both = screen.frame.intersection(appKitRect)
      return both.isNull ? 0 : both.width * both.height
    }
    return NSScreen.screens.filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) } ?? fallback
  }
}
