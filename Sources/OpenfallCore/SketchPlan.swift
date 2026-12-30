import CoreGraphics
import Foundation

/// A validated sRGB color in 0...1, ready for Core Animation without reading the screen.
public struct SketchColor: Equatable, Hashable, Sendable {
  public var red: Double
  public var green: Double
  public var blue: Double

  public init(red: Double, green: Double, blue: Double) {
    self.red = min(1, max(0, red.isFinite ? red : 0))
    self.green = min(1, max(0, green.isFinite ? green : 0))
    self.blue = min(1, max(0, blue.isFinite ? blue : 0))
  }

  /// Warm terracotta-amber ink used when no color is requested.
  public static let defaultInk = SketchColor(hex: 0xDF5E3C)
  /// Soft warm paper used as the contrasting halo behind rich and dark inks.
  public static let lightEdge = SketchColor(hex: 0xFCF9F2)
  /// Deep warm slate used as the contrasting halo behind very light inks.
  public static let darkEdge = SketchColor(hex: 0x1D2228)
  /// Nearly solid warm paper backing behind text labels so words read cleanly on any ground.
  public static let paper = SketchColor(hex: 0xFCF8EE)
  /// Subtle kraft border so the warm paper label stays distinct even on pure white.
  public static let paperBorder = SketchColor(hex: 0xC8BFA8)

  public init(hex: UInt32) {
    self.init(
      red: Double((hex >> 16) & 0xFF) / 255.0,
      green: Double((hex >> 8) & 0xFF) / 255.0,
      blue: Double(hex & 0xFF) / 255.0
    )
  }

  /// Named palette tuned to feel like warm felt-tip markers instead of harsh primaries.
  private static let named: [String: UInt32] = [
    "red": 0xE04F4F,
    "crimson": 0xC9384D,
    "coral": 0xE8715C,
    "vermilion": 0xE05E3A,
    "terracotta": 0xCF6A47,
    "orange": 0xE8822A,
    "amber": 0xE69A22,
    "gold": 0xD6A024,
    "yellow": 0xEBBC2E,
    "lime": 0x82B02E,
    "green": 0x339C63,
    "emerald": 0x2A9E73,
    "sage": 0x629674,
    "mint": 0x3EB094,
    "teal": 0x21999C,
    "cyan": 0x2699C2,
    "sky": 0x3E8FD4,
    "blue": 0x3578C2,
    "navy": 0x385E8F,
    "indigo": 0x5664C9,
    "purple": 0x865BC2,
    "violet": 0x8E5AD1,
    "plum": 0x9E4D87,
    "pink": 0xD95996,
    "rose": 0xDB5F77,
    "magenta": 0xC44696,
    "brown": 0x9E6B47,
    "sepia": 0x8C6245,
    "charcoal": 0x4A5059,
    "slate": 0x657482,
    "gray": 0x7A8490,
    "grey": 0x7A8490,
    "black": 0x323740,
    "white": 0xF7F4EC,
    "cream": 0xF2E8D5,
    "ink": 0x44596E,
  ]

  public static func parse(_ raw: String?) -> SketchColor {
    guard let raw else { return .defaultInk }
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !key.isEmpty else { return .defaultInk }
    if let value = named[key] { return SketchColor(hex: value) }
    let hex = key.hasPrefix("#") ? String(key.dropFirst()) : key
    if hex.count == 3, let digits = parseHexDigits(hex) {
      let r = Double((digits >> 8) & 0xF) / 15.0
      let g = Double((digits >> 4) & 0xF) / 15.0
      let b = Double(digits & 0xF) / 15.0
      return SketchColor(red: r, green: g, blue: b)
    }
    if hex.count == 6, let digits = parseHexDigits(hex) {
      return SketchColor(hex: digits)
    }
    return .defaultInk
  }

