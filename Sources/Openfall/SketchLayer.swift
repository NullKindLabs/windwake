import AppKit
import CoreGraphics
import CoreText
import OpenfallCore
import QuartzCore

/// Renders one named drawing using Core Animation layers only, with zero timers while at rest.
@MainActor final class SketchDrawingLayer: CALayer {
  private let drawingArea: CGRect
  private let canvas: CGSize
  private let scale: CGFloat

  init(area: CGRect, canvas: CGSize, scale: CGFloat) {
    self.drawingArea = area
    self.canvas = canvas
    self.scale = scale
    super.init()
    self.contentsScale = scale
    self.frame = area
  }

  override init(layer: Any) {
    self.drawingArea = .zero
    self.canvas = CGSize(width: SketchPlan.canvasWidth, height: SketchPlan.defaultCanvasHeight)
    self.scale = 1
    super.init(layer: layer)
  }

  required init?(coder: NSCoder) { nil }

  /// Appends timed strokes to this drawing. When `isStill` is true, everything appears at once.
  func append(_ strokes: [SketchPlan.Stroke], baseTime: CFTimeInterval, isStill: Bool) {
    guard !strokes.isEmpty else { return }
    let localBounds = CGRect(origin: .zero, size: drawingArea.size)
    let unitScale = SketchPlan.canvasScale(in: localBounds, canvas: canvas)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for stroke in strokes {
      switch stroke.kind {
      case .fill:
        let layer = makeFillLayer(stroke, in: localBounds)
        addSublayer(layer)
        if !isStill { animateFade(layer, target: 0.16, at: baseTime + stroke.startTime, duration: stroke.duration) }

      case .ink:
        let path = SketchPlan.path(for: stroke.points, closed: stroke.isClosed, in: localBounds, canvas: canvas)
        let width = max(2.2, stroke.lineWidth * unitScale)
        let edgeWidth = width + max(2.2, 3.0 * unitScale)
        let edge = makeStrokeLayer(path: path, color: stroke.edgeColor.cgColor(alpha: 0.62), width: edgeWidth)
        let ink = makeStrokeLayer(path: path, color: stroke.color.cgColor(alpha: 0.98), width: width)
        addSublayer(edge)
        addSublayer(ink)
        if !isStill {
          let start = baseTime + stroke.startTime
          animateStroke(edge, at: start, duration: stroke.duration)
          animateStroke(ink, at: start, duration: stroke.duration)
        }

      case .text:
        guard let text = stroke.text, let anchor = stroke.anchor else { continue }
        let card = makeTextCard(
          text, anchor: anchor, canvasHeight: stroke.fontSize,
          color: stroke.color,
          in: localBounds, unitScale: unitScale
        )
        addSublayer(card)
        if !isStill {
          animateTextAppear(card, at: baseTime + stroke.startTime, duration: max(0.14, stroke.duration))
        }
      }
    }
    CATransaction.commit()
  }

  /// Removes all animations and child layers so nothing stays in memory.
  func clearContents() {
    if let children = sublayers {
      for child in children {
        child.removeAllAnimations()
        child.sublayers?.forEach { $0.removeAllAnimations() }
        child.removeFromSuperlayer()
      }
    }
    removeAllAnimations()
  }

  // MARK: - Layer builders

  private func makeFillLayer(_ stroke: SketchPlan.Stroke, in bounds: CGRect) -> CAShapeLayer {
    let layer = CAShapeLayer()
    layer.frame = bounds
    layer.contentsScale = scale
    layer.path = SketchPlan.path(for: stroke.points, closed: true, in: bounds, canvas: canvas)
    layer.fillColor = stroke.color.cgColor(alpha: 1.0)
    layer.opacity = 0.16
    layer.strokeColor = nil
    return layer
  }

