import CoreGraphics
import Foundation

/// Pure geometry for placing windows inside a screen's visible area (Accessibility coordinates:
/// origin at top-left, y growing downward).
public enum WindowPlaces {
  /// Result of adjusting target frames for windows that expose minimum sizes.
  public struct PlacementAdjustment: Equatable, Sendable {
    public var frames: [CGRect]
    public var overlaps: Bool

    public init(frames: [CGRect], overlaps: Bool) {
      self.frames = frames
      self.overlaps = overlaps
    }
  }

  /// Splits `[start, start + length]` into `count` integer-rounded segments with zero gap or overlap.
  public static func split(_ start: CGFloat, length: CGFloat, count: Int) -> [CGFloat] {
    guard count > 0 else { return [] }
    let safeLength = max(0, length)
    return (0...count).map { index in
      if index == 0 { return start.rounded() }
      if index == count { return (start + safeLength).rounded() }
      return (start + safeLength * CGFloat(index) / CGFloat(count)).rounded()
    }
  }

  /// Computes the integer-rounded target frame for `place` inside `area`.
  public static func frame(for place: WindowPlacement.Place, in area: CGRect) -> CGRect {
    let x = split(area.minX, length: area.width, count: 2)
    let y = split(area.minY, length: area.height, count: 2)
    let tx = split(area.minX, length: area.width, count: 3)

    switch place {
    case .left:
      return CGRect(x: x[0], y: y[0], width: x[1] - x[0], height: y[2] - y[0])
    case .right:
      return CGRect(x: x[1], y: y[0], width: x[2] - x[1], height: y[2] - y[0])
    case .top:
      return CGRect(x: x[0], y: y[0], width: x[2] - x[0], height: y[1] - y[0])
    case .bottom:
      return CGRect(x: x[0], y: y[1], width: x[2] - x[0], height: y[2] - y[1])
    case .topLeft:
      return CGRect(x: x[0], y: y[0], width: x[1] - x[0], height: y[1] - y[0])
    case .topRight:
      return CGRect(x: x[1], y: y[0], width: x[2] - x[1], height: y[1] - y[0])
    case .bottomLeft:
      return CGRect(x: x[0], y: y[1], width: x[1] - x[0], height: y[2] - y[1])
    case .bottomRight:
      return CGRect(x: x[1], y: y[1], width: x[2] - x[1], height: y[2] - y[1])
    case .leftThird:
      return CGRect(x: tx[0], y: y[0], width: tx[1] - tx[0], height: y[2] - y[0])
    case .middleThird:
      return CGRect(x: tx[1], y: y[0], width: tx[2] - tx[1], height: y[2] - y[0])
    case .rightThird:
      return CGRect(x: tx[2], y: y[0], width: tx[3] - tx[2], height: y[2] - y[0])
    case .full:
      return CGRect(x: x[0], y: y[0], width: x[2] - x[0], height: y[2] - y[0])
    case .center:
      let w = (area.width * 0.72).rounded()
      let h = (area.height * 0.78).rounded()
      let originX = (area.minX + (area.width - w) / 2).rounded()
      let originY = (area.minY + (area.height - h) / 2).rounded()
      return CGRect(x: originX, y: originY, width: max(0, w), height: max(0, h))
    case .part(let rect):
      guard !rect.isNull, !rect.isInfinite,
        rect.origin.x.isFinite, rect.origin.y.isFinite,
        rect.size.width.isFinite, rect.size.height.isFinite
      else {
        return CGRect(x: x[0], y: y[0], width: 0, height: 0)
      }
      let minX = clampFraction(rect.origin.x)
      let minY = clampFraction(rect.origin.y)
      let rawW = max(0, rect.size.width)
      let rawH = max(0, rect.size.height)
      let maxX = clampFraction(minX + rawW)
      let maxY = clampFraction(minY + rawH)
      let px0 = (area.minX + area.width * minX).rounded()
      let py0 = (area.minY + area.height * minY).rounded()
      let px1 = (area.minX + area.width * maxX).rounded()
      let py1 = (area.minY + area.height * maxY).rounded()
      return CGRect(x: px0, y: py0, width: max(0, px1 - px0), height: max(0, py1 - py0))
    }
  }