  private static func parseHexDigits(_ string: String) -> UInt32? {
    guard string.utf8.allSatisfy({ byte in
      (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }) else { return nil }
    return UInt32(string, radix: 16)
  }

  /// WCAG relative luminance.
  public var luminance: Double {
    func linear(_ c: Double) -> Double {
      c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
  }

  public func contrast(against other: SketchColor) -> Double {
    let hi = max(luminance, other.luminance)
    let lo = min(luminance, other.luminance)
    return (hi + 0.05) / (lo + 0.05)
  }

  /// Moves this color toward white or black only as far as needed to reach `minContrast`.
  /// Colors that are already clearly seen against `background` are returned unchanged.
  public func adjusted(against background: SketchColor, minContrast: Double = 3.0) -> SketchColor {
    if contrast(against: background) >= minContrast { return self }
    let white = SketchColor(red: 1, green: 1, blue: 1)
    let black = SketchColor(red: 0, green: 0, blue: 0)
    let preferLight = white.contrast(against: background) >= black.contrast(against: background)
    let target = preferLight ? white : black
    var low = 0.0
    var high = 1.0
    var best = target
    for _ in 0..<18 {
      let mid = (low + high) / 2.0
      let candidate = SketchColor(
        red: red + (target.red - red) * mid,
        green: green + (target.green - green) * mid,
        blue: blue + (target.blue - blue) * mid
      )
      if candidate.contrast(against: background) >= minContrast {
        best = candidate
        high = mid
      } else {
        low = mid
      }
    }
    return best
  }

  /// Ensures text ink is easy to read on the warm paper label regardless of the requested color.
  public var inkOnPaper: SketchColor {
    adjusted(against: .paper, minContrast: 4.6)
  }

  /// A contrasting edge color so the stroke stands out on both light and dark grounds
  /// without ever reading pixels from the screen.
  public var edgeColor: SketchColor {
    // Keep vibrant mid-tones on the warm-paper halo instead of flipping them to harsh black outlines.
    if luminance > 0.45 {
      return .darkEdge
    }
    return .lightEdge
  }

  public var cgColor: CGColor {
    CGColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
  }

  public func cgColor(alpha: Double) -> CGColor {
    CGColor(srgbRed: red, green: green, blue: blue, alpha: min(1, max(0, alpha)))
  }
}

/// Pure validation, bounding, color balancing, hand-drawn path building, and stroke timing.
public enum SketchPlan {
  public static let canvasWidth: CGFloat = 1000
  public static let defaultCanvasHeight: CGFloat = 625
  public static let minCanvasHeight: CGFloat = 200
  public static let maxCanvasHeight: CGFloat = 2500
  public static let maxShapes = 120
  public static let maxPoints = 4000
  public static let maxTextLength = 200
  public static let maxTextLines = 6
  public static let maxTextWidth: CGFloat = 340
  public static let maxDrawings = 10
  public static let maxDrawingDuration: Double = 2.0
  /// Maximum time the pen may trail behind the newest shape in a drawing.
  public static let maxQueueLag: Double = 0.9
  public static let minTextHeight: CGFloat = 12
  public static let maxTextHeight: CGFloat = 160
  public static let defaultTextHeight: CGFloat = 28

  /// Returns a canvas that is 1000 wide with the screen's aspect ratio.
  public static func canvasSize(for screenSize: CGSize) -> CGSize {
    guard screenSize.width.isFinite, screenSize.height.isFinite,
      screenSize.width > 0, screenSize.height > 0
    else { return CGSize(width: canvasWidth, height: defaultCanvasHeight) }
    let rawHeight = (canvasWidth * screenSize.height / screenSize.width).rounded()
    let clamped = min(maxCanvasHeight, max(minCanvasHeight, rawHeight))
    return CGSize(width: canvasWidth, height: clamped)
  }

  /// Canonical hashable identity used to avoid drawing the same shape twice inside one drawing.
  public struct ShapeKey: Equatable, Hashable, Sendable {
    private let kind: UInt8
    private let numbers: [Double]
    private let text: String
    private let color: SketchColor
    private let isFilled: Bool

    init(form: SketchShape.Form, color: SketchColor, isFilled: Bool) {
      self.color = color
      self.isFilled = isFilled
      func canonical(_ value: CGFloat) -> Double {
        let rounded = (Double(value) * 10.0).rounded() / 10.0
        return rounded == 0 ? 0 : rounded
      }
      switch form {
      case .line(let pts):
        kind = 1
        numbers = pts.flatMap { [canonical($0.x), canonical($0.y)] }
        text = ""
      case .curve(let pts):
        kind = 2
        numbers = pts.flatMap { [canonical($0.x), canonical($0.y)] }
        text = ""
      case .box(let rect):
        kind = 3
        numbers = [canonical(rect.minX), canonical(rect.minY), canonical(rect.width), canonical(rect.height)]
        text = ""
      case .oval(let rect):
        kind = 4
        numbers = [canonical(rect.minX), canonical(rect.minY), canonical(rect.width), canonical(rect.height)]
        text = ""
      case .arrow(let from, let to):
        kind = 5
        numbers = [canonical(from.x), canonical(from.y), canonical(to.x), canonical(to.y)]
        text = ""
      case .text(let string, let at, let height):
        kind = 6
        numbers = [canonical(at.x), canonical(at.y), canonical(height)]
        text = string
      }
    }
  }

  public struct CleanedShape: Equatable, Sendable {
    public var form: SketchShape.Form
    public var color: SketchColor
    public var edgeColor: SketchColor
    public var isFilled: Bool
    public var pointCost: Int
    public var key: ShapeKey
  }

  public struct CleanBatch: Equatable, Sendable {
    public var shapes: [CleanedShape]
    public var totalPoints: Int
    public var droppedCount: Int
    public var duplicateCount: Int
  }

  /// A single timed piece of a drawing, in canvas coordinates (top-left origin).
  public struct Stroke: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
      case fill
      case ink
      case text
    }
    public var kind: Kind
    public var points: [CGPoint]
    public var isClosed: Bool
    public var text: String?
    public var anchor: CGPoint?
    public var fontSize: CGFloat
    public var color: SketchColor
    public var edgeColor: SketchColor
    public var lineWidth: CGFloat
    public var length: CGFloat
    public var startTime: Double
    public var duration: Double
    public var shapeIndex: Int
  }

