import Foundation

/// Where a provider that takes a key is, what it speaks, and where its keys come from. Everything that
/// sets one apart from another is in this table; the rest of Windwake treats them alike.
public struct ProviderPlace: Sendable {
  let base: String
  let transport: ModelTransport
  public let keyPage: URL

  init(_ base: String, _ transport: ModelTransport, keys: String) {
    self.base = base
    self.transport = transport
    keyPage = URL(string: keys)!
  }

  var host: String { URL(string: base)!.host()! }

  static let all: [Provider: ProviderPlace] = [
    .openAI: .init("https://api.openai.com/v1", .responses, keys: "https://platform.openai.com/api-keys"),
    .anthropic: .init("https://api.anthropic.com/v1", .messages, keys: "https://platform.claude.com/settings/keys"),
    .gemini: .init(
      "https://generativelanguage.googleapis.com/v1beta/openai", .chatCompletions,
      keys: "https://aistudio.google.com/apikey"),
    .openRouter: .init("https://openrouter.ai/api/v1", .chatCompletions, keys: "https://openrouter.ai/settings/keys"),
    .groq: .init("https://api.groq.com/openai/v1", .chatCompletions, keys: "https://console.groq.com/keys"),
    .mistral: .init("https://api.mistral.ai/v1", .chatCompletions, keys: "https://console.mistral.ai/api-keys"),
    .deepSeek: .init("https://api.deepseek.com", .chatCompletions, keys: "https://platform.deepseek.com/api_keys"),
  ]
}

/// A server the user runs or has the address of, that speaks Chat Completions: Ollama, LM Studio,
/// llama.cpp, or one of a company. Its address is the account, so that a key, a model and a permission
/// given for one address never go to another.
public enum OwnServer {
  public static let usual: [(name: String, address: String)] = [
    ("Ollama", "http://127.0.0.1:11434/v1"),
    ("LM Studio", "http://127.0.0.1:1234/v1"),
    ("llama.cpp", "http://127.0.0.1:8080/v1"),
  ]

  /// The address in one spelling, or why it cannot be used. What the user types may be short:
  /// "localhost:1234" is enough.
  public static func address(from typed: String) throws -> String {
    var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw Problem("Enter the address of your server.") }
    if !text.contains("://") {
      let host = text.prefix { $0 != ":" && $0 != "/" }.lowercased()
      text = (loopback.contains(host) ? "http://" : "https://") + text
    }
    guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
      let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil,
      parts.query == nil, parts.fragment == nil, parts.port.map({ (1...65535).contains($0) }) ?? true
    else { throw Problem("That is not an address Windwake can use.") }
    guard scheme == "https" || (scheme == "http" && loopback.contains(host)) else {
      throw Problem("Only a server on this Mac may use http. Others need https, so that nobody on the way can read along.")
    }
    var clean = URLComponents()
    (clean.scheme, clean.host, clean.port) = (scheme, host, parts.port)
    var path = parts.path
    // The whole address of a request is what many pages show.
    if path.hasSuffix("/chat/completions") { path.removeLast("/chat/completions".count) }
    while path.hasSuffix("/") { path.removeLast() }
    clean.path = path.isEmpty ? "/v1" : path
    guard let address = clean.string else { throw Problem("That is not an address Windwake can use.") }
    return address
  }

  /// What to call the server at `address`.
  public static func name(of address: String) -> String {
    if let known = usual.first(where: { $0.address == address }) { return known.name }
    guard let url = URL(string: address), let host = url.host() else { return Provider.own.shortName }
    return url.port.map { "\(host):\($0)" } ?? host
  }

  public static func account(_ address: String) -> ProviderAccountRef {
    let isHere = isOnThisMac(address)
    return ProviderAccountRef(
      provider: .own, accountID: address, displayLabel: name(of: address),
      planLabel: isHere ? "On this Mac" : Provider.own.planLabel)
  }

  static let loopback: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
  static func isOnThisMac(_ address: String) -> Bool {
    URL(string: address)?.host()?.lowercased().isLoopback ?? false
  }
}

extension String {
  fileprivate var isLoopback: Bool { OwnServer.loopback.contains(self) }
}

extension ProviderAccountRef {
  /// Nothing leaves the Mac and nothing is paid for.
  public var isOnThisMac: Bool { provider == .own && OwnServer.isOnThisMac(accountID) }

  func inferenceURL(for transport: ModelTransport) -> URL {
    guard provider == .own else { return provider.inferenceURL(for: transport) }
    return ownURL("/chat/completions")
  }
  var modelsURL: URL { provider == .own ? ownURL("/models") : provider.modelsURL }

  private func ownURL(_ path: String) -> URL {
    let url = URL(string: accountID + path) ?? provider.inferenceURL
    if !isOnThisMac { CloudGate.shared.close(forHost: url.host()) }
    return url
  }
}

extension ProviderCredential {
  /// Puts the key where the provider looks for it, and nowhere else.
  func authorize(_ request: inout URLRequest, for provider: Provider) throws {
    // A server on this Mac mostly wants none.
    if provider == .own, secrets.isEmpty { return }
    let key = try bearerToken()
    if provider == .anthropic {
      request.setValue(key, forHTTPHeaderField: "x-api-key")
    } else {
      request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    }
  }

  /// What must never show up in an error.
  var secrets: [String] { (try? bearerToken()).map { [$0] } ?? [] }
}

extension ModelCapabilities {
  /// What is known of the models of a provider whose list only has names. Being wrong costs one more
  /// request: a picture or a setting that is turned down is left out from then on.
  static func known(for id: String, of provider: Provider) -> (readsImages: Bool, efforts: [String]) {
    let name = id.lowercased()
    return switch provider {
    case .openAI:
      (!["gpt-3", "gpt-4-", "o1-mini", "o3-mini"].contains { name.hasPrefix($0) } && name != "gpt-4", [])
    case .gemini: (true, name.contains("gemini") ? ["low", "medium", "high"] : [])
    case .groq: (name.contains("llama-4"), name.contains("gpt-oss") ? ["low", "medium", "high"] : [])
    default: (false, [])
    }
  }
}
