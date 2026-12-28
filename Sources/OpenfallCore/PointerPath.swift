import CoreGraphics
import Foundation

/// The way Windwake's own pointer takes to the next control: a short bow, quick at first and gentle
/// on arrival. It only shows what happens; no action ever waits for it.
public enum PointerPath {
  static let shortest = 0.12
  static let longest = 0.30
  private static let perPoint = 0.00018
  private static let mostBend = 46.0
  /// Closer than this is the same place to the eye.
  public static let near = 4.0

  public static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
    hypot(Double(b.x - a.x), Double(b.y - a.y))
  }

  /// In seconds. A far target takes longer, but not much longer. Zero when it is there already or
  /// the user asked for less motion.
  public static func duration(from: CGPoint, to: CGPoint, isStill: Bool = false) -> Double {
    let way = distance(from, to)
    guard !isStill, way >= near else { return 0 }
    return min(max(shortest + way * perPoint, shortest), longest)
  }

  /// The point that bends the way. It always bows to the same side of the direction of travel, so
  /// that going there and back does not look like a pendulum.
  public static func control(from: CGPoint, to: CGPoint) -> CGPoint {
    let way = distance(from, to)
    guard way >= near else { return to }
    let bend = min(way * 0.12, mostBend)
    let dx = Double(to.x - from.x) / way
    let dy = Double(to.y - from.y) / way
    return CGPoint(
      x: Double(from.x + to.x) / 2 - dy * bend, y: Double(from.y + to.y) / 2 + dx * bend)
  }

  /// Accessibility counts from the top of the main screen, AppKit from its bottom.
  public static func flipped(_ point: CGPoint, mainHeight: CGFloat) -> CGPoint {
    CGPoint(x: point.x, y: mainHeight - point.y)
  }

  /// The part of a control the pointer goes to: its middle, or near the start of a long field or
  /// row, where the eye looks for the text.
  public static func aim(in rect: CGRect) -> CGPoint {
    let isLong = rect.width > 360 && rect.width > rect.height * 6
    return CGPoint(x: isLong ? rect.minX + 120 : rect.midX, y: rect.midY)
  }

  /// A few words next to the pointer. One line, never a whole sentence.
  public static func label(_ text: String) -> String {
    let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return line.count <= 34 ? line : line.prefix(33).trimmingCharacters(in: .whitespaces) + "…"
  }
}

/// Where a ring and its words go, in the coordinates of one screen that count from the bottom.
public enum MarkPlace {
  static let gap = 11.0

  /// The ring around a control: a little larger, but never beyond the screen.
  public static func ring(around rect: CGRect, in area: CGRect) -> CGRect {
    rect.insetBy(dx: -6, dy: -5).intersection(area.insetBy(dx: 3, dy: 3))
  }

  /// The words stand where there is room: below the ring, above it, beside it, or inside its lower end
  /// when it fills the screen. They never cover what is to be clicked if there is any other place.
  public static func label(_ size: CGSize, at ring: CGRect, in area: CGRect) -> CGRect {
    let free = area.insetBy(dx: 8, dy: 8)
    func fitted(_ x: CGFloat, _ y: CGFloat) -> CGRect {
      CGRect(
        x: min(max(x, free.minX), max(free.minX, free.maxX - size.width)),
        y: min(max(y, free.minY), max(free.minY, free.maxY - size.height)), width: size.width, height: size.height)
    }
    let x = ring.midX - size.width / 2, y = ring.midY - size.height / 2
    let places = [
      fitted(x, ring.minY - gap - size.height), fitted(x, ring.maxY + gap), fitted(ring.maxX + gap, y),
      fitted(ring.minX - gap - size.width, y),
    ]
    return places.first { !$0.insetBy(dx: -2, dy: -2).intersects(ring) } ?? fitted(x, ring.minY + gap)
  }
}