  /// Checks, clamps, strips control characters, removes duplicates, and enforces shape/point budgets.
  public static func clean(
    _ rawShapes: [SketchShape],
    canvas: CGSize,
    existingShapes: Int = 0,
    existingPoints: Int = 0,
    seenKeys: inout Set<ShapeKey>
  ) -> CleanBatch {
    let validCanvas = CGSize(
      width: canvas.width.isFinite && canvas.width > 0 ? canvas.width : canvasWidth,
      height: canvas.height.isFinite && canvas.height > 0 ? canvas.height : defaultCanvasHeight
    )
    var accepted: [CleanedShape] = []
    var pointsUsed = max(0, existingPoints)
    var shapeCount = max(0, existingShapes)
    var dropped = 0
    var duplicates = 0

    for shape in rawShapes {
      guard shapeCount < maxShapes else {
        dropped += 1
        continue
      }
      let remainingPoints = maxPoints - pointsUsed
      guard remainingPoints > 0 else {
        dropped += 1
        continue
      }
      guard let cleaned = cleanSingle(shape, canvas: validCanvas, remainingPoints: remainingPoints) else {
        dropped += 1
        continue
      }
      if seenKeys.contains(cleaned.key) {
        duplicates += 1
        continue
      }
      seenKeys.insert(cleaned.key)
      accepted.append(cleaned)
      pointsUsed += cleaned.pointCost
      shapeCount += 1
    }

    return CleanBatch(
      shapes: accepted,
      totalPoints: pointsUsed - max(0, existingPoints),
      droppedCount: dropped,
      duplicateCount: duplicates
    )
  }

  /// Convenience wrapper when no prior drawing state exists.
  public static func clean(_ rawShapes: [SketchShape], canvas: CGSize) -> CleanBatch {
    var seen: Set<ShapeKey> = []
    return clean(rawShapes, canvas: canvas, existingShapes: 0, existingPoints: 0, seenKeys: &seen)
  }

  private static func cleanSingle(
    _ shape: SketchShape,
    canvas: CGSize,
    remainingPoints: Int
  ) -> CleanedShape? {
    let color = SketchColor.parse(shape.color)
    let edge = color.edgeColor

    switch shape.form {
    case .line(let rawPoints):
      guard remainingPoints >= 2 else { return nil }
      let pts = clampPoints(rawPoints, in: canvas, limit: remainingPoints)
      guard pts.count >= 2 else { return nil }
      let form = SketchShape.Form.line(pts)
      return CleanedShape(
        form: form, color: color, edgeColor: edge, isFilled: shape.isFilled && pts.count >= 3,
        pointCost: pts.count, key: ShapeKey(form: form, color: color, isFilled: shape.isFilled && pts.count >= 3)
      )

    case .curve(let rawPoints):
      guard remainingPoints >= 2 else { return nil }
      let pts = clampPoints(rawPoints, in: canvas, limit: remainingPoints)
      guard pts.count >= 2 else { return nil }
      let form = SketchShape.Form.curve(pts)
      return CleanedShape(
        form: form, color: color, edgeColor: edge, isFilled: shape.isFilled && pts.count >= 3,
        pointCost: pts.count, key: ShapeKey(form: form, color: color, isFilled: shape.isFilled && pts.count >= 3)
      )

    case .box(let rawRect):
      guard remainingPoints >= 4, let rect = clampRect(rawRect, in: canvas) else { return nil }
      let form = SketchShape.Form.box(rect)
      return CleanedShape(
        form: form, color: color, edgeColor: edge, isFilled: shape.isFilled,
        pointCost: 4, key: ShapeKey(form: form, color: color, isFilled: shape.isFilled)
      )

    case .oval(let rawRect):
      guard remainingPoints >= 4, let rect = clampRect(rawRect, in: canvas) else { return nil }
      let form = SketchShape.Form.oval(rect)
      return CleanedShape(
        form: form, color: color, edgeColor: edge, isFilled: shape.isFilled,
        pointCost: 4, key: ShapeKey(form: form, color: color, isFilled: shape.isFilled)
      )

    case .arrow(let from, let to):
      guard remainingPoints >= 2,
        from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite
      else { return nil }
      let start = clampPoint(from, in: canvas)
      let end = clampPoint(to, in: canvas)
      guard hypot(end.x - start.x, end.y - start.y) >= 1.0 else { return nil }
      let form = SketchShape.Form.arrow(from: start, to: end)
      return CleanedShape(
        form: form, color: color, edgeColor: edge, isFilled: false,
        pointCost: 2, key: ShapeKey(form: form, color: color, isFilled: false)
      )

    case .text(let rawText, let at, let rawHeight):
      guard remainingPoints >= 1, at.x.isFinite, at.y.isFinite else { return nil }
      let cleanedText = cleanText(rawText)
      guard !cleanedText.isEmpty else { return nil }
      let height: CGFloat
      if rawHeight.isFinite, rawHeight > 0 {
        height = min(maxTextHeight, max(minTextHeight, rawHeight))
      } else {
        height = defaultTextHeight
      }
      let anchor = clampPoint(at, in: canvas)
      let form = SketchShape.Form.text(cleanedText, at: anchor, height: height)
      return CleanedShape(
        form: form, color: color, edgeColor: edge, isFilled: false,
        pointCost: 1, key: ShapeKey(form: form, color: color, isFilled: false)
      )
    }
  }

