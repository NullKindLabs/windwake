import Foundation

/// Expected arrival state checked before a planned step following a later `open`/`url`/`search` may act.
public struct StepExpectation: Equatable, Sendable {
  public let app: String?
  public let host: String?
  public let control: String?

  public init(app: String? = nil, host: String? = nil, control: String? = nil) {
    let clean: (String?) -> String? = { raw in
      let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return trimmed.isEmpty ? nil : trimmed
    }
    self.app = clean(app)
    self.host = clean(host)
    self.control = clean(control)
  }

  /// A control alone says nothing about where the task has arrived.
  public var isEmpty: Bool { app == nil && host == nil }

  func matchesArrival(on screen: ScreenState) -> Bool {
    if let app, screen.app.lowercased() != app.lowercased() {
      return false
    }
    if let host {
      // The address itself; a title can say anything.
      let wanted = host.lowercased()
      guard let here = screen.host?.lowercased(), here == wanted || here.hasSuffix("." + wanted) || here == "www." + wanted
      else { return false }
    }
    if let control {
      let found = screen.named(control, kind: nil, forTyping: false, isLoose: false)
      if case .one = found {
        return true
      }
      return screen.line(named: control) != nil
    }
    return true
  }
}

/// A step for something that is not on screen yet, such as an entry of a menu that the step before
/// it opens. It goes by name, and is looked up when its turn comes.
public struct LaterStep: Equatable, Sendable {
  public enum Act: Equatable, Sendable {
    case click, open
    case type(text: String, submit: Bool)
    case show(text: String, waits: Bool)
  }
  public let act: Act
  public let name: String
  /// Only settles which one is meant when several have the name.
  public let kind: ScreenControl.Kind?
  /// Optional arrival check required when this step follows a later `open`/`url`/`search`.
  public let expect: StepExpectation?
  public init(
    _ act: Act,
    name: String,
    kind: ScreenControl.Kind? = nil,
    expect: StepExpectation? = nil
  ) {
    self.act = act
    self.name = name
    self.kind = kind
    self.expect = expect
  }
  var summary: String {
    let name = "“\(ScreenState.clean(name, 60))”"
    return switch act {
    case .click: "Click \(name)"
    case .open: "Open \(name)"
    case .type(let text, _): "Type “\(ScreenState.clean(text, 60))” in \(name)"
    case .show(let text, _): "Show “\(ScreenState.clean(text, 60))” at \(name)"
    }
  }
}

/// How the task ends once the steps it comes with have worked: what is said, and the texts of which
/// each one alone shows it on the screen. Without any of them, nothing is said and the model looks again.
public struct PlannedFinish: Equatable, Sendable {
  public let say: String
  public let see: [String]
  public init(say: String, see: String...) {
    self.init(say: say, see: see)
  }
  public init(say: String, see: [String]) {
    self.say = say
    self.see = see
  }
}

/// All that one reply of the model asks for.
public struct AgentPlan: Equatable, Sendable {
  public enum Item: Equatable, Sendable {
    case now(AgentStep)
    case later(LaterStep)
    var isShow: Bool {
      switch self {
      case .now(let step): return step.isShow
      case .later(let step):
        if case .show = step.act { return true }
        return false
      }
    }
    /// Changes nothing and waits for nobody.
    var pointsOut: Bool {
      switch self {
      case .now(let step): return step.isShow && !step.waitsForUser
      case .later(let step):
        if case .show(_, false) = step.act { return true }
        return false
      }
    }
  }
  public let items: [Item]
  public let finish: PlannedFinish?
  public let note: String?
}

/// A step that waits for its turn, with the screen its numbers are from.
struct PlannedStep {
  let item: AgentPlan.Item
  let shown: ScreenState
  var isShow: Bool { item.isShow }
  var summary: String {
    switch item {
    case .now(let step): step.summary(on: shown)
    case .later(let step): step.summary
    }
  }
}

/// Finds what a planned step means on the screen there is now, and decides whether it may run there.
///
/// The model has not seen this screen. So only what cannot do harm runs without a new look: one thing
/// that bears the name, in the same app, at most one page further. Anything that sends, pays,
/// deletes, saves or agrees goes back to the model, which then sees the screen first.
enum PlanAhead {
  enum Found: Equatable {
    case step(AgentStep)
    /// Not there yet; it may still come.
    case missing
    case drop(String)
  }

