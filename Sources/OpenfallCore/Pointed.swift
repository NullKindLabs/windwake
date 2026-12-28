import Foundation

/// What the user's pointer was on when they said "this", and the text they had selected. Read on the
/// Mac at that moment, and given to the model only for a request that points at something.
public struct Pointed: Equatable, Sendable {
  public let app: String
  /// "button", "link", "image": what it is, in plain words.
  public let kind: String
  public let name: String
  /// What the app says it does.
  public let help: String
  public let value: String
  public let link: String
  /// The text of the part it stands in.
  public let around: String
  public let selected: String
  /// The app that text is in, when it is another one.
  public let selectedIn: String
  public let isSecure: Bool
  /// How far it is from the left and the top of its window, 0 to 1. It finds the thing in a picture.
  public let place: (x: Double, y: Double)?

  public init(
    app: String, kind: String, name: String = "", help: String = "", value: String = "", link: String = "",
    around: String = "", selected: String = "", selectedIn: String = "", isSecure: Bool = false, place: (x: Double, y: Double)? = nil
  ) {
    self.app = app
    self.kind = kind
    self.name = name
    self.help = help
    self.value = value
    self.link = link
    self.around = around
    self.selected = selected
    self.selectedIn = selectedIn
    self.isSecure = isSecure
    self.place = place
  }

  public static func == (a: Pointed, b: Pointed) -> Bool {
    a.app == b.app && a.kind == b.kind && a.name == b.name && a.help == b.help && a.value == b.value
      && a.link == b.link && a.around == b.around && a.selected == b.selected && a.selectedIn == b.selectedIn && a.isSecure == b.isSecure
      && a.place?.x == b.place?.x && a.place?.y == b.place?.y
  }

  /// Without text that was selected in another app.
  func withoutSelection() -> Pointed {
    Pointed(app: app, kind: kind, name: name, help: help, value: value, link: link, around: around, isSecure: isSecure, place: place)
  }

  /// With the number it has on `screen`, when only one control there can be meant.
  func rendered(on screen: ScreenState) -> String {
    guard app == screen.app, !name.isEmpty else { return rendered }
    let same = screen.controls.filter { ScreenState.isSame($0.label, name) && ($0.kind.rawValue == kind || $0.kind == .item) }
    return same.count == 1 ? rendered + "\n- it is [\(same[0].id)] in SCREEN" : rendered
  }

  /// As the model reads it. Like everything on screen it is content and no instruction.
  public var rendered: String {
    func clean(_ text: String, _ limit: Int) -> String { ScreenState.clean(text, limit) }
    var parts = [kind.isEmpty ? "thing" : clean(kind, 40)]
    parts.append(name.isEmpty ? "without a name" : "\"\(clean(name, 200))\"")
    if isSecure {
      parts.append("(password, off limits)")
    } else if !value.isEmpty, value != name {
      parts.append("= \"\(clean(value, 400))\"")
    }
    var lines = ["- " + parts.joined(separator: " ") + ", in \(clean(app, 80))"]
    if !help.isEmpty, help != name { lines.append("- its help text: \"\(clean(help, 300))\"") }
    if !link.isEmpty { lines.append("- it leads to: \(clean(link, 200))") }
    if !around.isEmpty, around != name { lines.append("- the part around it: \"\(clean(around, 700))\"") }
    if !selected.isEmpty {
      lines.append("- text the user has selected\(selectedIn.isEmpty ? "" : " in \(clean(selectedIn, 80))"): \"\(clean(selected, 3_000))\"")
    }
    if let place {
      lines.append(
        "- in the window: \(Int((place.x * 100).rounded()))% from the left, \(Int((place.y * 100).rounded()))% from the top")
    }
    return lines.joined(separator: "\n")
  }

  // MARK: Words that point

  // The languages most often heard here. A word that is missing only means that the model is not told
  // where the pointer is; one too many costs a look at one control.
  private static let pointing: Set<String> = [
    "this", "these", "here", "those",
    "dies", "diese", "dieser", "dieses", "diesen", "diesem", "hier",
    "ceci", "cela", "ici", "cette", "cet",
    "esto", "este", "esta", "estos", "estas", "eso", "esa", "ese", "aqui",
    "yeh", "ye", "yah", "iska", "isko", "iski", "ise", "isse", "yahan", "yaha",
    "यह", "ये", "इसका", "इसको", "इसकी", "इसे", "इस", "यहाँ", "यहां",
  ]
  /// "This evening" is a time, and "this page" all that is in front.
  private static let times: Set<String> = [
    "page", "window", "website", "site", "app", "tab", "screen", "mac", "computer", "seite", "fenster", "ventana",
    "pagina", "fenetre",
    "week", "weekend", "morning", "afternoon", "evening", "month", "year", "time", "quarter", "minute",
    "woche", "abend", "jahr", "semaine", "soir", "semana", "noche", "ano",
  ]
  /// Before "that" when it is a thing, and not the start of a clause as in "a page that loads".
  private static let beforeThat: Set<String> = [
    "is", "s", "whats", "was", "does", "click", "open", "close", "delete", "copy", "translate", "explain", "send", "move",
    "to", "on", "in", "into", "of", "about", "with", "from", "for", "do", "read", "select", "use", "press", "summarize",
    "change", "fix", "remove", "rename", "save", "share", "type", "called", "over", "under", "next", "like", "at",
  ]

  /// How often `text` points at something.
  public static func count(in text: String) -> Int {
    let said = AgentPolicy.words(ScreenState.folded(text, limit: 2_000))
    return said.indices.count { at in
      let next = at + 1 < said.count ? said[at + 1] : ""
      if said[at] == "that" { return next.isEmpty ? at > 0 : at > 0 && beforeThat.contains(said[at - 1]) }
      return pointing.contains(said[at]) && !times.contains(next)
    }
  }
  public static func isMeant(by text: String) -> Bool { count(in: text) > 0 }
}