  /// Strips control characters, keeps explicit line breaks (up to 6 lines), and caps text at 200 characters.
  public static func cleanText(_ raw: String) -> String {
    let normalized = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    var paragraphs: [String] = []
    paragraphs.reserveCapacity(maxTextLines)

    for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
      var line = String()
      var lastWasSpace = false
      for scalar in rawLine.unicodeScalars {
        if scalar == "\t" {
          if !lastWasSpace && !line.isEmpty {
            line.append(" ")
            lastWasSpace = true
          }
          continue
        }
        if CharacterSet.controlCharacters.contains(scalar)
          || scalar.properties.generalCategory == .control
        {
          continue
        }
        let isSpace = scalar.properties.isWhitespace
        if isSpace {
          if !lastWasSpace && !line.isEmpty {
            line.append(" ")
            lastWasSpace = true
          }
        } else {
          line.unicodeScalars.append(scalar)
          lastWasSpace = false
        }
      }
      paragraphs.append(line.trimmingCharacters(in: .whitespaces))
    }

    // Trim leading and trailing blank lines while keeping meaningful internal breaks.
    while paragraphs.first?.isEmpty == true { paragraphs.removeFirst() }
    while paragraphs.last?.isEmpty == true { paragraphs.removeLast() }
    guard !paragraphs.isEmpty else { return "" }

    if paragraphs.count > maxTextLines {
      paragraphs = Array(paragraphs.prefix(maxTextLines))
    }
    let joined = paragraphs.joined(separator: "\n")
    if joined.count <= maxTextLength { return joined }
    return String(joined.prefix(maxTextLength)).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func clampPoint(_ point: CGPoint, in canvas: CGSize) -> CGPoint {
    CGPoint(
      x: min(canvas.width, max(0, point.x)),
      y: min(canvas.height, max(0, point.y))
    )
  }

  private static func clampRect(_ rect: CGRect, in canvas: CGSize) -> CGRect? {
    guard rect.origin.x.isFinite, rect.origin.y.isFinite,
      rect.size.width.isFinite, rect.size.height.isFinite
    else { return nil }
    let std = rect.standardized
    let minX = min(canvas.width, max(0, std.minX))
    let minY = min(canvas.height, max(0, std.minY))
    let maxX = min(canvas.width, max(0, std.maxX))
    let maxY = min(canvas.height, max(0, std.maxY))
    let width = maxX - minX
    let height = maxY - minY
    guard width >= 1, height >= 1 else { return nil }
    return CGRect(x: minX, y: minY, width: width, height: height)
  }

  private static func clampPoints(_ raw: [CGPoint], in canvas: CGSize, limit: Int) -> [CGPoint] {
    var finite: [CGPoint] = []
    finite.reserveCapacity(min(raw.count, limit))
    for point in raw where point.x.isFinite && point.y.isFinite {
      finite.append(clampPoint(point, in: canvas))
    }
    guard finite.count > limit else { return finite }
    guard limit >= 2 else { return [] }
    var resampled: [CGPoint] = []
    resampled.reserveCapacity(limit)
    let step = Double(finite.count - 1) / Double(limit - 1)
    for i in 0..<limit {
      let index = Int((Double(i) * step).rounded())
      resampled.append(finite[min(finite.count - 1, max(0, index))])
    }
    return resampled
  }

