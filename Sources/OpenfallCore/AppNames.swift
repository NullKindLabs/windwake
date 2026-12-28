import Foundation

/// Resolves installed app names for local open commands and reviewed AI context.
public enum AppNames {
  static let builtinNames = ["Safari", "Finder", "Notes", "Calculator", "TextEdit"]
  private static let builtinKeys: Set<String> = [
    "safari", "finder", "notes", "calculator", "textedit",
  ]
  private static let aliasGroups: [[String]] = [
    ["brave browser", "brave"],
    ["google chrome", "chrome"],
    ["visual studio code", "vs code"],
  ]
  private static let unsafeCharacters: Set<Character> = [
    "/", "\\", "~", ";", "|", "&", "`", "$", "<", ">", ":", "\"", "*", "?", "{", "}",
    "=", "!", "#", "%", "^", "[", "]", ",", "@",
  ]
  private static let bidiControls: Set<UInt32> = [
    0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067,
    0x2068, 0x2069,
  ]
  private static let maxMentioned = 5

  // MARK: The other names of an app

  private static let lock = NSLock()
  nonisolated(unsafe) private static var others: [String: [String]] = [:]
  nonisolated(unsafe) private static var blocked: Set<String> = []

  /// What else each installed app is called: Finder may show "T3 Code" for an app that calls itself
  /// "T3 Code (Beta)". `blocked` are apps that are off limits because of what they are, whatever
  /// name they go by.
  public static func register(aliases: [String: [String]], blocked: Set<String> = []) {
    lock.withLock {
      others = aliases
      self.blocked = Set(blocked.map(normalizedName))
    }
  }
  static func isRegisteredAsBlocked(_ app: String) -> Bool {
    lock.withLock { blocked.contains(normalizedName(app)) }
  }

  /// "T3 Code (Beta)" without the brackets at its end.
  static func plain(_ name: String) -> String {
    let short = name.replacing(/\s*[\(\[][^\(\)\[\]]*[\)\]]\s*$/, with: "")
    return short.isEmpty ? name : short
  }

  /// Every full name of an installed app, its own first.
  static func names(of app: String) -> [String] {
    var result: [String] = []
    for name in [app] + (lock.withLock { others[app] } ?? []) {
      for form in [name, plain(name)] where !result.contains(form) { result.append(form) }
    }
    return result
  }

  /// "Microsoft Teams" is called "Teams", "Brave Browser" is called "Brave".
  static func shortForms(of key: String) -> [String] {
    var words = key.split(separator: " ").map(String.init)
    var result: [String] = []
    let makers: Set<String> = ["microsoft", "google", "adobe", "apple", "jetbrains"]
    if words.count > 1, makers.contains(words[0]) {
      words.removeFirst()
      result.append(words.joined(separator: " "))
    }
    if words.count > 1, ["browser", "app", "desktop"].contains(words[words.count - 1]) {
      words.removeLast()
      result.append(words.joined(separator: " "))
    }
    return result
  }

