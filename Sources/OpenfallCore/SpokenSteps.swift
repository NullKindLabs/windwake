import Foundation

/// Something Windwake can do at once, without a model: it is harmless and easily undone.
public enum SpokenStep: Equatable, Sendable {
  case open(String)
  case visit(name: String, url: URL, browser: String?)
  /// `place` is the site whose own search is used; nil for the web.
  case search(query: String, place: String?, url: URL, browser: String?)

  /// What a task is told about it.
  public var done: String {
    switch self {
    case .open(let app): return "Opened \(app)"
    case .visit(let name, let url, let browser):
      return "Opened \(name) (\(url.host() ?? ""))" + (browser.map { " in \($0)" } ?? "")
    case .search(let query, let place, _, _):
      return "Searched \(place ?? "the web") for “\(query)”; the results are open"
    }
  }

  /// The same thing, although two recognizers wrote it a little differently.
  public func isSame(as other: SpokenStep) -> Bool {
    switch (self, other) {
    case (.open(let a), .open(let b)): return a == b
    case (.visit(_, let a, let one), .visit(_, let b, let two)):
      return a == b && Self.agree(one, two)
    case (.search(let a, let x, _, let one), .search(let b, let y, _, let two)):
      return x == y && Self.agree(one, two) && Self.isAlike(a, b)
    default: return false
    }
  }

  private static func agree(_ a: String?, _ b: String?) -> Bool { a == nil || b == nil || a == b }

  private static func isAlike(_ a: String, _ b: String) -> Bool {
    let small: Set<String> = ["the", "a", "an", "about", "for", "on", "of"]
    let one = AgentPolicy.words(a).filter { !small.contains($0) }
    let two = AgentPolicy.words(b).filter { !small.contains($0) }
    if one.joined() == two.joined() { return true }
    return one.count == two.count && !one.isEmpty
      && zip(one, two).allSatisfy { SiteBook.likeness($0, $1) >= 0.8 }
  }
}

/// The names a step can hold: installed apps, well-known sites, and the user's own sites.
public struct SpokenNames: Sendable {
  let apps: [String: String]
  let browsers: [String: String]
  let places: [String: KnownPlace]
  let sites: SiteBook
  /// What names begin with, for those of more than one word.
  let beginnings: Set<String>

  public init(
    apps: [String], browsers: Set<String> = [], sites: SiteBook = SiteBook(), region: String? = nil
  ) {
    var names: [String: Set<String>] = [:]
    for app in Set(apps + AppNames.builtinNames) where !AgentPolicy.isBlocked(app: app) {
      for spoken in Self.spoken(app) { names[spoken, default: []].insert(app) }
    }
    // The full name wins over the short form of another app; a name two apps share opens neither.
    self.apps = names.reduce(into: [:]) { result, entry in
      if let whole = entry.value.first(where: { Self.key($0) == entry.key }) {
        result[entry.key] = whole
      } else if entry.value.count == 1 {
        result[entry.key] = entry.value.first
      }
    }
    self.browsers = self.apps.filter { browsers.contains($0.value) }
    var places: [String: KnownPlace] = [:]
    for place in KnownPlace.all(region: region) { for name in place.spoken { places[name] = place } }
    self.places = places
    self.sites = sites
    var beginnings: Set<String> = []
    for name in Array(self.apps.keys) + Array(places.keys) {
      let words = name.split(separator: " ")
      for count in 1..<max(1, words.count) { beginnings.insert(words.prefix(count).joined(separator: " ")) }
    }
    self.beginnings = beginnings
  }

  /// Words for a speech recognizer to expect.
  public var vocabulary: [String] {
    Array(Set(apps.values.flatMap { AppNames.names(of: $0).map(AppNames.plain) })).sorted() + Array(Set(places.values.map(\.name))).sorted()
  }

  static func key(_ name: String) -> String {
    name.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "+" }.joined(separator: " ")
  }

  private static func spoken(_ app: String) -> [String] {
    var result: [String] = []
    for whole in AppNames.names(of: app).map(key) where !whole.isEmpty {
      for form in [whole] + AppNames.shortForms(of: whole) {
        result.append(form)
        result += AppNames.spokenNumbers(in: form)
      }
      if whole == "visual studio code" { result += ["vs code", "vscode", "v s code"] }
    }
    return result
  }
}

