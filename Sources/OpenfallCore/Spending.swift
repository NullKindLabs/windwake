import Foundation

/// What one reply of a model used.
public struct TokenUse: Equatable, Sendable {
  /// All that was sent, what the provider had cached of it included.
  public let input: Int
  public let cached: Int
  public let output: Int
  public init(input: Int, cached: Int = 0, output: Int) {
    self.input = max(0, input)
    self.cached = min(max(0, cached), max(0, input))
    self.output = max(0, output)
  }
  /// For a reply that did not say, or that never came: about four characters are a token.
  static func estimate(sent: Int, received: Int = 0) -> TokenUse {
    TokenUse(input: sent / 4 + 1, output: received / 4)
  }
  public var total: Int { input + output }
}

/// US dollars for a million tokens.
public struct ModelPrice: Equatable, Codable, Sendable {
  public let input: Double
  public let cached: Double
  public let output: Double
  public func cost(of use: TokenUse) -> Double {
    (Double(use.input - use.cached) * input + Double(use.cached) * cached + Double(use.output) * output) / 1_000_000
  }

  /// Taken for a model nobody here knows: as dear as the dearest common ones, so that a limit is
  /// reached too soon rather than too late.
  static let unknown = ModelPrice(input: 12.5, cached: 1, output: 50)

  static let nothing = ModelPrice(input: 0, cached: 0, output: 0)

  /// What the provider's own list says goes first. What a server of the user's own costs is not
  /// Windwake's to guess.
  static func of(_ selection: ModelSelection) -> (price: ModelPrice, isKnown: Bool) {
    if selection.provider == .own { return (nothing, true) }
    return selection.model.price.map { ($0, true) } ?? of(selection.modelID)
  }

  /// The price of `model`, and whether it is known. A name goes by the longest entry it begins with, so
  /// that a dated version costs what its model costs.
  static func of(_ model: String) -> (price: ModelPrice, isKnown: Bool) {
    let name = (model.split(separator: "/").last.map(String.init) ?? model).lowercased()
    if name.hasSuffix("-free") { return (nothing, true) }
    var best: (key: String, price: ModelPrice)?
    for (key, price) in table where name == key || name.hasPrefix(key + "-") {
      // "gpt-6-sol-pro" is not "gpt-6-sol": only a date or a size of the same thing may follow.
      let rest = name.dropFirst(key.count)
      // One or two digits are a later model: "claude-opus-5-7" is not "claude-opus-5".
      let isDate = rest.dropFirst().allSatisfy { $0.isNumber || $0 == "-" } && rest.count(where: \.isNumber) >= 4
      guard rest.isEmpty || isDate || rest == "-latest" || rest == "-preview"
      else { continue }
      if best.map({ key.count > $0.key.count }) ?? true { best = (key, price) }
    }
    return best.map { ($0.price, true) } ?? (unknown, false)
  }