  /// A step that is `taught` was done by the user themselves before, so nobody has to look first. What
  /// is serious is still asked about, by the rules every step goes through.
  static func resolve(_ planned: PlannedStep, on screen: ScreenState, isTaught: Bool = false) -> Found {
    let isSeen = isTaught || screen.hasSameControls(as: planned.shown)
    switch planned.item {
    case .later(let step):
      if let expect = step.expect, !expect.matchesArrival(on: screen) {
        return .missing
      }
      return find(step, on: screen, isSeen: isSeen, isTaught: isTaught)
    case .now(let step):
      if isSeen { return .step(step) }
      return carry(step, from: planned.shown, to: screen)
    }
  }

  /// The next step could run now. When the step before it did nothing, that means it would run on what
  /// was there already, such as the old conversation instead of a new one.
  static func isThere(_ planned: PlannedStep, on screen: ScreenState) -> Bool {
    resolve(planned, on: screen) != .missing
  }

  /// `step` was made for `shown`. Typing into a form or opening a list adds and removes controls and
  /// so moves the numbers; the control that was meant is still the same one.
  private static func carry(_ step: AgentStep, from shown: ScreenState, to screen: ScreenState) -> Found {
    // Drawing and placing windows need no screen controls and survive app changes.
    if step.isScreenless { return .step(step) }
    guard screen.app == shown.app else { return .drop("another app is in front") }
    func same(_ id: Int, _ make: (Int) -> AgentStep) -> Found {
      guard let old = shown.control(id) else { return .drop("it is not on screen") }
      guard let now = screen.counterpart(of: id, on: shown) else { return .drop("it is not there any more") }
      // The same button may mean something else once a question is in front of it.
      if AgentPolicy.isRisky(old.label), screen.topic != shown.topic || asks(screen, since: shown) {
        return .drop("the screen has to be looked at first")
      }
      return .step(make(now))
    }
    switch step {
    // Pointing at something does nothing to it.
    case .show(let id, let text, let waits):
      return screen.counterpart(of: id, on: shown).map { .step(.show(id: $0, text: text, waits: waits)) }
        ?? .drop("it is not there any more")
    // An answer only follows what was pointed out.
    case .showMenu, .answer: return .step(step)
    // The menu bar belongs to the app and not to a page in it. A command that is hard to undo is looked at first.
    case .menu(let path): return AgentPolicy.isRisky(path.last ?? "") ? .drop("the screen has to be looked at first") : .step(step)
    case .click(let id): return same(id) { .click($0) }
    case .openItem(let id): return same(id) { .openItem($0) }
    case .type(let id, let text, let submit): return same(id) { .type(id: $0, text: text, submit: submit) }
    case .clickText(let text):
      guard !AgentPolicy.isRisky(text) else { return .drop("the screen has to be looked at first") }
      return screen.line(named: text) == nil ? .missing : .step(step)
    case .press(let key):
      switch key {
      case .enter: return entersHarmlessly(on: screen) ? .step(step) : .drop("the screen has to be looked at first")
      case .closeTab: return .drop("the screen has to be looked at first")
      default: return .step(step)
      }
    case .find: return .step(step)
    case .scroll(let direction, let id):
      guard let id else { return .step(step) }
      return same(id) { .scroll(direction, in: $0) }
    default: return .drop("the screen has to be looked at first")
    }
  }