/// Where a search belongs, and which browser is meant, from what was said before.
public struct SpokenScene: Equatable, Sendable {
  public var browser: String?
  /// The site that is open there, as it is named in `KnownPlace`; empty for a site without a search.
  public var site: String?
  /// An app that is no browser came last: a search there is not one of the web.
  public var isInApp = false
  public init(browser: String? = nil, site: String? = nil) {
    self.browser = browser
    self.site = site
  }
}

/// Reads a sentence that is still being said as steps. Only what the sentence plainly begins with
/// counts: a question, a story or anything unknown ends the steps, and the rest is for a task.
public struct SpokenSteps: Equatable, Sendable {
  public struct Item: Equatable, Sendable {
    public let step: SpokenStep
    /// The words after it belong to something else, so it cannot change any more.
    public let isClosed: Bool
    /// The whole name of an app was said, and no other name goes on from there: "open Brave Browser".
    public let isCertain: Bool
    /// Another known name begins with these words: "Visual Studio", "Google".
    public let mayGrow: Bool

    init(step: SpokenStep, isClosed: Bool, isCertain: Bool = false, mayGrow: Bool = false) {
      (self.step, self.isClosed, self.isCertain, self.mayGrow) = (step, isClosed, isCertain, mayGrow)
    }
  }
  public private(set) var items: [Item] = []
  /// Everything from the first part that is no such step.
  public private(set) var rest: String?
  /// It ends in the middle of something: "and then", "go to", "search for the".
  public private(set) var isOpenEnded = false
  /// "No", "actually", "don't": what was said before may not be wanted.
  public private(set) var isRevised = false
  public private(set) var scene: SpokenScene

  public init(_ text: String, names: SpokenNames, scene: SpokenScene = SpokenScene()) {
    self.init(Self.strippingEchoFragment(Self.tokens(HindiOrders.english(text))), names: names, scene: scene, lastWasOpen: false)
  }

  private init(_ words: [Token], names: SpokenNames, scene: SpokenScene, lastWasOpen: Bool) {
    self.scene = scene
    guard Self.firstRevision(in: words) == nil else {
      isRevised = true
      rest = Self.text(words[...])
      return
    }
    var reader = Reader(words: words, names: names, scene: scene, lastWasOpen: lastWasOpen)
    reader.read()
    items = reader.items
    rest = reader.rest
    isOpenEnded = reader.isOpenEnded
    self.scene = reader.scene
  }

  /// For "open Brave, no, Chrome": the steps of the part after the last change of mind. Nil when it
  /// takes more than such steps to understand it.
  public static func corrected(
    _ text: String, names: SpokenNames, scene: SpokenScene = SpokenScene()
  ) -> SpokenSteps? {
    let words = tokens(text)
    var start = 0
    while let mark = firstRevision(in: Array(words[start...])) {
      // "Don't open it" is an order of its own, not a second thought.
      guard !mark.isRefusal else { return nil }
      start += mark.end
    }
    guard start > 0, start < words.count else { return nil }
    let steps = SpokenSteps(Array(words[start...]), names: names, scene: scene, lastWasOpen: true)
    return steps.items.isEmpty || steps.rest != nil || steps.isOpenEnded ? nil : steps
  }

  /// Steps that appeared before a revision marker ("no", "actually") so a live update that later
  /// drops the correction word cannot resurrect and execute them.
  public static func beforeRevision(
    _ text: String, names: SpokenNames, scene: SpokenScene = SpokenScene()
  ) -> [SpokenStep] {
    let words = tokens(text)
    var collected: [SpokenStep] = []
    var start = 0
    while let mark = firstRevision(in: Array(words[start...])) {
      guard !mark.isRefusal else { return collected }
      let prefix = Array(words[start..<(start + mark.start)])
      if !prefix.isEmpty {
        collected.append(
          contentsOf: SpokenSteps(prefix, names: names, scene: scene, lastWasOpen: start > 0)
            .items.map(\.step))
      }
      start += mark.end
    }
    return collected
  }

