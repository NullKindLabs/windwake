import CoreGraphics
import Foundation

/// One control the agent may address by id. Ids are valid for one observation only.
public struct ScreenControl: Equatable, Sendable {
  public enum Kind: String, Sendable {
    case button, link, field, area, checkbox, radio, menu, tab, item
  }
  public let id: Int
  public let kind: Kind
  public let label: String
  public let value: String
  public let isSecure: Bool
  /// The address or search field of a browser's own toolbar, never one inside a page.
  public let isAddressBar: Bool
  /// Part of the browser itself, such as its find bar. No page can read it.
  public let isBrowserUI: Bool
  /// The page itself says this is a search field.
  public let isSearch: Bool
  /// What is typed now goes here. Only kept for fields.
  public let isFocused: Bool
  /// What Return presses when it is typed here: the name of the form's button, "" for one without a
  /// name. Nil when that is not known.
  public let returnPresses: String?
  public init(
    id: Int, kind: Kind, label: String, value: String = "", isSecure: Bool = false,
    isAddressBar: Bool = false, isBrowserUI: Bool = false, isSearch: Bool = false,
    isFocused: Bool = false, returnPresses: String? = nil
  ) {
    self.isFocused = isFocused
    self.returnPresses = returnPresses
    self.id = id
    self.kind = kind
    self.label = label
    self.value = value
    self.isSecure = isSecure
    self.isAddressBar = isAddressBar
    self.isBrowserUI = isBrowserUI
    self.isSearch = isSearch
  }
  public var acceptsText: Bool { kind == .field || kind == .area }
}

public enum ScreenLine: Equatable, Sendable {
  case control(ScreenControl)
  case text(String)
}

/// What is visible in the front window, in reading order.
public struct ScreenState: Equatable, Sendable {
  public let app: String
  public let window: String
  public let isBrowser: Bool
  public let lines: [ScreenLine]
  /// The lines in view, when the page has more than that.
  public let inView: Range<Int>?
  /// Lines that are scrolled away or cut off at an edge.
  public let hidden: Set<Int>
  /// There was more than could be read, so what is missing here may still exist.
  public let isPartial: Bool
  /// Lines of the browser itself, such as the titles of other tabs. The page does not know them.
  public let browserLines: Set<Int>
  /// The user keeps this site from Windwake, so there is nothing of it here.
  public private(set) var isOffLimits = false
  public static func offLimits(app: String, site: String) -> ScreenState {
    var state = ScreenState(
      app: app, window: "", isBrowser: true,
      lines: [.text("(hidden: the user has put \(site) off limits. Say so if the task needs it, or go elsewhere with \"url\" or \"search\")")])
    state.isOffLimits = true
    return state
  }
  public init(
    app: String, window: String, isBrowser: Bool = false, lines: [ScreenLine],
    inView: Range<Int>? = nil, hidden: Set<Int> = [], isPartial: Bool = false,
    browserLines: Set<Int> = []
  ) {
    self.browserLines = browserLines
    self.inView = inView
    self.hidden = hidden
    self.isPartial = isPartial
    self.app = app
    self.window = window
    self.isBrowser = isBrowser
    self.lines = lines
  }
  public var controls: [ScreenControl] {
    lines.compactMap { if case .control(let control) = $0 { control } else { nil } }
  }
  public func control(_ id: Int) -> ScreenControl? {
    for case .control(let control) in lines where control.id == id { return control }
    return nil
  }
  /// True when both show the same controls under the same ids, whatever text or values changed.
  func hasSameControls(as other: ScreenState) -> Bool {
    guard app == other.app, window == other.window else { return false }
    let (mine, theirs) = (controls, other.controls)
    return mine.count == theirs.count
      && zip(mine, theirs).allSatisfy {
        $0.id == $1.id && $0.kind == $1.kind && $0.label == $1.label && $0.isSecure == $1.isSecure
      }
  }

  /// True when what an approval was given for is still in front: the same controls, and the same text
  /// in the fields. A chat app can show the next conversation with identical controls.
  func stillMatchesApproval(for shown: ScreenState) -> Bool {
    guard hasSameControls(as: shown) else { return false }
    return zip(controls, shown.controls).allSatisfy { now, then in
      // A terminal or log is a text area too, and never stands still.
      !now.acceptsText || now.isSecure || now.value == then.value
        || (now.kind == .area && min(now.value.count, then.value.count) > 2_000)
    }
  }

  /// `step`, as it may run on this screen after it was approved on `shown`; nil when the approval no
  /// longer covers it.
  ///
  /// Apps such as Teams never stand still: a message comes in, somebody starts typing, a counter
  /// goes up. None of that is what the user was asked about. It counts only when the user has used
  /// the Mac meanwhile, because then they may have gone to another chat with the same controls.
  func approvedStep(_ step: AgentStep, shownOn shown: ScreenState, userActed: Bool) -> AgentStep? {
    if stillMatchesApproval(for: shown) { return step }
    guard !userActed, app == shown.app, Self.topic(window) == Self.topic(shown.window),
      drafts == shown.drafts
    else { return nil }
    switch step {
    case .click(let id): return counterpart(of: id, on: shown).map { .click($0) }
    case .openItem(let id): return counterpart(of: id, on: shown).map { .openItem($0) }
    case .clickText(let text): return line(named: text) == nil ? nil : step
    case .type(let id, let text, let submit):
      return counterpart(of: id, on: shown).map { .type(id: $0, text: text, submit: submit) }
    default: return step
    }
  }

