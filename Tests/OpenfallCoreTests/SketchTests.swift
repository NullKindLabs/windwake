import CoreGraphics
import Foundation
import OpenfallCore

struct SketchTests {
  func all() {
    canvasKeepsAspectRatio()
    clampsAndRejectsBadGeometry()
    enforcesShapeAndPointCaps()
    cleansAndCapsText()
    deduplicatesRepeatedShapes()
    parsesAndBalancesColors()
    plansOrderAndTimingWithinBudget()
    print("Passed SketchTests")
  }

  private func canvasKeepsAspectRatio() {
    expect(SketchPlan.canvasSize(for: CGSize(width: 1440, height: 900)) == CGSize(width: 1000, height: 625))
    expect(SketchPlan.canvasSize(for: CGSize(width: 1920, height: 1080)) == CGSize(width: 1000, height: 563))
    expect(SketchPlan.canvasSize(for: .zero) == CGSize(width: 1000, height: 625))
    expect(SketchPlan.canvasSize(for: CGSize(width: CGFloat.nan, height: 900)) == CGSize(width: 1000, height: 625))
    expect(SketchPlan.canvasSize(for: CGSize(width: 1000, height: 5000)).height == SketchPlan.maxCanvasHeight)
    expect(SketchPlan.canvasSize(for: CGSize(width: 1000, height: 20)).height == SketchPlan.minCanvasHeight)
  }

  private func clampsAndRejectsBadGeometry() {
    let canvas = CGSize(width: 1000, height: 625)
    let shapes: [SketchShape] = [
      SketchShape(.box(CGRect(x: -50, y: -20, width: 200, height: 120))),
      SketchShape(.box(CGRect(x: 900, y: 500, width: 300, height: 300))),
      SketchShape(.box(CGRect(x: CGFloat.nan, y: 10, width: 50, height: 50))),
      SketchShape(.oval(CGRect(x: 100, y: 100, width: 0, height: 80))),
      SketchShape(.oval(CGRect(x: 100, y: 100, width: CGFloat.infinity, height: 80))),
      SketchShape(.line([CGPoint(x: -10, y: 700), CGPoint(x: CGFloat.nan, y: 50), CGPoint(x: 1200, y: 100)])),
      SketchShape(.line([CGPoint(x: 10, y: 10)])),
      SketchShape(.arrow(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 50, y: 50))),
      SketchShape(.arrow(from: CGPoint(x: -20, y: 100), to: CGPoint(x: 1100, y: 200))),
    ]
    let batch = SketchPlan.clean(shapes, canvas: canvas)
    expect(batch.shapes.count == 4, "expected 4 valid shapes, got \(batch.shapes.count)")
    expect(batch.droppedCount == 5, "expected 5 dropped shapes, got \(batch.droppedCount)")

