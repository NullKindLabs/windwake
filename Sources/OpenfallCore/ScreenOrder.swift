import Foundation

/// A plain spoken or typed order that places windows or manages the screen drawing without asking
/// a model. Every word must be understood; anything ambiguous or extra returns nil.
public enum ScreenOrder: Equatable, Sendable {
  case arrange(WindowArrangement)
  case undoArrange
  case clearDrawing
  case undoDrawing
  case number(NumberOrder)
  case fact(FactOrder)

  /// Parses `text` using `resolve` to map spoken app names to installed app names.
  /// Returns nil whenever any word is not part of a known window or drawing order.
  /// Undo and clear orders only match when we actually have something to undo or clear, and numbers
  /// only up to `numbers`, which is how many are on screen.
  public static func parse(
    _ text: String,
    hasUndo: Bool = false,
    hasDrawing: Bool = false,
    numbers: Int = 0,
    resolve: (String) -> String?
  ) -> ScreenOrder? {
    if let order = FactOrder(text) { return .fact(order) }
    guard text.count <= 200, !text.contains(where: \.isNewline) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let lowerOriginal = trimmed.lowercased().replacingOccurrences(of: "’", with: "'")
    let isPoliteQuestion =
      lowerOriginal.hasPrefix("can you ")
      || lowerOriginal.hasPrefix("could you ")
      || lowerOriginal.hasPrefix("would you ")
    if trimmed.contains("?") && !isPoliteQuestion { return nil }

    // Reject negated orders so "don't clear the drawing" never acts.
    let rawWords = lowerOriginal.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    if rawWords.contains(where: { negationWords.contains($0) || $0.hasSuffix("n't") }) {
      return nil
    }

    var body = lowerOriginal
    while let last = body.last, ".!?".contains(last) {
      body.removeLast()
      body = body.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    body = stripPolite(body)
    guard !body.isEmpty else { return nil }

    let collapsed = collapseSpaces(body)

    if clearDrawingPhrases.contains(collapsed) { return hasDrawing ? .clearDrawing : nil }
    if undoDrawingPhrases.contains(collapsed) { return hasDrawing ? .undoDrawing : nil }
    if undoArrangePhrases.contains(collapsed) { return hasUndo ? .undoArrange : nil }
    if let order = NumberOrder.parse(collapsed, shown: numbers) { return .number(order) }

    if let allPattern = parseAllWindows(collapsed) {
      return .arrange(.all(allPattern))
    }

    if let group = parseAppGroupPattern(collapsed, resolve: resolve) {
      return .arrange(.these(group))
    }

    if let soloFull = parseStandaloneFullSize(collapsed, resolve: resolve) {
      return .arrange(.these([soloFull]))
    }

    if let placements = parsePlacementClauses(body, resolve: resolve) {
      return .arrange(.these(placements))
    }

    return nil
  }

  // MARK: - Word lists

  private static let negationWords: Set<String> = [
    "no", "not", "never", "none", "nothing", "neither", "nor",
    "dont", "cannot", "cant", "wont", "wouldnt", "couldnt", "shouldnt",
    "didnt", "doesnt", "isnt", "arent", "wasnt", "werent", "aint",
    "without", "stop", "avoid", "skip", "cancel", "except", "instead",
  ]

  private static let clearDrawingPhrases: Set<String> = [
    "clear drawing", "clear the drawing", "clear drawings", "clear the drawings",
    "clear all drawings", "clear all the drawings",
    "clear sketch", "clear the sketch", "clear sketches", "clear the sketches",
    "clear screen drawing", "clear the screen drawing",
    "erase drawing", "erase the drawing", "erase drawings", "erase the drawings",
    "erase sketch", "erase the sketch", "erase all drawings",
    "remove drawing", "remove the drawing", "remove drawings", "remove the drawings",
    "remove sketch", "remove the sketch", "remove all drawings",
  ]

  private static let undoDrawingPhrases: Set<String> = [
    "undo drawing", "undo the drawing", "undo last drawing", "undo the last drawing",
    "undo sketch", "undo the sketch", "undo last sketch", "undo the last sketch",
    "remove last drawing", "remove the last drawing",
    "remove last sketch", "remove the last sketch",
    "erase last drawing", "erase the last drawing",
    "erase last sketch", "erase the last sketch",
  ]

  private static let undoArrangePhrases: Set<String> = [
    "put windows back", "put the windows back", "put my windows back",
    "move windows back", "move the windows back", "move my windows back",
    "restore windows", "restore the windows", "restore my windows",
    "restore window layout", "restore the window layout",
    "undo arrangement", "undo the arrangement",
    "undo window arrangement", "undo the window arrangement",
    "undo window layout", "undo the window layout",
    "reset windows", "reset the windows", "reset window layout", "reset the window layout",
  ]

  private static let allVerbs = [
    "tile", "arrange", "organize", "organise", "lay out", "layout", "spread out", "spread",
    "put", "place", "stack", "line up",
  ]

  private static let allTargets: Set<String> = [
    "all windows", "all the windows", "all my windows",
    "all open windows", "all the open windows", "all my open windows",
    "every window", "every open window",
    "the windows", "my windows", "open windows", "windows",
  ]

  private static let placementVerbs = [
    "put", "place", "move", "snap", "resize", "make", "send", "dock",
    "align", "position", "arrange", "tile", "set",
  ]

  private static let frontWindowTargets: Set<String> = [
    "this window", "the current window", "current window",
    "the active window", "active window",
    "the front window", "front window", "frontmost window",
    "this app", "the window", "my window", "window",
    "this", "it",
  ]

  private static let barePronouns: Set<String> = ["this", "it"]

  private static let connectors = [
    "on the ", "to the ", "in the ", "into the ", "at the ",
    "covering the ", "filling the ", "taking the ", "taking up the ",
    "on ", "to ", "in ", "into ", "at ", "covering ", "filling ", "taking ", "as ",
  ]

  private static let patternSuffixes: [(phrase: String, pattern: WindowArrangement.Pattern)] = [
    ("side by side", .columns),
    ("next to each other", .columns),
    ("into columns", .columns),
    ("in columns", .columns),
    ("as columns", .columns),
    ("horizontally", .columns),
    ("columns", .columns),
    ("one above the other", .rows),
    ("stacked vertically", .rows),
    ("top to bottom", .rows),
    ("into rows", .rows),
    ("in rows", .rows),
    ("as rows", .rows),
    ("vertically", .rows),
    ("stacked", .rows),
    ("rows", .rows),
    ("into a grid", .grid),
    ("in a grid", .grid),
    ("in the grid", .grid),
    ("as a grid", .grid),
    ("evenly", .grid),
    ("grid", .grid),
  ]

  private static let sortedPlacePhrases: [(key: String, value: WindowPlacement.Place)] =
    placePhrases.sorted { $0.key.count > $1.key.count }

  private static let placePhrases: [String: WindowPlacement.Place] = [
    // Halves
    "left": .left, "left half": .left, "left side": .left, "half left": .left,
    "left of screen": .left, "left of the screen": .left, "left screen": .left,
    "right": .right, "right half": .right, "right side": .right, "half right": .right,
    "right of screen": .right, "right of the screen": .right, "right screen": .right,
    "top": .top, "top half": .top, "upper half": .top, "top side": .top,
    "bottom": .bottom, "bottom half": .bottom, "lower half": .bottom, "bottom side": .bottom,
    // Quarters / corners
    "top left": .topLeft, "top-left": .topLeft, "upper left": .topLeft,
    "top left corner": .topLeft, "upper left corner": .topLeft,
    "top left quarter": .topLeft, "upper left quarter": .topLeft,
    "top right": .topRight, "top-right": .topRight, "upper right": .topRight,
    "top right corner": .topRight, "upper right corner": .topRight,
    "top right quarter": .topRight, "upper right quarter": .topRight,
    "bottom left": .bottomLeft, "bottom-left": .bottomLeft, "lower left": .bottomLeft,
    "bottom left corner": .bottomLeft, "lower left corner": .bottomLeft,
    "bottom left quarter": .bottomLeft, "lower left quarter": .bottomLeft,
    "bottom right": .bottomRight, "bottom-right": .bottomRight, "lower right": .bottomRight,
    "bottom right corner": .bottomRight, "lower right corner": .bottomRight,
    "bottom right quarter": .bottomRight, "lower right quarter": .bottomRight,
    // Thirds
    "left third": .leftThird, "first third": .leftThird, "left 1/3": .leftThird,
    "far left": .leftThird,
    "middle third": .middleThird, "center third": .middleThird, "centre third": .middleThird,
    "second third": .middleThird, "middle 1/3": .middleThird,
    "right third": .rightThird, "last third": .rightThird, "third third": .rightThird,
    "right 1/3": .rightThird, "far right": .rightThird,
    // Center
    "center": .center, "centre": .center, "centered": .center, "centred": .center,
    "middle": .center,
    "center of screen": .center, "center of the screen": .center,
    "centre of screen": .center, "centre of the screen": .center,
    "middle of screen": .center, "middle of the screen": .center,
    // Full size (distinct from QuickCommand's native "full screen")
    "full size": .full, "full-size": .full, "full window": .full,
    "maximized": .full, "maximised": .full,
    "whole screen": .full, "entire screen": .full,
    "full width and height": .full, "fill screen": .full, "fill the screen": .full,
  ]

  // MARK: - Parsing stages

  private static func parseAllWindows(_ text: String) -> WindowArrangement.Pattern? {
    var rest = text
    var matchedVerb: String?
    for verb in allVerbs where rest.hasPrefix(verb + " ") {
      matchedVerb = verb
      rest = String(rest.dropFirst(verb.count + 1))
      break
    }
    guard let verb = matchedVerb else { return nil }

    // Bare "tile all" only; other verbs must name windows.
    if rest == "all" {
      return verb == "tile" ? .grid : nil
    }

    if allTargets.contains(rest) {
      if verb == "stack" { return .rows }
      if verb == "put" || verb == "place" { return nil }
      return .grid
    }

    for entry in patternSuffixes where rest.hasSuffix(" " + entry.phrase) {
      let targetPart = String(rest.dropLast(entry.phrase.count + 1))
      if allTargets.contains(targetPart) {
        return entry.pattern
      }
    }
    return nil
  }

  private static func parseAppGroupPattern(
    _ text: String, resolve: (String) -> String?
  ) -> [WindowPlacement]? {
    let groupVerbs = [
      "put", "place", "arrange", "tile", "show", "lay out", "layout",
      "move", "line up", "stack",
    ]
    var rest = text
    for verb in groupVerbs where rest.hasPrefix(verb + " ") {
      rest = String(rest.dropFirst(verb.count + 1))
      break
    }

    var matchedPattern: WindowArrangement.Pattern?
    var listText = ""
    for entry in patternSuffixes where rest.hasSuffix(" " + entry.phrase) {
      matchedPattern = entry.pattern
      listText = String(rest.dropLast(entry.phrase.count + 1))
      break
    }
    guard let pattern = matchedPattern, !listText.isEmpty else { return nil }

    let rawItems = splitAppList(listText)
    guard rawItems.count >= 2 else { return nil }

    var apps: [String] = []
    apps.reserveCapacity(rawItems.count)
    for item in rawItems {
      let cleaned = stripLeadingArticle(item)
      guard !cleaned.isEmpty, let resolved = resolve(cleaned) else { return nil }
      apps.append(resolved)
    }

    let places = WindowPlaces.patternPlaces(count: apps.count, pattern: pattern)
    guard places.count == apps.count else { return nil }
    return zip(apps, places).map { WindowPlacement(app: $0.0, place: $0.1) }
  }

  private static func parseStandaloneFullSize(
    _ text: String, resolve: (String) -> String?
  ) -> WindowPlacement? {
    let soloFullFront: Set<String> = [
      "maximize", "maximise", "maximize window", "maximise window",
      "maximize this window", "maximise this window",
      "maximize the window", "maximise the window",
      "maximize this", "maximise this", "maximize it", "maximise it",
      "fill screen", "fill the screen", "full size",
    ]
    if soloFullFront.contains(text) {
      return WindowPlacement(app: nil, place: .full)
    }
    let soloCenterFront: Set<String> = [
      "center window", "centre window",
      "center this window", "centre this window",
      "center the window", "centre the window",
    ]
    if soloCenterFront.contains(text) {
      return WindowPlacement(app: nil, place: .center)
    }
    for prefix in ["maximize ", "maximise "] where text.hasPrefix(prefix) {
      let targetText = stripLeadingArticle(String(text.dropFirst(prefix.count)))
      guard !targetText.isEmpty, let resolved = resolve(targetText) else { return nil }
      return WindowPlacement(app: resolved, place: .full)
    }
    for prefix in ["center ", "centre "] where text.hasPrefix(prefix) {
      let targetText = stripLeadingArticle(String(text.dropFirst(prefix.count)))
      guard !targetText.isEmpty, let resolved = resolve(targetText) else { return nil }
      return WindowPlacement(app: resolved, place: .center)
    }
    return nil
  }

  private static func parsePlacementClauses(
    _ body: String, resolve: (String) -> String?
  ) -> [WindowPlacement]? {
    let clauses = splitClauses(body)
    guard !clauses.isEmpty else { return nil }

    var placements: [WindowPlacement] = []
    var sawVerb = false
    var sawMiddleWord = false

    for (index, rawClause) in clauses.enumerated() {
      let clause = collapseSpaces(rawClause)
      guard !clause.isEmpty else { return nil }
      guard let parsed = parseSingleClause(
        clause, isFirst: index == 0, clauseCount: clauses.count,
        resolve: resolve, inheritedVerb: sawVerb)
      else { return nil }
      if parsed.hadVerb { sawVerb = true }
      if parsed.wasMiddleWord { sawMiddleWord = true }
      placements.append(parsed.placement)
    }

    // "put Notes on the left, Safari in the middle, and Calendar on the right" -> thirds.
    if placements.count == 3,
      sawMiddleWord
        || placements.contains(where: { $0.place == .middleThird || $0.place == .center })
    {
      let eligible = placements.allSatisfy {
        switch $0.place {
        case .left, .right, .center, .leftThird, .middleThird, .rightThird: true
        default: false
        }
      }
      if eligible {
        for index in placements.indices {
          switch placements[index].place {
          case .left: placements[index].place = .leftThird
          case .center: placements[index].place = .middleThird
          case .right: placements[index].place = .rightThird
          default: break
          }
        }
      }
    }

    return placements
  }

  private struct ParsedClause {
    let placement: WindowPlacement
    let hadVerb: Bool
    let wasMiddleWord: Bool
  }

  private static func parseSingleClause(
    _ clause: String,
    isFirst: Bool,
    clauseCount: Int,
    resolve: (String) -> String?,
    inheritedVerb: Bool
  ) -> ParsedClause? {
    var rest = clause
    var hadVerb = false
    for verb in placementVerbs where rest.hasPrefix(verb + " ") {
      rest = String(rest.dropFirst(verb.count + 1))
      hadVerb = true
      break
    }

    // Find the longest matching place suffix so "top left corner" beats "left".
    var matchedPlaceKey: String?
    var matchedPlace: WindowPlacement.Place?
    var beforePlace = ""

    for (key, place) in sortedPlacePhrases where rest.hasSuffix(" " + key) {
      matchedPlaceKey = key
      matchedPlace = place
      beforePlace = String(rest.dropLast(key.count + 1))
      break
    }

    // Allow "make Safari full" / "put Notes full" when an explicit placing verb is present.
    if matchedPlace == nil, hadVerb || inheritedVerb, rest.hasSuffix(" full") {
      matchedPlaceKey = "full"
      matchedPlace = .full
      beforePlace = String(rest.dropLast(" full".count))
    }

    guard let placeKey = matchedPlaceKey, let place = matchedPlace else { return nil }

    var hadConnector = false
    var targetPart = beforePlace
    for connector in connectors where targetPart.hasSuffix(" " + connector.trimmingCharacters(in: .whitespaces)) {
      let trimmedConn = connector.trimmingCharacters(in: .whitespaces)
      targetPart = String(targetPart.dropLast(trimmedConn.count + 1))
      hadConnector = true
      break
    }
    targetPart = targetPart.trimmingCharacters(in: .whitespaces)
    guard !targetPart.isEmpty else { return nil }

    let wasMiddleWord = placeKey == "middle"

    // Check front-window targets first so "this window" never resolves to an app.
    if frontWindowTargets.contains(targetPart) {
      // Bare "this"/"it" can refer to text or items inside an app, so only allow window-only places.
      if barePronouns.contains(targetPart) {
        let windowOnly =
          placeKey.contains("half") || placeKey.contains("third")
          || placeKey.contains("quarter") || placeKey.contains("corner")
          || placeKey.contains("full size") || placeKey.contains("full-size")
          || placeKey.contains("full window") || placeKey.contains("whole screen")
          || placeKey.contains("entire screen") || placeKey.contains("full width and height")
          || placeKey.contains("fill screen") || placeKey.contains("fill the screen")
          || placeKey.contains("of the screen") || placeKey.contains("of screen")
        guard windowOnly else { return nil }
      }
      // Require an explicit verb for single-clause front-window orders like "move this to the right half".
      if clauseCount == 1 && !hadVerb && isFirst && !hadConnector {
        return nil
      }
      return ParsedClause(
        placement: WindowPlacement(app: nil, place: place),
        hadVerb: hadVerb,
        wasMiddleWord: wasMiddleWord
      )
    }

    // Only strip "the" before a resolved app name, never random words like "the file".
    let candidate = stripLeadingArticle(targetPart)
    guard !candidate.isEmpty, let resolvedApp = resolve(candidate) else { return nil }

    return ParsedClause(
      placement: WindowPlacement(app: resolvedApp, place: place),
      hadVerb: hadVerb,
      wasMiddleWord: wasMiddleWord
    )
  }

  // MARK: - Text helpers

  private static func stripPolite(_ input: String) -> String {
    var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let leads = [
      "can you please ", "could you please ", "would you please ",
      "can you ", "could you ", "would you ",
      "please ", "okay ", "ok ", "hey ", "um ", "uh ", "now ", "just ",
    ]
    var changed = true
    while changed {
      changed = false
      for lead in leads where value.hasPrefix(lead) {
        value = String(value.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
        changed = true
      }
    }
    for tail in [" please", " now"] where value.hasSuffix(tail) {
      value = String(value.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
    }
    return value
  }

  private static func stripLeadingArticle(_ input: String) -> String {
    let trimmed = input.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("the ") { return String(trimmed.dropFirst(4)) }
    return trimmed
  }

  private static func collapseSpaces(_ input: String) -> String {
    input.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }

  private static func splitAppList(_ text: String) -> [String] {
    var normalized = text
    for sep in [", and ", " and ", " & ", ", "] {
      normalized = normalized.replacingOccurrences(of: sep, with: "|")
    }
    return normalized
      .split(separator: "|")
      .map { collapseSpaces(String($0)) }
      .filter { !$0.isEmpty }
  }

  private static func splitClauses(_ text: String) -> [String] {
    var normalized = text
    for sep in [", and then ", ", then ", " and then ", ", and ", " and ", "; ", ", "] {
      normalized = normalized.replacingOccurrences(of: sep, with: "|")
    }
    return normalized
      .split(separator: "|")
      .map { collapseSpaces(String($0)) }
      .filter { !$0.isEmpty }
  }
}