  /// The app, and in a browser the site too: what is read in one does not belong into another.
  var place: String {
    isBrowser ? app + "|" + (host ?? "") : app
  }
  /// The site that a browser shows, from its address bar.
  var host: String? {
    guard isBrowser, let address = controls.first(where: \.isAddressBar)?.value else { return nil }
    let text = address.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty, !text.contains(" ") else { return nil }
    return URLComponents(string: text.contains("://") ? text : "https://" + text)?.host?.lowercased()
  }
  /// The form that a field stands in: the page with its address and title, and the next button below
  /// the field, which is the one that sends it.
  func form(around id: Int?) -> String {
    let all = controls, address = all.first { $0.isAddressBar }?.value ?? ""
    let place = id.flatMap { id in all.firstIndex { $0.id == id } }
    let next = place.flatMap { all[$0...].firstIndex { $0.kind == .button && !$0.isBrowserUI } }
    // Two forms can have buttons of the same name.
    let button = next.map { next in "\(all[next].label)#\(all[..<next].count { $0.label == all[next].label })" }
    return [self.place, String(address.prefix { $0 != "#" }), topic, button ?? ""].joined(separator: "|")
  }
  /// All that can be read here, as plain words, to find out where a text comes from.
  var allWords: String {
    " " + lines.map { AgentPolicy.words(Self.folded(Self.content($0), limit: 20_000)).joined(separator: " ") }
      .joined(separator: " | ") + " "
  }

  /// The same for what the page itself shows, and so knows.
  var pageWords: String {
    let own = lines.indices.filter { index in
      if case .control(let control) = lines[index], control.isBrowserUI { return false }
      return !browserLines.contains(index)
    }
    return " " + own.map { AgentPolicy.words(Self.folded(Self.content(lines[$0]), limit: 20_000)).joined(separator: " ") }
      .joined(separator: " | ") + " "
  }

  /// A window title without its count of unread messages.
  var topic: String { Self.topic(window) }
  public static func topic(_ window: String) -> String {
    window.replacing(/^\s*[\(\[]\d+\+?[\)\]]\s*/, with: "")
  }

  private var drafts: [String] {
    controls.filter { $0.acceptsText && !$0.isSecure && !($0.kind == .area && $0.value.count > 2_000) }
      .map { "\($0.kind.rawValue)|\($0.label)|\($0.value)" }.sorted()
  }

  /// The control here that `id` was on `shown`. New rows above shift the numbers, so it goes by name,
  /// and only when the name means one control on both.
  func counterpart(of id: Int, on shown: ScreenState) -> Int? {
    guard let then = shown.control(id) else { return nil }
    func isSame(_ control: ScreenControl) -> Bool {
      control.kind == then.kind && control.label == then.label && control.isSecure == then.isSecure
    }
    let matches = controls.filter(isSame)
    guard matches.count == 1, shown.controls.filter(isSame).count == 1 else { return nil }
    return matches[0].id
  }

  static let maxCharacters = 18_000
  /// What stands for the screen before the task has opened anything.
  public static let noApp = "Desktop"

  /// The field a search moved to when the one that was clicked only opened it.
  func successor(of old: ScreenControl?) -> Int? {
    let focused = controls.filter { $0.isFocused && $0.acceptsText && !$0.isSecure && !$0.isAddressBar }
    guard let old, focused.count == 1, focused[0].isSearch || focused[0].label == old.label else { return nil }
    return focused[0].id
  }

  /// The screen as the model reads it. Values of secure fields never appear.
  public var rendered: String { rendered(lookingFor: "") }

  /// The screen as the model reads it.
  ///
  /// A page that fits is given whole. Of a longer one, what is in view comes first, and scrolling
  /// moves on from there. Written in one pass that stops at the limit: long pages have thousands of
  /// lines, and only the first few hundred are ever sent. Lines left out that hold a telling word of
  /// `goal` are listed after it, so that nobody has to scroll for them.
  public func rendered(lookingFor goal: String) -> String {
    var page = Page()
    var start = 0
    var end = write(0, to: &page)
    if page.isOver, let inView, inView.lowerBound > 0, inView.upperBound <= lines.count {
      page = Page()
      start = inView.lowerBound
      _ = page.add("(more above, scroll up to see it)")
      end = write(start, to: &page)
    }
    guard !page.text.isEmpty else { return "(nothing readable)" }
    var text = page.text
    if page.isOver {
      let others = Set(0..<start).union(end..<max(end, lines.count))
      let rows = matches(for: goal, in: others).map { Self.row(lines[$0]) }
      if !rows.isEmpty {
        text += "ALSO ON THIS PAGE, not shown above:\n" + rows.joined(separator: "\n") + "\n"
      }
    }
    if isPartial { text += "(there is more here than could be read at once; use find or scroll)\n" }
    return text
  }