  /// Name, new input, cached input, output. List prices as of 29 December 2026, from models.dev.
  private static let table: [String: ModelPrice] = {
    var table: [String: ModelPrice] = [:]
    for line in list.split(separator: "\n") {
      let parts = line.split(separator: " ")
      guard parts.count == 4, let input = Double(parts[1]), let cached = Double(parts[2]), let output = Double(parts[3])
      else { continue }
      table[String(parts[0])] = ModelPrice(input: input, cached: cached, output: output)
    }
    return table
  }()
  private static let list = """
    amazon-ergo-1.0 1.375 0.033 3.3
    beam-contributor 0 0 0
    big-pickle 0 0 0
    claude-3-5-haiku 1 0.08 4
    claude-fable-5 12.5 1 50
    claude-fable-5-1 12.5 0.25 50
    claude-fable-5-2 10 0.2 40
    claude-haiku-4-5 1.25 0.1 5
    claude-haiku-5-5 0.125 0.01 0.5
    claude-opus-4-1 18.75 1.5 75
    claude-opus-4-5 6.25 0.5 25
    claude-opus-4-6 6.25 0.5 25
    claude-opus-4-7 6.25 0.5 25
    claude-opus-4-8 6.25 0.5 25
    claude-opus-5 6.25 0.5 25
    claude-opus-5-5 5 0.2 20
    claude-opus-5-6 5 0.2 20
    claude-sonnet-4 3.75 0.3 15
    claude-sonnet-5 2.5 0.2 10
    claude-sonnet-5-5 2.5 0.1 10
    claude-sonnet-5-6 2.5 0.1 10
    deepseek-v4-flash 0.14 0.028 0.28
    deepseek-v4-pro 1.74 0.145 3.48
    deepseek-v4.1-flash 0.12 0.0024 0.48
    deepseek-v4.1-flash-fast 0.6 0.012 2.4
    deepseek-v4.1-flash-ultra-fast 1.2 0.024 4.8
    gemini-3-flash 0.5 0.05 3
    gemini-3-pro 2 0.2 12
    gemini-3.1-pro 2 0.2 12
    gemini-3.5-flash 1.5 0.15 9
    gemini-3.5-flash-lite 0.3 0.03 2.5
    gemini-3.6-flash 0.75 0.075 3.75
    gemini-3.7-flash 0.75 0.075 3.75
    gemini-3.8-flash 0.75 0.075 3.75
    gemini-4-argon 4 0.2 20
    gemini-4-carbon 4 0.2 20
    gemini-4-hydrogen 1.5 0.075 7.5
    gemini-4-neon 3 0.15 15
    gemini-helium 1.5 0.075 7.5
    glm-4.6 0.6 0.1 2.2
    glm-4.7 0.6 0.1 2.2
    glm-5 1 0.2 3.2
    glm-5.1 1.4 0.26 4.4
    glm-5.2 1.4 0.26 4.4
    glm-5.3 0.56 0.104 1.76
    glm-5.3-fast 2.8 0.52 8.8
    glm-5.3-flash 0.15 0.03 0.5
    glm-5.4 1.4 0.26 4.4
    gpt-4.1 2 0.5 8
    gpt-4.1-mini 0.4 0.1 1.6
    gpt-4o 2.5 1.25 10
    gpt-4o-mini 0.15 0.075 0.6
    gpt-5 1.07 0.107 8.5
    gpt-5-nano 0.05 0.005 0.4
    gpt-5.1 1.07 0.107 8.5
    gpt-5.1-codex-max 1.25 0.125 10
    gpt-5.1-codex-mini 0.25 0.025 2
    gpt-5.2 1.75 0.175 14
    gpt-5.2-pro 21 21 168
    gpt-5.3-codex 1.75 0.175 14
    gpt-5.4 2.5 0.25 15
    gpt-5.4-mini 0.75 0.075 4.5
    gpt-5.4-nano 0.2 0.02 1.25
    gpt-5.4-pro 30 30 180
    gpt-5.5 5 0.5 30
    gpt-5.5-pro 30 30 180
    gpt-5.6 6.25 0.5 30
    gpt-5.6-luna 0.25 0.02 1.2
    gpt-5.6-sol 5 0.4 20
    gpt-5.6-terra 2.5 0.2 12
    gpt-6-astra 12.5 1 50
    gpt-6-luna 0.125 0.01 0.5
    gpt-6-sol 2.5 0.2 10
    gpt-6.1-sol 2.5 0.1 10
    gpt-6.1-terra 1.25 0.05 5
    gpt-6.2-astra 10 0.4 40
    gpt-6.2-sol 2.5 0.1 10
    gpt-6.3-astra 10 0.4 40
    gpt-daybreak-blue-latest 6.25 0.5 30
    gpt-daybreak-red-latest 15.625 1.25 75
    grok-4.5 2 0.3 6
    grok-4.6 2 0.5 6
    grok-4.7 2 0.5 6
    grok-build-0.1 1 0.2 2
    grok-code 0 0 0
    hy3 0.14 0.035 0.58
    hy4 0.834 0.042 2.501
    hy4-flash 0.07 0.003 0.281
    kimi-k2 0.4 0.4 2.5
    kimi-k2.5 0.6 0.1 3
    kimi-k2.6 0.95 0.16 4
    kimi-k3 3 0.3 15
    kimi-k3.1-pro 2 0.2 10
    kimi-k3.1-pro-fast 4 0.4 20
    kimi-k3.2-flash 0.3 0.006 1.2
    longcat-2.0 0.3 0.006 1.2
    longcat-2.5 0.3 0.006 1.2
    mimo-v2.5 0.14 0.0028 0.28
    mimo-v2.5-pro 0.435 0.003625 0.87
    mimo-v2.6-flash 0.14 0.0028 0.28
    mimo-v2.6-pro 0.435 0.003625 0.87
    minimax-m2.1 0.3 0.1 1.2
    minimax-m2.5 0.3 0.06 1.2
    minimax-m2.7 0.3 0.06 1.2
    minimax-m3 0.3 0.06 1.2
    minimax-m3.1-flash 0.15 0.015 0.6
    minimax-m4 0.8 0.05 3.1
    mistral-large-4 0.68 0.07 2.09
    muse-ember-1.0 0.1 0.004 0.5
    muse-ember-1.1 0.07 0.002 0.35
    muse-spark-1.2 1.25 0.15 4.25
    muse-spark-1.2-contributor 0.1 0.002 0.2
    muse-spark-1.3 1.25 0.15 4.25
    muse-spark-1.3-contributor 0.1 0.002 0.2
    muse-wonder-1.0 4 0.2 20
    nemotron-3.5-super-vl 0.15 0.02 0.5
    qwen3-coder 0.45 0.45 1.8
    qwen3.5-plus 0.25 0.02 1.2
    qwen3.6-plus 0.625 0.05 3
    qwen3.7-plus 0.5 0.04 1.6
    qwen3.8-flash 0.2 0.016 0.47
    qwen3.8-max 2.5 0.25 6
    qwen3.8-omni-flash 0.113 0.014 0.382
    qwen4-max 1.875 0.075 4.5
    space-bunny 0.15 0.03 0.6
    step-5 1 0.1 2.7
    subq-savant-1.4 0.1 0.01 0.5
    subq-savant-1.5 0.1 0.01 0.5
    """
}