  private static func find(_ step: LaterStep, on screen: ScreenState, isSeen: Bool, isTaught: Bool) -> Found {
    let types = if case .type = step.act { true } else { false }
    let shows = if case .show = step.act { true } else { false }
    switch screen.named(step.name, kind: step.kind, forTyping: types, isLoose: isTaught) {
    case .none:
      // Some pages make plain text work like a button.
      if !types, !shows, !AgentPolicy.isRisky(step.name), screen.line(named: step.name) != nil {
        return .step(.clickText(step.name))
      }
      return .missing
    case .several: return .drop("several things are called “\(ScreenState.clean(step.name, 60))”")
    case .one(let id):
      guard let control = screen.control(id) else { return .missing }
      if case .show(let text, let waits) = step.act { return .step(.show(id: id, text: text, waits: waits)) }
      if control.isSecure { return .drop("password fields are off limits") }
      if !types, !control.acceptsText, AgentPolicy.isRisky(control.label), !isSeen {
        return .drop("the screen has to be looked at first")
      }
      switch step.act {
      case .click: return .step(.click(id))
      case .open: return .step(.openItem(id))
      case .show: return .missing
      case .type(let text, let submit):
        // Return in a field nobody has seen could send something.
        let isSearch = control.isSearch || control.isAddressBar
          || !Set(AgentPolicy.words(control.label)).isDisjoint(with: ["search", "filter", "find"])
        return .step(.type(id: id, text: text, submit: submit && (isSearch || isSeen)))
      }
    }
  }

  /// Return picks the first entry of a list or starts a search; in a message it would send.
  private static func entersHarmlessly(on screen: ScreenState) -> Bool {
    screen.controls.contains { $0.isFocused && $0.kind == .field && !$0.isSecure && !AgentPolicy.isMessage($0) }
  }

  private static let answers: Set<String> = [
    "ok", "cancel", "yes", "no", "close", "dismiss", "got it", "accept", "allow", "agree", "continue",
    "not now", "don't allow", "confirm",
  ]
  /// A question came up that was not there before.
  static func asks(_ screen: ScreenState, since before: ScreenState) -> Bool {
    func buttons(_ screen: ScreenState) -> Set<String> {
      Set(
        screen.controls.filter { !$0.isBrowserUI && ($0.kind == .button || $0.kind == .link) }
          .map { $0.label.lowercased().trimmingCharacters(in: .whitespaces) }
      ).intersection(answers)
    }
    return !buttons(screen).subtracting(buttons(before)).isEmpty
  }

  // MARK: The end

  private static let troubles: Set<String> = [
    "error", "failed", "failure", "unable", "invalid", "required", "denied", "expired", "oops",
    "wrong", "unavailable", "couldn't", "cannot", "can't", "unsaved",
  ]
  fileprivate static let denials: Set<String> = [
    "not", "no", "never", "nothing", "none", "isn't", "wasn't", "weren't", "aren't", "hasn't", "haven't",
    "didn't", "doesn't", "don't", "won't", "nor", "without", "un", "before", "until", "pending",
  ]
  private static let questions: Set<String> = [
    "what", "what's", "which", "who", "whose", "when", "where", "why", "how", "is", "are", "does", "do",
    "did", "was", "were", "should",
  ]
  private static let telling: Set<String> = [
    "summarize", "summarise", "explain", "compare", "read", "count", "cheapest", "best",
    "price", "check", "describe", "report", "list", "recommend",
  ]

  /// The user wants to know something. That is answered from the screen, never foretold.
  static func wantsAnswer(_ goal: String) -> Bool {
    let clauses = goal.lowercased().replacingOccurrences(of: "’", with: "'").split { ".;,!?\n".contains($0) }
    if goal.contains("?") { return true }
    for clause in clauses {
      let words = clause.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
      let lead = words.drop { ["and", "then", "also", "please", "so", "okay", "ok", "hey"].contains($0) }
      if let first = lead.first, questions.contains(first) { return true }
      for (index, word) in words.enumerated() {
        if telling.contains(word) { return true }
        if ["find", "get", "give", "show", "let", "tell"].contains(word), index + 1 < words.count, words[index + 1] == "me",
          word != "show"
        { return true }
        if questions.contains(word), index > 0, ["me", "out", "and", "see", "then", "tell"].contains(words[index - 1]) {
          return true
        }
      }
    }
    return false
  }

  fileprivate static func plainWords(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'").split { !$0.isLetter && $0 != "'" }.map(String.init)
  }