  /// Up to 25 lines among `candidates` with words of `goal` that are rare enough to say something.
  private func matches(for goal: String, in candidates: Set<Int>) -> [Int] {
    let wanted = Set(AgentPolicy.words(goal)).subtracting(Self.plainWords).filter { $0.count > 1 }
    guard !wanted.isEmpty, !candidates.isEmpty else { return [] }
    var found: [String: [Int]] = [:]
    for index in candidates {
      for word in Set(AgentPolicy.words(Self.content(lines[index]))) where wanted.contains(word) {
        found[word, default: []].append(index)
      }
    }
    var scores: [Int: Double] = [:]
    for (_, places) in found where places.count <= 25 {
      for place in places { scores[place, default: 0] += 1 / Double(places.count) + 1 }
    }
    return scores.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(25).map(\.key).sorted()
  }
  private static let plainWords: Set<String> = [
    "the", "a", "an", "and", "or", "of", "to", "in", "on", "at", "for", "from", "with", "by", "is",
    "are", "be", "it", "its", "this", "that", "these", "those", "me", "my", "i", "you", "your", "we",
    "our", "can", "could", "would", "will", "please", "hey", "ok", "okay", "just", "then", "now",
    "go", "open", "click", "press", "tap", "select", "choose", "find", "show", "tell", "give", "get",
    "see", "look", "check", "search", "scroll", "down", "up", "left", "right", "page", "site",
    "what", "which", "who", "where", "when", "how", "there", "here", "all", "any", "some", "do",
    "does", "have", "has", "want", "need", "one", "into", "out", "if", "not", "no", "so", "use",
  ]

  /// The words of a line: its label and what is written in it, unless that is secret.
  static func content(_ line: ScreenLine) -> String {
    switch line {
    case .text(let text): return text
    case .control(let control):
      return control.isSecure || control.value.isEmpty
        ? control.label : control.label + " " + control.value
    }
  }

  /// The same words, whatever the case and the spaces.
  public static func isSame(_ a: String, _ b: String) -> Bool { folded(a) == folded(b) }
  /// True when `text` holds `part`, whatever the case and the spaces.
  public static func contains(_ text: String, _ part: String) -> Bool {
    func plain(_ text: String) -> String {
      text.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }
    let part = plain(part)
    return !part.isEmpty && plain(text).contains(part)
  }