  private func makeStrokeLayer(path: CGPath, color: CGColor, width: CGFloat) -> CAShapeLayer {
    let layer = CAShapeLayer()
    layer.frame = CGRect(origin: .zero, size: drawingArea.size)
    layer.contentsScale = scale
    layer.path = path
    layer.fillColor = nil
    layer.strokeColor = color
    layer.lineWidth = width
    layer.lineCap = .round
    layer.lineJoin = .round
    layer.strokeStart = 0
    layer.strokeEnd = 1
    return layer
  }

  /// Places wrapped text (at most 340 canvas units wide and 6 lines) on a soft warm paper label.
  private func makeTextCard(
    _ text: String,
    anchor: CGPoint,
    canvasHeight: CGFloat,
    color: SketchColor,
    in bounds: CGRect,
    unitScale: CGFloat
  ) -> CALayer {
    let pointSize = max(11, canvasHeight * unitScale)
    let font = roundedFont(ofSize: pointSize)
    let padX = max(8, pointSize * 0.48)
    let padY = max(5, pointSize * 0.28)
    let edgeMargin = max(6, 10 * unitScale)
    let maxTextWidth = max(40, min(SketchPlan.maxTextWidth * unitScale, bounds.width - (edgeMargin + padX) * 2))

    let wrapped = wrapLines(text, font: font, maxWidth: maxTextWidth, maxLines: SketchPlan.maxTextLines)
    let lines = wrapped.map(\.line)
    let sampleBounds = lineMetrics(for: lines, font: font)
    let lineGap = max(2, pointSize * 0.18)
    let lineHeight = sampleBounds.ascent + sampleBounds.descent + lineGap
    let textBlockWidth = ceil(sampleBounds.maxWidth)
    let textBlockHeight = ceil(CGFloat(lines.count) * lineHeight - lineGap)

    let cardWidth = min(bounds.width - edgeMargin * 2, textBlockWidth + padX * 2)
    let cardHeight = min(bounds.height - edgeMargin * 2, textBlockHeight + padY * 2)

    let tilt = labelTiltRadians(for: text, anchor: anchor)
    let rotMargin = ceil(abs(sin(tilt)) * max(cardWidth, cardHeight) * 0.5)
    let safeMargin = edgeMargin + rotMargin

    let mapped = SketchPlan.mapPoint(anchor, in: bounds, canvas: canvas)
    // Treat the requested anchor as the top-left of the paper label so labels never cover shapes above.
    let minX = min(safeMargin, bounds.width * 0.5)
    let maxX = max(minX, bounds.width - cardWidth - safeMargin)
    let minY = min(safeMargin, bounds.height * 0.5)
    let maxY = max(minY, bounds.height - cardHeight - safeMargin)
    let originX = min(max(minX, mapped.x), maxX)
    let originY = min(max(minY, mapped.y - cardHeight), maxY)

    let card = CALayer()
    card.contentsScale = scale
    card.bounds = CGRect(x: 0, y: 0, width: cardWidth, height: cardHeight)
    card.position = CGPoint(x: originX + cardWidth * 0.5, y: originY + cardHeight * 0.5)
    card.backgroundColor = SketchColor.paper.cgColor(alpha: 0.94)
    card.borderColor = SketchColor.paperBorder.cgColor(alpha: 0.78)
    card.borderWidth = max(0.8, 1.0 * unitScale)
    card.cornerRadius = min(8.5, max(5, pointSize * 0.34))
    card.cornerCurve = .continuous
    card.shadowColor = SketchColor.darkEdge.cgColor
    card.shadowOpacity = 0.14
    card.shadowRadius = max(2.5, 4.5 * unitScale)
    card.shadowOffset = CGSize(width: 0, height: -1.5)
    card.transform = CATransform3DMakeRotation(tilt, 0, 0, 1)

    let ink = color.inkOnPaper
    let glyphPath = CGMutablePath()
    var hasNonPathRun = false
    let localTop = cardHeight - padY

    for (index, ctLine) in lines.enumerated() {
      let baselineY = localTop - sampleBounds.ascent - CGFloat(index) * lineHeight
      let (linePath, missing) = glyphOutline(for: ctLine, at: CGPoint(x: padX, y: baselineY))
      if missing {
        hasNonPathRun = true
        break
      }
      glyphPath.addPath(linePath)
    }

    if !glyphPath.isEmpty && !hasNonPathRun {
      let textFill = CAShapeLayer()
      textFill.frame = card.bounds
      textFill.contentsScale = scale
      textFill.path = glyphPath
      textFill.fillColor = ink.cgColor(alpha: 0.98)
      textFill.strokeColor = nil
      card.addSublayer(textFill)
    } else {
      // Fallback for emoji or scripts without outline paths.
      let textLayer = CATextLayer()
      textLayer.contentsScale = scale
      textLayer.font = font
      textLayer.fontSize = pointSize
      textLayer.isWrapped = true
      textLayer.truncationMode = .end
      textLayer.string = wrapped.map(\.text).joined(separator: "\n")
      textLayer.foregroundColor = ink.cgColor(alpha: 0.98)
      textLayer.frame = CGRect(x: padX, y: padY, width: textBlockWidth + 2, height: textBlockHeight + 2)
      card.addSublayer(textLayer)
    }

    return card
  }