    if case .box(let first) = batch.shapes[0].form {
      expect(first == CGRect(x: 0, y: 0, width: 150, height: 100))
    } else {
      expect(false, "first shape should be clamped box")
    }
    if case .box(let second) = batch.shapes[1].form {
      expect(second == CGRect(x: 900, y: 500, width: 100, height: 125))
    } else {
      expect(false, "second shape should be clamped box")
    }
    if case .line(let pts) = batch.shapes[2].form {
      expect(pts == [CGPoint(x: 0, y: 625), CGPoint(x: 1000, y: 100)])
    } else {
      expect(false, "third shape should keep finite clamped line points")
    }
    if case .arrow(let from, let to) = batch.shapes[3].form {
      expect(from == CGPoint(x: 0, y: 100) && to == CGPoint(x: 1000, y: 200))
    } else {
      expect(false, "fourth shape should be clamped arrow")
    }
  }

  private func enforcesShapeAndPointCaps() {
    let canvas = CGSize(width: 1000, height: 625)
    let manyBoxes = (0..<140).map { (i: Int) -> SketchShape in
      let box = CGRect(x: (i * 5) % 900, y: (i * 3) % 500, width: 30, height: 30)
      return SketchShape(.box(box))
    }
    let shapeBatch = SketchPlan.clean(manyBoxes, canvas: canvas)
    expect(shapeBatch.shapes.count == SketchPlan.maxShapes)
    expect(shapeBatch.droppedCount == 20)

    let hugeLine = (0..<5000).map { (i: Int) -> CGPoint in CGPoint(x: i % 1000, y: i % 625) }
    let pointBatch = SketchPlan.clean([SketchShape(.line(hugeLine))], canvas: canvas)
    expect(pointBatch.shapes.count == 1)
    expect(pointBatch.totalPoints == SketchPlan.maxPoints)
    if case .line(let pts) = pointBatch.shapes[0].form {
      expect(pts.count == SketchPlan.maxPoints)
    } else {
      expect(false, "expected resampled line")
    }
    var seen = Set(pointBatch.shapes.map(\.key))
    let extra = SketchPlan.clean(
      [SketchShape(.box(CGRect(x: 10, y: 10, width: 40, height: 40)))],
      canvas: canvas,
      existingShapes: pointBatch.shapes.count,
      existingPoints: pointBatch.totalPoints,
      seenKeys: &seen
    )
    expect(extra.shapes.isEmpty && extra.droppedCount == 1)
  }

  private func cleansAndCapsText() {
    let dirty = "\u{0007}\u{001B}Hello\t\tworld\n\nfrom\u{0000} sketch  "
    expect(SketchPlan.cleanText(dirty) == "Hello world\n\nfrom sketch")

    let tooManyLines = (1...9).map { "Line \($0)" }.joined(separator: "\n")
    let cappedLines = SketchPlan.cleanText(tooManyLines)
    expect(cappedLines.split(separator: "\n").count == SketchPlan.maxTextLines)
    expect(cappedLines.hasPrefix("Line 1") && cappedLines.hasSuffix("Line 6"))

    let long = String(repeating: "a", count: 260)
    expect(SketchPlan.cleanText(long).count == SketchPlan.maxTextLength)

    let canvas = CGSize(width: 1000, height: 625)
    let onlyControls = SketchShape(.text("\u{0000}\u{0007}\n\t", at: CGPoint(x: 50, y: 50), height: 24))
    let tinyHeight = SketchShape(.text("Note", at: CGPoint(x: 50, y: 50), height: 2))
    let hugeHeight = SketchShape(.text("Title", at: CGPoint(x: 50, y: 50), height: 900))
    let batch = SketchPlan.clean([onlyControls, tinyHeight, hugeHeight], canvas: canvas)
    expect(batch.shapes.count == 2 && batch.droppedCount == 1)
    if case .text(_, _, let h1) = batch.shapes[0].form { expect(h1 == SketchPlan.minTextHeight) }
    if case .text(_, _, let h2) = batch.shapes[1].form { expect(h2 == SketchPlan.maxTextHeight) }
  }

  private func deduplicatesRepeatedShapes() {
    let canvas = CGSize(width: 1000, height: 625)
    let box = SketchShape(.box(CGRect(x: 100, y: 100, width: 120, height: 80)), color: "teal")
    let circle = SketchShape(.oval(CGRect(x: 300, y: 100, width: 80, height: 80)), color: "amber")
    var seen: Set<SketchPlan.ShapeKey> = []
    let first = SketchPlan.clean([box], canvas: canvas, seenKeys: &seen)
    let second = SketchPlan.clean([box, circle], canvas: canvas, existingShapes: 1, existingPoints: first.totalPoints, seenKeys: &seen)
    expect(first.shapes.count == 1)
    expect(second.shapes.count == 1 && second.duplicateCount == 1)
  }

  private func parsesAndBalancesColors() {
    expect(SketchColor.parse(nil) == .defaultInk)
    expect(SketchColor.parse("#2B6CB0") == SketchColor(hex: 0x2B6CB0))
    expect(SketchColor.parse("#0F0") == SketchColor(red: 0, green: 1, blue: 0))
    expect(SketchColor.parse("not-a-color") == .defaultInk)

    let bright = SketchColor(hex: 0xFFFFFF)
    let darkBg = SketchColor(hex: 0x1A1A1A)
    expect(bright.adjusted(against: darkBg, minContrast: 3.0) == bright)

    let faintGray = SketchColor(hex: 0xCCCCCC)
    let whiteBg = SketchColor(hex: 0xFFFFFF)
    let moved = faintGray.adjusted(against: whiteBg, minContrast: 3.0)
    expect(moved.contrast(against: whiteBg) >= 3.0)
    expect(moved.luminance < faintGray.luminance)

    for name in ["red", "amber", "teal", "blue", "white", "black", "gray", "yellow", "cream", "ink"] {
      let c = SketchColor.parse(name)
      expect(c.inkOnPaper.contrast(against: .paper) >= 4.5, "text contrast on paper too low for \(name)")
      expect(c.edgeColor.contrast(against: c) >= 2.2, "edge contrast too low for \(name)")
    }
  }

  private func plansOrderAndTimingWithinBudget() {
    let canvas = CGSize(width: 1000, height: 625)
    let arrowAndText: [SketchShape] = [
      SketchShape(.box(CGRect(x: 80, y: 120, width: 160, height: 90)), color: "blue", isFilled: true),
      SketchShape(.arrow(from: CGPoint(x: 240, y: 165), to: CGPoint(x: 420, y: 165)), color: "amber"),
      SketchShape(.text("Next", at: CGPoint(x: 440, y: 150), height: 28), color: "teal"),
    ]
    let batch = SketchPlan.clean(arrowAndText, canvas: canvas)
    let strokes = SketchPlan.plan(batch.shapes)
    expect(strokes.count == 5, "expected fill + box + shaft + head + text, got \(strokes.count)")
    expect(strokes[0].kind == .fill && strokes[1].kind == .ink)
    expect(strokes[2].kind == .ink && strokes[3].kind == .ink)
    expect(strokes[2].startTime <= strokes[3].startTime)
    expect(strokes[4].kind == .text && strokes[4].startTime >= strokes[3].startTime)

    let many: [SketchShape] = (0..<120).map { i in
      let x = CGFloat((i * 17) % 800)
      let y = CGFloat((i * 11) % 500)
      return SketchShape(.arrow(from: CGPoint(x: x, y: y), to: CGPoint(x: x + 120, y: y + 40)))
    }
    let full = SketchPlan.clean(many, canvas: canvas)
    let planned = SketchPlan.plan(full.shapes)
    let total = planned.map { $0.startTime + $0.duration }.max() ?? 0
    expect(total <= SketchPlan.maxDrawingDuration + 0.05, "drawing ran \(total)s, over 2s cap")

    let tight = SketchPlan.plan(full.shapes, maxDuration: 0.03)
    let tightTotal = tight.map { $0.startTime + $0.duration }.max() ?? 0
    expect(tightTotal <= 0.031, "tight budget ran \(tightTotal)s, over 0.03s")

    let queueCapped = SketchPlan.plan(full.shapes, maxDuration: SketchPlan.maxQueueLag)
    let queueTotal = queueCapped.map { $0.startTime + $0.duration }.max() ?? 0
    expect(queueTotal <= SketchPlan.maxQueueLag + 0.001, "queue cap ran \(queueTotal)s")

    let instant = SketchPlan.plan(full.shapes, maxDuration: 0)
    expect(instant.allSatisfy { $0.duration == 0 }, "zero budget should produce instant strokes")
  }
}