  static func folded(_ text: String, limit: Int = 600) -> String {
    clean(text, limit).folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: Locale(identifier: "en_US_POSIX"))
  }

  /// The line that fits `text` best: the same words, then the words in it, then the letters in it.
  /// A control comes before plain text, and what is in view before what is not.
  public func find(_ text: String) -> Int? {
    let wanted = Self.folded(text)
    let words = AgentPolicy.words(wanted)
    guard !wanted.isEmpty else { return nil }
    var best: (score: Int, line: Int)?
    for (index, line) in lines.enumerated() {
      let content = Self.folded(Self.content(line))
      guard !content.isEmpty else { continue }
      var score = 0
      if content == wanted {
        score = 40
      } else if !words.isEmpty {
        let parts = AgentPolicy.words(content)
        if (" " + parts.joined(separator: " ") + " ").contains(" " + words.joined(separator: " ") + " ") {
          score = 30
        } else if Set(words).isSubset(of: parts) {
          score = 20
        }
      }
      if score == 0, wanted.count > 2, Self.holds(content, wanted) { score = 10 }
      guard score > 0 else { continue }
      if case .control(let control) = line { score += control.isBrowserUI ? -8 : 4 }
      if !hidden.contains(index) { score += 2 }
      if best.map({ score > $0.score }) ?? true { best = (score, index) }
    }
    return best?.line
  }

  /// True when `part` is in `text`, but not as a piece of a longer number: 143 is not in 1434.
  private static func holds(_ text: String, _ part: String) -> Bool {
    var rest = text[...]
    while let range = rest.range(of: part) {
      let isCut =
        part.first!.isNumber && range.lowerBound > text.startIndex
          && text[text.index(before: range.lowerBound)].isNumber
        || part.last!.isNumber && range.upperBound < text.endIndex && text[range.upperBound].isNumber
      if !isCut { return true }
      rest = text[text.index(after: range.lowerBound)...]
    }
    return false
  }

  /// The one line in view that says exactly `text`; nil when there is none or more than one.
  public func line(named text: String) -> Int? {
    let wanted = Self.folded(text)
    guard !wanted.isEmpty else { return nil }
    let found = lines.indices.filter { !hidden.contains($0) && Self.folded(Self.content(lines[$0])) == wanted }
    return found.count == 1 ? found[0] : nil
  }

  /// Rows up to the limit, counted as they are added.
  private struct Page {
    var text = ""
    var count = 0
    /// The rows with their line ends are more than fit.
    var isOver = false
    private var isFull = false
    init() { text.reserveCapacity(4096) }
    /// False once nothing more fits.
    mutating func add(_ row: String) -> Bool {
      guard !isFull else { return false }
      let length = ScreenState.length(row)
      if count + length + 1 > ScreenState.maxCharacters { isOver = true }
      guard count + length <= ScreenState.maxCharacters else {
        text += "(more below, scroll to see it)\n"
        isFull = true
        return false
      }
      text += row
      text += "\n"
      count += length + 1
      return true
    }
  }

  /// Writes the lines from `start` on. Returns the first one that did not fit.
  private func write(_ start: Int, to page: inout Page) -> Int {
    // Pages split a sentence into many pieces; neighbors become one line again. A piece that begins
    // like a name or a number may be a cell or a label of its own, which can be clicked by its text.
    var text: String?
    var length = 0
    var from = start
    var isHidden = false
    func flush() -> Bool {
      guard let whole = text else { return true }
      text = nil
      return page.add("- " + Self.clean(whole, 300))
    }
    for index in start..<max(start, lines.count) {
      if !hidden.isEmpty, hidden.contains(index) != isHidden {
        guard flush() else { return from }
        isHidden.toggle()
        guard page.add(isHidden ? "--- out of view: ---" : "--- in view: ---") else { return index }
      }
      switch lines[index] {
      case .text(let next):
        let more = Self.length(next)
        if let previous = text, length + more < 280 {
          let isOwn = next.first.map { $0.isUppercase || $0.isNumber } ?? false
          text = previous + (isOwn ? " | " : " ") + next
          length = Self.length(text!)
        } else {
          guard flush() else { return from }
          text = next
          length = more
          from = index
        }
      case .control(let control):
        guard flush() else { return from }
        guard page.add(Self.row(control)) else { return index }
      }
    }
    return flush() ? lines.count : from
  }

  private static func row(_ line: ScreenLine) -> String {
    switch line {
    case .text(let text): return "- " + clean(text, 300)
    case .control(let control): return row(control)
    }
  }

  private static func row(_ control: ScreenControl) -> String {
    var text = "[\(control.id)] \(control.kind.rawValue) \"\(clean(control.label, 100))\""
    if control.isAddressBar { text += " (address bar)" }
    if control.isSearch { text += " (search field)" }
    if control.isFocused { text += " (has the cursor)" }
    if control.isSecure {
      text += " (password, off limits)"
    } else if !control.value.isEmpty {
      text += " = \"\(clean(control.value, 120))\""
    }
    return text
  }

  /// `text.count`, without looking for grapheme clusters where there can be none.
  static func length(_ text: String) -> Int {
    var text = text
    let bytes: Int? = text.withUTF8 { bytes in
      // Of plain characters only a carriage return joins the next one.
      bytes.allSatisfy { $0 < 0x80 && $0 != 0x0D } ? bytes.count : nil
    }
    return bytes ?? text.count
  }

  /// One line without control characters or quotes, and at most `limit` characters long.
  public static func clean(_ text: String, _ limit: Int) -> String {
    var text = text
    // Most text is plain ASCII, where a byte is a character.
    let plain: String? = text.withUTF8 { bytes in
      var line: [UInt8] = []
      line.reserveCapacity(min(bytes.count, limit + 2))
      var hasGap = false
      for byte in bytes {
        guard byte < 0x80 else { return nil }
        if byte <= 0x20 || byte == 0x7F || byte == 0x22 {
          hasGap = !line.isEmpty
          continue
        }
        if hasGap { line.append(0x20) }
        hasGap = false
        line.append(byte)
        // What follows may still not be ASCII, but it is cut off either way.
        if line.count > limit { return String(decoding: line.prefix(limit - 1), as: UTF8.self) + "…" }
      }
      return String(decoding: line, as: UTF8.self)
    }
    if let plain { return plain }
    var flat = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      let isSpace =
        scalar.isASCII
        ? scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\""
        : CharacterSet.controlCharacters.contains(scalar)
      flat.append(isSpace ? " " : scalar)
    }
    let line = String(flat).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
  }
}

public enum AgentKey: String, CaseIterable, Sendable {
  case enter, escape, tab, up, down, left, right
  case newTab, closeTab, find, reload, back, address, new
  case pageUp, pageDown, home, end
}

public enum AgentStep: Equatable, Sendable {
  case open(String)
  case search(String)
  case url(URL)
  case click(Int)
  /// Text without an id. Some pages make it work like a button and do not say so.
  case clickText(String)
  /// Opens a file, folder or row, as a double click does.
  case openItem(Int)
  case type(id: Int, text: String, submit: Bool)
  case press(AgentKey)
  /// Moves the part of the window that holds the control, or the main part.
  case scroll(String, in: Int? = nil)
  /// Looks for text on the whole page, scrolling as far as needed, and brings it into view.
  case find(String)
  case wait
  case answer(String)
  case ask(String)
  /// Something for later: under a name, at a time, or once something is to be seen.
  case keep(KeptOrder)
  /// A command of the menu bar, from the menu down. The menus stay closed.
  case menu([String])
  /// Draws a ring and `text` at a control, for the user to do it. With `waits` the task goes on once
  /// they have.
  case show(id: Int, text: String, waits: Bool)
  /// The same for a command of the menu bar, from the menu down.
  case showMenu([String], text: String)
  /// Places windows on the screen and reads back where they stand.
  case arrange(WindowArrangement)
  /// Draws shapes over every app without taking a click, or clears the drawing.
  case draw([SketchShape], clear: Bool = false)

  /// True for steps that need no front app, screen read, or picture.
  public var isScreenless: Bool {
    switch self {
    case .arrange, .draw: true
    default: false
    }
  }

  /// Effects recorded in `AgentActionDeduplicator` so they never run twice after a later failure.
  var isRecordedOnce: Bool {
    switch self {
    case .arrange, .draw: true
    default: false
    }
  }