  private static let digits = [
    "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
    "seven": "7", "eight": "8", "nine": "9", "ten": "10",
  ]
  /// Letters and digits only: "T 3 code" and "T3Code" are the same.
  private static func compact(_ name: String, numbers: Bool = false) -> String {
    name.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "+" }
      .map { numbers ? digits[String($0)] ?? String($0) : String($0) }.joined()
  }

  /// How a name with a digit in it may be heard: "t 3 code", "t three code".
  static func spokenNumbers(in key: String) -> [String] {
    guard key.contains(where: \.isNumber), key.contains(where: \.isLetter) else { return [] }
    var parts: [String] = []
    for word in key.split(separator: " ") {
      var part = ""
      for character in word {
        if let last = part.last, last.isNumber != character.isNumber {
          parts.append(part)
          part = ""
        }
        part.append(character)
      }
      parts.append(part)
    }
    let words = parts.map { part in digits.first { $0.value == part }?.key ?? part }
    return [parts.joined(separator: " "), words.joined(separator: " ")].filter { $0 != key }
  }

  /// Installed apps explicitly mentioned by whole words or reviewed aliases.
  public static func mentioned(in goal: String, installedApps: [String]) -> [String] {
    let normalizedGoal = normalizedName(goal)
    guard !normalizedGoal.isEmpty else { return [] }

    var results: [String] = []
    var seen: Set<String> = []
    for raw in installedApps {
      guard results.count < maxMentioned else { break }
      guard let app = sanitizedAppName(raw) else { continue }
      let key = normalizedName(app)
      guard !key.isEmpty, !builtinKeys.contains(key), !seen.contains(key) else { continue }
      let phrases = acceptedPhrases(for: app)
      guard
        phrases.contains(where: { phrase in
          // "Code" is also the name of Visual Studio Code: as a word of its own it means the app
          // only where an app is meant.
          let isWord =
            !phrase.contains(" ")
            && phrases.contains { $0.contains(" ") && containsWholeWords(phrase, in: $0) }
          return isWord
            ? isPlace(phrase, in: normalizedGoal) : containsWholeWords(phrase, in: normalizedGoal)
        })
      else { continue }
      seen.insert(key)
      results.append(app)
    }
    return results
  }

  /// True where the goal names `word` as the app to work in: "open notes", "in the notes".
  static func isPlace(_ word: String, in goal: String) -> Bool {
    let name = NSRegularExpression.escapedPattern(for: word)
    let before = #"\b(open|launch|start|switch to|in|into|to|from|using|use|with)\s+((the|my)\s+)?"#
    return goal.range(of: before + name + #"\b"#, options: .regularExpression) != nil
  }

  /// The one installed app that is called `target`. A full name wins over a short one; two apps with
  /// the same claim open neither.
  public static func openTarget(_ target: String, installedApps: [String]) -> String? {
    let key = normalizedName(target)
    guard !key.isEmpty, isSafeName(key) else { return nil }

    if let builtin = builtinNames.first(where: { normalizedName($0) == key }) {
      return builtin
    }

    var known: [(app: String, phrases: [String])] = []
    var seen: Set<String> = []
    for raw in installedApps {
      guard let app = sanitizedAppName(raw) else { continue }
      let appKey = normalizedName(app)
      guard !appKey.isEmpty, !builtinKeys.contains(appKey), !seen.contains(appKey) else {
        continue
      }
      seen.insert(appKey)
      known.append((app, acceptedPhrases(for: app)))
    }
    let (letters, numbers) = (compact(key), compact(key, numbers: true))
    let ways: [([String]) -> Bool] = [
      { $0.contains(key) },
      { $0.contains { compact($0) == letters } },
      { $0.contains { compact($0, numbers: true) == numbers } },
      { $0.contains { shortForms(of: $0).contains { compact($0) == letters } } },
    ]
    for way in ways {
      let matches = known.filter { way($0.phrases) }
      if !matches.isEmpty { return matches.count == 1 ? matches[0].app : nil }
    }
    return nil
  }

  static func normalizedName(_ raw: String) -> String {
    raw
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .split(whereSeparator: { $0.isWhitespace })
      .joined(separator: " ")
      .lowercased()
  }

  private static func acceptedPhrases(for name: String) -> [String] {
    let key = normalizedName(name)
    guard !key.isEmpty else { return [] }
    var phrases: [String] = []
    for form in names(of: name).map(normalizedName) {
      let group = aliasGroups.first { $0.contains(form) } ?? []
      for phrase in [form] + group where !phrases.contains(phrase) { phrases.append(phrase) }
    }
    return phrases
  }

  private static func sanitizedAppName(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isSafeName(trimmed) else { return nil }
    return trimmed
  }

  private static func isSafeName(_ text: String) -> Bool {
    guard !text.isEmpty, !text.hasPrefix("-"), !text.hasPrefix(".") else { return false }
    for scalar in text.unicodeScalars {
      if CharacterSet.newlines.contains(scalar)
        || CharacterSet.controlCharacters.contains(scalar)
        || bidiControls.contains(scalar.value)
      {
        return false
      }
    }
    if text.contains(where: { unsafeCharacters.contains($0) }) { return false }
    if text.contains("--") { return false }
    return true
  }

  private static func containsWholeWords(_ phrase: String, in text: String) -> Bool {
    guard !phrase.isEmpty else { return false }
    var start = text.startIndex
    while start < text.endIndex {
      guard let range = text.range(of: phrase, options: [], range: start..<text.endIndex) else {
        return false
      }
      let beforeIsWord: Bool
      if range.lowerBound == text.startIndex {
        beforeIsWord = false
      } else {
        beforeIsWord = isWordCharacter(text[text.index(before: range.lowerBound)])
      }
      let afterIsWord: Bool
      if range.upperBound == text.endIndex {
        afterIsWord = false
      } else {
        afterIsWord = isWordCharacter(text[range.upperBound])
      }
      if !beforeIsWord && !afterIsWord { return true }
      start = text.index(after: range.lowerBound)
    }
    return false
  }

  private static func isWordCharacter(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "_"
  }
}
