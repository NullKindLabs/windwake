import Foundation

/// What makes a step hard to undo.
public enum SeriousKind: String, Codable, CaseIterable, Sendable {
  case paying, sending, deleting, resetting, running, installing, typing

  /// Reads after "Always allow" and "Allow".
  public var title: String {
    switch self {
    case .paying: "paying"
    case .sending: "sending"
    case .deleting: "deleting"
    case .resetting: "resetting"
    case .running: "starting and stopping things"
    case .installing: "installing and granting access"
    case .typing: "typing on pages"
    }
  }
}

/// "Do not ask me about this again": one kind of step in one app.
public struct StandingApproval: Hashable, Codable, Sendable {
  public let app: String
  public let kind: SeriousKind
  public init(app: String, kind: SeriousKind) {
    self.app = app
    self.kind = kind
  }
  /// Money is asked about every time, and one browser stands for every site there is.
  public func canLast(isBrowser: Bool) -> Bool { kind != .paying && !isBrowser }
}

/// When the agent stops for the user's OK.
public struct Approvals: Equatable, Sendable {
  /// Before each new app, site and unusual step.
  public var everyday: Bool
  /// Before paying, and before sending, deleting or running something the request did not ask for.
  public var serious: Bool
  /// What the user has allowed for good, or for the running task.
  public var standing: Set<StandingApproval>
  public init(
    everyday: Bool = false, serious: Bool = true, standing: Set<StandingApproval> = []
  ) {
    self.everyday = everyday
    self.serious = serious
    self.standing = standing
  }
  public static let all = Approvals(everyday: true, serious: true)
}

/// A kind of step that is hard to undo.
private struct SeriousAction {
  let kind: SeriousKind
  /// What its buttons say.
  let labels: Set<String>
  /// What a request says when it wants this.
  let requests: Set<String>
}

extension AgentPolicy {
  private static let paying: Set<String> = [
    "buy", "pay", "payment", "purchase", "order", "checkout", "subscribe", "donate", "book",
    "reserve", "transfer",
  ]
  private static let sending = SeriousAction(
    kind: .sending,
    labels: [
      "send", "submit", "post", "publish", "share", "reply", "tweet", "comment", "invite", "forward",
    ],
    requests: [
      "send", "submit", "post", "publish", "share", "reply", "respond", "tweet", "comment", "invite",
      "forward", "message", "text", "email", "mail", "tell", "ask", "dm", "ping", "greet",
      "congratulate", "thank", "notify", "inform",
    ])
  private static let actions: [SeriousAction] = [
    sending,
    SeriousAction(
      kind: .deleting,
      labels: [
        "delete", "remove", "erase", "trash", "discard", "uninstall", "empty", "overwrite", "wipe",
        "replace",
      ],
      requests: [
        "delete", "remove", "erase", "trash", "discard", "uninstall", "empty", "overwrite", "wipe",
        "replace", "clear", "clean",
      ]),
    SeriousAction(kind: .resetting, labels: ["reset"], requests: ["reset", "restore"]),
    SeriousAction(
      kind: .running,
      labels: [
        "run", "rerun", "re-run", "trigger", "retry", "execute", "deploy", "merge", "rollback",
        "release", "start", "restart", "stop", "kill",
      ],
      requests: [
        "run", "rerun", "trigger", "retry", "execute", "deploy", "merge", "rollback", "release",
        "start", "restart", "stop", "kill", "launch",
      ]),
    SeriousAction(
      kind: .installing,
      labels: ["authorize", "approve", "grant", "install"],
      requests: ["authorize", "approve", "grant", "install", "allow", "update"]),
  ]
  /// Words that are as often a thing as an action: "the blog post", "a failed run".
  private static let nouns: Set<String> = [
    "post", "reply", "comment", "share", "run", "release", "merge", "start", "stop", "message",
    "text", "email", "mail", "tell", "ask", "update", "tweet", "trash", "empty", "clean", "clear",
    "forward", "trigger", "launch", "ping", "dm",
  ]
  private static let composing: Set<String> = [
    "write", "type", "enter", "fill", "draft", "compose", "create", "add", "translate", "rewrite",
    "answer", "put", "insert", "note",
  ]

