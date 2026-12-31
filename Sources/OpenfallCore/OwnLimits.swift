import Foundation

/// What the user keeps from Windwake beside what is always off limits: apps, sites, or everything but
/// looking. It is asked before every step, so a look costs nothing while nothing is set.
public final class OwnLimits: @unchecked Sendable {
  public static let shared = OwnLimits()

  private let lock = NSLock()
  private var names: Set<String> = []
  private var bundles: Set<String> = []
  private var sites: Set<String> = []
  private var isLooking = false

  public init() {}

  public func set(apps: [(name: String, bundleID: String?)] = [], sites: [String] = [], looksOnly: Bool = false) {
    let names = Set(apps.flatMap { [$0.name.lowercased(), AppNames.plain($0.name.lowercased())] })
    lock.withLock {
      (self.names, bundles) = (names, Set(apps.compactMap { $0.bundleID?.lowercased() }))
      (self.sites, isLooking) = (Set(sites.compactMap(Self.site)), looksOnly)
    }
  }

  func blocks(app name: String) -> Bool { lock.withLock { !names.isEmpty && (names.contains(name) || names.contains(AppNames.plain(name))) } }
  func blocks(bundleID: String) -> Bool { lock.withLock { bundles.contains(bundleID) } }
  public var bundleIDs: Set<String> { lock.withLock { bundles } }
  public var appNames: Set<String> { lock.withLock { names } }

  /// A site stands for everything below it: "example.com" for "mail.example.com" too.
  public func blocks(_ url: URL?) -> Bool {
    let sites = lock.withLock { self.sites }
    guard !sites.isEmpty, var host = url?.host()?.lowercased() else { return false }
    while true {
      if sites.contains(host) { return true }
      guard let dot = host.firstIndex(of: ".") else { return false }
      host = String(host[host.index(after: dot)...])
    }
  }

  /// Windwake may open, read and search, and change nothing.
  public var looksOnly: Bool { lock.withLock { isLooking } }
  public static let looksOnlyNote = "Windwake may only look right now. The user can change that in Settings → Permissions."

  /// "https://www.example.com/a" and "example.com" are the same site; nil when it is none.
  public static func site(_ typed: String) -> String? {
    let text = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !text.isEmpty, let host = URL(string: text.contains("://") ? text : "https://" + text)?.host() else { return nil }
    let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    return bare.contains(".") || bare == "localhost" ? bare : nil
  }
}

extension AgentPolicy {
  /// More than looking: it types, presses or switches something, or may.
  static func changes(_ step: AgentStep, on screen: ScreenState) -> Bool {
    func isSearch(_ control: ScreenControl) -> Bool {
      control.isAddressBar || control.isSearch || !Set(words(control.label)).isDisjoint(with: ["search", "filter", "find"])
    }
    switch step {
    case .type(let id, _, _): return screen.control(id).map { !isSearch($0) } ?? true
    case .click(let id):
      guard let control = screen.control(id) else { return true }
      return control.kind == .checkbox || control.kind == .radio || (control.kind != .link && isRisky(control.label)) || doesMore(step, on: screen)
    case .clickText(let text): return isRisky(text) || doesMore(step, on: screen)
    case .menu(let path): return path.last.map(isRisky) ?? false
    case .press(.enter): return screen.controls.first(where: \.isFocused).map { !($0.acceptsText && isSearch($0)) } ?? true
    case .press(.closeTab): return true
    default: return doesMore(step, on: screen)
    }
  }
}