  /// The items of a finished sentence that were not done yet. Each thing done counts once, so what
  /// is asked for twice is done twice.
  public static func remaining(_ items: [Item], done: [SpokenStep]) -> [SpokenStep] {
    var left = done
    var result: [SpokenStep] = []
    for item in items {
      if let index = left.firstIndex(where: { item.step.isSame(as: $0) }) {
        left.remove(at: index)
      } else {
        result.append(item.step)
      }
    }
    return result
  }

  /// Outcome when comparing a late final transcript against local steps already executed.
  public enum LateFinalOutcome: Equatable, Sendable {
    /// Same command or likely mishearing of what already ran: do nothing.
    case ignore
    /// Executed prefix plus genuine new work: run only the remaining steps/rest.
    case continueWith(remaining: [SpokenStep], rest: String?)
    /// Different target than what already ran: do NOT run automatically, ask with "Do it".
    case confirmConflict(newText: String, prompt: String)
  }

  /// Compares a late final transcript with local steps already executed in the same utterance,
  /// matching ordered steps from the executed prefix first.
  public static func compareLateFinal(
    turnWasClear: Bool,
    turnIsWhole: Bool,
    done: [SpokenStep],
    finalSteps: SpokenSteps,
    finalText: String
  ) -> LateFinalOutcome {
    guard !done.isEmpty else {
      return .continueWith(remaining: finalSteps.items.map(\.step), rest: finalSteps.rest)
    }
    let finalOnly = finalSteps.items.map(\.step)
    var prefix = 0
    while prefix < done.count, prefix < finalOnly.count, done[prefix].isSame(as: finalOnly[prefix]) {
      prefix += 1
    }
    // Executed prefix matched in full: ignore if exact same, otherwise run only the continuation
    // (even when the live turn had been marked clear and whole).
    if prefix == done.count {
      let restSteps = Array(finalOnly[prefix...])
      if restSteps.isEmpty && finalSteps.rest == nil && !finalSteps.isOpenEnded {
        return .ignore
      }
      return .continueWith(remaining: restSteps, rest: finalSteps.rest)
    }
    // First conflicting step holds for confirmation, even when there is a rest or a shared later step.
    if prefix < finalOnly.count {
      let didText = done.dropFirst(prefix).map(shortDescription).joined(separator: ", ")
      let meantText = finalOnly.dropFirst(prefix).map(shortDescription).joined(separator: ", ")
      return .confirmConflict(
        newText: finalText,
        prompt: "Opened \(didText). Did you mean \(meantText)?"
      )
    }
    // Fewer parsed steps than executed: ignore ONLY a genuine mishearing of the same short
    // command (never swallow a final that carries real extra work such as "and tell me..." or
    // "delete all files").
    if prefix == 0 && finalOnly.isEmpty && finalSteps.rest != nil && !finalSteps.isOpenEnded {
      if isLikelyMishearing(finalText, of: done)
        || (turnWasClear && turnIsWhole && isSameShortCommandMishearing(finalText, of: done))
      {
        return .ignore
      }
    }
    if turnWasClear && turnIsWhole && !finalSteps.isOpenEnded && isLikelyMishearing(finalText, of: done) {
      return .ignore
    }
    if finalSteps.rest != nil {
      return .continueWith(remaining: [], rest: finalSteps.rest)
    }
    return .ignore
  }

  /// True when a non-parsed final text is the same short opening command with a misheard target
  /// (e.g. "Open nose" / "Open North" for `open("Notes")`), with no continuation clause.
  private static func isSameShortCommandMishearing(_ finalText: String, of done: [SpokenStep]) -> Bool {
    guard done.count == 1, case .open = done[0] else { return false }
    let words = finalText.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    guard words.count >= 2, words.count <= 4,
      ["open", "launch", "start"].contains(words[0])
    else { return false }
    let extras: Set<String> = [
      "and", "then", "also", "check", "tell", "find", "search", "send", "delete", "remove",
      "create", "write", "draft", "run", "close", "quit", "go", "visit",
    ]
    return !words.dropFirst().contains(where: { extras.contains($0) })
  }

