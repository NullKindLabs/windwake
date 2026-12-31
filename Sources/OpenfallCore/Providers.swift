import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Shared Windwake branding labels for outbound provider and OAuth HTTP requests.
public enum ProviderClientIdentity {
  public static let productName = "Windwake"
  public static let userAgent = "Windwake/0.2"
}

public enum Provider: String, CaseIterable, Codable, Identifiable, Sendable {
  case go = "OpenCode Go"
  case console = "Console · pay as you go"
  case chatGPT = "ChatGPT"
  case openAI = "OpenAI"
  case anthropic = "Anthropic"
  case gemini = "Google Gemini"
  case openRouter = "OpenRouter"
  case groq = "Groq"
  case mistral = "Mistral"
  case deepSeek = "DeepSeek"
  case own = "Your own server"

  public var id: String { rawValue }

  public var isOpenCode: Bool { self == .go || self == .console }

  /// Everything but ChatGPT, which is signed in to. A server of the user's own may do without a key.
  public var usesKey: Bool { self != .chatGPT }

  public var shortName: String { self == .console ? "OpenCode Console" : rawValue }

  /// Both plans of OpenCode share one key.
  public var keyName: String { (isOpenCode ? "OpenCode" : rawValue) + " key" }

  public var place: ProviderPlace? { ProviderPlace.all[self] }

  public var planLabel: String {
    switch self {
    case .go: "OpenCode Go plan"
    case .chatGPT: "ChatGPT plan"
    case .own: "Your own server"
    default: "Pay as you go"
    }
  }

  public var transport: ModelTransport {
    self == .chatGPT ? .responses : place?.transport ?? .chatCompletions
  }

  public var inferenceURL: URL {
    switch self {
    case .go: URL(string: "https://opencode.ai/inference/go/openai/v1/chat/completions")!
    case .console: URL(string: "https://opencode.ai/inference/openai/v1/chat/completions")!
    case .chatGPT: URL(string: "https://api.openai.com/v1/responses")!
    default:
      URL(string: (place?.base ?? OwnServer.usual[0].address) + (Self.paths[transport] ?? "/chat/completions"))!
    }
  }
  private static let paths: [ModelTransport: String] = [.responses: "/responses", .messages: "/messages"]

  public var modelsURL: URL {
    switch self {
    case .go: URL(string: "https://opencode.ai/inference/go/v1/models")!
    case .console: URL(string: "https://opencode.ai/inference/v1/models")!
    case .chatGPT: URL(string: "https://api.openai.com/v1/models")!
    // The list of Anthropic comes in pages of twenty.
    case .anthropic: URL(string: place!.base + "/models?limit=1000")!
    default: URL(string: (place?.base ?? OwnServer.usual[0].address) + "/models")!
    }
  }

  var url: URL { inferenceURL }

  func inferenceURL(for transport: ModelTransport) -> URL {
    let base = self == .go ? "https://opencode.ai/inference/go" : "https://opencode.ai/inference"
    return switch transport {
    case .messages where isOpenCode: URL(string: base + "/anthropic/v1/messages")!
    case .openResponses where isOpenCode: URL(string: base + "/openai/v1/responses")!
    default: inferenceURL
    }
  }

  /// Legacy v0.0.2 UserDefaults provider identifier mapping.
  public static func fromLegacyRawValue(_ raw: String?) -> Provider? {
    guard let raw else { return nil }
    return Provider(rawValue: raw)
  }
}

public enum ModelTransport: String, Codable, CaseIterable, Sendable {
  case chatCompletions
  /// The streaming client for ChatGPT and OpenAI.
  case responses
  /// Anthropic, and models of OpenCode that only speak the Messages format, such as Claude Haiku.
  case messages
  /// OpenCode models that only speak the Responses format, such as GPT‑6 Luna.
  case openResponses

  /// What the OpenCode catalog says a model speaks; nil when Windwake speaks none of it.
  static func openCode(_ api: [String: Any]) -> ModelTransport? {
    if api["chat-completions"] != nil { return .chatCompletions }
    if api["messages"] != nil { return .messages }
    if api["responses"] != nil { return .openResponses }
    return nil
  }
}

public enum ModelTokenLimitParameter: String, Codable, Sendable {
  case maxTokens = "max_tokens"
  case maxCompletionTokens = "max_completion_tokens"
  case maxOutputTokens = "max_output_tokens"
}

public struct ModelCapabilities: Equatable, Codable, Sendable {
  public let supportsChat: Bool
  public let supportsTextInput: Bool
  public let supportsTextOutput: Bool
  public let supportsImageInput: Bool
  public let supportsReasoning: Bool
  public let reasoningEfforts: [String]
  public let tokenLimitParameter: ModelTokenLimitParameter
  public let maxOutputTokens: Int?
  public let contextWindow: Int?
  public let isVerified: Bool

  public init(
    supportsChat: Bool = true,
    supportsTextInput: Bool = true,
    supportsTextOutput: Bool = true,
    supportsImageInput: Bool = false,
    supportsReasoning: Bool = false,
    reasoningEfforts: [String] = [],
    tokenLimitParameter: ModelTokenLimitParameter = .maxTokens,
    maxOutputTokens: Int? = nil,
    contextWindow: Int? = nil,
    isVerified: Bool = true
  ) {
    self.supportsChat = supportsChat
    self.supportsTextInput = supportsTextInput
    self.supportsTextOutput = supportsTextOutput
    self.supportsImageInput = supportsImageInput
    self.supportsReasoning = supportsReasoning
    self.reasoningEfforts = reasoningEfforts
    self.tokenLimitParameter = tokenLimitParameter
    self.maxOutputTokens = maxOutputTokens
    self.contextWindow = contextWindow
    self.isVerified = isVerified
  }