  /// Turns cleaned shapes into slightly hand-drawn strokes scheduled within `maxDuration`.
  public static func plan(
    _ shapes: [CleanedShape],
    startingAt startOffset: Double = 0,
    shapeIndexOffset: Int = 0,
    maxDuration: Double = maxDrawingDuration
  ) -> [Stroke] {
    guard !shapes.isEmpty else { return [] }
    var rawStrokes: [Stroke] = []
    for (localIndex, shape) in shapes.enumerated() {
      let index = shapeIndexOffset + localIndex
      rawStrokes.append(contentsOf: buildStrokes(for: shape, shapeIndex: index))
    }
    guard !rawStrokes.isEmpty else { return [] }

    // Assign natural relative weights: ink follows distance, fills fade quickly, text arrives briskly.
    let penGap = 0.035
    let naturalDurations = rawStrokes.map { stroke -> Double in
      switch stroke.kind {
      case .fill: return 0.14
      case .text: return 0.16
      case .ink:
        return min(0.55, max(0.09, Double(stroke.length) / 950.0))
      }
    }
    let naturalGaps = rawStrokes.enumerated().map { idx, stroke -> Double in
      guard idx > 0 else { return 0 }
      let prev = rawStrokes[idx - 1]
      if prev.shapeIndex == stroke.shapeIndex && (prev.kind == .fill || stroke.kind == .fill) {
        return 0
      }
      return penGap
    }
    let rawTotal = zip(naturalDurations, naturalGaps).reduce(0.0) { $0 + $1.0 + $1.1 }
    let budget = max(0, maxDuration)
    if budget <= 0.001 {
      for i in rawStrokes.indices {
        rawStrokes[i].startTime = startOffset
        rawStrokes[i].duration = 0
      }
      return rawStrokes
    }
    let scale = rawTotal > budget ? budget / rawTotal : 1.0

    var cursor = startOffset
    for i in rawStrokes.indices {
      let gap = naturalGaps[i] * scale
      cursor += gap
      if rawStrokes[i].kind == .fill {
        // Fill washes in immediately beneath its outline instead of stalling the pen.
        rawStrokes[i].startTime = cursor
        rawStrokes[i].duration = max(0.001, naturalDurations[i] * scale)
      } else {
        rawStrokes[i].startTime = cursor
        rawStrokes[i].duration = max(0.001, naturalDurations[i] * scale)
        cursor += rawStrokes[i].duration
      }
    }
    let totalSpan = rawStrokes.map { ($0.startTime - startOffset) + $0.duration }.max() ?? 0
    if totalSpan > budget, totalSpan > 0 {
      let fit = budget / totalSpan
      for i in rawStrokes.indices {
        rawStrokes[i].startTime = startOffset + (rawStrokes[i].startTime - startOffset) * fit
        rawStrokes[i].duration *= fit
      }
    }
    return rawStrokes
  }

  /// Builds a smooth hand-drawn `CGPath` mapped from canvas coords to bottom-left layer coords.
  public static func path(
    for points: [CGPoint],
    closed: Bool,
    in area: CGRect,
    canvas: CGSize
  ) -> CGPath {
    let cgPath = CGMutablePath()
    guard points.count >= 2, canvas.width > 0, canvas.height > 0,
      area.width > 0, area.height > 0
    else { return cgPath }
    let scale = min(area.width / canvas.width, area.height / canvas.height)
    let offsetX = area.minX + (area.width - canvas.width * scale) / 2.0
    let offsetY = area.minY + (area.height - canvas.height * scale) / 2.0
    func map(_ p: CGPoint) -> CGPoint {
      CGPoint(
        x: offsetX + p.x * scale,
        y: offsetY + (canvas.height - p.y) * scale
      )
    }
    cgPath.move(to: map(points[0]))
    for i in 1..<points.count {
      cgPath.addLine(to: map(points[i]))
    }
    if closed { cgPath.closeSubpath() }
    return cgPath
  }

  /// Maps a single canvas point (top-left origin) into bottom-left layer coordinates.
  public static func mapPoint(_ point: CGPoint, in area: CGRect, canvas: CGSize) -> CGPoint {
    let scale = min(area.width / canvas.width, area.height / canvas.height)
    let offsetX = area.minX + (area.width - canvas.width * scale) / 2.0
    let offsetY = area.minY + (area.height - canvas.height * scale) / 2.0
    return CGPoint(x: offsetX + point.x * scale, y: offsetY + (canvas.height - point.y) * scale)
  }

  public static func canvasScale(in area: CGRect, canvas: CGSize) -> CGFloat {
    guard canvas.width > 0, canvas.height > 0, area.width > 0, area.height > 0 else { return 1 }
    return min(area.width / canvas.width, area.height / canvas.height)
  }

  // MARK: - Hand-drawn geometry

  private static let mainWidth: CGFloat = 4.8
  private static let accentWidth: CGFloat = 4.2