  /// True only when the screen itself shows that it worked: the words are there now and were not
  /// before the steps, and nothing went wrong or asks something.
  static func isReached(_ finish: PlannedFinish, from before: ScreenState, to now: ScreenState, goal: String) -> Bool {
    guard !wantsAnswer(goal), !asks(now, since: before) else { return false }
    // Every line once: the checks below look at all of them again and again.
    let texts = now.lines.map { Told(ScreenState.content($0)) }
    let oldTexts = before.lines.map { Told(ScreenState.content($0)) }
    let old = Set(oldTexts.map(\.words)), oldKinds = Set(oldTexts.map(\.withoutNumbers))
    let new = Set(now.lines.indices.filter { !now.hidden.contains($0) && !old.contains(texts[$0].words) })
    let hasTrouble = new.contains { texts[$0].plain.count < 40 && !troubles.isDisjoint(with: texts[$0].plain) }
    guard !hasTrouble else { return false }
    let sends = AgentPolicy.wantsToSend(in: goal)
    let title = Told(now.window), oldTitle = Told(before.window)
    // "Inbox (13)" after "Inbox (12)" is the same page.
    let isNewTitle = title.withoutNumbers != oldTitle.withoutNumbers
    let shown = now.lines.indices.filter { index in
      if now.hidden.contains(index) || now.browserLines.contains(index) && !new.contains(index) { return false }
      guard case .control(let control) = now.lines[index] else { return true }
      // What still stands in a field has not been sent.
      if sends, control.acceptsText { return false }
      return !control.isBrowserUI || control.isAddressBar
    }
    return finish.see.contains { see in
      // SCREEN puts short lines on one, with | between them. All must be there, and one must be new.
      let pieces = see.split(separator: "|").map { Told(String($0)) }.filter { !$0.words.isEmpty }
      guard !pieces.isEmpty else { return false }
      // For each piece the lines that show it, and whether that is news there.
      var spots: [[Int: Bool]] = []
      var isNew = false
      for piece in pieces {
        // "Page 2" after "Page 1" is one when the number was expected.
        if isNewTitle || !sends && piece.hasNumber && !oldTitle.tells(piece), title.tells(piece) {
          isNew = true
          continue
        }
        let places = shown.filter { texts[$0].tells(piece) }
        guard !places.isEmpty else { return false }
        // "Sent 13" after "Sent 12" says nothing about "Sent": something else counted on.
        spots.append(
          Dictionary(uniqueKeysWithValues: places.map {
            ($0, new.contains($0) && (piece.hasNumber || !oldKinds.contains(texts[$0].withoutNumbers)))
          }))
      }
      guard let end = together(spots), end || isNew else { return false }
      // Of a message, only what was nowhere before speaks: there may be others that were sent.
      return !sends || isNewTitle || together(pieces.map { piece in
          Dictionary(uniqueKeysWithValues: oldTexts.indices.filter { oldTexts[$0].tells(piece) }.map { ($0, false) })
        }) == nil
    }
  }

  /// A text as the proof of an end looks at it.
  private struct Told {
    let words: [String]
    /// With "don't" and the like in one piece.
    let plain: [String]
    let withoutNumbers: [String]
    var hasNumber: Bool { withoutNumbers.count < words.count }

    init(_ text: String) {
      words = AgentPolicy.words(ScreenState.folded(text))
      plain = plainWords(text)
      withoutNumbers = words.filter { !$0.contains(where: \.isNumber) }
    }
    /// "Not sent" holds the word "sent" too, and does not tell it.
    func tells(_ part: Told) -> Bool {
      ScreenState.tells(words, part.words) && Set(plain).intersection(denials).isSubset(of: part.plain)
    }
  }
}

extension PlanAhead {
  /// Whether the pieces stand together in their order, each at most one line after the one before: the
  /// state of one row does not prove anything about another. Nil when they do not, else whether one of
  /// those very lines is new.
  static func together(_ spots: [[Int: Bool]]) -> Bool? {
    guard var ends = spots.first else { return false }
    for places in spots.dropFirst() {
      var next: [Int: Bool] = [:]
      for (place, isNew) in places {
        let before = (place - 2...place).compactMap { ends[$0] }
        if !before.isEmpty { next[place] = isNew || before.contains(true) }
      }
      ends = next
    }
    return ends.isEmpty ? nil : ends.values.contains(true)
  }
}