  private enum CodingKeys: String, CodingKey {
    case supportsChat, supportsTextInput, supportsTextOutput, supportsImageInput
    case supportsReasoning, reasoningEfforts, tokenLimitParameter
    case maxOutputTokens, contextWindow, isVerified
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      supportsChat: try c.decodeIfPresent(Bool.self, forKey: .supportsChat) ?? true,
      supportsTextInput: try c.decodeIfPresent(Bool.self, forKey: .supportsTextInput) ?? true,
      supportsTextOutput: try c.decodeIfPresent(Bool.self, forKey: .supportsTextOutput) ?? true,
      supportsImageInput: try c.decodeIfPresent(Bool.self, forKey: .supportsImageInput) ?? false,
      supportsReasoning: try c.decodeIfPresent(Bool.self, forKey: .supportsReasoning) ?? false,
      reasoningEfforts: try c.decodeIfPresent([String].self, forKey: .reasoningEfforts) ?? [],
      tokenLimitParameter: try c.decodeIfPresent(ModelTokenLimitParameter.self, forKey: .tokenLimitParameter) ?? .maxTokens,
      maxOutputTokens: try c.decodeIfPresent(Int.self, forKey: .maxOutputTokens),
      contextWindow: try c.decodeIfPresent(Int.self, forKey: .contextWindow),
      isVerified: try c.decodeIfPresent(Bool.self, forKey: .isVerified) ?? true
    )
  }

  public static let unknownManual = ModelCapabilities(
    supportsChat: true,
    supportsTextInput: true,
    supportsTextOutput: true,
    supportsReasoning: false,
    reasoningEfforts: [],
    tokenLimitParameter: .maxTokens,
    maxOutputTokens: nil,
    contextWindow: nil,
    isVerified: false
  )

  /// Chooses a supported reasoning effort level, or nil so unsupported options are omitted.
  public func supportedReasoningEffort(preferred: String) -> String? {
    guard supportsReasoning, !reasoningEfforts.isEmpty else { return nil }
    let normalized = preferred.lowercased()
    let available = Set(reasoningEfforts.map { $0.lowercased() })
    if available.contains(normalized) {
      return reasoningEfforts.first { $0.lowercased() == normalized }
    }
    let fallbackOrder: [String]
    switch normalized {
    case "max": fallbackOrder = ["high", "medium", "low"]
    case "high": fallbackOrder = ["medium", "max", "low"]
    case "medium": fallbackOrder = ["low", "high"]
    case "low": fallbackOrder = ["minimal", "medium"]
    default: fallbackOrder = ["medium", "low"]
    }
    for candidate in fallbackOrder where available.contains(candidate) {
      return reasoningEfforts.first { $0.lowercased() == candidate }
    }
    return nil
  }

  public func clampedTokenLimit(_ requested: Int) -> Int {
    guard let maxOutputTokens, maxOutputTokens > 0 else { return requested }
    return min(requested, maxOutputTokens)
  }
}

/// Non-secret identity for a provider account profile.
public struct ProviderAccountRef: Equatable, Hashable, Codable, Identifiable, Sendable {
  public let provider: Provider
  public let accountID: String
  public let displayLabel: String
  public let planLabel: String?

  public init(
    provider: Provider,
    accountID: String,
    displayLabel: String? = nil,
    planLabel: String? = nil
  ) {
    self.provider = provider
    self.accountID = accountID
    self.displayLabel = displayLabel ?? provider.shortName
    self.planLabel = planLabel ?? provider.planLabel
  }

  public var id: String { "\(provider.rawValue)::\(accountID)" }

  /// Stable filesystem-safe identifier derived without storing secrets.
  public var profileKey: String {
    let raw = "\(provider.rawValue)-\(accountID)"
    let allowed = raw.unicodeScalars.map { scalar -> Character in
      if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
        return Character(scalar)
      }
      return "_"
    }
    let digest = PKCE.sha256Hex(raw)
    return "\(String(allowed).prefix(32))-\(digest.prefix(12))"
  }

  public static func openCodeDefault(provider: Provider) -> ProviderAccountRef {
    ProviderAccountRef(
      provider: provider,
      accountID: "default",
      displayLabel: provider.shortName,
      planLabel: provider.planLabel
    )
  }

  /// Stable hashed key for the person behind this account, or `nil` when identity parts are missing.
  /// For ChatGPT, requires a person-identifying pair (never the workspace account ID alone and never
  /// the per-sign-in `clientID`). For other providers, hashes the provider and account ID.
  public func visualPersonHash(
    chatGPTAccountID: String? = nil,
    email: String? = nil,
    issuer: String? = nil,
    subject: String? = nil
  ) -> String? {
    var resolvedAccountID = chatGPTAccountID
    var resolvedIssuer = issuer
    var resolvedSubject = subject
    if provider == .chatGPT, resolvedAccountID == nil, resolvedIssuer == nil, resolvedSubject == nil {
      let pipeParts = accountID.split(separator: "|", omittingEmptySubsequences: false)
      if pipeParts.count >= 3 {
        resolvedIssuer = String(pipeParts[0])
        resolvedSubject = pipeParts.dropFirst(2).joined(separator: "|")
      } else {
        let colonParts = accountID.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if colonParts.count == 2 {
          resolvedSubject = String(colonParts[0])
          resolvedAccountID = String(colonParts[1])
        }
      }
    }
    return VisualPersonIdentity.hash(
      provider: provider,
      accountID: accountID,
      chatGPTAccountID: resolvedAccountID,
      email: email,
      issuer: resolvedIssuer,
      subject: resolvedSubject
    )
  }
}

/// Standing permission choice for whether a provider may receive sampled still frames.
public enum VisualPermissionChoice: String, Codable, Equatable, Sendable {
  case undecided
  case yes
  case no
}

/// Computes a privacy-safe SHA-256 hex digest representing the person behind an account.
/// Only the digest is stored; emails, account IDs, client IDs, and subjects are never persisted here.
/// Returns `nil` when a ChatGPT profile lacks enough identity to distinguish team members safely.
public enum VisualPersonIdentity {
  public static func hash(
    provider: Provider,
    accountID: String,
    chatGPTAccountID: String? = nil,
    email: String? = nil,
    issuer: String? = nil,
    subject: String? = nil
  ) -> String? {
    let raw: String
    if provider == .chatGPT {
      let acct = normalized(chatGPTAccountID)
      let mail = normalized(email)?.lowercased()
      let iss = normalized(issuer)?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let sub = normalized(subject)
      // Workspace account ID alone is shared by a team, so always pair it with email or issuer+subject.
      // Never use issuer+email alone.
      if let acct, let mail {
        raw = "chatgpt:acct-email:\(acct)|\(mail)"
      } else if let acct, let iss, let sub {
        raw = "chatgpt:acct-oidc:\(acct)|\(iss)|\(sub)"
      } else if let iss, let sub {
        raw = "chatgpt:iss-sub:\(iss)|\(sub)"
      } else {
        return nil
      }
    } else {
      raw = "\(provider.rawValue):\(accountID)"
    }
    return PKCE.sha256Hex(raw)
  }