  private static func buildStrokes(for shape: CleanedShape, shapeIndex: Int) -> [Stroke] {
    var rng = Seeded(seed: seed(for: shape, index: shapeIndex))
    var out: [Stroke] = []

    func addPath(
      _ pts: [CGPoint],
      kind: Stroke.Kind,
      closed: Bool = false,
      width: CGFloat = mainWidth
    ) {
      out.append(Stroke(
        kind: kind,
        points: pts,
        isClosed: closed,
        text: nil,
        anchor: nil,
        fontSize: 0,
        color: shape.color,
        edgeColor: shape.edgeColor,
        lineWidth: width,
        length: polylineLength(pts, closed: closed),
        startTime: 0,
        duration: 0,
        shapeIndex: shapeIndex
      ))
    }

    switch shape.form {
    case .line(let pts):
      let wobbled = handDrawnPolyline(pts, closed: false, rng: &rng)
      if shape.isFilled && pts.count >= 3 {
        addPath(wobbled, kind: .fill, closed: true, width: 0)
      }
      addPath(wobbled, kind: .ink, closed: false, width: mainWidth)

    case .curve(let pts):
      let smooth = catmullRom(pts)
      let wobbled = handDrawnCurve(smooth, rng: &rng)
      if shape.isFilled && pts.count >= 3 {
        addPath(wobbled, kind: .fill, closed: true, width: 0)
      }
      addPath(wobbled, kind: .ink, closed: false, width: mainWidth)

    case .box(let rect):
      let corners = [
        CGPoint(x: rect.minX, y: rect.minY),
        CGPoint(x: rect.maxX, y: rect.minY),
        CGPoint(x: rect.maxX, y: rect.maxY),
        CGPoint(x: rect.minX, y: rect.maxY),
      ]
      let radius = min(10, min(rect.width, rect.height) * 0.14)
      let outline = roundedHandBox(corners: corners, radius: radius, rng: &rng)
      if shape.isFilled {
        addPath(outline, kind: .fill, closed: true, width: 0)
      }
      addPath(outline, kind: .ink, closed: false, width: mainWidth)

    case .oval(let rect):
      let closedLoop = handOval(in: rect, extraRadians: 0, rng: &rng)
      if shape.isFilled {
        addPath(closedLoop, kind: .fill, closed: true, width: 0)
      }
      // A slight follow-through past the start gives the oval a confident pen loop feel.
      let inkLoop = handOval(in: rect, extraRadians: 0.12, rng: &rng)
      addPath(inkLoop, kind: .ink, closed: false, width: mainWidth)

    case .arrow(let from, let to):
      let dx = to.x - from.x
      let dy = to.y - from.y
      let dist = hypot(dx, dy)
      let bow = min(10, dist * 0.045) * (rng.nextSigned() * 0.7)
      let mid = CGPoint(x: (from.x + to.x) * 0.5, y: (from.y + to.y) * 0.5)
      let nx = -dy / dist
      let ny = dx / dist
      let ctrl = CGPoint(x: mid.x + nx * bow, y: mid.y + ny * bow)
      let shaft = sampleQuad(from: from, control: ctrl, to: to, segments: max(8, Int(dist / 14)))
      addPath(shaft, kind: .ink, closed: false, width: mainWidth)

      // Aim the arrowhead along the tangent at the tip of the arched shaft.
      let tangentX = to.x - ctrl.x
      let tangentY = to.y - ctrl.y
      let angle = atan2(tangentY, tangentX)
      let headLen = min(26, max(12, dist * 0.25))
      let spread: CGFloat = 0.50
      let wing1 = CGPoint(
        x: to.x - headLen * cos(angle - spread),
        y: to.y - headLen * sin(angle - spread)
      )
      let wing2 = CGPoint(
        x: to.x - headLen * cos(angle + spread),
        y: to.y - headLen * sin(angle + spread)
      )
      let headCtrl1 = CGPoint(x: (wing1.x + to.x) * 0.5 + nx * 1.2, y: (wing1.y + to.y) * 0.5 + ny * 1.2)
      let headCtrl2 = CGPoint(x: (wing2.x + to.x) * 0.5 - nx * 1.2, y: (wing2.y + to.y) * 0.5 - ny * 1.2)
      let head = sampleQuad(from: wing1, control: headCtrl1, to: to, segments: 5)
        + sampleQuad(from: to, control: headCtrl2, to: wing2, segments: 5).dropFirst()
      addPath(head, kind: .ink, closed: false, width: accentWidth)

    case .text(let string, let at, let height):
      out.append(Stroke(
        kind: .text,
        points: [],
        isClosed: false,
        text: string,
        anchor: at,
        fontSize: height,
        color: shape.color,
        edgeColor: shape.edgeColor,
        lineWidth: 0,
        length: CGFloat(string.count) * height * 0.5,
        startTime: 0,
        duration: 0,
        shapeIndex: shapeIndex
      ))
    }
    return out
  }

