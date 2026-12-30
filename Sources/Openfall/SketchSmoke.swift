#if DEBUG
  import AppKit
  import CoreGraphics
  import Foundation
  import OpenfallCore
  import QuartzCore

  /// `--sketch-picture FILE` and `--check-sketch`: renders sample sketches and checks lifecycle without showing windows.
  @MainActor enum SketchSmoke {
    static let isAsked = CommandLine.arguments.contains("--sketch-picture")
      || CommandLine.arguments.contains("--check-sketch")

    static func run() {
      let app = NSApplication.shared
      app.setActivationPolicy(.prohibited)
      Task { @MainActor in
        await runIfAsked()
        exit(0)
      }
      app.run()
    }

    static func runIfAsked() async {
      if let flag = CommandLine.arguments.firstIndex(of: "--sketch-picture"),
        CommandLine.arguments.count > flag + 1
      {
        let outURL = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
        renderPicture(to: outURL)
        if !CommandLine.arguments.contains("--check-sketch") { exit(0) }
      }
      if CommandLine.arguments.contains("--check-sketch") {
        await runChecks()
        exit(0)
      }
    }

    /// Three original demo scenes: a house, a three-box flow with arrows, and a circle with a note.
    static func sampleScenes() -> [(name: String, shapes: [SketchShape])] {
      let house: [SketchShape] = [
        // Warm sun in top right.
        SketchShape(.oval(CGRect(x: 785, y: 78, width: 88, height: 88)), color: "amber", isFilled: true),
        SketchShape(.line([CGPoint(x: 829, y: 56), CGPoint(x: 829, y: 34)]), color: "amber"),
        SketchShape(.line([CGPoint(x: 882, y: 76), CGPoint(x: 900, y: 58)]), color: "amber"),
        SketchShape(.line([CGPoint(x: 896, y: 122), CGPoint(x: 918, y: 122)]), color: "amber"),
        SketchShape(.line([CGPoint(x: 882, y: 168), CGPoint(x: 900, y: 186)]), color: "amber"),
        SketchShape(.line([CGPoint(x: 776, y: 76), CGPoint(x: 758, y: 58)]), color: "amber"),
        SketchShape(.line([CGPoint(x: 762, y: 122), CGPoint(x: 740, y: 122)]), color: "amber"),
        SketchShape(.line([CGPoint(x: 776, y: 168), CGPoint(x: 758, y: 186)]), color: "amber"),
        // Chimney cap and gentle curl of smoke.
        SketchShape(.box(CGRect(x: 560, y: 112, width: 46, height: 92)), color: "terracotta", isFilled: true),
        SketchShape(.box(CGRect(x: 553, y: 102, width: 60, height: 14)), color: "terracotta", isFilled: true),
        SketchShape(.curve([
          CGPoint(x: 585, y: 92),
          CGPoint(x: 604, y: 72),
          CGPoint(x: 590, y: 48),
          CGPoint(x: 618, y: 30),
        ]), color: "slate"),
        // Soft ground meadow line.
        SketchShape(.curve([
          CGPoint(x: 110, y: 472),
          CGPoint(x: 340, y: 464),
          CGPoint(x: 610, y: 474),
          CGPoint(x: 870, y: 466),
        ]), color: "sage"),
        // House walls.
        SketchShape(.box(CGRect(x: 270, y: 248, width: 400, height: 222)), color: "ink", isFilled: true),
        // Pitched terracotta roof.
        SketchShape(.line([
          CGPoint(x: 235, y: 256),
          CGPoint(x: 470, y: 94),
          CGPoint(x: 705, y: 256),
          CGPoint(x: 235, y: 256),
        ]), color: "vermilion", isFilled: true),
        // Cozy door and knob.
        SketchShape(.box(CGRect(x: 432, y: 346, width: 78, height: 124)), color: "brown", isFilled: true),
        SketchShape(.oval(CGRect(x: 488, y: 404, width: 12, height: 12)), color: "gold", isFilled: true),
        // Left window with panes.
        SketchShape(.box(CGRect(x: 312, y: 294, width: 82, height: 74)), color: "sky", isFilled: true),
        SketchShape(.line([CGPoint(x: 353, y: 294), CGPoint(x: 353, y: 368)]), color: "sky"),
        SketchShape(.line([CGPoint(x: 312, y: 331), CGPoint(x: 394, y: 331)]), color: "sky"),
        // Right window with panes.
        SketchShape(.box(CGRect(x: 546, y: 294, width: 82, height: 74)), color: "sky", isFilled: true),
        SketchShape(.line([CGPoint(x: 587, y: 294), CGPoint(x: 587, y: 368)]), color: "sky"),
        SketchShape(.line([CGPoint(x: 546, y: 331), CGPoint(x: 628, y: 331)]), color: "sky"),
        // Attic round window.
        SketchShape(.oval(CGRect(x: 444, y: 170, width: 52, height: 52)), color: "amber", isFilled: true),
        // Caption on a soft warm paper label.
        SketchShape(.text("A warm little house", at: CGPoint(x: 326, y: 498), height: 32), color: "ink"),
      ]

      let flow: [SketchShape] = [
        SketchShape(.box(CGRect(x: 66, y: 196, width: 220, height: 152)), color: "teal", isFilled: true),
        SketchShape(.text("1. Speak\nplain words", at: CGPoint(x: 92, y: 230), height: 28), color: "teal"),

        SketchShape(.arrow(from: CGPoint(x: 296, y: 272), to: CGPoint(x: 378, y: 272)), color: "amber"),

        SketchShape(.box(CGRect(x: 390, y: 196, width: 220, height: 152)), color: "indigo", isFilled: true),
        SketchShape(.text("2. Plan\ncheck steps", at: CGPoint(x: 416, y: 230), height: 28), color: "indigo"),

        SketchShape(.arrow(from: CGPoint(x: 620, y: 272), to: CGPoint(x: 702, y: 272)), color: "amber"),

        SketchShape(.box(CGRect(x: 714, y: 196, width: 220, height: 152)), color: "emerald", isFilled: true),
        SketchShape(.text("3. Act\non screen", at: CGPoint(x: 744, y: 230), height: 28), color: "yellow"),

        // Demonstrates wrapping on a wide sentence near the right edge.
        SketchShape(.text(
          "Click-through labels stay readable over light, dark, or busy photos without leaving the canvas.",
          at: CGPoint(x: 740, y: 418), height: 22), color: "white"),
      ]

      let note: [SketchShape] = [
        // Faint mock control box behind the callout ring so the framing reads naturally.
        SketchShape(.box(CGRect(x: 220, y: 196, width: 256, height: 84)), color: "slate"),
        SketchShape(.text("Export PDF", at: CGPoint(x: 266, y: 214), height: 28), color: "slate"),
        // Hand-drawn highlight circle.
        SketchShape(.oval(CGRect(x: 168, y: 146, width: 356, height: 184)), color: "vermilion", isFilled: true),
        // Sweeping arrow down-right to the multi-line note.
        SketchShape(.arrow(from: CGPoint(x: 516, y: 272), to: CGPoint(x: 618, y: 342)), color: "vermilion"),
        SketchShape(.text(
          "Start right here\nPress Esc anytime to clear.\nThis note wraps smoothly even when it keeps going.",
          at: CGPoint(x: 590, y: 358), height: 24), color: "vermilion"),
        // Small accent badge circle.
        SketchShape(.oval(CGRect(x: 112, y: 108, width: 92, height: 58)), color: "teal", isFilled: true),
        SketchShape(.text("New", at: CGPoint(x: 120, y: 118), height: 22), color: "teal"),
      ]

      return [("house", house), ("flow", flow), ("note", note)]
    }

    /// Renders all 3 scenes on light, dark, and busy photo-like grounds into one PNG file.
    static func renderPicture(to url: URL) {
      let cell = CGSize(width: 560, height: 350)
      let scenes = sampleScenes()
      let columns = 3
      let totalWidth = Int(cell.width * CGFloat(columns))
      let totalHeight = Int(cell.height * CGFloat(scenes.count))
      let scale = 2.0
      guard
        let context = CGContext(
          data: nil,
          width: Int(Double(totalWidth) * scale),
          height: Int(Double(totalHeight) * scale),
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
      else {
        fputs("FAIL could not create CGContext\n", stderr)
        exit(1)
      }
      context.scaleBy(x: scale, y: scale)
      let canvas = SketchPlan.canvasSize(for: cell)
      let area = CGRect(origin: .zero, size: cell)

      for (row, scene) in scenes.enumerated() {
        let y = cell.height * CGFloat(scenes.count - 1 - row)
        for col in 0..<columns {
          context.saveGState()
          context.translateBy(x: cell.width * CGFloat(col), y: y)
          switch col {
          case 0:
            context.setFillColor(red: 0.965, green: 0.96, blue: 0.945, alpha: 1.0)
            context.fill(area)
          case 1:
            context.setFillColor(red: 0.12, green: 0.125, blue: 0.14, alpha: 1.0)
            context.fill(area)
          default:
            drawBusyBackdrop(in: context, area: area)
          }

          // Thin frame line between tiles.
          context.setStrokeColor(gray: col == 1 ? 0.24 : 0.80, alpha: 1.0)
          context.setLineWidth(1.0)
          context.stroke(area.insetBy(dx: 0.5, dy: 0.5))

          let cleaned = SketchPlan.clean(scene.shapes, canvas: canvas)
          let strokes = SketchPlan.plan(cleaned.shapes)
          let layer = SketchDrawingLayer(area: area, canvas: canvas, scale: scale)
          layer.append(strokes, baseTime: 0, isStill: true)
          layer.render(in: context)
          layer.clearContents()
          context.restoreGState()
        }
      }

      guard let image = context.makeImage(),
        let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
      else {
        fputs("FAIL could not encode PNG\n", stderr)
        exit(1)
      }
      try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      do {
        try data.write(to: url)
        print("Wrote \(url.path) (\(totalWidth)x\(totalHeight) @2x)")
      } catch {
        fputs("FAIL could not write PNG: \(error)\n", stderr)
        exit(1)
      }
    }

    /// Procedural colorful photo-like backdrop with diagonal stripes, light/dark patches, and fake UI chrome.
    private static func drawBusyBackdrop(in context: CGContext, area: CGRect) {
      context.saveGState()
      defer { context.restoreGState() }
      context.clip(to: area)
      let space = CGColorSpace(name: CGColorSpace.sRGB)!
      let colors = [
        CGColor(srgbRed: 0.14, green: 0.24, blue: 0.38, alpha: 1),
        CGColor(srgbRed: 0.38, green: 0.56, blue: 0.62, alpha: 1),
        CGColor(srgbRed: 0.84, green: 0.68, blue: 0.48, alpha: 1),
        CGColor(srgbRed: 0.42, green: 0.26, blue: 0.34, alpha: 1),
      ] as CFArray
      if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.36, 0.72, 1]) {
        context.drawLinearGradient(
          gradient,
          start: CGPoint(x: 0, y: area.height),
          end: CGPoint(x: area.width, y: 0),
          options: []
        )
      }
      // Subtle translucent diagonal sunlight ribbons and horizon shapes.
      context.setFillColor(red: 1, green: 0.96, blue: 0.86, alpha: 0.22)
      context.fillEllipse(in: CGRect(x: 340, y: 170, width: 280, height: 220))
      context.setFillColor(red: 0.08, green: 0.18, blue: 0.24, alpha: 0.35)
      context.fill(CGRect(x: 0, y: 0, width: area.width, height: 115))
      context.setFillColor(red: 0.98, green: 0.98, blue: 0.99, alpha: 0.18)
      for i in stride(from: -120, to: Int(area.width) + 200, by: 48) {
        context.saveGState()
        context.translateBy(x: CGFloat(i), y: 0)
        context.rotate(by: 0.42)
        context.fill(CGRect(x: 0, y: -60, width: 12, height: area.height * 1.6))
        context.restoreGState()
      }
      // Faint contrasting cards to mimic busy open windows behind the overlay.
      context.setFillColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 0.42)
      context.fill(CGRect(x: 42, y: 58, width: 170, height: 110))
      context.setFillColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 0.50)
      context.fill(CGRect(x: 245, y: 118, width: 240, height: 95))
    }

    static func runChecks() async {
      func check(_ condition: Bool, _ message: String) {
        if !condition {
          fputs("FAIL \(message)\n", stderr)
          exit(1)
        }
      }

      let sketch = Sketch()
      sketch.usesOverlay = false
      var fakeNow: CFTimeInterval = 100.0
      sketch.now = { fakeNow }
      let screenA = Sketch.ScreenInfo(id: "display-1", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), scale: 2)
      let screenB = Sketch.ScreenInfo(id: "display-2", frame: CGRect(x: 1920, y: 0, width: 1440, height: 900), scale: 2)
      sketch.overrideScreens = [screenA, screenB]
      sketch.overrideTargetScreenID = screenA.id
      sketch.reduceMotion = { false }
      sketch.waitUntil = { target in fakeNow = max(fakeNow, target) }

      check(sketch.isEmpty, "starts empty")
      check(sketch.canvas == CGSize(width: 1000, height: 563), "canvas matches 16:9 screen A")

      // Bounds, control characters, and duplicates while adding incrementally on screen A.
      let firstChunk: [SketchShape] = [
        SketchShape(.box(CGRect(x: -40, y: -10, width: 200, height: 120)), color: "teal", isFilled: true),
        SketchShape(.box(CGRect(x: CGFloat.nan, y: 10, width: 50, height: 50))),
      ]
      sketch.add(firstChunk, to: "streamed")
      check(sketch.drawingCount == 1 && sketch.surfaceCount == 1, "one drawing on screen A")
      check(sketch.shapeCount(for: "streamed") == 1, "bad NaN box dropped")
      let endAfterFirst = sketch.endTime(for: "streamed") ?? 0
      check(endAfterFirst > fakeNow, "animation scheduled ahead of now")

      // Re-sending the first box plus a new arrow + multi-line text joins the queue without duplicating.
      fakeNow += 0.05
      let secondChunk: [SketchShape] = [
        SketchShape(.box(CGRect(x: -40, y: -10, width: 200, height: 120)), color: "teal", isFilled: true),
        SketchShape(.arrow(from: CGPoint(x: 160, y: 55), to: CGPoint(x: 340, y: 55)), color: "amber"),
        SketchShape(.text("\u{0007}Ready\nnow", at: CGPoint(x: 360, y: 40), height: 26), color: "yellow"),
      ]
      sketch.add(secondChunk, to: "streamed")
      check(sketch.shapeCount(for: "streamed") == 3, "duplicate skipped, two new shapes appended")
      let endAfterSecond = sketch.endTime(for: "streamed") ?? 0
      check(endAfterSecond > endAfterFirst, "new strokes queued after first chunk")

      let result = await sketch.finish("streamed")
      check(result.isDone, "finish succeeds once virtual clock reaches endTime")
      check(result.text.contains("Drew 3 shapes"), "honest result text: \(result.text)")

      // Multi-screen: switching front window to screen B places a new drawing on B while keeping A on A.
      sketch.overrideTargetScreenID = screenB.id
      check(sketch.canvas == CGSize(width: 1000, height: 625), "canvas follows screen B")
      sketch.add([SketchShape(.oval(CGRect(x: 100, y: 100, width: 120, height: 120)), color: "indigo")], to: "on-b")
      check(sketch.surfaceCount == 2, "two independent surfaces")
      check(sketch.surfaceID(for: "streamed") == screenA.id, "older drawing stays on screen A")
      check(sketch.surfaceID(for: "on-b") == screenB.id, "new drawing lands on screen B")

      // Streaming more into "streamed" keeps it on screen A.
      sketch.add([SketchShape(.line([CGPoint(x: 10, y: 10), CGPoint(x: 80, y: 80)]))], to: "streamed")
      check(sketch.surfaceID(for: "streamed") == screenA.id, "streamed drawing never jumps screens")

      // Changing screen A's size drops only screen A's drawings.
      let resizedA = Sketch.ScreenInfo(id: "display-1", frame: CGRect(x: 0, y: 0, width: 1680, height: 1050), scale: 2)
      sketch.overrideScreens = [resizedA, screenB]
      sketch.reconcileScreensForCheck()
      check(!sketch.drawingIDs.contains("streamed"), "resized screen A drawing removed")
      check(sketch.drawingIDs.contains("on-b"), "untouched screen B drawing stays")
      check(sketch.surfaceCount == 1, "resized screen A surface released")

      // Disconnecting screen B drops its drawings and releases everything.
      sketch.overrideScreens = [resizedA]
      sketch.reconcileScreensForCheck()
      check(sketch.isEmpty && sketch.surfaceCount == 0, "disconnected screen releases drawing and surface")

      // Verify stroke order via SketchPlan.
      let ordered = SketchPlan.clean(secondChunk, canvas: CGSize(width: 1000, height: 625))
      let strokes = SketchPlan.plan(ordered.shapes)
      check(strokes.count == 5, "fill + box + shaft + head + text")
      check(strokes[0].startTime <= strokes[1].startTime, "fill starts with outline")
      check(strokes[2].startTime <= strokes[3].startTime, "arrow shaft precedes arrowhead")
      check(strokes[3].startTime <= strokes[4].startTime, "text follows arrow")

      // Reduce Motion makes strokes appear immediately with zero waiting.
      sketch.overrideTargetScreenID = resizedA.id
      sketch.reduceMotion = { true }
      sketch.add([SketchShape(.oval(CGRect(x: 500, y: 200, width: 100, height: 100)))], to: "still")
      check(sketch.endTime(for: "still") == fakeNow, "reduce motion sets endTime immediately")

      // Cap at 10 drawings evicts oldest; invalid new drawings never evict valid ones.
      for i in 0..<12 {
        sketch.add([SketchShape(.box(CGRect(x: CGFloat(i * 20), y: 10, width: 40, height: 40)))], to: "d-\(i)")
      }
      check(sketch.drawingIDs.contains("still"), "one that may be taken back pushes nothing out")
      _ = await sketch.finish("d-11")
      check(sketch.drawingCount == SketchPlan.maxDrawings, "capped at 10 drawings")
      check(!sketch.drawingIDs.contains("still"), "oldest evicted")
      check(sketch.drawingIDs.last == "d-11", "newest kept")
      let beforeInvalid = sketch.drawingIDs
      sketch.add([SketchShape(.box(CGRect(x: CGFloat.nan, y: 10, width: 50, height: 50)))], to: "invalid-new")
      check(sketch.drawingIDs == beforeInvalid, "invalid new drawing must not evict oldest valid drawing")

      // 60 long shapes at once: end is at most ~0.9s after add.
      sketch.reduceMotion = { false }
      let burstStart = fakeNow
      let sixtyLong: [SketchShape] = (0..<60).map { i in
        let y = CGFloat((i * 9) % 520 + 20)
        return SketchShape(.line([CGPoint(x: 20, y: y), CGPoint(x: 960, y: y)]))
      }
      sketch.add(sixtyLong, to: "burst-60")
      let burstLag = (sketch.endTime(for: "burst-60") ?? 0) - burstStart
      check(burstLag > 0 && burstLag <= SketchPlan.maxQueueLag + 0.02, "burst 60 lag was \(burstLag)s")

      // 60 long shapes streamed one every 30 ms: pen never trails more than ~0.9s behind newest add.
      fakeNow += 2.0
      for i in 0..<60 {
        sketch.add([sixtyLong[i]], to: "stream-60")
        let lag = (sketch.endTime(for: "stream-60") ?? 0) - fakeNow
        check(lag <= SketchPlan.maxQueueLag + 0.02, "stream lag exceeded budget at \(i): \(lag)s")
        if i < 59 { fakeNow += 0.03 }
      }
      let finalStreamLag = (sketch.endTime(for: "stream-60") ?? 0) - fakeNow
      check(finalStreamLag <= SketchPlan.maxQueueLag + 0.02, "final stream lag was \(finalStreamLag)s")

      // Slow stream (1 shape every 600 ms): each shape gets a natural drawn duration.
      fakeNow += 2.0
      let slowBefore = fakeNow
      sketch.add([sixtyLong[0]], to: "slow")
      let slowFirstLag = (sketch.endTime(for: "slow") ?? 0) - slowBefore
      check(slowFirstLag >= 0.25 && slowFirstLag <= SketchPlan.maxQueueLag, "slow shape felt natural: \(slowFirstLag)s")
      fakeNow += 0.6
      let slowSecondStart = fakeNow
      sketch.add([sixtyLong[1]], to: "slow")
      let slowSecondLag = (sketch.endTime(for: "slow") ?? 0) - slowSecondStart
      check(slowSecondLag >= 0.25 && slowSecondLag <= SketchPlan.maxQueueLag, "second slow shape felt natural: \(slowSecondLag)s")

      // Undo removes last drawing; clear empties everything and releases all state.
      let beforeUndo = sketch.drawingCount
      check(sketch.undo(), "undo returns true when non-empty")
      check(sketch.drawingCount == beforeUndo - 1 && !sketch.drawingIDs.contains("slow"), "undo removed newest")
      check(sketch.clear(), "clear returns true when non-empty")
      check(!sketch.clear(), "clear returns false when already empty")
      check(!sketch.undo(), "undo returns false when already empty")
      check(sketch.isEmpty && sketch.drawingCount == 0 && sketch.surfaceCount == 0, "empty after clear")
      check(!sketch.hasLivePanel && !sketch.hasEscMonitor && !sketch.hasScreenObserver, "nothing left in memory")

      print("PASS check-sketch (order, bounds, wrap/text, streaming lag, invalid no-evict, two screens, resize/remove, reduce motion, cap 10, undo, clear, memory)")
    }
  }
#endif