  private static func shortDescription(_ step: SpokenStep) -> String {
    switch step {
    case .open(let app): return app
    case .visit(let name, _, _): return name
    case .search(let query, let place, _, _):
      return place.map { "\($0) search for \(query)" } ?? "search for \(query)"
    }
  }

  /// Drops a trailing noise fragment that is a strict prefix of the word right before it
  /// (for example "Open Brave Browser bro"), while keeping short real words such as "no".
  static func strippingEchoFragment(_ words: [Token]) -> [Token] {
    guard words.count >= 2 else { return words }
    let last = words[words.count - 1].key
    let prev = words[words.count - 2].key
    let keep: Set<String> = ["no", "on", "in", "to", "or", "is", "it", "at", "by", "of", "up", "go", "me", "my", "we", "us", "an", "as", "do"]
    guard last.count >= 2, last.count < prev.count, prev.hasPrefix(last), !keep.contains(last)
    else { return words }
    return Array(words.dropLast())
  }

  /// True when `finalText` looks like a mishearing of the already-done local steps rather than a
  /// new request (no continuation connector, similar length, shared verb/word likeness).
  static func isLikelyMishearing(_ finalText: String, of done: [SpokenStep]) -> Bool {
    let words = tokens(finalText).map(\.key)
    guard !words.isEmpty else { return true }
    let connectors: Set<String> = ["and", "then", "also", "plus", "next"]
    if words.contains(where: connectors.contains) { return false }
    let doneWords: [String] = done.flatMap { step -> [String] in
      switch step {
      case .open(let app): return ["open"] + SpokenNames.key(app).split(separator: " ").map(String.init)
      case .visit(let name, _, _): return ["go", "to"] + SpokenNames.key(name).split(separator: " ").map(String.init)
      case .search(let query, _, _, _): return ["search"] + AgentPolicy.words(query)
      }
    }
    guard !doneWords.isEmpty, words.count <= doneWords.count + 1 else { return false }
    let verbMatches: Bool = {
      let openVerbs: Set<String> = ["open", "launch", "start", "switch"]
      let goVerbs: Set<String> = ["go", "open", "visit", "navigate"]
      let searchVerbs: Set<String> = ["search", "find", "google", "look"]
      guard let first = done.first, let w = words.first else { return false }
      switch first {
      case .open: return openVerbs.contains(w)
      case .visit: return goVerbs.contains(w)
      case .search: return searchVerbs.contains(w)
      }
    }()
    guard verbMatches else { return false }
    let nameDone = doneWords.dropFirst()
    let nameFinal = words.dropFirst()
    if !nameDone.isEmpty, !nameFinal.isEmpty {
      let shared = nameDone.filter { target in
        nameFinal.contains { SiteBook.likeness(target, $0) >= 0.7 }
      }.count
      if Double(shared) / Double(nameDone.count) >= 0.5 { return true }
    }
    return SiteBook.likeness(words.joined(separator: " "), doneWords.joined(separator: " ")) >= 0.65
  }

  // MARK: Words

  struct Token: Equatable, Sendable {
    /// As it was written, without the punctuation around it.
    let raw: String
    let key: String
    /// Followed by a comma, a full stop or the like.
    let hasBreak: Bool
  }

  static func tokens(_ text: String) -> [Token] {
    text.replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace)
      .compactMap { part in
        let marks = CharacterSet(charactersIn: ".,;:!?…\"“”()[]")
        let raw = String(part).trimmingCharacters(in: marks)
        guard !raw.isEmpty, raw.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let hasBreak = part.last.map { ".,;:!?…".contains($0) } ?? false
        return Token(raw: raw, key: raw.lowercased(), hasBreak: hasBreak)
      }
  }

  fileprivate static func text(_ words: ArraySlice<Token>) -> String {
    words.map(\.raw).joined(separator: " ")
  }

  private static func firstRevision(in words: [Token]) -> (start: Int, end: Int, isRefusal: Bool)? {
    let single: Set<String> = [
      "no", "nope", "wait", "actually", "instead", "sorry", "rather", "oops",
    ]
    let refusals: Set<String> = [
      "don't", "dont", "not", "never", "cancel", "stop", "nevermind", "without", "undo",
    ]
    let phrases = [
      ["i", "mean"], ["i", "meant"], ["make", "that"], ["scratch", "that"], ["forget", "that"],
      ["forget", "it"], ["hold", "on"],
    ]
    for (index, word) in words.enumerated() {
      if refusals.contains(word.key) { return (index, index + 1, true) }
      if single.contains(word.key) { return (index, index + 1, false) }
      for phrase in phrases where words[index...].prefix(phrase.count).map(\.key) == phrase {
        return (
          index, index + phrase.count, phrase == ["forget", "it"] || phrase == ["forget", "that"]
        )
      }
    }
    return nil
  }
}