  /// May come after another step of the same reply, without a new decision.
  var canFollow: Bool {
    switch self {
    case .click, .clickText, .openItem, .menu, .type, .press, .scroll, .find, .keep, .show, .showMenu, .arrange, .draw: true
    default: false
    }
  }
  /// Only points at things.
  public var isShow: Bool {
    switch self {
    case .show, .showMenu: true
    default: false
    }
  }
  /// The user is to do something before the task goes on.
  var waitsForUser: Bool {
    switch self {
    case .show(_, _, let waits): waits
    case .showMenu: true
    default: false
    }
  }
  /// Uses the app instead of the user.
  var usesApp: Bool {
    switch self {
    case .click, .clickText, .openItem, .menu, .type, .press: true
    default: false
    }
  }
  /// The control it is for, by its number.
  var target: Int? {
    switch self {
    case .click(let id), .openItem(let id), .type(let id, _, _): id
    case .scroll(_, let id): id
    case .show(let id, _, _): id
    default: nil
    }
  }
  /// Leads to another app or page. Only the first step of a reply may do that.
  var goesAway: Bool {
    switch self {
    case .open, .search, .url: true
    default: false
    }
  }

  /// True when repeating the exact same step on the unchanged screen risks a duplicate side effect
  /// (for example sending a message, deleting, paying, submitting a form, or navigating again).
  public func isOneShotSideEffect(on screen: ScreenState, afterTyping: Bool = false) -> Bool {
    switch self {
    case .search, .url:
      return true
    case .type(_, _, let submit):
      return submit
    case .press(.enter):
      return afterTyping
    case .click(let id):
      guard let control = screen.control(id), !control.acceptsText else { return false }
      return AgentPolicy.isRisky(control.label)
    case .clickText(let text):
      return AgentPolicy.isRisky(text)
    case .menu(let path):
      return AgentPolicy.isRisky(path.last ?? "")
    default:
      return false
    }
  }

  /// The step as the rules look at it: every kind of click is a click on a control with that name.
  func judged(on screen: ScreenState) -> (step: AgentStep, screen: ScreenState) {
    switch self {
    case .openItem(let id): return (.click(id), screen)
    case .clickText, .menu:
      let id = (screen.controls.map(\.id).max() ?? 0) + 1
      let control: ScreenControl = switch self {
      case .menu(let path): ScreenControl(id: id, kind: .menu, label: path.last ?? "")
      case .clickText(let text): ScreenControl(id: id, kind: .item, label: text)
      default: ScreenControl(id: id, kind: .item, label: "")
      }
      return (
        .click(id),
        ScreenState(
          app: screen.app, window: screen.window, isBrowser: screen.isBrowser,
          lines: screen.lines + [.control(control)])
      )
    default: return (self, screen)
    }
  }

  var fieldID: Int? {
    if case .type(let id, _, _) = self { return id }
    return nil
  }

  /// True when the step acts on what is in front, so an approval holds only for that screen.
  var actsOnScreen: Bool {
    switch self {
    case .click, .clickText, .openItem, .menu, .type, .press, .scroll, .find: true
    default: false
    }
  }

  private static let repeatableLabels: Set<String> = [
    "retry", "try again", "refresh", "reload", "reload page", "refresh page", "rerun", "re-run",
    "run again", "check again", "reconnect", "next", "next page", "previous", "previous page",
    "load more", "show more", "see more",
  ]