/// Today's limit is used up. Nothing was sent.
public struct SpendingLimitReached: Error, LocalizedError, Equatable {
  public let spent: Double
  public let limit: Double
  public init(spent: Double, limit: Double) { (self.spent, self.limit) = (spent, limit) }
  public var errorDescription: String? {
    "Today’s limit of \(Spending.money(limit)) is reached. Raise it in Settings → AI."
  }
}

/// What was used today, over all providers and everything that asks a model.
public struct SpendingDay: Codable, Equatable, Sendable {
  public internal(set) var day: String
  /// Paid for by use, in US dollars.
  public internal(set) var paid = 0.0
  /// What a plan covered, at the price it would have had.
  public internal(set) var planned = 0.0
  public internal(set) var tokens = 0
  public internal(set) var replies = 0
  /// Some of it was priced by a guess.
  public internal(set) var isGuess = false
  /// Added to the limit for today only, by the user.
  public internal(set) var extra = 0.0
  public init(day: String = "") { self.day = day }
}

/// Counts what replies cost and stops before a request once the day's limit is reached. Every way to a
/// model goes through here: tasks, the background, watches, mini apps and tests of a connection.
public final class Spending: @unchecked Sendable {
  public static let shared = Spending()

  private let lock = NSLock()
  private var today = SpendingDay(day: "")
  private var isOn = false
  private var most: Double?
  private var plansCount = false
  /// What requests that are under way may cost, so that several at once cannot all pass the limit.
  private var underWay = 0.0
  private var requests = 0
  private var save: (@Sendable (SpendingDay) -> Void)?
  private var now: @Sendable () -> Date

  public init(now: @escaping @Sendable () -> Date = { .now }) { self.now = now }

  /// Starts to count. Without this nothing is counted and nothing is stopped.
  public func begin(with saved: SpendingDay?, onChange: @escaping @Sendable (SpendingDay) -> Void) {
    lock.withLock {
      isOn = true
      save = onChange
      if let saved { today = saved }
      turn()
    }
  }

  /// `limit` in US dollars a day; nil for none. With `plansCount` what a plan covers counts too.
  public func setLimit(_ limit: Double?, plansCount: Bool) {
    lock.withLock {
      most = limit.map { max(0, $0) }
      self.plansCount = plansCount
    }
  }

  public var day: SpendingDay {
    lock.withLock {
      turn()
      return today
    }
  }

