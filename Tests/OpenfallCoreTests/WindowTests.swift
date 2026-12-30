import CoreGraphics
import Foundation
import OpenfallCore

struct WindowTests {
  func all() {
    halvesAndQuartersHaveNoGapsOrOverlap()
    thirdsCoverOddWidthsExactly()
    centerAndPartClampCorrectly()
    patternsCoverScreenWithoutHoles()
    minimumSizesShiftNeighboursAndReportOverlap()
    areaRectConvertsCoordinates()
    parsesWindowAndDrawingOrders()
    rejectsTrapSentences()
  }

  // MARK: - WindowPlaces

  private func halvesAndQuartersHaveNoGapsOrOverlap() {
    let area = CGRect(x: 0, y: 25, width: 1441, height: 875)
    let left = WindowPlaces.frame(for: .left, in: area)
    let right = WindowPlaces.frame(for: .right, in: area)
    expect(left.minX == area.minX, "left touches minX")
    expect(left.maxX == right.minX, "halves meet exactly without gap or overlap")
    expect(right.maxX == area.maxX, "right touches maxX")
    expect(left.width + right.width == area.width, "halves sum to full width")

    let top = WindowPlaces.frame(for: .top, in: area)
    let bottom = WindowPlaces.frame(for: .bottom, in: area)
    expect(top.minY == area.minY && top.maxY == bottom.minY && bottom.maxY == area.maxY)
    expect(top.height + bottom.height == area.height)

    let tl = WindowPlaces.frame(for: .topLeft, in: area)
    let tr = WindowPlaces.frame(for: .topRight, in: area)
    let bl = WindowPlaces.frame(for: .bottomLeft, in: area)
    let br = WindowPlaces.frame(for: .bottomRight, in: area)
    expect(tl.maxX == tr.minX && bl.maxX == br.minX)
    expect(tl.maxY == bl.minY && tr.maxY == br.minY)
    expect(tl.height == tr.height && bl.height == br.height)
    expect(tl.width == bl.width && tr.width == br.width)
    let quarterArea = (tl.width * tl.height) + (tr.width * tr.height)
      + (bl.width * bl.height) + (br.width * br.height)
    expect(quarterArea == area.width * area.height, "quarters cover exact area")
  }

  private func thirdsCoverOddWidthsExactly() {
    for width in [1000, 1001, 1002, 1440, 1441, 1728, 1920, 2560] {
      let area = CGRect(x: 10, y: 24, width: CGFloat(width), height: 900)
      let a = WindowPlaces.frame(for: .leftThird, in: area)
      let b = WindowPlaces.frame(for: .middleThird, in: area)
      let c = WindowPlaces.frame(for: .rightThird, in: area)
      expect(a.minX == area.minX, "third A starts at minX for width \(width)")
      expect(a.maxX == b.minX, "third A meets B for width \(width)")
      expect(b.maxX == c.minX, "third B meets C for width \(width)")
      expect(c.maxX == area.maxX, "third C ends at maxX for width \(width)")
      expect(a.width + b.width + c.width == area.width, "thirds sum exactly for width \(width)")
      expect(abs(a.width - b.width) <= 1 && abs(b.width - c.width) <= 1, "thirds stay balanced")
    }
  }

  private func centerAndPartClampCorrectly() {
    let area = CGRect(x: 0, y: 25, width: 1200, height: 800)
    let center = WindowPlaces.frame(for: .center, in: area)
    expect(area.contains(center), "center fits in area")
    expect(abs(center.midX - area.midX) <= 1, "center horizontally centered")
    expect(abs(center.midY - area.midY) <= 1, "center vertically centered")

    let full = WindowPlaces.frame(for: .full, in: area)
    expect(full == area, "full matches visible area")

    let part = WindowPlaces.frame(
      for: .part(CGRect(x: -0.2, y: 0.25, width: 1.5, height: 0.5)), in: area)
    expect(part.minX == area.minX && part.maxX == area.maxX, "part clamped horizontally")
    expect(part.minY == 225 && part.maxY == 625, "part positioned inside area")

    let nanPart = WindowPlaces.frame(
      for: .part(CGRect(x: CGFloat.nan, y: CGFloat.infinity, width: CGFloat.nan, height: CGFloat(-1))), in: area)
    expect(nanPart.width == 0 && nanPart.height == 0, "non-finite part stays safe")
  }