// MARK: - Reader

private struct Reader {
  typealias Token = SpokenSteps.Token
  let words: [Token]
  let names: SpokenNames
  var scene: SpokenScene
  var lastWasOpen: Bool
  var items: [SpokenSteps.Item] = []
  var rest: String?
  var isOpenEnded = false
  private var at = 0

  init(words: [Token], names: SpokenNames, scene: SpokenScene, lastWasOpen: Bool) {
    self.words = words
    self.names = names
    self.scene = scene
    self.lastWasOpen = lastWasOpen
  }

  private static let links: Set<String> = [
    "and", "then", "also", "next", "afterwards", "plus", "after", "meanwhile",
  ]
  private static let fillers: [[String]] = [
    ["i", "would", "like", "you", "to"], ["i", "want", "you", "to"], ["i", "need", "you", "to"],
    ["i'd", "like", "you", "to"], ["go", "ahead", "and"], ["i", "want", "to"], ["after", "that"],
    ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["you", "can"],
    ["you", "could"], ["you", "should"], ["you", "may"], ["let", "us"], ["let's"], ["wind", "wake"],
    ["windwake"], ["hey"], ["hi"], ["hello"], ["ok"], ["okay"], ["please"], ["kindly"], ["so"],
    ["um"], ["uh"], ["hmm"], ["now"], ["just"], ["well"], ["first"], ["and"], ["then"], ["also"],
    ["next"], ["afterwards"], ["plus"], ["meanwhile"],
  ]
  private static let openVerbs: [[String]] = [
    ["open", "up"], ["open"], ["launch"], ["start", "up"], ["start"], ["bring", "up"],
    ["pull", "up"], ["switch", "over", "to"], ["switch", "to"],
  ]
  private static let goVerbs: [[String]] = [
    ["go", "over", "to"], ["go", "on", "to"], ["go", "to"], ["go", "on"], ["navigate", "to"],
    ["head", "over", "to"], ["head", "to"], ["take", "me", "to"], ["visit"], ["move", "to"],
    ["jump", "to"],
  ]
  private static let searchVerbs: [[String]] = [
    ["do", "a", "search"], ["run", "a", "search"], ["search", "up"], ["search"], ["look", "up"],
    ["google"],
  ]
  /// After "and", these begin something new; anything else may belong to the words of a search.
  private static let actions: Set<String> = [
    "open", "click", "go", "search", "find", "tell", "show", "give", "read", "play", "scroll",
    "press", "type", "write", "send", "copy", "paste", "create", "make", "close", "summarize",
    "summarise", "compare", "check", "pick", "choose", "select", "download", "look", "explain",
    "translate", "draft", "reply", "email", "message", "call", "navigate", "visit", "switch", "take",
    "add", "save", "launch", "start", "bring", "pull", "google", "then", "also", "please", "let",
    "ask", "book", "buy", "print", "share", "put", "you", "in", "can", "could", "get", "see",
    "say", "describe", "remind", "remember", "count",
  ]
  private static let after: [[String]] = [
    ["for", "me"], ["dot", "com"], ["dot", "org"], ["app"], ["application"], ["browser"],
    ["website"], ["web", "site"], ["site"], ["homepage"], ["home", "page"], ["please"], ["now"],
    ["again"], ["quickly"],
  ]
  private static let dangling: Set<String> = [
    "the", "a", "an", "my", "your", "of", "for", "in", "on", "to", "with", "about", "by", "at",
    "from", "and", "or", "between", "how", "what", "who",
  ]
  private static let pronouns: Set<String> = [
    "it", "this", "that", "them", "these", "those", "him", "her", "something", "there", "here", "one",
  ]