  private static func normalized(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// Provider model descriptor keeping the upstream ID opaque and intact.
public struct ModelDescriptor: Equatable, Codable, Identifiable, Sendable {
  public let id: String
  public let displayName: String
  public let provider: Provider
  public let ownedBy: String?
  public let transport: ModelTransport
  public let capabilities: ModelCapabilities
  public let isCustom: Bool
  public let sourceNote: String?
  /// Only when the provider's own list says it.
  public let price: ModelPrice?

  public init(
    id: String,
    displayName: String,
    provider: Provider,
    ownedBy: String? = nil,
    transport: ModelTransport? = nil,
    capabilities: ModelCapabilities,
    isCustom: Bool = false,
    sourceNote: String? = nil,
    price: ModelPrice? = nil
  ) {
    self.price = price
    self.id = id
    self.displayName = displayName
    self.provider = provider
    self.ownedBy = ownedBy
    self.transport = transport ?? provider.transport
    self.capabilities = capabilities
    self.isCustom = isCustom
    self.sourceNote = sourceNote
  }

  public var isVerified: Bool { !isCustom && capabilities.isVerified }

  public static func manual(id rawID: String, provider: Provider) throws -> ModelDescriptor {
    let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw Problem("Enter a model ID.") }
    guard trimmed.count <= 200 else { throw Problem("Model ID is too long.") }
    guard
      !trimmed.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0)
          || CharacterSet.controlCharacters.contains($0)
      })
    else {
      throw Problem("Model ID cannot contain spaces or control characters.")
    }
    let caps = ModelCapabilities(
      supportsChat: true,
      supportsTextInput: true,
      supportsTextOutput: true,
      supportsReasoning: false,
      reasoningEfforts: [],
      tokenLimitParameter: provider.transport == .responses ? .maxOutputTokens : .maxTokens,
      maxOutputTokens: nil,
      contextWindow: nil,
      isVerified: false
    )
    return ModelDescriptor(
      id: trimmed,
      displayName: trimmed,
      provider: provider,
      ownedBy: nil,
      transport: provider.transport,
      capabilities: caps,
      isCustom: true,
      sourceNote: "Custom ID · unverified"
    )
  }

  public func matches(search query: String) -> Bool {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !needle.isEmpty else { return true }
    return displayName.lowercased().contains(needle)
      || id.lowercased().contains(needle)
      || (ownedBy?.lowercased().contains(needle) ?? false)
  }
}

/// Immutable selection captured once at the start of a request or agent run. Holds no secrets.
public struct ModelSelection: Equatable, Codable, Sendable {
  public let account: ProviderAccountRef
  public let model: ModelDescriptor
  public let capturedAt: Date

  public init(account: ProviderAccountRef, model: ModelDescriptor, capturedAt: Date = Date()) {
    self.account = account
    self.model = model
    self.capturedAt = capturedAt
  }

  public var provider: Provider { account.provider }
  public var modelID: String { model.id }

  public var sourceLabel: String {
    let base = "\(provider.shortName) · \(model.displayName)"
    if model.isCustom { return "\(base) (custom, unverified)" }
    if !model.capabilities.isVerified { return "\(base) (unverified)" }
    return base
  }

  public var reviewLabel: String {
    if model.provider.transport == .chatCompletions,
      let effort = model.capabilities.supportedReasoningEffort(preferred: "max")
    {
      return "\(model.displayName) · \(effort.capitalized)"
    }
    return model.isCustom ? "\(model.id) · Unverified" : model.displayName
  }
}

/// Distinguishes authentication/reachability from task-format compatibility.
public struct ConnectionTestResult: Equatable, Sendable {
  public let authenticated: Bool
  public let formatCompatible: Bool
  public let tokens: Int?
  public let summary: String
  public let detail: String?

  public init(
    authenticated: Bool,
    formatCompatible: Bool,
    tokens: Int?,
    summary: String,
    detail: String? = nil
  ) {
    self.authenticated = authenticated
    self.formatCompatible = formatCompatible
    self.tokens = tokens
    self.summary = summary
    self.detail = detail
  }
}

public enum CatalogError: LocalizedError, Equatable, Sendable {
  case noModels(Provider)
  case offline(String)
  case unauthorized(Provider)
  case planDenied(Provider, String?)
  case quotaExhausted(Provider, String?)
  case rateLimited(Provider, retryAfter: TimeInterval?, detail: String?)
  case unavailableModel(String, Provider)
  case malformedCatalog(Provider, String)
  case untrustedEndpoint(String)
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .noModels(let provider):
      "No compatible chat models were returned for \(provider.shortName)."
    case .offline(let reason):
      "Offline or unreachable: \(reason)"
    case .unauthorized(let provider):
      provider == .chatGPT
        ? "ChatGPT authorization was rejected. Reconnect your account."
        : "\(provider.shortName) rejected the API key. Check your key."
    case .planDenied(let provider, let detail):
      if let detail, !detail.isEmpty {
        "\(provider.shortName) plan does not allow this request: \(detail)"
      } else {
        "\(provider.shortName) plan does not allow access to this catalog or model."
      }
    case .quotaExhausted(let provider, let detail):
      if let detail, !detail.isEmpty {
        "\(provider.shortName) usage limit reached: \(detail)"
      } else {
        "\(provider.shortName) usage limit reached."
      }
    case .rateLimited(let provider, _, _):
      "\(provider.shortName) is busy, going on in a moment."
    case .unavailableModel(let id, let provider):
      "Model “\(id)” is unavailable on \(provider.shortName). Choose another model."
    case .malformedCatalog(let provider, let reason):
      "Could not read \(provider.shortName) model catalog: \(reason)"
    case .untrustedEndpoint(let reason):
      "Blocked untrusted endpoint: \(reason)"
    case .cancelled:
      "Model catalog refresh cancelled."
    }
  }
}

/// Maps HTTP errors and API error envelopes to typed errors without leaking secrets.
public enum ProviderHTTPErrorClassifier {
  private struct ErrorEnvelope: Decodable {
    struct Body: Decodable {
      let message: String?
      let type: String?
      let code: String?
    }
    let error: Body?
    let error_description: String?
  }

  /// Maximum wait honored for a short HTTP 429 rate-limit pause.
  public static let maxShortRateLimitWait: TimeInterval = 20

