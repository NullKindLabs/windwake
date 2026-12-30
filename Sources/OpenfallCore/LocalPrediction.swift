import Foundation

/// What a phrase that is still being said will probably ask for, read before its final text is there.
/// Nothing in here acts: it only keeps the reading, so that the final text need not be read again.
public struct LocalPrediction: Equatable, Sendable {
  /// What a reading depends on besides the words. When any of it changes, the reading is void.
  public struct Context: Equatable, Sendable {
    /// Installed apps and their bundle ids.
    public var apps: [String: String]
    /// Counts how often the names that steps may hold were made anew.
    public var namesRevision: Int
    public init(apps: [String: String], namesRevision: Int) {
      self.apps = apps
      self.namesRevision = namesRevision
    }
  }

  /// One moment of a phrase: its words so far, and how sure it is that no other word follows.
  public struct Hearing: Equatable, Sendable {
    public var utteranceID: UUID
    public var words: String
    public var steadySeconds: Double
    public var quietSeconds: Double
    public var isLast: Bool
    public init(
      utteranceID: UUID, words: String, steadySeconds: Double = 0, quietSeconds: Double = 0,
      isLast: Bool = false
    ) {
      self.utteranceID = utteranceID
      self.words = words
      self.steadySeconds = steadySeconds
      self.quietSeconds = quietSeconds
      self.isLast = isLast
    }

    /// A wrong guess costs nothing, so this may be sooner than what an action would wait for.
    public var isStable: Bool {
      isLast || steadySeconds >= LocalPrediction.steadySeconds
        || quietSeconds >= LocalPrediction.quietSeconds
    }
  }

  public static let steadySeconds = 0.15
  public static let quietSeconds = 0.3

  public let utteranceID: UUID
  public let words: String
  public let scene: SpokenScene
  public let context: Context
  /// The words as steps, exactly as `SpokenSteps` reads them.
  public let steps: SpokenSteps
  /// The steps after the last change of mind, when `steps` is revised.
  public let corrected: SpokenSteps?
  public let route: BarRoute
  /// The answer of the site book that `route` was made with.
  let siteMatch: SiteBook.Match

  /// True when `text` is certain to be read as the same steps. Two recognizers write one sentence
  /// with other capitals and another last mark, which matters only where words are kept as text.
  func readsLike(_ text: String) -> Bool {
    if Self.trimmed(text) == words { return true }
    guard steps.rest == nil, !steps.isRevised, !steps.isOpenEnded, !steps.items.isEmpty,
      steps.items.allSatisfy({ if case .search = $0.step { false } else { true } })
    else { return false }
    let mine = SpokenSteps.tokens(words)
    let other = SpokenSteps.tokens(text)
    return mine.map(\.key) == other.map(\.key)
      && mine.dropLast().map(\.hasBreak) == other.dropLast().map(\.hasBreak)
  }

  static func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Keeps the reading of the phrase that is being said now, and gives it back only where reading the
/// final text again would give the same.
public struct LocalPredictor: Sendable {
  public private(set) var prepared: LocalPrediction?

  public init() {}

  /// Takes the latest words. Other words than before void what was prepared at once; new ones are
  /// prepared as soon as they are stable. Returns true when something is prepared for them.
  @discardableResult
  public mutating func follow(
    _ hearing: LocalPrediction.Hearing, steps: SpokenSteps, corrected: SpokenSteps? = nil,
    scene: SpokenScene, context: LocalPrediction.Context, sites: SiteBook
  ) -> Bool {
    if isPrepared(for: hearing, scene: scene, context: context) { return true }
    prepared = nil
    let words = LocalPrediction.trimmed(hearing.words)
    // "Open Notes, no" has no meaning yet, and "open Notes and then" is about to get another one.
    guard hearing.isStable, !words.isEmpty, !steps.isOpenEnded,
      !steps.isRevised || corrected != nil
    else { return false }
    prepared = LocalPrediction(
      utteranceID: hearing.utteranceID, words: words, scene: scene, context: context, steps: steps,
      corrected: steps.isRevised ? corrected : nil,
      route: BarRoute.route(words, installedApps: Array(context.apps.keys), sites: sites),
      siteMatch: sites.match(words))
    return true
  }

  /// These very words of this phrase were read already.
  public func isPrepared(
    for hearing: LocalPrediction.Hearing, scene: SpokenScene, context: LocalPrediction.Context
  ) -> Bool {
    guard let prepared else { return false }
    return prepared.utteranceID == hearing.utteranceID && prepared.scene == scene
      && prepared.words == LocalPrediction.trimmed(hearing.words) && prepared.context == context
  }

  /// The prepared reading of `text`, if it still holds for this scene and these names.
  public func reading(
    of text: String, scene: SpokenScene, context: LocalPrediction.Context
  ) -> LocalPrediction? {
    guard let prepared, prepared.scene == scene, prepared.context == context,
      prepared.readsLike(text)
    else { return nil }
    return prepared
  }

  /// The prepared route of `text`. A route may keep words as text, so it takes the same ones; and
  /// where the user's sites had a say, they must still say the same.
  public func route(of text: String, apps: [String: String], sites: () -> SiteBook) -> BarRoute? {
    guard let prepared, prepared.words == LocalPrediction.trimmed(text),
      prepared.context.apps == apps
    else { return nil }
    switch prepared.route {
    case .site, .agent:
      guard sites().match(prepared.words) == prepared.siteMatch else { return nil }
    case .result, .open, .search, .quick: break
    }
    return prepared.route
  }

  /// Forgets what was prepared, or only what was prepared for one phrase.
  public mutating func invalidate(_ utteranceID: UUID? = nil) {
    guard let prepared, utteranceID == nil || prepared.utteranceID == utteranceID else { return }
    self.prepared = nil
  }
}