  private func patternsCoverScreenWithoutHoles() {
    let wide = CGRect(x: 0, y: 25, width: 1441, height: 875)
    let narrow = CGRect(x: 0, y: 25, width: 700, height: 1000)

    expect(WindowPlaces.patternFrames(count: 0, pattern: .grid, in: wide).isEmpty)
    expect(WindowPlaces.patternFrames(count: 1, pattern: .columns, in: wide) == [wide])

    for count in 2...4 {
      let cols = WindowPlaces.patternFrames(count: count, pattern: .columns, in: wide)
      expect(cols.count == count)
      expect(cols.allSatisfy { $0.height == wide.height }, "\(count) columns span full height")
      assertExactCover(cols, of: wide, label: "wide columns \(count)")
    }

    // 5+ columns on a wide screen become a balanced grid so windows stay usable.
    let fiveCols = WindowPlaces.patternFrames(count: 5, pattern: .columns, in: wide)
    expect(fiveCols.count == 5)
    expect(Set(fiveCols.map(\.minY)).count == 2, "5 columns become 2 rows")
    assertExactCover(fiveCols, of: wide, label: "wide columns 5->grid")

    // Narrow screen wraps columns at 3+.
    let threeNarrow = WindowPlaces.patternFrames(count: 3, pattern: .columns, in: narrow)
    expect(Set(threeNarrow.map(\.minY)).count == 2, "3 columns wrap on narrow screen")
    assertExactCover(threeNarrow, of: narrow, label: "narrow columns 3->grid")

    for count in 1...9 {
      assertExactCover(
        WindowPlaces.patternFrames(count: count, pattern: .rows, in: wide),
        of: wide, label: "rows \(count)")
      assertExactCover(
        WindowPlaces.patternFrames(count: count, pattern: .grid, in: wide),
        of: wide, label: "grid \(count)")
    }

    let fourGrid = WindowPlaces.patternFrames(count: 4, pattern: .grid, in: wide)
    expect(Set(fourGrid.map(\.minY)).count == 2 && Set(fourGrid.map(\.minX)).count == 2)
  }

  private func assertExactCover(_ frames: [CGRect], of area: CGRect, label: String) {
    var totalArea: CGFloat = 0
    for i in 0..<frames.count {
      expect(area.contains(frames[i]), "\(label): frame \(i) inside area")
      totalArea += frames[i].width * frames[i].height
      for j in (i + 1)..<frames.count {
        let overlap = frames[i].intersection(frames[j])
        let hasOverlap = !overlap.isNull && overlap.width > 0 && overlap.height > 0
        expect(!hasOverlap, "\(label): frames \(i) and \(j) do not overlap")
      }
    }
    expect(totalArea == area.width * area.height, "\(label): exact area covered with zero gaps")
  }

  private func minimumSizesShiftNeighboursAndReportOverlap() {
    let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let halves = [
      WindowPlaces.frame(for: .left, in: area),
      WindowPlaces.frame(for: .right, in: area),
    ]

    // Left window needs 800pt; right window fits in the remaining 400pt.
    let fit = WindowPlaces.resolveMinimumSizes(
      targets: halves,
      minimumSizes: [CGSize(width: 800, height: 400), CGSize(width: 300, height: 300)],
      in: area)
    expect(!fit.overlaps, "fits without overlap")
    expect(fit.frames[0].minX == 0 && fit.frames[0].width == 800, "left keeps its edge and min width")
    expect(fit.frames[1].minX == 800 && fit.frames[1].width == 400, "right shares the rest")

    // Right window needs 750pt; left window shrinks to 450pt.
    let rightFit = WindowPlaces.resolveMinimumSizes(
      targets: halves,
      minimumSizes: [CGSize(width: 400, height: 300), CGSize(width: 750, height: 300)],
      in: area)
    expect(!rightFit.overlaps, "right min fits without overlap")
    expect(rightFit.frames[0].width == 450 && rightFit.frames[1].maxX == 1200 && rightFit.frames[1].width == 750)

    // Both windows need 700pt (1400 > 1200): accept overlap and keep their sides.
    let tight = WindowPlaces.resolveMinimumSizes(
      targets: halves,
      minimumSizes: [CGSize(width: 700, height: 300), CGSize(width: 700, height: 300)],
      in: area)
    expect(tight.overlaps, "reports overlap when minimums cannot fit")
    expect(tight.frames[0].minX == 0 && tight.frames[0].width == 700, "left keeps left side")
    expect(tight.frames[1].maxX == 1200 && tight.frames[1].width == 700, "right keeps right side")

    // Three windows: middle needs 600pt; sides share 600pt (300 each).
    let thirds = WindowPlaces.patternFrames(count: 3, pattern: .columns, in: area)
    let midFit = WindowPlaces.resolveMinimumSizes(
      targets: thirds,
      minimumSizes: [CGSize(width: 200, height: 0), CGSize(width: 600, height: 0), CGSize(width: 200, height: 0)],
      in: area)
    expect(!midFit.overlaps, "three windows adjust without overlap")
    expect(midFit.frames[0].width == 300 && midFit.frames[1].width == 600 && midFit.frames[2].width == 300)
    expect(midFit.frames[0].maxX == midFit.frames[1].minX && midFit.frames[1].maxX == midFit.frames[2].minX)

    // Odd total width preserves minimum width exactly without rounding below it.
    let oddArea = CGRect(x: 0, y: 0, width: 1201, height: 800)
    let oddThirds = WindowPlaces.patternFrames(count: 3, pattern: .columns, in: oddArea)
    let oddFit = WindowPlaces.resolveMinimumSizes(
      targets: oddThirds,
      minimumSizes: [CGSize(width: 200, height: 0), CGSize(width: 601, height: 0), CGSize(width: 200, height: 0)],
      in: oddArea)
    expect(!oddFit.overlaps)
    expect(oddFit.frames[1].width == 601, "locked middle keeps exact minimum width")
    expect(oddFit.frames.map(\.width).reduce(0, +) == 1201, "odd widths sum exactly")
  }