  private func has(_ phrase: [String], at index: Int) -> Bool {
    index + phrase.count <= words.count
      && zip(phrase, words[index...]).allSatisfy { $0 == $1.key }
  }
  private func first(_ phrases: [[String]], at index: Int) -> Int? {
    phrases.first { has($0, at: index) }?.count
  }

  mutating func read() {
    while at < words.count {
      let start = at
      var isLinked = false
      skip(&isLinked)
      // Only "in Brave, …": the browser for what follows.
      if let (browser, end) = browserPlace(at: at, allowsNoise: true) {
        if end >= words.count {
          isOpenEnded = true
          if !items.isEmpty || isLinked { return }
          return fail(from: start)
        }
        // "In Brave go to Wikipedia" opens Brave with it; nothing to do for the name alone.
        scene.browser = browser
        scene.isInApp = false
        at = end
        skip(&isLinked)
      }
      guard at < words.count else {
        // Nothing but "hey" or "and then" is left.
        isOpenEnded = isLinked || items.isEmpty
        return
      }
      guard readStep(isLinked: isLinked) else { return fail(from: start) }
    }
  }

  private mutating func skip(_ isLinked: inout Bool) {
    while at < words.count, let count = first(Self.fillers, at: at) {
      if Self.links.contains(words[at].key) { isLinked = true }
      at += count
    }
  }

  private mutating func fail(from start: Int) {
    rest = SpokenSteps.text(words[start...])
  }

  private mutating func readStep(isLinked: Bool) -> Bool {
    if let count = first(Self.openVerbs, at: at) {
      return readName(from: at + count, isGoing: false)
    }
    if let count = first(Self.goVerbs, at: at) { return readName(from: at + count, isGoing: true) }
    if let count = first(Self.searchVerbs, at: at) { return readSearch(from: at + count) }
    // "Hey, open Brave" is easily heard as "Hey Brave".
    if items.isEmpty, at > 0, ["hey", "hi", "okay", "ok"].contains(words[at - 1].key),
      at + 1 < words.count, Self.links.contains(words[at + 1].key),
      names.apps[SpokenNames.key(words[at].key)] != nil
    {
      return readName(from: at, isGoing: false, isBare: true)
    }
    // "Open Slack and Notes."
    if lastWasOpen, isLinked || items.isEmpty { return readName(from: at, isGoing: false, isBare: true) }
    return false
  }

  // MARK: Opening

  private mutating func readName(from start: Int, isGoing: Bool, isBare: Bool = false) -> Bool {
    var index = start
    while index < words.count, ["the", "my"].contains(words[index].key) { index += 1 }
    guard index < words.count else {
      isOpenEnded = true
      return false
    }
    for length in stride(from: min(4, words.count - index), through: 1, by: -1) {
      let part = words[index..<index + length]
      // A name does not go over a comma.
      guard !part.dropLast().contains(where: \.hasBreak) else { continue }
      let name = part.map(\.key).joined(separator: " ")
      let app = names.apps[SpokenNames.key(name)]
      let place = names.places[Self.withoutDomain(name)]
      // "Home" and the like are places on a page as often as apps.
      let asApp = isGoing && name == "home" ? nil : app
      var step: SpokenStep?
      var end = index + length
      if let asApp, !(isGoing && place != nil) {
        skipAfterName(&end)
        step = .open(asApp)
      } else if let place {
        skipAfterName(&end)
        let browser = browserAfterName(&end)
        step = .visit(name: place.name, url: place.home, browser: browser ?? scene.browser)
      } else if length == 1, let url = Self.address(part[index].key) {
        skipAfterName(&end)
        let browser = browserAfterName(&end)
        step = .visit(name: url.host() ?? name, url: url, browser: browser ?? scene.browser)
      }
      guard let step else { continue }
      guard isBoundary(end) else { continue }
      let key = SpokenNames.key(name)
      let mayGrow = names.beginnings.contains(key)
      let isOpenStep: Bool
      if case .open = step { isOpenStep = true } else { isOpenStep = false }
      // One word is often the start of something else: "open Notes from yesterday".
      // `isCertain` is strictly only for `.open` steps, never for site visits or searches.
      let isWhole = isOpenStep && length > 1 && asApp.map(SpokenNames.key) == key && !mayGrow
      return add(step, end: end, isCertain: isWhole && !isBare, mayGrow: mayGrow)
    }
    guard !isBare else { return false }
    // The user's own sites: "my CI dashboard".
    var end = index
    while end < words.count {
      if end > index, Self.links.contains(words[end].key) { break }
      end += 1
      if words[end - 1].hasBreak { break }
    }
    let match = names.sites.match("open " + SpokenSteps.text(words[start..<end]))
    guard match.isWhole, let site = match.best, isBoundary(end) else { return false }
    return add(.visit(name: site.title, url: site.url, browser: scene.browser), end: end)
  }