  /// Keeps explicit `\n` breaks and word-wraps long lines within `maxWidth` and `maxLines`.
  private func wrapLines(
    _ text: String, font: NSFont, maxWidth: CGFloat, maxLines: Int
  ) -> [(line: CTLine, text: String)] {
    var result: [(line: CTLine, text: String)] = []
    let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var wasTruncated = false

    for (pIndex, paragraph) in paragraphs.enumerated() {
      if result.count >= maxLines {
        wasTruncated = true
        break
      }
      if paragraph.isEmpty {
        let empty = CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: [.font: font]))
        result.append((empty, ""))
        continue
      }
      let attr = NSAttributedString(string: paragraph, attributes: [.font: font])
      let typesetter = CTTypesetterCreateWithAttributedString(attr)
      let totalLength = attr.length
      var start = 0

      while start < totalLength {
        if result.count >= maxLines {
          wasTruncated = true
          break
        }
        var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(maxWidth))
        if count <= 0 { count = 1 }
        if start + count > totalLength { count = totalLength - start }
        let lineRange = CFRangeMake(start, count)
        let piece = attr.attributedSubstring(from: NSRange(location: start, length: count)).string
        let isLastSlot = (result.count == maxLines - 1)
        let hasMoreText = (start + count < totalLength)
          || paragraphs.dropFirst(pIndex + 1).contains { !$0.isEmpty }
        if isLastSlot && hasMoreText {
          let sub = piece.trimmingCharacters(in: .whitespaces)
          let truncated = sub.isEmpty ? "…" : sub + "…"
          let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: truncated, attributes: [.font: font]))
          let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [.font: font]))
          let fitted = CTLineCreateTruncatedLine(ctLine, Double(maxWidth), .end, token) ?? ctLine
          result.append((fitted, truncated))
          wasTruncated = true
          break
        }
        let ctLine = CTTypesetterCreateLine(typesetter, lineRange)
        result.append((ctLine, piece.trimmingCharacters(in: .whitespaces)))
        start += count
      }
      if wasTruncated { break }
    }

    if result.isEmpty {
      let empty = CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: [.font: font]))
      result.append((empty, ""))
    }
    return result
  }

  private func lineMetrics(for lines: [CTLine], font: NSFont) -> (ascent: CGFloat, descent: CGFloat, maxWidth: CGFloat) {
    let ctFont = font as CTFont
    var maxAscent = CTFontGetAscent(ctFont)
    var maxDescent = CTFontGetDescent(ctFont)
    var maxWidth: CGFloat = 0
    for line in lines {
      var a: CGFloat = 0
      var d: CGFloat = 0
      var l: CGFloat = 0
      let w = CGFloat(CTLineGetTypographicBounds(line, &a, &d, &l))
      let trailing = CGFloat(CTLineGetTrailingWhitespaceWidth(line))
      maxWidth = max(maxWidth, max(0, w - trailing))
      maxAscent = max(maxAscent, a)
      maxDescent = max(maxDescent, d)
    }
    return (maxAscent, maxDescent, maxWidth)
  }

  /// Gentle deterministic tilt under 1 degree so labels feel placed by hand.
  private func labelTiltRadians(for text: String, anchor: CGPoint) -> CGFloat {
    var hash: UInt64 = 14695981039346656037
    for b in text.utf8.prefix(16) {
      hash ^= UInt64(b)
      hash = hash &* 1099511628211
    }
    hash ^= UInt64(bitPattern: Int64((anchor.x * 10).rounded()))
    hash = hash &* 1099511628211
    hash ^= UInt64(bitPattern: Int64((anchor.y * 10).rounded()))
    let unit = Double(hash % 1000) / 999.0
    let degrees = (unit * 2.0 - 1.0) * 0.72
    return CGFloat(degrees * .pi / 180.0)
  }

  private func roundedFont(ofSize size: CGFloat) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: .semibold)
    guard let descriptor = base.fontDescriptor.withDesign(.rounded),
      let rounded = NSFont(descriptor: descriptor, size: size)
    else { return base }
    return rounded
  }

  private func glyphOutline(for line: CTLine, at origin: CGPoint) -> (CGPath, Bool) {
    let path = CGMutablePath()
    let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
    var sawMissingGlyph = false
    for run in runs {
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      let attributes = CTRunGetAttributes(run) as NSDictionary
      guard let rawFont = attributes[kCTFontAttributeName as String] else {
        sawMissingGlyph = true
        continue
      }
      let font = rawFont as! CTFont
      var glyphs = [CGGlyph](repeating: 0, count: count)
      var positions = [CGPoint](repeating: .zero, count: count)
      CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
      CTRunGetPositions(run, CFRangeMake(0, count), &positions)
      for i in 0..<count {
        if let letter = CTFontCreatePathForGlyph(font, glyphs[i], nil) {
          let transform = CGAffineTransform(
            translationX: origin.x + positions[i].x,
            y: origin.y + positions[i].y
          )
          path.addPath(letter, transform: transform)
        } else {
          // Whitespace returns nil cleanly; visible characters with no path fall back to CATextLayer.
          let bounds = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyphs[i], nil, 1)
          if !bounds.isEmpty && bounds.width > 0.5 && bounds.height > 0.5 {
            sawMissingGlyph = true
          }
        }
      }
    }
    return (path, sawMissingGlyph)
  }

  // MARK: - Core Animation scheduling

  private func animateStroke(_ layer: CAShapeLayer, at start: CFTimeInterval, duration: CFTimeInterval) {
    let draw = CABasicAnimation(keyPath: "strokeEnd")
    draw.fromValue = 0
    draw.toValue = 1
    draw.beginTime = start
    draw.duration = max(0.012, duration)
    draw.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.08, 0.25, 1.0)
    draw.fillMode = .backwards
    layer.add(draw, forKey: "drawStroke")
  }

  private func animateFade(_ layer: CALayer, target: Float, at start: CFTimeInterval, duration: CFTimeInterval) {
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = target
    fade.beginTime = start
    fade.duration = max(0.05, duration)
    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
    fade.fillMode = .backwards
    layer.add(fade, forKey: "fadeFill")
  }

  private func animateTextAppear(_ layer: CALayer, at start: CFTimeInterval, duration: CFTimeInterval) {
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    fade.beginTime = start
    fade.duration = duration
    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
    fade.fillMode = .backwards
    layer.add(fade, forKey: "textFade")

    let drift = CABasicAnimation(keyPath: "transform.translation.y")
    drift.fromValue = -4
    drift.toValue = 0
    drift.beginTime = start
    drift.duration = duration
    drift.timingFunction = CAMediaTimingFunction(name: .easeOut)
    drift.fillMode = .backwards
    layer.add(drift, forKey: "textDrift")
  }
}