  /// Parses a numeric-seconds or HTTP-date `Retry-After` header into seconds from `now`.
  public static func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
    guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
      return seconds
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    for format in [
      "EEE, dd MMM yyyy HH:mm:ss zzz",
      "EEEE, dd-MMM-yy HH:mm:ss zzz",
      "EEE MMM d HH:mm:ss yyyy",
    ] {
      formatter.dateFormat = format
      if let date = formatter.date(from: raw) {
        return max(0, date.timeIntervalSince(now))
      }
    }
    return nil
  }

  /// Extracts a short wait in seconds from error prose like "Please try again in 3.5s".
  private static func parseMessageRetryWait(_ message: String?) -> TimeInterval? {
    guard let message else { return nil }
    let pattern = #"(?i)(?:try again|retry)\s+(?:in|after)\s+(\d+(?:\.\d+)?)\s*(ms|milliseconds?|s|sec(?:onds?)?)?"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
      let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..<message.endIndex, in: message)),
      let valueRange = Range(match.range(at: 1), in: message),
      let value = Double(message[valueRange]), value.isFinite, value >= 0
    else { return nil }
    let unit: String
    if let unitRange = Range(match.range(at: 2), in: message) {
      unit = message[unitRange].lowercased()
    } else {
      unit = "s"
    }
    let seconds = unit.hasPrefix("ms") || unit.hasPrefix("milli") ? value / 1000.0 : value
    return seconds <= maxShortRateLimitWait ? seconds : nil
  }

  public static func classify(
    statusCode: Int,
    data: Data,
    provider: Provider,
    modelID: String? = nil,
    secrets: [String] = [],
    retryAfterHeader: String? = nil
  ) -> CatalogError? {
    let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
    let code = (envelope?.error?.code ?? envelope?.error?.type ?? "").lowercased()
    let rawMessage = envelope?.error?.message ?? envelope?.error_description
    let safeMessage = rawMessage.map { SecretRedactor.redact($0, secrets: secrets) }
    let shortMessage = safeMessage.map { message -> String in
      let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.count > 180 ? String(trimmed.prefix(179)) + "…" : trimmed
    }

    let isExhaustedQuotaCode = code == "subscription_sharing_usage_limit_exceeded"
      || code == "insufficient_quota"
      || code == "quota_exceeded"
    if statusCode == 429 && !isExhaustedQuotaCode {
      if let wait = parseRetryAfter(retryAfterHeader), wait <= maxShortRateLimitWait {
        return .rateLimited(provider, retryAfter: wait, detail: shortMessage)
      }
      if retryAfterHeader == nil, let wait = parseMessageRetryWait(shortMessage) {
        return .rateLimited(provider, retryAfter: wait, detail: shortMessage)
      }
    }

    if isExhaustedQuotaCode
      || code == "rate_limit_exceeded"
      || statusCode == 402
      || statusCode == 429
    {
      return .quotaExhausted(provider, shortMessage)
    }

    if code == "model_not_found" || (statusCode == 404 && modelID != nil) {
      return .unavailableModel(modelID ?? "selected model", provider)
    }

    switch statusCode {
    case 401:
      return .unauthorized(provider)
    case 403:
      return .planDenied(provider, shortMessage)
    default:
      return nil
    }
  }

  public static func error(
    statusCode: Int,
    data: Data,
    provider: Provider,
    modelID: String? = nil,
    secrets: [String] = [],
    retryAfterHeader: String? = nil
  ) -> Error {
    if let typed = classify(
      statusCode: statusCode, data: data, provider: provider, modelID: modelID,
      secrets: secrets, retryAfterHeader: retryAfterHeader)
    {
      return typed
    }
    let excerpt = SecretRedactor.sanitizedExcerpt(data, maxLength: 160, secrets: secrets)
    if excerpt.isEmpty {
      return Problem(
        "\(provider.shortName) HTTP \(statusCode). Check \(provider.rawValue) access, usage limits and model availability."
      )
    }
    return Problem("\(provider.shortName) HTTP \(statusCode): \(excerpt)")
  }
}

public struct ModelCatalogSnapshot: Codable, Equatable, Sendable {
  public let account: ProviderAccountRef
  public let models: [ModelDescriptor]
  public let fetchedAt: Date
  public let isFromCache: Bool

  public init(
    account: ProviderAccountRef,
    models: [ModelDescriptor],
    fetchedAt: Date = Date(),
    isFromCache: Bool = false
  ) {
    self.account = account
    self.models = models
    self.fetchedAt = fetchedAt
    self.isFromCache = isFromCache
  }

  /// Saved by a version that could not read how long OpenCode's models may think, and so let each
  /// think as long as it liked.
  public var isMissingEfforts: Bool {
    account.provider.isOpenCode && models.contains { $0.capabilities.supportsReasoning }
      && !models.contains { !$0.capabilities.reasoningEfforts.isEmpty }
  }

  public func asCached() -> ModelCatalogSnapshot {
    ModelCatalogSnapshot(
      account: account, models: models, fetchedAt: fetchedAt, isFromCache: true)
  }

  public func isStale(now: Date = Date(), maxAge: TimeInterval = 3600) -> Bool {
    now.timeIntervalSince(fetchedAt) >= maxAge
  }

  public func model(id: String) -> ModelDescriptor? {
    models.first { $0.id == id }
  }
}

/// Defensively parses OpenCode (`data`) and OpenAI SIWC (`models` filtered by `visibility == "list"`).
public enum ModelCatalogParser {
  private static let excludedTypes: Set<String> = [
    "embedding", "embeddings", "image", "image_generation", "audio", "speech", "tts", "stt",
    "whisper", "rerank", "moderation", "video",
  ]

  private static let excludedIDTokens: [String] = [
    "text-embedding", "whisper-", "tts-", "dall-e", "gpt-image", "omni-moderation", "rerank-",
    "babbage-", "davinci-",
  ]