  private mutating func add(
    _ step: SpokenStep, end: Int, isCertain: Bool = false, mayGrow: Bool = false
  ) -> Bool {
    items.append(
      .init(step: step, isClosed: end < words.count, isCertain: isCertain, mayGrow: mayGrow))
    lastWasOpen = true
    switch step {
    case .open(let app):
      scene.site = nil
      scene.isInApp = !names.browsers.values.contains(app)
      if !scene.isInApp { scene.browser = app }
    case .visit(let name, _, let browser):
      scene.site = names.places[name.lowercased()]?.search == nil ? "" : name
      scene.isInApp = false
      scene.browser = browser ?? scene.browser
    case .search: break
    }
    at = end
    return true
  }

  private func skipAfterName(_ end: inout Int) {
    while end < words.count, !words[end - 1].hasBreak, let count = first(Self.after, at: end) {
      end += count
    }
  }

  private func browserAfterName(_ end: inout Int) -> String? {
    guard let (browser, next) = browserPlace(at: end, allowsNoise: false) else { return nil }
    end = next
    return browser
  }

  /// "In Brave", "using the Chrome browser". A misheard small word in between is forgiven where
  /// nothing else can be meant.
  private func browserPlace(at index: Int, allowsNoise: Bool) -> (String, Int)? {
    guard index < words.count, ["in", "on", "using", "with", "from"].contains(words[index].key) else {
      return nil
    }
    var start = index + 1
    while start < words.count, ["the", "that", "same", "my"].contains(words[start].key) { start += 1 }
    for skipped in 0...(allowsNoise ? 1 : 0) {
      for length in [3, 2, 1] where start + skipped + length <= words.count {
        let from = start + skipped
        let name = words[from..<from + length].map(\.key).joined(separator: " ")
        guard let browser = names.browsers[SpokenNames.key(name)] else { continue }
        var end = from + length
        while end < words.count, ["browser", "app", "window", "itself"].contains(words[end].key) {
          end += 1
        }
        return (browser, end)
      }
    }
    return nil
  }

  /// True when what was read ends here: at the end, or before something new.
  private func isBoundary(_ index: Int) -> Bool {
    guard index < words.count else { return true }
    if Self.links.contains(words[index].key) { return true }
    return beginsAnew(index)
  }

  private func beginsAnew(_ index: Int) -> Bool {
    first(Self.openVerbs, at: index) != nil || first(Self.goVerbs, at: index) != nil
      || first(Self.searchVerbs, at: index) != nil || first(Self.fillers, at: index) != nil
      || browserPlace(at: index, allowsNoise: false) != nil
      || (words[index - 1].hasBreak && Self.actions.contains(words[index].key))
  }

  // MARK: Searching