extension ScreenState {
  /// Which of the names of a menu is meant: "Export…" is the "Export" somebody asks for, and one that
  /// two of them begin with is neither.
  public static func match(_ wanted: String, in names: [String]) -> Int? {
    func plain(_ text: String) -> [String] { AgentPolicy.words(folded(text)) }
    let wanted = plain(wanted), all = names.map(plain)
    guard !wanted.isEmpty else { return nil }
    if let same = all.firstIndex(of: wanted) { return same }
    let near = all.indices.filter { !all[$0].isEmpty && all[$0].starts(with: wanted) }
    return near.count == 1 ? near[0] : nil
  }

  enum Named: Equatable { case none, several, one(Int) }

  /// The control called `name`: the same words first, then the one that begins with them, such as
  /// "Varanasi (VNS), India" for "Varanasi". What is in view comes before what is not.
  ///
  /// With `isLoose` a count at the end may differ: "Inbox (12)" is still the "Inbox (9)" of yesterday.
  /// Any other number is part of a name, as in "Account 123".
  func named(_ name: String, kind: ScreenControl.Kind?, forTyping types: Bool, isLoose: Bool = false) -> Named {
    let wanted = AgentPolicy.words(Self.folded(name))
    guard !wanted.isEmpty else { return .none }
    var all: [(control: ScreenControl, words: [String], isHidden: Bool)] = []
    for (index, line) in lines.enumerated() {
      guard case .control(let control) = line, !control.isBrowserUI, !types || control.acceptsText else { continue }
      all.append((control, AgentPolicy.words(Self.folded(control.label)), hidden.contains(index)))
    }
    func uncounted(_ text: String) -> String? {
      guard let count = text.firstMatch(of: /\s*[(\[]\s*[\d.,]{1,7}\+?\s*[)\]]\s*$/) else { return nil }
      return Self.folded(String(text[..<count.range.lowerBound]))
    }
    var ways = [{ $0.words == wanted }, { $0.words.starts(with: wanted) }]
      as [((control: ScreenControl, words: [String], isHidden: Bool)) -> Bool]
    if isLoose, let plain = uncounted(name), !plain.isEmpty {
      ways.append { (uncounted($0.control.label) ?? Self.folded($0.control.label)) == plain }
    }
    for fits in ways {
      var found = all.filter(fits)
      guard !found.isEmpty else { continue }
      for narrow in [{ $0.control.kind == kind }, { !$0.isHidden }]
        as [((control: ScreenControl, words: [String], isHidden: Bool)) -> Bool] where found.count > 1
      {
        let less = found.filter(narrow)
        if !less.isEmpty { found = less }
      }
      return found.count == 1 ? .one(found[0].control.id) : .several
    }
    return .none
  }

  /// All of `wanted` in its order and without a gap, but for names of things before a number: "Opened
  /// 143" for "Opened job 143". A number between them speaks of something else: "Opened 7 of 143".
  static func tells(_ all: [String], _ wanted: [String]) -> Bool {
    guard let head = wanted.first else { return false }
    return all.indices.contains { start in
      guard all[start] == head else { return false }
      var at = start + 1, gap = 0
      for word in wanted.dropFirst() {
        if word.contains(where: \.isNumber) {
          while gap < 2, at < all.count, all[at] != word, !all[at].contains(where: \.isNumber) { at += 1; gap += 1 }
        }
        guard at < all.count, all[at] == word else { return false }
        at += 1
      }
      return true
    }
  }

  /// All the words of `part`, in their order.
  static func says(_ text: String, _ part: String) -> Bool {
    let words = AgentPolicy.words(folded(part))
    return !words.isEmpty
      && (" " + AgentPolicy.words(folded(text)).joined(separator: " ") + " ").contains(" " + words.joined(separator: " ") + " ")
  }
}

extension AgentStep {
  /// Clicking and Return are done for what comes of them. Putting the cursor into a field is not.
  func shouldChangeScreen(_ screen: ScreenState) -> Bool {
    switch self {
    case .click(let id): screen.control(id)?.acceptsText != true
    case .openItem, .clickText, .menu, .press(.enter): true
    default: false
    }
  }
}