  public static func parse(data: Data, provider: Provider) throws -> [ModelDescriptor] {
    let raw: Any
    do {
      raw = try JSONSerialization.jsonObject(with: data)
    } catch {
      throw CatalogError.malformedCatalog(provider, "Invalid JSON.")
    }
    guard let root = raw as? [String: Any] else {
      throw CatalogError.malformedCatalog(provider, "Expected a JSON object.")
    }

    let entries: [Any]
    let isOpenAIModelsShape: Bool
    if let list = root["models"] as? [Any] {
      entries = list
      isOpenAIModelsShape = true
    } else if let list = root["data"] as? [Any] {
      entries = list
      isOpenAIModelsShape = false
    } else {
      throw CatalogError.malformedCatalog(provider, "Missing model list field.")
    }

    var seen = Set<String>()
    var results: [ModelDescriptor] = []
    // Only these two list their models in no order. The newest are what one looks for.
    let sorted =
      provider == .openAI || provider == .groq
      ? entries.sorted { created($0) > created($1) } : entries
    for item in sorted {
      guard let obj = item as? [String: Any] else { continue }
      if isOpenAIModelsShape {
        // OpenAI SIWC docs: filter to visibility == "list" and preserve server order.
        if let visibility = obj["visibility"] as? String, visibility != "list" {
          continue
        }
      }
      var rawID = (obj["slug"] as? String) ?? (obj["id"] as? String)
      if provider == .gemini, let long = rawID, long.hasPrefix("models/") { rawID = String(long.dropFirst(7)) }
      guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines),
        !id.isEmpty,
        !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { continue }
      guard seen.insert(id).inserted else { continue }
      guard isCompatibleChatModel(id: id, object: obj), !isOtherKind(id, of: provider) else { continue }

      let displayName = parseDisplayName(id: id, object: obj)
      let ownedBy = (obj["owned_by"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let capabilities = parseCapabilities(id: id, object: obj, provider: provider)
      results.append(
        ModelDescriptor(
          id: id,
          displayName: displayName,
          provider: provider,
          ownedBy: (ownedBy?.isEmpty ?? true) ? nil : ownedBy,
          transport: provider.isOpenCode
            ? (obj["api"] as? [String: Any]).flatMap(ModelTransport.openCode) ?? provider.transport
            : provider.transport,
          capabilities: capabilities,
          isCustom: false,
          sourceNote: "Catalog",
          price: provider == .openRouter ? price(obj["pricing"]) : nil
        ))
    }

    if results.isEmpty {
      throw CatalogError.noModels(provider)
    }
    return results
  }

  private static func created(_ entry: Any) -> Double {
    ((entry as? [String: Any])?["created"] as? NSNumber)?.doubleValue ?? 0
  }

  /// Dollars for one token, written as text.
  private static func price(_ raw: Any?) -> ModelPrice? {
    guard let raw = raw as? [String: Any] else { return nil }
    func dollars(_ key: String) -> Double? { (raw[key] as? String).flatMap(Double.init).map { $0 * 1_000_000 } }
    guard let input = dollars("prompt"), let output = dollars("completion"), input >= 0, output >= 0 else { return nil }
    return ModelPrice(input: input, cached: dollars("input_cache_read") ?? input, output: output)
  }

  /// Models for sound, pictures or search, in lists that only give names.
  private static func isOtherKind(_ id: String, of provider: Provider) -> Bool {
    guard provider.place != nil || provider == .own, provider != .openRouter, provider != .anthropic else { return false }
    let name = id.lowercased()
    return otherKinds.contains { name.contains($0) }
  }
  private static let otherKinds = [
    "embed", "whisper", "tts", "-image", "imagen", "veo-", "lyria", "aqa", "realtime", "-audio", "-live", "transcribe",
    "moderation", "sora", "guard", "orpheus", "turbo-instruct", "deep-research", "ocr", "rerank", "robotics",
  ]

  private static func parseDisplayName(id: String, object: [String: Any]) -> String {
    for key in ["display_name", "name"] {
      if let value = (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
        !value.isEmpty
      {
        return value
      }
    }
    return id
  }

  private static func isCompatibleChatModel(id: String, object: [String: Any]) -> Bool {
    if let type = (object["type"] as? String)?.lowercased(), excludedTypes.contains(type) {
      return false
    }
    // Models that only answer yes/no questions, or only speak a format Windwake does not.
    if let api = object["api"] as? [String: Any], ModelTransport.openCode(api) == nil,
      ["systemone", "embeddings", "generate-content", "interactions"].contains(where: { api[$0] != nil })
    {
      return false
    }
    let loweredID = id.lowercased()
    if excludedIDTokens.contains(where: { loweredID.contains($0) }) {
      return false
    }
    if let modalities = object["modalities"] as? [String: Any] {
      if let input = modalities["input"] as? [String], !input.isEmpty,
        !input.map({ $0.lowercased() }).contains("text")
      {
        return false
      }
      if let output = modalities["output"] as? [String], !output.isEmpty,
        !output.map({ $0.lowercased() }).contains("text")
      {
        return false
      }
    }
    let output = (object["architecture"] as? [String: Any])?["output_modalities"] ?? object["output_modalities"]
    if let output = output as? [String], !output.isEmpty, !output.contains("text") { return false }
    if let caps = object["capabilities"] as? [String: Any] {
      if let chat = (caps["chat"] ?? caps["completion_chat"]) as? Bool, !chat { return false }
      if let textOut = caps["text_output"] as? Bool, !textOut { return false }
    }
    return true
  }

  private static func parseCapabilities(
    id: String,
    object: [String: Any],
    provider: Provider
  ) -> ModelCapabilities {
    var supportsImageInput = false
    var supportsReasoning = false
    var reasoningEfforts: [String] = []
    var maxOutputTokens: Int?
    var contextWindow: Int?
    var tokenParam: ModelTokenLimitParameter =
      provider.transport == .responses ? .maxOutputTokens : .maxTokens

    func hasImageModality(_ list: [String]) -> Bool {
      list.contains { raw in
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == "image" || value == "vision" || value.hasPrefix("image/")
      }
    }

    if let modalities = object["modalities"] as? [String: Any],
      let input = modalities["input"] as? [String], hasImageModality(input)
    {
      supportsImageInput = true
    }
    if !supportsImageInput,
      let inputModalities = ((object["architecture"] as? [String: Any])?["input_modalities"]
        ?? object["input_modalities"]) as? [String],
      hasImageModality(inputModalities)
    {
      supportsImageInput = true
    }

    if let caps = object["capabilities"] as? [String: Any] {
      if caps["vision"] as? Bool == true
        || caps["image_input"] as? Bool == true
        || (caps["image_input"] as? [String: Any])?["supported"] as? Bool == true
        || caps["images"] as? Bool == true
      {
        supportsImageInput = true
      } else if let inputMods = caps["input_modalities"] as? [String], hasImageModality(inputMods) {
        supportsImageInput = true
      }
      if let reasoningBool = caps["reasoning"] as? Bool {
        supportsReasoning = reasoningBool
      } else if let reasoningObj = caps["reasoning"] as? [String: Any] {
        if let supported = reasoningObj["supported"] as? Bool {
          supportsReasoning = supported
        } else {
          supportsReasoning = true
        }
        // Without these the model thinks as long as it likes, and every step takes longer.
        if let efforts = (reasoningObj["effort"] ?? reasoningObj["efforts"]) as? [String] {
          reasoningEfforts = normalizedEfforts(efforts)
        } else if let variants = reasoningObj["variants"] as? [String: Any] {
          reasoningEfforts = normalizedEfforts(Array(variants.keys))
        } else if let levels = reasoningObj["levels"] as? [String] {
          reasoningEfforts = normalizedEfforts(levels)
        }
      }
      if let efforts = caps["reasoning_efforts"] as? [String] {
        let normalized = normalizedEfforts(efforts)
        if !normalized.isEmpty {
          supportsReasoning = true
          reasoningEfforts = normalized
        }
      }
      if let param = (caps["token_limit_parameter"] as? String)?.lowercased() {
        switch param {
        case "max_completion_tokens": tokenParam = .maxCompletionTokens
        case "max_tokens": tokenParam = .maxTokens
        case "max_output_tokens": tokenParam = .maxOutputTokens
        default: break
        }
      } else if caps["uses_max_completion_tokens"] as? Bool == true {
        tokenParam = .maxCompletionTokens
      }
      if let limit = intValue(caps["max_output_tokens"] ?? caps["max_tokens"]) {
        maxOutputTokens = limit
      }
      if let ctx = intValue(caps["context_window"] ?? caps["max_context_tokens"]) {
        contextWindow = ctx
      }
    }

    if reasoningEfforts.isEmpty,
      let efforts = (object["supported_reasoning_efforts"] ?? object["reasoning_efforts"])
        as? [String]
    {
      let normalized = normalizedEfforts(efforts)
      if !normalized.isEmpty {
        supportsReasoning = true
        reasoningEfforts = normalized
      }
    }

    // Anthropic, DeepSeek and OpenRouter each have a way of their own to say how hard a model may think.
    if reasoningEfforts.isEmpty {
      let byName = ((object["capabilities"] as? [String: Any])?["effort"] as? [String: Any] ?? [:])
        .filter { ($0.value as? [String: Any])?["supported"] as? Bool == true }.map(\.key)
      let listed =
        ((object["effort"] as? [String: Any])?["supported_levels"]
          ?? (object["reasoning"] as? [String: Any])?["supported_efforts"]) as? [String]
      reasoningEfforts = normalizedEfforts(listed ?? byName)
      if !reasoningEfforts.isEmpty { supportsReasoning = true }
    }
    if provider.place != nil {
      let known = ModelCapabilities.known(for: id, of: provider)
      if known.readsImages { supportsImageInput = true }
      if reasoningEfforts.isEmpty, !known.efforts.isEmpty { (supportsReasoning, reasoningEfforts) = (true, known.efforts) }
      if provider == .groq { tokenParam = .maxCompletionTokens }
      if provider == .anthropic { maxOutputTokens = intValue(object["max_tokens"]) }
      if provider == .openRouter {
        maxOutputTokens = intValue((object["top_provider"] as? [String: Any])?["max_completion_tokens"])
      }
    }

    if maxOutputTokens == nil {
      if let limitObj = object["limit"] as? [String: Any] {
        maxOutputTokens = intValue(limitObj["output"])
        if contextWindow == nil { contextWindow = intValue(limitObj["context"]) }
      } else {
        maxOutputTokens = intValue(object["max_output_tokens"] ?? object["max_completion_tokens"])
      }
    }
    if contextWindow == nil {
      contextWindow = intValue(
        object["context_window"] ?? object["context_length"] ?? object["max_context_length"] ?? object["max_input_tokens"])
    }

    // Explicitly avoid guessing reasoning_effort for unknown OpenCode models.
    // Known OpenAI/reasoning compatibility hint for token limit key only when not Responses.
    if provider.transport == .chatCompletions, tokenParam == .maxTokens,
      let apiObj = object["api"] as? [String: Any],
      let param = (apiObj["token_limit_parameter"] as? String)?.lowercased(),
      param == "max_completion_tokens"
    {
      tokenParam = .maxCompletionTokens
    }

    return ModelCapabilities(
      supportsChat: true,
      supportsTextInput: true,
      supportsTextOutput: true,
      supportsImageInput: supportsImageInput,
      supportsReasoning: supportsReasoning,
      reasoningEfforts: reasoningEfforts,
      tokenLimitParameter: tokenParam,
      maxOutputTokens: maxOutputTokens,
      contextWindow: contextWindow,
      isVerified: true
    )
  }

  private static func normalizedEfforts(_ raw: [String]) -> [String] {
    let order = ["none", "minimal", "low", "medium", "high", "max"]
    let cleaned = Set(
      raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty })
    let ordered = order.filter { cleaned.contains($0) }
    let extras = cleaned.subtracting(order).sorted()
    return ordered + extras
  }

  private static func intValue(_ value: Any?) -> Int? {
    if let int = value as? Int, int > 0 { return int }
    if let double = value as? Double, double > 0, double.rounded() == double { return Int(double) }
    return nil
  }
}

public protocol ModelCatalogStorage: Sendable {
  func load(for account: ProviderAccountRef) -> ModelCatalogSnapshot?
  func save(_ snapshot: ModelCatalogSnapshot)
  func remove(for account: ProviderAccountRef)
}

public final class InMemoryCatalogStorage: ModelCatalogStorage, @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [String: ModelCatalogSnapshot] = [:]

