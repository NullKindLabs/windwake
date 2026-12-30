import AppKit
import Network
import OpenfallCore
import WebKit

/// Small tools the user asks for, written by the model and shown in a window of their own. Their code
/// is trusted with nothing: it can draw, calculate and keep notes of its own.
@MainActor @Observable final class MiniApps {
  struct App: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var html: String
    /// What it keeps for the next time.
    var saved: String?
  }

  private(set) var apps: [App] = []
  private(set) var making: [String] = []
  @ObservationIgnored private let folder: URL?
  @ObservationIgnored private var windows: [UUID: MiniAppWindow] = [:]
  @ObservationIgnored var ask: (String, String) async throws -> String = { _, _ in throw Problem("No AI provider.") }
  @ObservationIgnored var tell: (String) -> Void = { _ in }
  static let most = 50
  private static let largest = 400_000

  init(folder: URL?) { self.folder = folder }

  func start() {
    guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    else { return }
    apps = files.filter { $0.pathExtension == "json" }
      .compactMap { try? JSONDecoder().decode(App.self, from: Data(contentsOf: $0)) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func app(named text: String) -> App? {
    apps.first { KeptList.isName($0.name, saidIn: text, opening: true) }
  }

  // MARK: Making

  static let maker = """
    You write one small tool as a single HTML page for the user of a Mac. Reply with the complete page and nothing else: it starts with <!doctype html> and ends with </html>. Plain HTML, CSS and JavaScript, all inside the page.
    It runs sealed off: there is no network, no other file, no library, no link and no form that goes anywhere. Pictures only as inline SVG or data addresses. To keep something for the next time call windwake.save(text) with one text of at most 100,000 characters; windwake.saved is that text, or null at first.
    Make it work completely, with the keyboard too, and check what is typed. Keep it short, below 250 lines. It should look like a calm, well made Mac tool: system-ui font, generous space, one accent colour, light and dark by prefers-color-scheme, and it fits a window 420 wide and 560 high as well as a larger one. Language: that of the request.
    """

  /// Begins to write one, or to change the one with that name. Returns what the user is told.
  func make(_ name: String, _ wish: String) throws -> String {
    let known = app(named: name)
    guard known != nil || apps.count < Self.most else { throw Problem("There are \(Self.most) mini apps. Remove one in Settings → Saved.") }
    guard !making.contains(name) else { throw Problem("I am making that one already.") }
    making.append(name)
    Task { [weak self] in
      guard let self else { return }
      defer { making.removeAll { $0 == name } }
      do {
        let task = "NAME: \(name)\nWHAT IT SHOULD DO: \(wish)"
        let raw = try await ask(
          Self.maker,
          known.map { task + "\n\nCHANGE THIS PAGE and keep what is not mentioned:\n\($0.html)" } ?? task)
        guard let html = Self.page(in: raw) else { throw Problem("the page was not complete") }
        var app = known ?? App(name: name, html: html)
        app.html = html
        // It may have saved something meanwhile.
        app.saved = apps.first { $0.id == app.id }?.saved
        keep(app)
        await open(app)
        tell(known == nil ? "\(name) is ready. Say “open \(name)” to have it again." : "\(app.name) is changed.")
      } catch {
        tell("I could not make \(name): \(error.localizedDescription)")
      }
    }
    return known == nil ? "I am making \(name). It opens when it is ready." : "I am changing \(name)."
  }

  static func page(in raw: String) -> String? {
    guard let start = raw.range(of: "<!doctype html", options: .caseInsensitive) ?? raw.range(of: "<html", options: .caseInsensitive),
      let end = raw.range(of: "</html>", options: [.caseInsensitive, .backwards]), start.lowerBound < end.lowerBound
    else { return nil }
    let page = String(raw[start.lowerBound..<end.upperBound])
    return page.utf8.count <= largest ? page : nil
  }

  private func file(_ id: UUID) -> URL? { folder?.appending(path: id.uuidString + ".json") }

  private func keep(_ app: App) {
    apps.removeAll { $0.id == app.id }
    apps.append(app)
    apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    guard let file = file(app.id), let data = try? JSONEncoder().encode(app) else { return }
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? data.write(to: file, options: .atomic)
  }

  #if DEBUG
    func keepForCheck(_ app: App) { keep(app) }
  #endif

  func remove(_ app: App) {
    windows.removeValue(forKey: app.id)?.window?.close()
    apps.removeAll { $0.id == app.id }
    if let file = file(app.id) { try? FileManager.default.removeItem(at: file) }
  }

  // MARK: Showing

  func open(_ app: App) async {
    if let old = windows.removeValue(forKey: app.id) { old.window?.close() }
    guard let window = await MiniAppWindow.make(app) else {
      return tell("\(app.name) could not be sealed off, so it stays closed.")
    }
    window.onSave = { [weak self] text in
      guard let self, var now = apps.first(where: { $0.id == app.id }), text.utf8.count <= 400_000 else { return }
      now.saved = text
      keep(now)
    }
    window.onClose = { [weak self, weak window] in
      if self?.windows[app.id] === window { self?.windows[app.id] = nil }
    }
    windows[app.id] = window
    window.present()
  }
}

/// The window of one mini app. Every way out of it is closed twice: by what the page may do, and by
/// where anything it asks for would end up.
@MainActor final class MiniAppWindow: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, NSWindowDelegate {
  private(set) var window: NSWindow?
  let view: WKWebView
  var onSave: ((String) -> Void)?
  var onClose: (() -> Void)?
  private var hasLoaded = false

  private static let policy =
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; "
    + "media-src data: blob:; form-action 'none'; base-uri 'none'"
  private static let nothing = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
    """
  private static let noLines = """
    for (const name of ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "WebTransport", "WebSocket", "EventSource", "Worker", "SharedWorker"])
      try { Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false }); } catch {}
    """

  static func sealed(_ html: String) -> String {
    // Rules in a page only ever add up, so nothing after this one can loosen it.
    "<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"x-dns-prefetch-control\" content=\"off\">"
      + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">" + html
  }

  /// Nil when a part of the seal is missing: then there is no window rather than an open one.
  static func make(_ app: MiniApps.App) async -> MiniAppWindow? {
    guard let rules = try? await WKContentRuleListStore.default()
      .compileContentRuleList(forIdentifier: "windwake-mini-app", encodedContentRuleList: nothing)
    else { return nil }
    let configuration = WKWebViewConfiguration()
    let store = WKWebsiteDataStore.nonPersistent()
    // Whoever still asks the network asks a port where nobody answers.
    store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))]
    configuration.websiteDataStore = store
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    let scripts = configuration.userContentController
    scripts.add(rules)
    let saved = (try? JSONEncoder().encode(app.saved)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    let memory = """
      (() => {
        const port = window.webkit?.messageHandlers?.save;
        Object.defineProperty(window, "windwake", { value: Object.freeze({ saved: \(saved), save: text => { port?.postMessage(String(text)); } }) });
      })();
      """
    for (source, isMain) in [(noLines, false), (memory, true)] {
      scripts.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: isMain))
    }
    let result = MiniAppWindow(app, configuration)
    scripts.add(WeakHandler(result), name: "save")
    return result
  }

  private init(_ app: MiniApps.App, _ configuration: WKWebViewConfiguration) {
    view = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 560), configuration: configuration)
    super.init()
    view.navigationDelegate = self
    view.uiDelegate = self
    view.loadHTMLString(Self.sealed(app.html), baseURL: nil)
    let window = NSWindow(
      contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
    window.title = app.name
    window.isReleasedWhenClosed = false
    window.contentMinSize = CGSize(width: 280, height: 240)
    window.contentView = view
    window.delegate = self
    self.window = window
  }

  func present() {
    window?.center()
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    view.configuration.userContentController.removeAllScriptMessageHandlers()
    view.stopLoading()
    onClose?()
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    if message.frameInfo.isMainFrame, let text = message.body as? String { onSave?(text) }
  }

  /// The page itself, and nothing after it: no link, no form, no download.
  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    guard !hasLoaded, action.targetFrame?.isMainFrame == true, action.request.url?.scheme == "about" else { return .cancel }
    hasLoaded = true
    return .allow
  }
  func webView(
    _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
    type: WKMediaCaptureType
  ) async -> WKPermissionDecision { .deny }

  /// The page's controller would otherwise keep the window alive.
  private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: MiniAppWindow?
    init(_ target: MiniAppWindow) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      target?.userContentController(controller, didReceive: message)
    }
  }
}