  /// True for a control that is there to be pressed again and again, such as "Retry".
  func isRepeatable(on screen: ScreenState) -> Bool {
    guard case .click(let id) = self, let control = screen.control(id) else { return false }
    let label = control.label.lowercased().trimmingCharacters(
      in: .whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
    return Self.repeatableLabels.contains(label)
  }

  /// A short line for the card and the model's history, resolved against the screen it was made for.
  public func summary(on screen: ScreenState) -> String {
    func name(_ id: Int) -> String {
      guard let control = screen.control(id) else { return "control \(id)" }
      let label = ScreenState.clean(control.label, 60)
      return label.isEmpty ? "unlabeled \(control.kind.rawValue)" : "“\(label)”"
    }
    switch self {
    case .open(let app): return "Open \(app)"
    case .search(let query): return "Search the web for “\(query)”"
    case .url(let url): return "Go to \(url.absoluteString)"
    case .click(let id): return "Click \(name(id))"
    case .clickText(let text): return "Click “\(ScreenState.clean(text, 60))”"
    case .openItem(let id): return "Open \(name(id))"
    case .type(let id, let text, let submit):
      return "Type “\(ScreenState.clean(text, 80))” in \(name(id))" + (submit ? " and press Return" : "")
    case .press(let key): return "Press \(key.rawValue)"
    case .scroll(let direction, let id): return "Scroll \(direction)" + (id.map { " at \(name($0))" } ?? "")
    case .find(let text): return "Look for “\(ScreenState.clean(text, 60))”"
    case .wait: return "Wait for the screen"
    case .answer(let text): return text
    case .ask(let text): return text
    case .keep(let order):
      let what = order.request.map { ": \(ScreenState.clean($0, 200))" } ?? ""
      return (!order.isLater ? "" : order.isReminder ? "Remind you. " : "Keep for later. ") + order.title() + what
    case .show(_, let text, let waits): return (waits ? "You: " : "Point out: ") + ScreenState.clean(text, 120)
    case .menu(let path): return "Choose “\(ScreenState.clean(path.joined(separator: " → "), 100))”"
    case .showMenu(let path, _): return "You: choose “\(ScreenState.clean(path.joined(separator: " → "), 100))” in the menu bar"
    case .arrange(.all(let pattern)): return "Arrange all windows in \(pattern.rawValue)"
    case .arrange(.these(let list)):
      let items = list.map { placement -> String in
        let who = placement.app ?? "front window"
        return "\(who) \(Self.placeLabel(placement.place))"
      }
      return "Arrange " + items.joined(separator: ", ")
    case .draw(let shapes, let clear):
      if shapes.isEmpty { return clear ? "Clear drawing" : "Draw nothing" }
      let noun = shapes.count == 1 ? "shape" : "shapes"
      return (clear ? "Clear and draw" : "Draw") + " \(shapes.count) \(noun)"
    }
  }

  private static func placeLabel(_ place: WindowPlacement.Place) -> String {
    switch place {
    case .left: "left"
    case .right: "right"
    case .top: "top"
    case .bottom: "bottom"
    case .topLeft: "top left"
    case .topRight: "top right"
    case .bottomLeft: "bottom left"
    case .bottomRight: "bottom right"
    case .leftThird: "left third"
    case .middleThird: "middle third"
    case .rightThird: "right third"
    case .full: "full"
    case .center: "center"
    case .part(let r):
      "\(Int((r.minX * 100).rounded())),\(Int((r.minY * 100).rounded())),\(Int((r.width * 100).rounded()))x\(Int((r.height * 100).rounded()))%"
    }
  }
}

/// What a step did, as far as the world could tell.
public struct StepOutcome: Equatable, Sendable {
  /// Whether anything moved; nil when the step does not move things.
  public let moved: Bool?
  /// Said to the model after the step.
  public let note: String?
  /// Whether the step did what it was for; nil when a changed screen tells.
  public let didWork: Bool?
  public init(moved: Bool? = nil, note: String? = nil, didWork: Bool? = nil) {
    self.moved = moved
    self.note = note
    self.didWork = didWork
  }
}

/// Thrown when a step may have reached its target although no answer came back.
public protocol MayHaveHappened: Error {}

/// A click on a field put the cursor into another one, as search boxes that open a larger one do.
/// Nothing was typed.
public struct FieldMoved: Error, LocalizedError {
  public init() {}
  public var errorDescription: String? { "Clicking that field opened another one; nothing was typed yet." }
}

/// The desktop as the loop sees it. Tests use a simulated one.
@MainActor public protocol AgentWorld: AnyObject {
  /// Resolves what the model called an app to one installed app.
  func resolveApp(_ name: String) -> String?
  /// The apps that may be opened, for a model that asked for one that is not there.
  func installedApps() -> [String]
  /// What the last step did. Asked once after every step.
  func takeOutcome() -> StepOutcome?
  /// Brings a line of `screen` into view.
  func reveal(line: Int, on screen: ScreenState) async throws
  func observe() async throws -> ScreenState
  /// Performs a step made for `screen`. Throws `Problem` when the target is gone or nothing was done.
  func perform(_ step: AgentStep, on screen: ScreenState) async throws
  /// While the user has control nothing may be clicked, typed or brought to the front, and a step
  /// that is under way must end.
  func setUserHasControl(_ hasControl: Bool)
  /// The names a command of the menu bar has in full, so that the rules see what will be chosen.
  func menuNames(_ path: [String], on screen: ScreenState) async throws -> [String]
  /// Ends the wait of a step that shows something: the user says that it is done, or wants something else.
  func endShow(isDone: Bool)
  /// The drawing canvas size in its own units (1000 wide).
  var canvas: CGSize { get }
  /// True when the world accepts incremental `addSketch`/`finishSketch` calls per shape.
  var streamsSketch: Bool { get }
  /// Streams shapes into an in-progress drawing without waiting for the pen.
  func addSketch(_ shapes: [SketchShape], to id: String)
  /// Removes a previously streamed drawing (for example when final JSON disagrees with what streamed).
  func removeSketch(_ id: String)
  /// Clears the overlay drawing immediately.
  func clearSketch(except id: String?)
  /// Waits until a streamed drawing finishes.
  func finishSketch(_ id: String) async -> ScreenToolResult
  /// Hints before `observe()` whether another step is already planned.
  func setNextIsPlanned(_ isPlanned: Bool)
  /// Sets a predicate returning the control id of a planned next target, cleared after `observe()`.
  func setPlannedTargetCheck(_ check: ((ScreenState) -> Int?)?)
  /// Sets a predicate returning true when a planned finish proof text is newly visible, cleared after `observe()`.
  func setFinishCheck(_ check: ((ScreenState) -> Bool)?)
}

extension AgentWorld {
  public func endShow(isDone: Bool) {}
  public var canvas: CGSize { CGSize(width: 1000, height: 625) }
  public var streamsSketch: Bool { false }
  public func addSketch(_ shapes: [SketchShape], to id: String) {}
  public func removeSketch(_ id: String) {}
  public func clearSketch(except id: String?) {}
  public func finishSketch(_ id: String) async -> ScreenToolResult {
    ScreenToolResult(isDone: false, text: "Drawing is not possible here.")
  }
  public func setNextIsPlanned(_ isPlanned: Bool) {}
  public func setPlannedTargetCheck(_ check: ((ScreenState) -> Int?)?) {}
  public func setFinishCheck(_ check: ((ScreenState) -> Bool)?) {}
  public func menuNames(_ path: [String], on screen: ScreenState) async throws -> [String] { path }
  public func setUserHasControl(_ hasControl: Bool) {}
  public func installedApps() -> [String] { [] }
  public func takeOutcome() -> StepOutcome? { nil }
  public func reveal(line: Int, on screen: ScreenState) async throws {}
}

/// Coarse wait stage reported while a brain is preparing an inference reply.
public enum AgentInferenceStage: Equatable, Sendable {
  /// Waiting for credentials or an OAuth token refresh before the provider request starts.
  case loadingCredentials
  /// Credentials are ready; waiting for the provider to produce a reply.
  case awaitingProvider
}

/// Chooses the next step from a prompt. Tests use a scripted one.
public protocol AgentBrain: Sendable {
  func reply(system: String, user: String) async throws -> (String, tokens: Int)
  /// Called when a task starts, while the screen is read, to open the connection. Sends nothing of
  /// the task.
  func prepare() async
  /// The same brain, asked to think longer: the last step did not work.
  func thinkingHarder() -> any AgentBrain
  /// It answers when it likes, as another program does, and must never be asked twice.
  var takesItsTime: Bool { get }
  /// Reports coarse wait stages while replying when the brain supports them.
  func reply(
    system: String,
    user: String,
    onStage: @escaping @Sendable (AgentInferenceStage) async -> Void
  ) async throws -> (String, tokens: Int)
}
extension AgentBrain {
  public var takesItsTime: Bool { false }
  public func prepare() async {}
  public func thinkingHarder() -> any AgentBrain { self }
  public func reply(
    system: String,
    user: String,
    onStage: @escaping @Sendable (AgentInferenceStage) async -> Void
  ) async throws -> (String, tokens: Int) {
    try await reply(system: system, user: user)
  }
}
extension VisualAgentBrain {
  public func reply(
    system: String,
    user: String,
    visualFrame: AuthorizedVisualFrame,
    onStage: @escaping @Sendable (AgentInferenceStage) async -> Void
  ) async throws -> (String, tokens: Int) {
    try await reply(system: system, user: user, visualFrame: visualFrame)
  }
}

/// Where a steering directive or clause originated.
public enum AgentInputSource: String, Equatable, Sendable {
  case typed
  case voice
  case system
}

/// How a mid-task directive modifies an active agent session.
public enum AgentSteerKind: String, Equatable, Sendable {
  /// Appends a complete follow-up clause without dropping preserved approvals or questions.
  case appendClause
  /// Corrects or redirects the active task: interrupts in-flight planning, drops stale queued steps,
  /// invalidates any stale unexecuted action approval (never visual consent), and re-plans.
  case correction
}

/// One validated mid-task user directive accepted by an agent session.
public struct AgentDirective: Identifiable, Equatable, Sendable {
  public let id: UUID
  public let kind: AgentSteerKind
  public let source: AgentInputSource
  public let text: String
  public let revision: Int
  public let acceptedAt: Date