  public init() {}

  public func load(for account: ProviderAccountRef) -> ModelCatalogSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    return entries[account.profileKey]?.asCached()
  }

  public func save(_ snapshot: ModelCatalogSnapshot) {
    lock.lock()
    defer { lock.unlock() }
    entries[snapshot.account.profileKey] = snapshot
  }

  public func remove(for account: ProviderAccountRef) {
    lock.lock()
    defer { lock.unlock() }
    entries.removeValue(forKey: account.profileKey)
  }
}

public struct CatalogLoadResult: Equatable, Sendable {
  public let snapshot: ModelCatalogSnapshot?
  public let error: CatalogError?
  public let wasSuperseded: Bool

  public init(
    snapshot: ModelCatalogSnapshot?,
    error: CatalogError?,
    wasSuperseded: Bool = false
  ) {
    self.snapshot = snapshot
    self.error = error
    self.wasSuperseded = wasSuperseded
  }

  public func isStale(now: Date = Date(), maxAge: TimeInterval = 3600) -> Bool {
    guard let snapshot else { return false }
    return snapshot.isStale(now: now, maxAge: maxAge) || error != nil
  }
}

/// Loads, caches, deduplicates, and cancels superseded model catalog requests per profile.
public actor ModelCatalogLoader {
  private let transport: any HTTPTransport
  private let storage: any ModelCatalogStorage
  private let maxAge: TimeInterval
  private var generations: [String: UInt64] = [:]
  private var activeTasks: [String: Task<CatalogLoadResult, Never>] = [:]

  public init(
    transport: any HTTPTransport = Planner.defaultTransport,
    storage: any ModelCatalogStorage = InMemoryCatalogStorage(),
    maxAge: TimeInterval = 3600
  ) {
    self.transport = transport
    self.storage = storage
    self.maxAge = maxAge
  }

  public func cached(for account: ProviderAccountRef) -> ModelCatalogSnapshot? {
    storage.load(for: account)
  }

  public func cancel(for account: ProviderAccountRef) {
    let key = account.profileKey
    generations[key, default: 0] &+= 1
    activeTasks[key]?.cancel()
    activeTasks.removeValue(forKey: key)
  }

  public func clear(for account: ProviderAccountRef) {
    cancel(for: account)
    storage.remove(for: account)
  }

  public func cancelAll() {
    for key in Set(activeTasks.keys).union(generations.keys) {
      generations[key, default: 0] &+= 1
    }
    for task in activeTasks.values { task.cancel() }
    activeTasks.removeAll()
  }

  public func load(
    account: ProviderAccountRef,
    credential: ProviderCredential?,
    forceRefresh: Bool = false,
    now: Date = Date()
  ) async -> CatalogLoadResult {
    let key = account.profileKey
    let cachedSnapshot = storage.load(for: account)
    if !forceRefresh, let cachedSnapshot, !cachedSnapshot.isStale(now: now, maxAge: maxAge) {
      return CatalogLoadResult(snapshot: cachedSnapshot, error: nil)
    }

    // Cancel any superseded fetch for this profile and issue a fresh generation token.
    activeTasks[key]?.cancel()
    generations[key, default: 0] &+= 1
    let generation = generations[key]!

    let transport = self.transport
    let storage = self.storage
    let task = Task<CatalogLoadResult, Never> {
      let url = account.modelsURL
      guard TrustedEndpointPolicy.isTrusted(url: url, for: account) else {
        return CatalogLoadResult(
          snapshot: cachedSnapshot,
          error: .untrustedEndpoint("Catalog URL is outside trusted provider origin."))
      }

      var request = URLRequest(url: url, timeoutInterval: 20)
      request.httpMethod = "GET"
      request.setValue(ProviderClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      var secretList: [String] = []
      if account.provider == .anthropic { request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version") }
      if let credential {
        if !credential.secrets.isEmpty {
          try? credential.authorize(&request, for: account.provider)
          secretList = credential.secrets
        } else if account.provider == .chatGPT {
          return CatalogLoadResult(
            snapshot: cachedSnapshot, error: .unauthorized(.chatGPT))
        }
      } else if account.provider == .chatGPT {
        return CatalogLoadResult(
          snapshot: cachedSnapshot, error: .unauthorized(.chatGPT))
      }

      do {
        try Task.checkCancellation()
        let (data, http) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard http.statusCode == 200 else {
          let err =
            ProviderHTTPErrorClassifier.classify(
              statusCode: http.statusCode,
              data: data,
              provider: account.provider,
              secrets: secretList
            )
            ?? .malformedCatalog(
              account.provider,
              "HTTP \(http.statusCode)."
            )
          return CatalogLoadResult(snapshot: cachedSnapshot, error: err)
        }
        let models = try ModelCatalogParser.parse(data: data, provider: account.provider)
        let snapshot = ModelCatalogSnapshot(
          account: account, models: models, fetchedAt: now, isFromCache: false)
        // Store only if this generation is still current.
        guard await self.isCurrent(key: key, generation: generation), !Task.isCancelled else {
          return CatalogLoadResult(snapshot: nil, error: .cancelled, wasSuperseded: true)
        }
        storage.save(snapshot)
        return CatalogLoadResult(snapshot: snapshot, error: nil)
      } catch is CancellationError {
        return CatalogLoadResult(snapshot: nil, error: .cancelled, wasSuperseded: true)
      } catch let catalogError as CatalogError {
        return CatalogLoadResult(snapshot: cachedSnapshot, error: catalogError)
      } catch let urlError as URLError {
        if urlError.code == .cancelled {
          return CatalogLoadResult(snapshot: nil, error: .cancelled, wasSuperseded: true)
        }
        let message = SecretRedactor.redact(urlError.localizedDescription, secrets: secretList)
        return CatalogLoadResult(snapshot: cachedSnapshot, error: .offline(message))
      } catch {
        let message = SecretRedactor.redact(error.localizedDescription, secrets: secretList)
        return CatalogLoadResult(snapshot: cachedSnapshot, error: .offline(message))
      }
    }

    activeTasks[key] = task
    let result = await task.value
    if generations[key] == generation {
      activeTasks.removeValue(forKey: key)
      return result
    }
    return CatalogLoadResult(snapshot: nil, error: .cancelled, wasSuperseded: true)
  }

  private func isCurrent(key: String, generation: UInt64) -> Bool {
    generations[key] == generation
  }
}

/// Resolves upgrade/refresh selection without silently switching plans, providers, or models.
public enum ModelSelectionResolver {
  public enum Resolution: Equatable, Sendable {
    case resolved(ModelSelection)
    case missingFromCatalog(previousID: String, provider: Provider)
    case needsChoice(provider: Provider)
  }

  public static func resolve(
    previousModelID: String?,
    previousWasCustom: Bool,
    account: ProviderAccountRef,
    catalog: ModelCatalogSnapshot?,
    now: Date = Date()
  ) -> Resolution {
    guard let rawID = previousModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawID.isEmpty
    else {
      return .needsChoice(provider: account.provider)
    }

    if let catalog, catalog.account == account {
      if let found = catalog.model(id: rawID) {
        return .resolved(ModelSelection(account: account, model: found, capturedAt: now))
      }
      if previousWasCustom, let manual = try? ModelDescriptor.manual(id: rawID, provider: account.provider) {
        return .resolved(ModelSelection(account: account, model: manual, capturedAt: now))
      }
      return .missingFromCatalog(previousID: rawID, provider: account.provider)
    }

    // No catalog yet: preserve previous choice honestly as unverified.
    let descriptor: ModelDescriptor
    if previousWasCustom, let manual = try? ModelDescriptor.manual(id: rawID, provider: account.provider) {
      descriptor = manual
    } else if account.provider.isOpenCode && rawID == Planner.model {
      descriptor = Planner.legacyDefaultDescriptor(for: account.provider)
    } else {
      descriptor = ModelDescriptor(
        id: rawID,
        displayName: rawID,
        provider: account.provider,
        ownedBy: nil,
        transport: account.provider.transport,
        capabilities: ModelCapabilities(
          supportsChat: true,
          supportsTextInput: true,
          supportsTextOutput: true,
          supportsReasoning: false,
          reasoningEfforts: [],
          tokenLimitParameter: account.provider.transport == .responses
            ? .maxOutputTokens : .maxTokens,
          maxOutputTokens: nil,
          contextWindow: nil,
          isVerified: false
        ),
        isCustom: false,
        sourceNote: "Saved selection · catalog not loaded yet"
      )
    }
    return .resolved(ModelSelection(account: account, model: descriptor, capturedAt: now))
  }
}

/// Routes a turn to OpenCode Chat Completions or ChatGPT Responses using the captured selection.
public enum ProviderInference {
  public static func complete(
    system: String,
    user: String,
    visualFrame: AuthorizedVisualFrame,
    credential: ProviderCredential,
    selection: ModelSelection,
    sessionID: UUID,
    effort: String = "low",
    isFast: Bool = false,
    canSendImage: (@Sendable () -> Bool)? = nil,
    transport: any HTTPTransport = Planner.defaultTransport
  ) async throws -> (String, tokens: Int) {
    try await VisualRequestBuilder.complete(
      system: system,
      user: user,
      visualFrame: visualFrame,
      credential: credential,
      selection: selection,
      sessionID: sessionID,
      effort: effort,
      cacheKey: sessionID.uuidString.lowercased(),
      isFast: isFast,
      canSendImage: canSendImage,
      transport: transport
    )
  }

  public static func complete(
    system: String,
    user: String,
    credential: ProviderCredential,
    selection: ModelSelection,
    sessionID: UUID,
    effort: String = "low",
    isFast: Bool = false,
    isLong: Bool = false,
    transport: any HTTPTransport = Planner.defaultTransport
  ) async throws -> (String, tokens: Int) {
    switch selection.model.transport {
    case .chatCompletions, .messages, .openResponses:
      return try await Planner.complete(
        system: system,
        user: user,
        credential: credential,
        selection: selection,
        sessionID: sessionID,
        effort: effort,
        isLong: isLong,
        transport: transport
      )
    case .responses:
      let result = try await ResponsesClient.complete(
        instructions: system,
        user: user,
        credential: credential,
        selection: selection,
        effort: effort,
        cacheKey: sessionID.uuidString.lowercased(),
        isFast: isFast,
        transport: transport,
        limits: isLong ? ResponsesStreamLimits(requestTimeout: 120, resourceTimeout: 300) : .default
      )
      return (result.text, result.tokens ?? 0)
    }
  }

  public static func suggest(
    _ context: Context,
    credential: ProviderCredential,
    selection: ModelSelection,
    sessionID: UUID,
    transport: any HTTPTransport = Planner.defaultTransport
  ) async throws -> (Suggestion, Int?) {
    switch selection.model.transport {
    case .chatCompletions, .messages, .openResponses:
      return try await Planner.suggest(
        context,
        credential: credential,
        selection: selection,
        sessionID: sessionID,
        transport: transport
      )
    case .responses:
      let result = try await ResponsesClient.complete(
        instructions: Planner.suggestionInstructions,
        user: context.json,
        credential: credential,
        selection: selection,
        transport: transport
      )
      return try Planner.decodeSuggestionContent(
        result.text, tokens: result.tokens, context: context)
    }
  }

  public static func plan(
    _ context: Context,
    credential: ProviderCredential,
    selection: ModelSelection,
    sessionID: UUID,
    transport: any HTTPTransport = Planner.defaultTransport
  ) async throws -> (Action, Int?) {
    switch selection.model.transport {
    case .chatCompletions, .messages, .openResponses:
      return try await Planner.plan(
        context,
        credential: credential,
        selection: selection,
        sessionID: sessionID,
        transport: transport
      )
    case .responses:
      let result = try await ResponsesClient.complete(
        instructions: Planner.instructions,
        user: context.json,
        credential: credential,
        selection: selection,
        transport: transport
      )
      let (suggestion, tokens) = try Planner.decodeSuggestionContent(
        result.text, tokens: result.tokens, context: context)
      guard case .single(let action) = suggestion else {
        throw Problem("Expected a single action. Nothing was executed.")
      }
      return (action, tokens)
    }
  }

  /// Explicit synthetic connection test distinguishing auth/reachability from task-format compatibility.
  public static func testConnection(
    credential: ProviderCredential,
    selection: ModelSelection,
    sessionID: UUID = UUID(),
    transport: any HTTPTransport = Planner.defaultTransport
  ) async throws -> ConnectionTestResult {
    let sample = Context(
      goal: "Select the button to save my Swift source code edits",
      app: "TextEdit",
      buttons: ["Cancel", "Save"],
      history: []
    )

    let rawText: String
    let tokens: Int?
    switch selection.model.transport {
    case .chatCompletions, .messages, .openResponses:
      let (content, total) = try await Planner.rawPlan(
        sample,
        credential: credential,
        selection: selection,
        sessionID: sessionID,
        transport: transport
      )
      rawText = content
      tokens = total
    case .responses:
      let result = try await ResponsesClient.complete(
        instructions: Planner.instructions,
        user: sample.json,
        credential: credential,
        selection: selection,
        transport: transport
      )
      rawText = result.text
      tokens = result.tokens
    }

    do {
      let (suggestion, _) = try Planner.decodeSuggestionContent(
        rawText, tokens: tokens, context: sample)
      if case .single(let action) = suggestion, action == .click("Save") {
        return ConnectionTestResult(
          authenticated: true,
          formatCompatible: true,
          tokens: tokens,
          summary: "Connected · task format compatible",
          detail: nil
        )
      }
      return ConnectionTestResult(
        authenticated: true,
        formatCompatible: false,
        tokens: tokens,
        summary: "Authenticated · unexpected sample action",
        detail: "The model responded, but did not return the expected Save action."
      )
    } catch {
      return ConnectionTestResult(
        authenticated: true,
        formatCompatible: false,
        tokens: tokens,
        summary: "Authenticated · task format incompatible",
        detail: "The model responded, but its output did not match Windwake’s action JSON format."
      )
    }
  }
}