  /// Chooses row counts for a balanced grid with zero empty cells.
  public static func gridRowCounts(count: Int, areaSize: CGSize) -> [Int] {
    guard count > 0 else { return [] }
    if count == 1 { return [1] }
    let aspect = areaSize.height > 0 ? Double(areaSize.width / areaSize.height) : 1.6
    let isWide = aspect >= 0.9

    let rows: Int
    switch count {
    case 2: rows = isWide ? 1 : 2
    case 4: rows = 2
    case 9: rows = 3
    default:
      let targetCols = max(1, Int(ceil(sqrt(Double(count) * (isWide ? 1.3 : 0.75)))))
      let clampedCols = min(count, targetCols)
      rows = max(1, (count + clampedCols - 1) / clampedCols)
    }

    let base = count / rows
    let remainder = count % rows
    // Put the extra windows in the top rows so the bottom row spans wider without holes.
    return (0..<rows).map { index in base + (index < remainder ? 1 : 0) }
  }

  /// Computes normalized `Place` values for `count` windows following `pattern`.
  public static func patternPlaces(
    count: Int, pattern: WindowArrangement.Pattern, wide: Bool = true
  ) -> [WindowPlacement.Place] {
    guard count > 0 else { return [] }
    if count == 1 { return [.full] }

    let effectivePattern: WindowArrangement.Pattern
    switch pattern {
    case .columns:
      let maxColumns = wide ? 4 : 2
      effectivePattern = count <= maxColumns ? .columns : .grid
    case .rows:
      effectivePattern = .rows
    case .grid:
      effectivePattern = .grid
    }

    switch effectivePattern {
    case .columns:
      if count == 2 { return [.left, .right] }
      if count == 3 { return [.leftThird, .middleThird, .rightThird] }
      return (0..<count).map { index in
        let x0 = CGFloat(index) / CGFloat(count)
        let x1 = CGFloat(index + 1) / CGFloat(count)
        return .part(CGRect(x: x0, y: 0, width: x1 - x0, height: 1))
      }
    case .rows:
      if count == 2 { return [.top, .bottom] }
      return (0..<count).map { index in
        let y0 = CGFloat(index) / CGFloat(count)
        let y1 = CGFloat(index + 1) / CGFloat(count)
        return .part(CGRect(x: 0, y: y0, width: 1, height: y1 - y0))
      }
    case .grid:
      if count == 4 { return [.topLeft, .topRight, .bottomLeft, .bottomRight] }
      let rowCounts = gridRowCounts(
        count: count, areaSize: wide ? CGSize(width: 16, height: 10) : CGSize(width: 10, height: 16))
      var places: [WindowPlacement.Place] = []
      places.reserveCapacity(count)
      for (rowIndex, cols) in rowCounts.enumerated() {
        let y0 = CGFloat(rowIndex) / CGFloat(rowCounts.count)
        let y1 = CGFloat(rowIndex + 1) / CGFloat(rowCounts.count)
        for colIndex in 0..<cols {
          let x0 = CGFloat(colIndex) / CGFloat(cols)
          let x1 = CGFloat(colIndex + 1) / CGFloat(cols)
          places.append(.part(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)))
        }
      }
      return places
    }
  }

  /// Computes exact integer-rounded frames for `count` windows covering `area` with zero gaps or
  /// overlap. On a wide screen `.columns` stays side-by-side up to 4 windows and then switches to a
  /// balanced grid.
  public static func patternFrames(
    count: Int, pattern: WindowArrangement.Pattern, in area: CGRect
  ) -> [CGRect] {
    guard count > 0 else { return [] }
    if count == 1 { return [frame(for: .full, in: area)] }

    let isWide = area.width >= area.height * 1.1 || area.width >= 1000
    let effectivePattern: WindowArrangement.Pattern
    switch pattern {
    case .columns:
      effectivePattern = count <= (isWide ? 4 : 2) ? .columns : .grid
    case .rows:
      effectivePattern = .rows
    case .grid:
      effectivePattern = .grid
    }

    switch effectivePattern {
    case .columns:
      let xs = split(area.minX, length: area.width, count: count)
      let y0 = area.minY.rounded()
      let y1 = area.maxY.rounded()
      return (0..<count).map { i in
        CGRect(x: xs[i], y: y0, width: xs[i + 1] - xs[i], height: y1 - y0)
      }
    case .rows:
      let x0 = area.minX.rounded()
      let x1 = area.maxX.rounded()
      let ys = split(area.minY, length: area.height, count: count)
      return (0..<count).map { i in
        CGRect(x: x0, y: ys[i], width: x1 - x0, height: ys[i + 1] - ys[i])
      }
    case .grid:
      let rowCounts = gridRowCounts(count: count, areaSize: area.size)
      let ys = split(area.minY, length: area.height, count: rowCounts.count)
      var frames: [CGRect] = []
      frames.reserveCapacity(count)
      for (row, cols) in rowCounts.enumerated() {
        let xs = split(area.minX, length: area.width, count: cols)
        let rowY0 = ys[row]
        let rowY1 = ys[row + 1]
        for col in 0..<cols {
          frames.append(CGRect(x: xs[col], y: rowY0, width: xs[col + 1] - xs[col], height: rowY1 - rowY0))
        }
      }
      return frames
    }
  }

  /// Adjusts target frames when one or more windows have minimum sizes larger than their slot.
  /// Oversized windows keep their side; neighbours in the same row/column share the remaining space
  /// when possible. If the combined minimums exceed `area`, overlap is accepted and reported.
  public static func resolveMinimumSizes(
    targets: [CGRect], minimumSizes: [CGSize], in area: CGRect
  ) -> PlacementAdjustment {
    guard targets.count == minimumSizes.count, !targets.isEmpty else {
      return PlacementAdjustment(frames: targets, overlaps: false)
    }

    let alreadyOverlapped = hasAnyOverlap(targets)
    var frames = targets
    var overlaps = false

    // Pass 1: horizontal bands (windows sharing a row).
    let bands = horizontalBands(for: targets)
    for band in bands where band.count >= 1 {
      let sorted = band.sorted { targets[$0].minX < targets[$1].minX }
      if band.count == 1 {
        let i = sorted[0]
        let minW = clampedMin(minimumSizes[i].width, limit: area.width)
        if frames[i].width < minW {
          frames[i] = anchoredHorizontally(frames[i], width: minW, in: area)
        }
        continue
      }
      // Only redistribute width across windows whose original targets did not overlap horizontally.
      let disjoint = areHorizontallyDisjoint(sorted.map { targets[$0] })
      guard disjoint else {
        for i in sorted {
          let minW = clampedMin(minimumSizes[i].width, limit: area.width)
          if frames[i].width < minW {
            frames[i] = anchoredHorizontally(frames[i], width: minW, in: area)
          }
        }
        continue
      }
      let bandMinX = sorted.map { targets[$0].minX }.min()!.rounded()
      let bandMaxX = sorted.map { targets[$0].maxX }.max()!.rounded()
      let available = max(0, bandMaxX - bandMinX)
      let mins = sorted.map { clampedMin(minimumSizes[$0].width, limit: area.width) }
      let desired = sorted.map { targets[$0].width }

      if mins.reduce(0, +) <= available + 0.5 {
        if zip(desired, mins).contains(where: { $0.0 < $0.1 - 0.5 }) {
          let widths = distribute(total: available, desired: desired, minimums: mins)
          var cursor = bandMinX
          for (offset, i) in sorted.enumerated() {
            let next = offset == sorted.count - 1 ? bandMaxX : (cursor + widths[offset]).rounded()
            frames[i] = CGRect(
              x: cursor, y: frames[i].minY, width: max(0, next - cursor), height: frames[i].height)
            cursor = next
          }
        }
      } else {
        overlaps = true
        for (offset, i) in sorted.enumerated() {
          let w = max(desired[offset], mins[offset])
          frames[i] = anchoredHorizontally(frames[i], width: min(w, area.width), in: area)
        }
      }
    }

    // Pass 2: vertical stacks (windows sharing a column).
    let columns = verticalColumns(for: targets)
    for column in columns where column.count >= 1 {
      let sorted = column.sorted { targets[$0].minY < targets[$1].minY }
      if column.count == 1 {
        let i = sorted[0]
        let minH = clampedMin(minimumSizes[i].height, limit: area.height)
        if frames[i].height < minH {
          frames[i] = anchoredVertically(frames[i], height: minH, in: area)
        }
        continue
      }
      let disjoint = areVerticallyDisjoint(sorted.map { targets[$0] })
      guard disjoint else {
        for i in sorted {
          let minH = clampedMin(minimumSizes[i].height, limit: area.height)
          if frames[i].height < minH {
            frames[i] = anchoredVertically(frames[i], height: minH, in: area)
          }
        }
        continue
      }
      let colMinY = sorted.map { targets[$0].minY }.min()!.rounded()
      let colMaxY = sorted.map { targets[$0].maxY }.max()!.rounded()
      let available = max(0, colMaxY - colMinY)
      let mins = sorted.map { clampedMin(minimumSizes[$0].height, limit: area.height) }
      let desired = sorted.map { frames[$0].height }

      if mins.reduce(0, +) <= available + 0.5 {
        if zip(desired, mins).contains(where: { $0.0 < $0.1 - 0.5 }) {
          let heights = distribute(total: available, desired: desired, minimums: mins)
          var cursor = colMinY
          for (offset, i) in sorted.enumerated() {
            let next = offset == sorted.count - 1 ? colMaxY : (cursor + heights[offset]).rounded()
            frames[i] = CGRect(
              x: frames[i].minX, y: cursor, width: frames[i].width, height: max(0, next - cursor))
            cursor = next
          }
        }
      } else {
        overlaps = true
        for (offset, i) in sorted.enumerated() {
          let h = max(desired[offset], mins[offset])
          frames[i] = anchoredVertically(frames[i], height: min(h, area.height), in: area)
        }
      }
    }

    let finalOverlap = !alreadyOverlapped && (overlaps || hasAnyOverlap(frames))
    return PlacementAdjustment(frames: frames, overlaps: finalOverlap)
  }

  /// True when an actual window frame matches its target within `tolerance` points per edge/size.
  public static func matches(_ actual: CGRect, _ target: CGRect, tolerance: CGFloat = 12) -> Bool {
    abs(actual.minX - target.minX) <= tolerance
      && abs(actual.minY - target.minY) <= tolerance
      && abs(actual.width - target.width) <= tolerance
      && abs(actual.height - target.height) <= tolerance
  }

  /// Converts an `NSScreen.visibleFrame` (bottom-left origin) into Accessibility coordinates
  /// (top-left origin of the primary screen).
  public static func areaRect(fromVisibleFrame visibleFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(
      x: visibleFrame.minX,
      y: primaryHeight - visibleFrame.maxY,
      width: visibleFrame.width,
      height: visibleFrame.height
    )
  }

  // MARK: - Private helpers

  private static func clampFraction(_ value: CGFloat) -> CGFloat {
    guard value.isFinite else { return 0 }
    return min(1, max(0, value))
  }

  private static func clampedMin(_ value: CGFloat, limit: CGFloat) -> CGFloat {
    guard value.isFinite, value > 0 else { return 0 }
    return min(value.rounded(), max(0, limit.rounded()))
  }

  private static func hasAnyOverlap(_ rects: [CGRect]) -> Bool {
    guard rects.count > 1 else { return false }
    for i in 0..<rects.count {
      for j in (i + 1)..<rects.count {
        let intersection = rects[i].intersection(rects[j])
        if !intersection.isNull && intersection.width > 1 && intersection.height > 1 {
          return true
        }
      }
    }
    return false
  }

  private static func areHorizontallyDisjoint(_ sortedRects: [CGRect]) -> Bool {
    for i in 1..<sortedRects.count {
      if sortedRects[i].minX < sortedRects[i - 1].maxX - 2 { return false }
    }
    return true
  }

  private static func areVerticallyDisjoint(_ sortedRects: [CGRect]) -> Bool {
    for i in 1..<sortedRects.count {
      if sortedRects[i].minY < sortedRects[i - 1].maxY - 2 { return false }
    }
    return true
  }

  /// Groups indices whose vertical spans overlap by more than 10% of the shorter frame.
  private static func horizontalBands(for rects: [CGRect]) -> [[Int]] {
    var groups: [[Int]] = []
    for index in rects.indices {
      let rect = rects[index]
      if let groupIndex = groups.firstIndex(where: { group in
        group.contains { other in
          let otherRect = rects[other]
          let overlap = min(rect.maxY, otherRect.maxY) - max(rect.minY, otherRect.minY)
          let shorter = min(rect.height, otherRect.height)
          return shorter > 0 && overlap > shorter * 0.1
        }
      }) {
        groups[groupIndex].append(index)
      } else {
        groups.append([index])
      }
    }
    return groups
  }

  /// Groups indices whose horizontal spans overlap by more than 10% of the narrower frame.
  private static func verticalColumns(for rects: [CGRect]) -> [[Int]] {
    var groups: [[Int]] = []
    for index in rects.indices {
      let rect = rects[index]
      if let groupIndex = groups.firstIndex(where: { group in
        group.contains { other in
          let otherRect = rects[other]
          let overlap = min(rect.maxX, otherRect.maxX) - max(rect.minX, otherRect.minX)
          let narrower = min(rect.width, otherRect.width)
          return narrower > 0 && overlap > narrower * 0.1
        }
      }) {
        groups[groupIndex].append(index)
      } else {
        groups.append([index])
      }
    }
    return groups
  }

  /// Water-filling distribution: locks items whose minimum exceeds their proportional share.
  private static func distribute(
    total: CGFloat, desired: [CGFloat], minimums: [CGFloat]
  ) -> [CGFloat] {
    var locked = Array(repeating: false, count: desired.count)
    var result = desired

    while true {
      var remaining = total
      var unlockedDesiredSum: CGFloat = 0
      for i in desired.indices {
        if locked[i] {
          remaining -= minimums[i]
          result[i] = minimums[i]
        } else {
          unlockedDesiredSum += max(1, desired[i])
        }
      }
      var newlyLocked = false
      for i in desired.indices where !locked[i] {
        let share = unlockedDesiredSum > 0
          ? remaining * max(1, desired[i]) / unlockedDesiredSum
          : remaining / CGFloat(desired.count)
        if share < minimums[i] - 0.01 {
          locked[i] = true
          result[i] = minimums[i]
          newlyLocked = true
        } else {
          result[i] = share
        }
      }
      if !newlyLocked { break }
    }
    var rounded = result.map { $0.rounded() }
    var diff = Int((total.rounded() - rounded.reduce(0, +)).rounded())
    if diff != 0 {
      // Absorb rounding residuals on unlocked slots first so minimum sizes stay intact.
      let candidates = desired.indices.filter { !locked[$0] } + desired.indices.filter { locked[$0] }
      var cursor = 0
      while diff != 0, !candidates.isEmpty {
        let i = candidates[cursor % candidates.count]
        if diff > 0 {
          rounded[i] += 1
          diff -= 1
        } else if rounded[i] > minimums[i] {
          rounded[i] -= 1
          diff += 1
        } else if cursor >= candidates.count {
          break
        }
        cursor += 1
      }
    }
    return rounded
  }

  private static func anchoredHorizontally(_ rect: CGRect, width: CGFloat, in area: CGRect) -> CGRect {
    let touchesLeft = abs(rect.minX - area.minX) <= 2
    let touchesRight = abs(rect.maxX - area.maxX) <= 2
    let x: CGFloat
    if touchesLeft && !touchesRight {
      x = area.minX
    } else if touchesRight && !touchesLeft {
      x = area.maxX - width
    } else {
      x = min(max(rect.midX - width / 2, area.minX), area.maxX - width)
    }
    return CGRect(x: x.rounded(), y: rect.minY, width: width.rounded(), height: rect.height)
  }

  private static func anchoredVertically(_ rect: CGRect, height: CGFloat, in area: CGRect) -> CGRect {
    let touchesTop = abs(rect.minY - area.minY) <= 2
    let touchesBottom = abs(rect.maxY - area.maxY) <= 2
    let y: CGFloat
    if touchesTop && !touchesBottom {
      y = area.minY
    } else if touchesBottom && !touchesTop {
      y = area.maxY - height
    } else {
      y = min(max(rect.midY - height / 2, area.minY), area.maxY - height)
    }
    return CGRect(x: rect.minX, y: y.rounded(), width: rect.width, height: height.rounded())
  }
}