  public init(
    id: UUID,
    kind: AgentSteerKind,
    source: AgentInputSource,
    text: String,
    revision: Int,
    acceptedAt: Date = Date()
  ) {
    self.id = id
    self.kind = kind
    self.source = source
    self.text = text
    self.revision = revision
    self.acceptedAt = acceptedAt
  }
}

/// Synchronous result returned when steering, appending a clause, or submitting a session directive.
public enum AgentCommandResult: Equatable, Sendable {
  /// Accepted into the active session. `interruptedPlanning` is true when an in-flight model call was cancelled.
  case accepted(directiveID: UUID, revision: Int, interruptedPlanning: Bool)
  /// Dropped because a directive with the same `id` was already processed in this session.
  case ignoredDuplicate(id: UUID)
  /// Ignored because no session is currently active.
  case ignoredInactive
  /// Rejected by validation (empty, incomplete clause, over-length, control/bidi characters, etc.).
  case rejected(String)
}

/// Fine-grained session phase preserving compatibility with `AgentLoop.State`.
public enum AgentSessionPhase: Equatable, Sendable {
  case idle
  case thinking
  /// Waiting for credential resolution or refresh before contacting the provider.
  case loadingCredentials
  /// Credentials are available and the provider reply is pending.
  case awaitingProvider
  case acting
  case paused(reason: String, waitingForUser: Bool)
  case confirming(id: UUID, step: String, reason: String)
  case asking(id: UUID, text: String, isVisualConsent: Bool)
  case finished(String)
  case stopped(String)

  public var isActive: Bool {
    switch self {
    case .thinking, .loadingCredentials, .awaitingProvider, .acting, .paused, .confirming, .asking:
      true
    case .idle, .finished, .stopped: false
    }
  }
}

/// Character and entry budgets enforced by `AgentBoundedContext`.
public struct AgentContextBudget: Equatable, Sendable {
  public var maxGoalCharacters: Int
  public var maxDirectiveCharacters: Int
  public var maxDirectives: Int
  public var maxHistoryEntries: Int
  public var maxHistoryEntryCharacters: Int
  public var maxNotes: Int
  public var maxNoteCharacters: Int
  public var maxPolicyWordsCharacters: Int
  public var maxTotalPromptCharacters: Int