  private mutating func readSearch(from start: Int) -> Bool {
    var index = start
    var place: KnownPlace?
    var isWeb = words[at].key == "google"
    var browser: String?
    // "Search the web for", "search Wikipedia for", "search in Brave for".
    for lead in [
      ["the", "web"], ["the", "internet"], ["the", "net"], ["the", "world", "wide", "web"], ["online"],
      ["web"], ["on", "the", "web"], ["on", "the", "internet"],
    ] where has(lead, at: index) {
      index += lead.count
      isWeb = true
      break
    }
    if !isWeb {
      let on = index < words.count && ["on", "in"].contains(words[index].key) ? index + 1 : index
      if let (found, end) = knownPlace(at: on),
        end < words.count, ["for", "about"].contains(words[end].key)
      {
        place = found
        index = end
      } else if let (found, end) = browserPlace(at: index, allowsNoise: false) {
        browser = found
        index = end
      }
    }
    if index < words.count, ["for", "about", "on"].contains(words[index].key) { index += 1 }
    guard index < words.count else {
      isOpenEnded = true
      return false
    }

    var end = index
    var isClosed = false
    while end < words.count {
      let key = words[end].key
      if end > index {
        let isAfterBreak = words[end - 1].hasBreak
        if key == "then" || (isAfterBreak && (beginsAnew(end) || Self.links.contains(key))) {
          isClosed = true
          break
        }
        if key == "and" {
          // The next word tells whether this "and" belongs to the search.
          if end + 1 == words.count { break }
          if Self.actions.contains(words[end + 1].key) {
            isClosed = true
            break
          }
        }
        if ["open", "go", "click"].contains(key), first(Self.goVerbs + [["open"], ["click", "on"]], at: end) != nil {
          isClosed = true
          break
        }
      }
      end += 1
    }
    var query = Array(words[index..<end])
    let next = end
    while let count = [["for", "me"], ["please"], ["now"]].first(where: {
      query.count > $0.count && query.suffix($0.count).map(\.key) == $0
    })?.count { query.removeLast(count) }
    // "… on YouTube", "… in Brave".
    for tail in 2...4 where query.count > tail {
      let from = query.count - tail
      guard ["on", "in", "at", "using"].contains(query[from].key) else { continue }
      let name = query[(from + 1)...].map(\.key).joined(separator: " ")
      if let found = names.places[Self.withoutDomain(name)] {
        place = found
      } else if let found = names.browsers[SpokenNames.key(name)] {
        browser = found
      } else if ["the web", "the internet"].contains(name) {
        isWeb = true
      } else {
        continue
      }
      query.removeLast(tail)
      break
    }
    if query.count > 2, ["on", "in"].contains(query[query.count - 2].key) {
      let name = query[query.count - 1].key
      if let found = names.places[Self.withoutDomain(name)] {
        place = found
        query.removeLast(2)
      } else if let found = names.browsers[SpokenNames.key(name)] {
        browser = found
        query.removeLast(2)
      }
    }
    guard let last = query.last else { return false }
    if Self.dangling.contains(last.key) {
      isOpenEnded = !isClosed
      return false
    }
    guard !query.allSatisfy({ Self.pronouns.contains($0.key) }) else { return false }

    if !isWeb, place == nil {
      // Searching inside another app, or a site without a known search, takes a task.
      guard !scene.isInApp || browser != nil, scene.site != "" else { return false }
      if browser == nil || browser == scene.browser, let site = scene.site {
        place = names.places[site.lowercased()]
      }
    }
    let text = query.map(\.raw).joined(separator: " ")
    let url: URL
    if let place {
      guard let found = place.searchURL(text) else { return false }
      url = found
    } else {
      guard let found = try? WebSearch.url(for: text) else { return false }
      url = found
    }
    items.append(
      .init(
        step: .search(
          query: text, place: place?.name, url: url, browser: browser ?? scene.browser),
        isClosed: isClosed))
    scene.browser = browser ?? scene.browser
    scene.site = place?.name
    scene.isInApp = false
    lastWasOpen = false
    at = next
    return true
  }

  private func knownPlace(at index: Int) -> (KnownPlace, Int)? {
    for length in [3, 2, 1] where index + length <= words.count {
      let name = words[index..<index + length].map(\.key).joined(separator: " ")
      if let place = names.places[Self.withoutDomain(name)] { return (place, index + length) }
    }
    return nil
  }

  private static func withoutDomain(_ name: String) -> String {
    for end in [".com", ".org", ".net"] where name.hasSuffix(end) {
      return String(name.dropLast(end.count))
    }
    return name
  }

  /// "example.com", as recognizers write a spoken address. Only its front page.
  private static func address(_ word: String) -> URL? {
    guard word.wholeMatch(of: /[a-z0-9][a-z0-9\-]*(?:\.[a-z0-9\-]+)*\.[a-z]{2,}/) != nil else {
      return nil
    }
    return URL(string: "https://\(word)/")
  }
}