  private static func handDrawnPolyline(_ pts: [CGPoint], closed: Bool, rng: inout Seeded) -> [CGPoint] {
    guard pts.count >= 2 else { return pts }
    var out: [CGPoint] = []
    let segCount = closed ? pts.count : pts.count - 1
    for i in 0..<segCount {
      let a = pts[i]
      let b = pts[(i + 1) % pts.count]
      let dx = b.x - a.x
      let dy = b.y - a.y
      let len = hypot(dx, dy)
      if len < 0.5 {
        if out.isEmpty { out.append(a) }
        continue
      }
      let nx = -dy / len
      let ny = dx / len
      let steps = max(4, min(28, Int(len / 14)))
      // Gentle bow keeps endpoints exact while avoiding sterile ruler-straight edges.
      let bow = min(2.6, len * 0.018) * rng.nextSigned()
      let phase = rng.nextUnit() * .pi * 2
      for s in 0...steps {
        if s == 0 && !out.isEmpty { continue }
        let t = CGFloat(s) / CGFloat(steps)
        let envelope = sin(t * .pi)
        let ripple = sin(t * .pi * 2.3 + phase) * min(0.9, len * 0.008)
        let offset = (bow + ripple) * envelope
        out.append(CGPoint(x: a.x + dx * t + nx * offset, y: a.y + dy * t + ny * offset))
      }
    }
    return out
  }

  private static func roundedHandBox(corners: [CGPoint], radius: CGFloat, rng: inout Seeded) -> [CGPoint] {
    var out: [CGPoint] = []
    for i in 0..<4 {
      let prev = corners[(i + 3) % 4]
      let curr = corners[i]
      let next = corners[(i + 1) % 4]
      let d1 = hypot(curr.x - prev.x, curr.y - prev.y)
      let d2 = hypot(next.x - curr.x, next.y - curr.y)
      let r = min(radius, min(d1, d2) * 0.4)
      let pIn = CGPoint(
        x: curr.x - (curr.x - prev.x) / max(1, d1) * r,
        y: curr.y - (curr.y - prev.y) / max(1, d1) * r
      )
      let pOut = CGPoint(
        x: curr.x + (next.x - curr.x) / max(1, d2) * r,
        y: curr.y + (next.y - curr.y) / max(1, d2) * r
      )
      let cornerPts = sampleQuad(from: pIn, control: curr, to: pOut, segments: 5)
      if out.isEmpty {
        out.append(contentsOf: cornerPts)
      } else {
        let edge = handDrawnPolyline([out.last!, pIn], closed: false, rng: &rng)
        out.append(contentsOf: edge.dropFirst())
        out.append(contentsOf: cornerPts.dropFirst())
      }
    }
    if let first = out.first, let last = out.last {
      let closing = handDrawnPolyline([last, first], closed: false, rng: &rng)
      out.append(contentsOf: closing.dropFirst())
    }
    return out
  }

  private static func handOval(in rect: CGRect, extraRadians: CGFloat, rng: inout Seeded) -> [CGPoint] {
    let cx = rect.midX
    let cy = rect.midY
    let rx = rect.width * 0.5
    let ry = rect.height * 0.5
    let perimeter = .pi * (3 * (rx + ry) - sqrt((3 * rx + ry) * (rx + 3 * ry)))
    let steps = max(24, min(96, Int(perimeter / 8)))
    let startAngle = -CGFloat.pi * 0.55 + CGFloat(rng.nextSigned()) * 0.25
    let total = CGFloat.pi * 2 + extraRadians
    let wobblePhase1 = rng.nextUnit() * .pi * 2
    let wobblePhase2 = rng.nextUnit() * .pi * 2
    var pts: [CGPoint] = []
    pts.reserveCapacity(steps + 1)
    for i in 0...steps {
      let t = CGFloat(i) / CGFloat(steps)
      let angle = startAngle + total * t
      let mod = 1.0
        + 0.014 * sin(Double(angle) * 2.0 + wobblePhase1)
        + 0.009 * sin(Double(angle) * 3.0 + wobblePhase2)
      let drift = extraRadians > 0 ? Double(t * t) * 0.012 : 0.0
      pts.append(CGPoint(
        x: cx + rx * CGFloat(mod + drift) * cos(angle),
        y: cy + ry * CGFloat(mod - drift * 0.5) * sin(angle)
      ))
    }
    return pts
  }

  private static func handDrawnCurve(_ pts: [CGPoint], rng: inout Seeded) -> [CGPoint] {
    guard pts.count >= 3 else { return pts }
    let phase = rng.nextUnit() * .pi * 2
    var out: [CGPoint] = []
    out.reserveCapacity(pts.count)
    for i in pts.indices {
      if i == 0 || i == pts.count - 1 {
        out.append(pts[i])
        continue
      }
      let prev = pts[i - 1]
      let next = pts[i + 1]
      let dx = next.x - prev.x
      let dy = next.y - prev.y
      let len = hypot(dx, dy)
      if len < 0.001 {
        out.append(pts[i])
        continue
      }
      let t = Double(i) / Double(pts.count - 1)
      let jitter = sin(t * .pi) * sin(Double(i) * 0.65 + phase) * 0.8
      out.append(CGPoint(x: pts[i].x - dy / len * jitter, y: pts[i].y + dx / len * jitter))
    }
    return out
  }