  /// True when the request itself wants one of `verbs` done.
  static func wants(_ verbs: Set<String>, in goal: String) -> Bool {
    let parts = goal.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !$0.isLetter && !$0.isNumber && !"',.;:\n".contains($0) }.map(String.init)
    let before: Set<String> = [
      "and", "then", "to", "please", "you", "just", "click", "press", "hit", "also", "now", "i",
    ]
    for (index, part) in parts.enumerated() {
      let word = part.trimmingCharacters(in: .punctuationCharacters)
      guard verbs.contains(word) else { continue }
      let previous = index > 0 ? parts[index - 1] : ""
      if ["don't", "not", "never", "without", "dont"].contains(previous) { continue }
      // "Tell me" and "ask me" want an answer, not a message to somebody.
      if ["tell", "ask", "text", "email", "message", "notify", "inform", "ping"].contains(word),
        index + 1 < parts.count,
        ["me", "us"].contains(parts[index + 1].trimmingCharacters(in: .punctuationCharacters))
      { continue }
      let isStart = previous.isEmpty || previous.last.map { ",.;:".contains($0) } == true
      if !nouns.contains(word) || isStart || before.contains(previous) { return true }
    }
    return false
  }

  /// True when the request wants something said to somebody: "send it", and also "say hi to him",
  /// "wish her luck", "let Sam know", "drop them a note".
  public static func wantsToSend(in goal: String) -> Bool {
    if wants(sending.requests, in: goal) { return true }
    let clauses = goal.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { ".;!?\n".contains($0) }
    return clauses.contains { clause in
      let said = clause.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
      return said.indices.contains { index in
        let before = index > 0 ? said[index - 1] : ""
        if ["don't", "dont", "not", "never", "without"].contains(before) { return false }
        if before == "to", index > 1, ["how", "not"].contains(said[index - 2]) { return false }
        let rest = Array(said[(index + 1)...].prefix(24))
        guard let next = rest.first, !["me", "us"].contains(next) else { return false }
        switch said[index] {
        case "say":
          // "Say what is next to the button" asks for an answer.
          guard !questionWords.contains(next) else { return false }
          return !chatWords.isDisjoint(with: rest)
            || rest.indices.dropLast().contains {
              $0 > 0 && rest[$0] == "to" && !["me", "us"].contains(rest[$0 + 1])
            }
        case "wish": return rest.count > 1 && !["i", "you"].contains(before)
        case "let": return rest.dropFirst().prefix(4).contains("know")
        case "write": return ["to", "him", "her", "them", "back"].contains(next)
        case "drop", "leave", "shoot", "give":
          return !Set(rest.prefix(6)).isDisjoint(
            with: ["message", "text", "note", "line", "reply", "comment", "email", "dm"])
        default: return false
        }
      }
    }
  }
  private static let chatWords: Set<String> = [
    "chat", "channel", "thread", "group", "conversation", "teams", "slack", "whatsapp", "messages",
    "discord", "telegram",
  ]
  private static let questionWords: Set<String> = [
    "what", "which", "whether", "how", "why", "who", "whose", "where", "when", "if", "nothing",
    "something", "anything",
  ]

  /// `judge`, with the questions the user switched off left out. What is off limits stays so.
  public static func decide(
    _ step: AgentStep, on screen: ScreenState, goal: String, granted: Set<String>,
    known: [KnownSite] = [], approvals: Approvals, elsewhere: [String] = [], carried: Int = 0
  ) -> Verdict {
    guard !approvals.everyday else {
      return judge(step, on: screen, goal: goal, granted: granted, known: known)
    }
    let verdict = judge(
      step, on: screen, goal: goal, granted: granted.union([screen.app]), known: known)
    if case .refuse = verdict { return verdict }
    switch step {
    case .url(let url):
      // Text from a page could leave the Mac inside an address, so nobody asks: it is not opened.
      if known.contains(where: { $0.url == url }) || KnownPlace.isSearch(url, for: goal) { return .allow }
      return url.query() != nil || SiteBook.acts(url)
        ? .refuse("Open the plain address of the site and use its own search field, or use \"search\".")
        : .allow
    case .click, .type, .press, .scroll:
      // The model has not been shown this app, so it would act blindly.
      guard granted.contains(screen.app) else {
        return .refuse("\(screen.app) is not part of this task yet. Open the app you need first.")
      }
    default: return .allow
    }
    if approvals.serious, let serious = serious(step, on: screen, goal: goal, elsewhere: elsewhere, carried: carried),
      serious.kind == .paying
        || !approvals.standing.contains(StandingApproval(app: screen.app, kind: serious.kind))
    {
      return .confirm(serious.reason)
    }
    return .allow
  }

  private static let everyday: Set<String> = [
    "from", "your", "this", "that", "with", "have", "will", "what", "when", "where", "there", "here",
    "about", "more", "than", "then", "they", "them", "their", "please", "page", "open", "next",
  ]
  /// How many words of `text` were read in another app or site and are neither in the request nor on
  /// the page that would get them: all of them, or at least three in a row, or a longer number.
  static func carriedWords(_ text: String, goal: String, elsewhere: [String], on screen: ScreenState, page known: String? = nil) -> Int {
    let own = words(ScreenState.folded(text, limit: 20_000))
    guard !own.isEmpty, !elsewhere.isEmpty, !comesFromGoal(text, goal: goal) else { return 0 }
    let page = known ?? screen.pageWords
    let request = " " + words(ScreenState.folded(goal, limit: 20_000)).joined(separator: " ") + " "
    func isCarried(_ part: some Collection<String>) -> Bool {
      let whole = " " + part.joined(separator: " ") + " "
      return !request.contains(whole) && elsewhere.contains { $0.contains(whole) } && !page.contains(whole)
    }
    if isCarried(own) { return own.count }
    func says(_ word: String) -> Bool { word.count >= 4 && !everyday.contains(word) }
    for at in own.indices {
      if own[at].count(where: \.isNumber) >= 4, isCarried(own[at...at]) { return 3 }
      if at + 2 < own.count, own[at...at + 2].count(where: says) >= 2, isCarried(own[at...at + 2]) { return 3 }
    }
    return 0
  }

  static let address = "This is an email address that your request did not give, and the page can read it."
  /// Whether one yes may stand for the rest of the form. Numbers, codes and what was read elsewhere are
  /// asked about each time, unless the user allows it for the whole task.
  static func holdsForForm(_ reason: String) -> Bool { reason == address || reason.hasPrefix("This text is not from your request") }

  /// Why a page should not get `text` by itself. It is something of the user's: an address, a long
  /// number, a key, or a code or a few words that stood in another app or site, unless the request or
  /// the page holds it already. `elsewhere` is what the task has read in those, and `carried` how many
  /// words of it this site has got so far, so that a text cannot be handed over in pieces.
  static func privateReason(
    _ text: String, goal: String, elsewhere: [String] = [], carried: Int = 0, on screen: ScreenState
  ) -> String? {
    // Each sort has its own words: a yes to an address is none to an account or a key.
    func reason(_ what: String) -> String { "This is \(what) that your request did not give, and the page can read it." }
    let known = goal.lowercased()
    let page = screen.pageWords
    func isKnown(_ part: String) -> Bool {
      let own = words(ScreenState.folded(part))
      return known.contains(part.lowercased()) || !own.isEmpty && page.contains(" " + own.joined(separator: " ") + " ")
    }
    let pieces = text.split(whereSeparator: \.isWhitespace).map(String.init)
    let pattern = /[\p{L}\d._%+\-]+@[\p{L}\d\-]+(?:\.[\p{L}\d\-]+)+/
    let addresses = text.matches(of: pattern).map { String($0.output) }
    // What stands beside an address is looked at first: a yes to the address is none to that.
    if !addresses.isEmpty {
      let rest = text.replacing(pattern, with: " ")
      if let more = privateReason(rest, goal: goal, elsewhere: elsewhere, carried: carried, on: screen) { return more }
      if addresses.contains(where: { !isKnown($0) }) { return Self.address }
      return nil
    }
    for piece in pieces where !isKnown(piece) {
      let digits = piece.count(where: \.isNumber)
      if piece.count >= 16, digits > 0, piece.contains(where: \.isLetter) { return reason("a long code") }
    }
    // Numbers are often written with spaces: a phone, a card, an account.
    let digitsOfGoal = goal.filter(\.isNumber)
    let hasNumber = text.matches(of: /[+\d][\d \-().]{6,}\d/).contains { run in
      let number = String(run.output), digits = number.filter(\.isNumber)
      return digits.count >= 9 && !digitsOfGoal.contains(digits) && !isKnown(number)
    }
    if hasNumber { return reason("a long number") }
    let here = carriedWords(text, goal: goal, elsewhere: elsewhere, on: screen, page: page)
    if here >= 3 || here > 0 && (text.count(where: \.isNumber) >= 4 || carried + here > 6) {
      return "This was read in another app or site, and the page can read it."
    }
    return nil
  }

  private static let sendWords: Set<String> = ["send", "reply", "post", "publish", "submit", "share", "tweet", "comment"]
  private static func isEditor(_ control: ScreenControl) -> Bool {
    control.acceptsText && !control.isBrowserUI && !control.isSecure && !control.isSearch
      && (control.kind == .area || isMessage(control))
  }

  /// The text that a step would send, if it sends one: what is typed, or what stands in the field for it.
  static func outgoing(_ step: AgentStep, on screen: ScreenState) -> String? { draft(step, on: screen)?.text }

  /// `isSure` is false when several texts are open and it cannot be told which of them goes.
  private static func draft(_ step: AgentStep, on screen: ScreenState) -> (text: String, isSure: Bool)? {
    let editors = screen.controls.filter(isEditor), drafts = editors.filter { !$0.value.isEmpty }
    switch step {
    case .type(let id, let text, true):
      guard let control = screen.control(id), isEditor(control) else { return nil }
      // A longer text only gets more, so all of it goes.
      return (control.kind == .area && !control.value.isEmpty ? control.value + text : text, true)
    case .press(.enter):
      // Return on "Send" is a click on it.
      if let focused = screen.controls.first(where: \.isFocused), !focused.acceptsText { return draft(.click(focused.id), on: screen) }
      return (drafts.first(where: \.isFocused) ?? (drafts.count == 1 ? drafts[0] : nil)).map { ($0.value, true) }
    case .click(let id):
      func sends(_ control: ScreenControl) -> Bool {
        !control.acceptsText && !sendWords.isDisjoint(with: words(control.label.lowercased()))
      }
      guard let button = screen.control(id), sends(button), !drafts.isEmpty else { return nil }
      if drafts.count == 1 { return (drafts[0].value, true) }
      // Several texts, each with a button of its own: they take turns, whichever comes first.
      let order = screen.controls.filter { isEditor($0) || sends($0) }
      let takeTurns = zip(order, order.dropFirst()).allSatisfy { $0.acceptsText != $1.acceptsText }
      if takeTurns, order.count.isMultiple(of: 2), let place = order.firstIndex(where: { $0.id == id }) {
        let own = order[order[0].acceptsText ? place - 1 : place + 1]
        if !own.value.isEmpty { return (own.value, true) }
      }
      return (drafts.map(\.value).joined(separator: "\n\n"), false)
    default: return nil
    }
  }

  /// Why a message is shown before it goes: Windwake wrote it, not the user. A few words around what
  /// the user said are no text of its own.
  static func composedReason(_ step: AgentStep, on screen: ScreenState, goal: String) -> String? {
    guard let (text, isSure) = draft(step, on: screen) else { return nil }
    guard isSure else { return "Several texts are open here. Have a look at which one goes." }
    let own = words(text)
    let known = Set(words(goal)).union(fillers)
    let new = own.count { !known.contains($0) }
    return own.count >= 6 && new * 2 > own.count ? "Windwake wrote this for you. Have a look before it goes." : nil
  }

  public static func isMessage(_ control: ScreenControl) -> Bool {
    !Set(words(control.label)).isDisjoint(with: ["message", "comment", "reply", "chat", "post", "email"])
  }

  static func seriousReason(_ step: AgentStep, on screen: ScreenState, goal: String) -> String? {
    serious(step, on: screen, goal: goal)?.reason
  }

  /// What is serious about the button that Return presses with this step: the one that has the
  /// cursor, or the one of the form around the field.
  static func pressedByReturn(_ step: AgentStep, on screen: ScreenState, goal: String) -> (kind: SeriousKind, reason: String)? {
    let field: ScreenControl? = switch step {
    case .type(let id, _, true): screen.control(id)
    case .press(.enter): screen.controls.first(where: \.isFocused)
    default: nil
    }
    guard let field else { return nil }
    if !field.acceptsText { return serious(.click(field.id), on: screen, goal: goal) }
    guard let name = field.returnPresses else { return nil }
    guard !name.isEmpty else {
      return field.isSearch || wantsToSend(in: goal) ? nil : (.sending, "Return sends this form, and its button has no name.")
    }
    let button = ScreenControl(id: (screen.controls.map(\.id).max() ?? 0) + 1, kind: .button, label: name)
    let found = serious(
      .click(button.id), on: ScreenState(app: screen.app, window: screen.window, lines: screen.lines + [.control(button)]),
      goal: goal)
    // "Submit" beside a search field only searches; paying there is paying.
    return field.isSearch && found?.kind != .paying ? nil : found
  }

  static func serious(
    _ step: AgentStep, on screen: ScreenState, goal: String, elsewhere: [String] = [], carried: Int = 0
  ) -> (kind: SeriousKind, reason: String)? {
    if let pressed = pressedByReturn(step, on: screen, goal: goal) { return pressed }
    switch step {
    case .click(let id):
      guard let control = screen.control(id), !control.acceptsText else { return nil }
      // Whole words only: a project called "BILLING-DEPLOY" deploys nothing.
      let label = control.label.lowercased().split(whereSeparator: \.isWhitespace)
        .map { $0.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
      // What a control does is said at its start; a long name is a title.
      let said = Set(label.count > 4 ? Array(label.prefix(3)) : label)
      if control.kind == .menu, label.first == "paste", screen.isBrowser, !words(goal).contains("paste") {
        return (.typing, "This puts what you copied last onto the page.")
      }
      if control.kind == .link {
        // A link opens a page. Few do more, and they say so.
        guard label.count <= 4 else { return nil }
        if !said.isDisjoint(with: paying), !said.isDisjoint(with: ["now", "place", "confirm"]) {
          return (.paying, "This may spend money.")
        }
      } else if !said.isDisjoint(with: paying),
        said.isDisjoint(with: ["history", "details", "status", "number", "summary"])
      {
        return (.paying, "This may spend money.")
      }
      for action in actions where !said.isDisjoint(with: action.labels) {
        let isWanted =
          action.kind == .sending ? wantsToSend(in: goal) : wants(action.requests, in: goal)
        if !isWanted {
          return (action.kind, "This may be hard to undo, and your request did not ask for it.")
        }
        if action.kind == .sending, let reason = composedReason(step, on: screen, goal: goal) { return (.sending, reason) }
      }
      return nil
    case .type(let id, let text, let submit):
      guard let control = screen.control(id), !control.isBrowserUI, !control.isAddressBar else {
        return nil
      }
      let isSearch =
        control.isSearch || !Set(words(control.label)).isDisjoint(with: ["search", "filter", "find"])
      let isOwn = comesFromGoal(text, goal: goal)
      if wantsToSend(in: goal) {
        return composedReason(step, on: screen, goal: goal).map { (.sending, $0) }
      }
      if isOwn && !(submit && isMessage(control)) { return nil }
      // A message is sent with Return; one line of a form is only filled in.
      if submit, !isSearch, control.kind == .area || isMessage(control) {
        return (.sending, "Return may send this text, and your request did not ask for that.")
      }
      // Pages can read a field as it is typed. Words the model came up with, such as an airport code
      // for a city, tell a page nothing. What belongs to the user is another matter.
      guard screen.isBrowser else { return nil }
      if let reason = privateReason(text, goal: goal, elsewhere: elsewhere, carried: carried, on: screen) {
        return (.typing, reason)
      }
      guard !isSearch, !wants(composing, in: goal) else { return nil }
      if control.kind == .area || isMessage(control) {
        return (.typing, "This text is not from your request, and the page can read it.")
      }
      return words(text).count > 12 && !isOwn
        ? (.typing, "This text is not from your request, and the page can read it.") : nil
    case .press(.enter):
      // Only where something written is waiting to be sent, and only from there: Return in a search
      // field or a menu leaves a draft elsewhere on the screen alone.
      let drafts = screen.controls.filter {
        $0.acceptsText && !$0.isBrowserUI && !$0.value.isEmpty && ($0.kind == .area || isMessage($0))
      }
      let focused = screen.controls.first { $0.isFocused }
      let isAtDraft = focused.map { focused in drafts.contains { $0.id == focused.id } } ?? drafts.contains(where: isMessage)
      guard isAtDraft else { return nil }
      guard wantsToSend(in: goal) else {
        return (.sending, "Return may send what is written here, and your request did not ask for that.")
      }
      return composedReason(step, on: screen, goal: goal).map { (.sending, $0) }
    default: return nil
    }
  }
}