  /// How much more the user allows with one yes: half of the limit, and at least a dollar.
  public var nextPart: Double { lock.withLock { max(1, ((most ?? 0) / 2).rounded(.up)) } }

  /// The user wants to go on today, for `nextPart` more.
  public func goOnToday() {
    let part = nextPart
    lock.withLock {
      turn()
      if let most { today.extra = max(today.extra, counted - most) + part }
      save?(today)
    }
  }

  private var counted: Double { today.paid + (plansCount ? today.planned : 0) }

  /// A new day starts at zero.
  private func turn() {
    let parts = Calendar.current.dateComponents([.year, .month, .day], from: now())
    let key = "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    if today.day != key { today = SpendingDay(day: key) }
  }

  static func isPlan(_ provider: Provider) -> Bool { provider == .go || provider == .chatGPT }

  /// Throws when nothing more may be asked of `provider` today.
  public func check(_ provider: Provider) throws { try lock.withLock { try look(provider) } }

  private func look(_ provider: Provider) throws {
    guard isOn, let most, plansCount || !Self.isPlan(provider) else { return }
    turn()
    if counted >= most + today.extra { throw SpendingLimitReached(spent: counted, limit: most + today.extra) }
  }

  func note(_ use: TokenUse, of model: String, from provider: Provider) {
    lock.withLock { count(use, at: ModelPrice.of(model), from: provider) }
  }
  /// Saved before the lock is let go, so that two replies at once cannot be saved the wrong way round.
  private func count(_ use: TokenUse, at price: (price: ModelPrice, isKnown: Bool), from provider: Provider) {
    guard isOn else { return }
    turn()
    let (price, isKnown) = price
    let cost = price.cost(of: use)
    if Self.isPlan(provider) { today.planned += cost } else { today.paid += cost }
    if !isKnown { today.isGuess = true }
    today.tokens += use.total
    today.replies += 1
    save?(today)
  }

  /// Sets aside what a request may cost. While others are under way that may use up the rest of the
  /// day's limit, it waits for them: only then is it known whether there is enough. False when nothing
  /// has to be set aside.
  private func reserve(_ expected: Double, for provider: Provider) async throws -> Bool {
    while true {
      let answer = try lock.withLock { () throws -> Bool? in
        try look(provider)
        guard isOn, plansCount || !Self.isPlan(provider) else { return false }
        if let most, counted + underWay + expected > most + today.extra {
          guard requests > 0 else { throw SpendingLimitReached(spent: counted, limit: most + today.extra) }
          return nil
        }
        underWay += expected
        requests += 1
        return true
      }
      if let answer { return answer }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// Runs one request to a model under the limit and counts it. `sent` is its size in characters, for a
  /// reply that does not say what it used. A request that was given up on costs what was sent, and
  /// `wasted` says what one that failed did cost.
  func metered<Reply>(
    _ selection: ModelSelection, sent: Int, wasted: () -> TokenUse? = { nil },
    _ ask: () async throws -> (Reply, TokenUse?)
  ) async throws -> Reply {
    let price = ModelPrice.of(selection)
    let expected = price.price.cost(of: TokenUse(input: sent / 4 + 1, output: 600))
    let isSetAside = selection.provider == .own ? false : try await reserve(expected, for: selection.provider)
    /// Counts what it did cost and gives back what was set aside, both at once.
    func settle(_ use: TokenUse?) {
      lock.withLock {
        if isSetAside {
          requests -= 1
          underWay = requests == 0 ? 0 : max(0, underWay - expected)
        }
        if let use { count(use, at: price, from: selection.provider) }
      }
    }
    do {
      let (reply, use) = try await ask()
      settle(use ?? wasted() ?? .estimate(sent: sent))
      return reply
    } catch {
      let isGivenUp = error is CancellationError || (error as? URLError)?.code == .cancelled
      settle(wasted() ?? (isGivenUp ? .estimate(sent: sent) : nil))
      throw error
    }
  }

  public static func money(_ dollars: Double) -> String {
    let isSmall = dollars > 0 && dollars < 0.01
    return (isSmall ? "less than $" : "$")
      + (isSmall ? 0.01 : dollars).formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
  }
}