  public static let `default` = AgentContextBudget()

  public init(
    maxGoalCharacters: Int = 2_000,
    maxDirectiveCharacters: Int = 1_000,
    maxDirectives: Int = 12,
    maxHistoryEntries: Int = 20,
    maxHistoryEntryCharacters: Int = 400,
    maxNotes: Int = 12,
    maxNoteCharacters: Int = 600,
    maxPolicyWordsCharacters: Int = 4_000,
    maxTotalPromptCharacters: Int = 30_000
  ) {
    self.maxGoalCharacters = max(120, maxGoalCharacters)
    self.maxDirectiveCharacters = max(1, maxDirectiveCharacters)
    self.maxDirectives = max(1, maxDirectives)
    self.maxHistoryEntries = max(1, maxHistoryEntries)
    self.maxHistoryEntryCharacters = max(80, maxHistoryEntryCharacters)
    self.maxNotes = max(0, maxNotes)
    self.maxNoteCharacters = max(40, maxNoteCharacters)
    self.maxPolicyWordsCharacters = max(200, maxPolicyWordsCharacters)
    self.maxTotalPromptCharacters = max(1_000, maxTotalPromptCharacters)
  }
}

/// Privacy-safe bounded-context metrics (no raw prompts, screen contents, or user words).
public struct AgentContextStats: Equatable, Sendable {
  public let goalCharacters: Int
  public let historyCount: Int
  public let droppedHistoryCount: Int
  public let notesCount: Int
  public let droppedNotesCount: Int
  public let directiveCount: Int
  public let droppedDirectiveCount: Int
  public let approvedWordsCharacters: Int
  public let totalPromptBudgetCharacters: Int
  public let estimatedPromptCharacters: Int

  public static func empty(budget: AgentContextBudget = .default) -> AgentContextStats {
    AgentContextStats(
      goalCharacters: 0,
      historyCount: 0,
      droppedHistoryCount: 0,
      notesCount: 0,
      droppedNotesCount: 0,
      directiveCount: 0,
      droppedDirectiveCount: 0,
      approvedWordsCharacters: 0,
      totalPromptBudgetCharacters: budget.maxTotalPromptCharacters,
      estimatedPromptCharacters: 0
    )
  }
}

/// Coherent read-only snapshot of the active or most recent agent session for UI wiring.
public struct AgentSessionSnapshot: Equatable, Sendable {
  public let taskID: UUID
  /// Real interactive session UUID (distinct from the per-task `taskID`).
  public let sessionID: UUID?
  public let phase: AgentSessionPhase
  public let loopState: AgentLoop.State
  public let isPaused: Bool
  public let pausedReason: String?
  public let revision: Int
  public let planGeneration: UInt64
  public let pendingConfirmationID: UUID?
  public let pendingQuestionID: UUID?
  public let queuedDirectiveCount: Int
  public let appliedDirectiveCount: Int
  /// Exact IDs of the applied directives retained in the session context, in application order.
  /// UI should match its own directive ID here instead of inferring completion from count changes.
  public let appliedDirectiveIDs: [UUID]
  public let discardedPlanCount: Int
  public let skippedDuplicateCount: Int
  public let contextStats: AgentContextStats
  public let baseGoal: String
  public let effectiveGoal: String
  public let grantedApps: [String]

  public init(
    taskID: UUID,
    sessionID: UUID? = nil,
    phase: AgentSessionPhase,
    loopState: AgentLoop.State,
    isPaused: Bool,
    pausedReason: String?,
    revision: Int,
    planGeneration: UInt64,
    pendingConfirmationID: UUID?,
    pendingQuestionID: UUID?,
    queuedDirectiveCount: Int,
    appliedDirectiveCount: Int,
    appliedDirectiveIDs: [UUID] = [],
    discardedPlanCount: Int,
    skippedDuplicateCount: Int,
    contextStats: AgentContextStats,
    baseGoal: String,
    effectiveGoal: String,
    grantedApps: [String]
  ) {
    self.taskID = taskID
    self.sessionID = sessionID
    self.phase = phase
    self.loopState = loopState
    self.isPaused = isPaused
    self.pausedReason = pausedReason
    self.revision = revision
    self.planGeneration = planGeneration
    self.pendingConfirmationID = pendingConfirmationID
    self.pendingQuestionID = pendingQuestionID
    self.queuedDirectiveCount = queuedDirectiveCount
    self.appliedDirectiveCount = appliedDirectiveCount
    self.appliedDirectiveIDs = appliedDirectiveIDs
    self.discardedPlanCount = discardedPlanCount
    self.skippedDuplicateCount = skippedDuplicateCount
    self.contextStats = contextStats
    self.baseGoal = baseGoal
    self.effectiveGoal = effectiveGoal
    self.grantedApps = grantedApps
  }

  /// True when the exact directive `id` has been applied and is retained in the session context.
  public func hasAppliedDirective(_ id: UUID) -> Bool {
    appliedDirectiveIDs.contains(id)
  }
}