  private static func catmullRom(_ pts: [CGPoint]) -> [CGPoint] {
    guard pts.count >= 3 else { return pts }
    var out: [CGPoint] = []
    let n = pts.count
    for i in 0..<(n - 1) {
      let p0 = pts[max(0, i - 1)]
      let p1 = pts[i]
      let p2 = pts[i + 1]
      let p3 = pts[min(n - 1, i + 2)]
      let dist = hypot(p2.x - p1.x, p2.y - p1.y)
      let segs = max(4, min(20, Int(dist / 10)))
      for s in 0...segs {
        if s == 0 && !out.isEmpty { continue }
        let t = CGFloat(s) / CGFloat(segs)
        let t2 = t * t
        let t3 = t2 * t
        let x = 0.5 * ((2 * p1.x)
          + (-p0.x + p2.x) * t
          + (2 * p0.x - 5 * p1.x + 4 * p2.x - p3.x) * t2
          + (-p0.x + 3 * p1.x - 3 * p2.x + p3.x) * t3)
        let y = 0.5 * ((2 * p1.y)
          + (-p0.y + p2.y) * t
          + (2 * p0.y - 5 * p1.y + 4 * p2.y - p3.y) * t2
          + (-p0.y + 3 * p1.y - 3 * p2.y + p3.y) * t3)
        out.append(CGPoint(x: x, y: y))
      }
    }
    return out
  }

  private static func sampleQuad(from: CGPoint, control: CGPoint, to: CGPoint, segments: Int) -> [CGPoint] {
    let n = max(2, segments)
    var pts: [CGPoint] = []
    pts.reserveCapacity(n + 1)
    for i in 0...n {
      let t = CGFloat(i) / CGFloat(n)
      let mt = 1 - t
      pts.append(CGPoint(
        x: mt * mt * from.x + 2 * mt * t * control.x + t * t * to.x,
        y: mt * mt * from.y + 2 * mt * t * control.y + t * t * to.y
      ))
    }
    return pts
  }

  private static func polylineLength(_ pts: [CGPoint], closed: Bool) -> CGFloat {
    guard pts.count >= 2 else { return 0 }
    var total: CGFloat = 0
    for i in 1..<pts.count {
      total += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
    }
    if closed {
      total += hypot(pts[0].x - pts[pts.count - 1].x, pts[0].y - pts[pts.count - 1].y)
    }
    return total
  }

  /// Deterministic per-shape seed so re-renders never flicker.
  private static func seed(for shape: CleanedShape, index: Int) -> UInt64 {
    var hash: UInt64 = 14695981039346656037
    func mix(_ value: UInt64) {
      hash ^= value
      hash = hash &* 1099511628211
    }
    mix(UInt64(bitPattern: Int64(index)))
    switch shape.form {
    case .line(let pts), .curve(let pts):
      for p in pts.prefix(8) {
        mix(UInt64(bitPattern: Int64((p.x * 10).rounded())))
        mix(UInt64(bitPattern: Int64((p.y * 10).rounded())))
      }
    case .box(let r), .oval(let r):
      mix(UInt64(bitPattern: Int64((r.minX * 10).rounded())))
      mix(UInt64(bitPattern: Int64((r.minY * 10).rounded())))
      mix(UInt64(bitPattern: Int64((r.width * 10).rounded())))
      mix(UInt64(bitPattern: Int64((r.height * 10).rounded())))
    case .arrow(let a, let b):
      mix(UInt64(bitPattern: Int64((a.x * 10).rounded())))
      mix(UInt64(bitPattern: Int64((a.y * 10).rounded())))
      mix(UInt64(bitPattern: Int64((b.x * 10).rounded())))
      mix(UInt64(bitPattern: Int64((b.y * 10).rounded())))
    case .text(let s, let p, let h):
      mix(UInt64(bitPattern: Int64((p.x * 10).rounded())))
      mix(UInt64(bitPattern: Int64((p.y * 10).rounded())))
      mix(UInt64(bitPattern: Int64((h * 10).rounded())))
      for b in s.utf8.prefix(16) { mix(UInt64(b)) }
    }
    return hash
  }

  private struct Seeded {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
      state &+= 0x9E3779B97F4A7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
      z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
      return z ^ (z >> 31)
    }
    mutating func nextUnit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func nextSigned() -> Double { nextUnit() * 2.0 - 1.0 }
  }
}