  private func areaRectConvertsCoordinates() {
    let primaryHeight: CGFloat = 982
    let visible = CGRect(x: 0, y: 72, width: 1512, height: 873)
    let ax = WindowPlaces.areaRect(fromVisibleFrame: visible, primaryHeight: primaryHeight)
    expect(ax == CGRect(x: 0, y: 37, width: 1512, height: 873))
  }

  // MARK: - ScreenOrder

  private func resolveApp(_ raw: String) -> String? {
    let catalog: [String: String] = [
      "notes": "Notes",
      "safari": "Safari",
      "calendar": "Calendar",
      "mail": "Mail",
      "music": "Music",
      "brave": "Brave Browser",
      "brave browser": "Brave Browser",
      "finder": "Finder",
      "preview": "Preview",
      "terminal": "Terminal",
    ]
    return catalog[raw.lowercased().trimmingCharacters(in: .whitespaces)]
  }

  private func parse(_ text: String, hasUndo: Bool = false, hasDrawing: Bool = false) -> ScreenOrder? {
    ScreenOrder.parse(text, hasUndo: hasUndo, hasDrawing: hasDrawing, resolve: resolveApp)
  }

  private func parsesWindowAndDrawingOrders() {
    expect(
      parse("Notes left and Safari right")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ])))
    expect(
      parse("Could you please put Notes on the left and Safari on the right?")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ])))
    expect(
      parse("put Notes, Safari and Calendar side by side")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .leftThird),
          WindowPlacement(app: "Safari", place: .middleThird),
          WindowPlacement(app: "Calendar", place: .rightThird),
        ])))
    expect(
      parse("put Notes on the left, Safari in the middle, and Calendar on the right")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .leftThird),
          WindowPlacement(app: "Safari", place: .middleThird),
          WindowPlacement(app: "Calendar", place: .rightThird),
        ])))
    expect(
      parse("Notes left, Safari center, Calendar right")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .leftThird),
          WindowPlacement(app: "Safari", place: .middleThird),
          WindowPlacement(app: "Calendar", place: .rightThird),
        ])))
    expect(
      parse("arrange Notes and Mail in rows")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .top),
          WindowPlacement(app: "Mail", place: .bottom),
        ])))
    expect(
      parse("put Notes, Safari, Calendar and Mail in a grid")
        == .arrange(.these([
          WindowPlacement(app: "Notes", place: .topLeft),
          WindowPlacement(app: "Safari", place: .topRight),
          WindowPlacement(app: "Calendar", place: .bottomLeft),
          WindowPlacement(app: "Mail", place: .bottomRight),
        ])))
    expect(
      parse("Safari left and Safari right")
        == .arrange(.these([
          WindowPlacement(app: "Safari", place: .left),
          WindowPlacement(app: "Safari", place: .right),
        ])))
    expect(
      parse("Brave top left, Finder bottom left, Preview right")
        == .arrange(.these([
          WindowPlacement(app: "Brave Browser", place: .topLeft),
          WindowPlacement(app: "Finder", place: .bottomLeft),
          WindowPlacement(app: "Preview", place: .right),
        ])))
    expect(parse("tile all windows") == .arrange(.all(.grid)))
    expect(parse("put all windows side by side") == .arrange(.all(.columns)))
    expect(parse("stack all open windows") == .arrange(.all(.rows)))
    expect(parse("arrange all windows in rows") == .arrange(.all(.rows)))
    expect(parse("organise all my windows in a grid") == .arrange(.all(.grid)))
    expect(parse("put my windows in the grid") == .arrange(.all(.grid)))
    expect(parse("tile all") == .arrange(.all(.grid)))

    expect(parse("make this window full size") == .arrange(.these([WindowPlacement(app: nil, place: .full)])))
    expect(parse("make this full size") == .arrange(.these([WindowPlacement(app: nil, place: .full)])))
    expect(parse("maximise this window") == .arrange(.these([WindowPlacement(app: nil, place: .full)])))
    expect(parse("move this to the right half") == .arrange(.these([WindowPlacement(app: nil, place: .right)])))
    expect(parse("put it in the top left corner") == .arrange(.these([WindowPlacement(app: nil, place: .topLeft)])))
    expect(parse("move it to the left of the screen") == .arrange(.these([WindowPlacement(app: nil, place: .left)])))
    expect(parse("snap this window to the top right corner") == .arrange(.these([WindowPlacement(app: nil, place: .topRight)])))
    expect(parse("centre this window") == .arrange(.these([WindowPlacement(app: nil, place: .center)])))
    expect(parse("put Safari on the left third") == .arrange(.these([WindowPlacement(app: "Safari", place: .leftThird)])))
    expect(parse("make Mail full size") == .arrange(.these([WindowPlacement(app: "Mail", place: .full)])))

    expect(parse("put the windows back", hasUndo: true) == .undoArrange)
    expect(parse("restore my windows", hasUndo: true) == .undoArrange)
    expect(parse("undo the window arrangement", hasUndo: true) == .undoArrange)
    expect(parse("restore windows", hasUndo: true) == .undoArrange)

    expect(parse("clear the drawing", hasDrawing: true) == .clearDrawing)
    expect(parse("please clear the sketch.", hasDrawing: true) == .clearDrawing)
    expect(parse("erase all drawings", hasDrawing: true) == .clearDrawing)
    expect(parse("undo the drawing", hasDrawing: true) == .undoDrawing)
    expect(parse("undo last sketch", hasDrawing: true) == .undoDrawing)
    expect(parse("remove the last drawing", hasDrawing: true) == .undoDrawing)
  }

  private func rejectsTrapSentences() {
    let traps = [
      // Required traps from brief and review
      "Move the file left",
      "write notes on the left",
      "side by side comparison of phones",
      "center the text",
      "put the title on top",
      "move it to the bottom",
      "keep Notes on top",
      "center this",
      "center it",
      "move this to the left",
      "put it on top",
      "align it right",
      "arrange everything",
      "organize all",
      "arrange all",
      // Undo/clear require active state (default false here)
      "restore windows",
      "put the windows back",
      "clear the drawing",
      "remove sketch",
      "undo the drawing",
      // Extra words / mixed actions
      "Notes left and Safari right and open Mail",
      "put Notes on the left and search for cats",
      "clear the drawing and open Notes",
      "put the windows back and minimize Safari",
      // Unknown nouns / apps
      "put apples and oranges side by side",
      "Notes left and groceries right",
      "put the document on the left",
      "move the tab to the right",
      "take notes on the left",
      "make the button full size",
      "arrange my files in a grid",
      "tile the bathroom",
      "put the book back",
      "clear the downloads",
      // Belongs to QuickCommand, not ScreenOrder
      "full screen",
      "go full screen",
      "exit full screen",
      "undo",
      "undo last change",
      // Belongs to model (drawing creation, questions, negation)
      "draw a house",
      "sketch three boxes on the left",
      "don't put Notes left",
      "don't clear the drawing",
      "is Safari on the left?",
      "this right",
      "notes",
      "",
    ]
    for sentence in traps {
      expect(parse(sentence) == nil, "Expected nil for trap: \(sentence)")
    }
    // Ambiguous bare "layout" phrases stay nil even when we have an undo snapshot.
    for layoutPhrase in ["undo layout", "restore layout", "reset layout", "restore the layout"] {
      expect(parse(layoutPhrase, hasUndo: true) == nil, "Expected nil even with hasUndo: \(layoutPhrase)")
    }
  }
}
