import AppKit
import OpenfallCore
import WebKit

/// A web page of Windwake's own for one task. The user's pointer, keys, tabs and sign-ins stay out of
/// it: it keeps its own cookies, and is signed in only where the user signed in here.
@MainActor final class WebWorld: NSObject, AgentWorld, WKNavigationDelegate, WKUIDelegate {
  static let name = "Background browser"
  private static let scripts = WKContentWorld.world(name: "windwake")
  private static let cookies = UUID(uuidString: "3B0B54B8-6C0D-4C9E-8E43-5D1F7C2A90E1")!

  /// Where the page is while nobody looks. Pages stop drawing, and many of them loading, in a window
  /// that cannot be seen, so this one says that it can. It lies beside every screen.
  private final class Backstage: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { .visible }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
  }

  let view: WKWebView
  private var backstage: NSWindow?
  private var last: ScreenState?
  private var outcome: StepOutcome?
  /// What the page said in a window of its own, for the next look.
  private var said: [String] = []
  /// The last step should change something: how long to wait for that to begin.
  private var patience: Duration?
  private var mark = 0
  private var failure: String?
  private var isClosed = false
  /// The site whose words were last read, or nil when no page showed any.
  private(set) var hostRead: String?

  init(isPersistent: Bool = true) {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = isPersistent ? WKWebsiteDataStore(forIdentifier: Self.cookies) : .nonPersistent()
    // Works on while nobody looks at it.
    configuration.preferences.inactiveSchedulingPolicy = .none
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
    configuration.userContentController.addUserScript(
      WKUserScript(source: Self.eyes, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.scripts))
    view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1180, height: 800), configuration: configuration)
    super.init()
    view.navigationDelegate = self
    view.uiDelegate = self
    goBackstage()
  }

  /// Also after the user had the page in a window of its own.
  func goBackstage() {
    let window = backstage ?? Backstage(
      contentRect: CGRect(x: -30000, y: -30000, width: 1180, height: 800), styleMask: .borderless, backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.isExcludedFromWindowsMenu = true
    window.ignoresMouseEvents = true
    window.hidesOnDeactivate = false
    window.canHide = false
    window.animationBehavior = .none
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    window.setAccessibilityElement(false)
    window.contentView = view
    window.orderBack(nil)
    backstage = window
  }

  func close() {
    isClosed = true
    backstage?.close()
    backstage = nil
    view.stopLoading()
    view.navigationDelegate = nil
    view.uiDelegate = nil
    view.removeFromSuperview()
  }

  // MARK: Looking

  func resolveApp(_ name: String) -> String? { nil }
  func takeOutcome() -> StepOutcome? {
    defer { outcome = nil }
    return outcome
  }

  private struct Line: Decodable {
    let k, l: String?
    let v, t: String?
    let s, q, f, h: Bool?
    /// What Return presses there.
    let e: String?
  }
  private struct Page: Decodable {
    let title, url: String
    let lines: [Line]
    let more: Bool
  }

  private struct Stuck: LocalizedError, MayHaveHappened { var errorDescription: String? { "The page does not answer any more." } }
  private final class Once { var isDone = false }
  /// Its answer as text. A page that hangs never gives one, so this does not wait for it forever.
  private struct Answer: @unchecked Sendable { let value: Any? }

  private func script(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Answer, any Error>) in
      let once = Once()
      let limit = Task {
        try await Task.sleep(for: .seconds(6))
        guard !once.isDone else { return }
        once.isDone = true
        continuation.resume(throwing: Stuck())
      }
      view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: Self.scripts) { result in
        guard !once.isDone else { return }
        once.isDone = true
        limit.cancel()
        continuation.resume(with: result.map { Answer(value: $0) })
      }
    }.value
  }

  /// Waits until the page is there and rests, but not forever: some never do.
  private func settle() async throws {
    let clock = ContinuousClock()
    let began = clock.now
    let patience = patience
    self.patience = nil
    while true {
      try Task.checkCancellation()
      let waited = clock.now - began
      if waited > .seconds(8) { return }
      let state: [String: Any]?
      do {
        state = try await script("return __windwake.state()") as? [String: Any]
      } catch let error as Stuck {
        throw error
      } catch {
        // The page is changing just now.
        state = nil
      }
      let changes = state?["changes"] as? Int ?? 0, idle = state?["idle"] as? Double ?? 0
      let isThere = state?["ready"] as? Bool == true && !view.isLoading
      let hasBegun = patience.map { changes != mark || waited > $0 } ?? true
      if isThere, hasBegun, idle > 220 || waited > .seconds(3) { return }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  func observe() async throws -> ScreenState {
    guard view.url != nil || view.isLoading else {
      let empty = ScreenState(
        app: Self.name, window: "Empty page", isBrowser: true,
        lines: [
          .text(
            "(an empty page of your own: use search or url. Apps, files and the user's own tabs are out of reach here.)")
        ])
      last = empty
      return empty
    }
    try await settle()
    var lines: [ScreenLine] = []
    if let failure { lines.append(.text("(the page could not be opened: \(failure))")) }
    failure = nil
    lines += said.map { .text("(the page said in a small window, which was closed: \($0))") }
    said = []
    var hidden: Set<Int> = []
    guard let raw = try await script("return JSON.stringify(__windwake.look())") as? String,
      let page = try? JSONDecoder().decode(Page.self, from: Data(raw.utf8))
    else { throw Problem("The page could not be read.") }
    lines.append(
      .control(
        ScreenControl(id: 0, kind: .field, label: "Address", value: page.url, isAddressBar: true, isBrowserUI: true)))
    if let address = URL(string: page.url), OwnLimits.shared.blocks(address) {
      let state = ScreenState.offLimits(app: Self.name, site: address.host() ?? "this site")
      last = state
      return state
    }
    let bars = Set(lines.indices)
    var id = 0
    for line in page.lines {
      if let kind = line.k.flatMap({ ScreenControl.Kind(rawValue: $0) }) {
        id += 1
        lines.append(
          .control(
            ScreenControl(
              id: id, kind: kind, label: line.l ?? "", value: line.s == true ? "" : line.v ?? "",
              isSecure: line.s ?? false, isSearch: line.q ?? false, isFocused: line.f ?? false,
              returnPresses: line.e)))
      } else {
        lines.append(.text(line.t ?? ""))
      }
      if line.h == true { hidden.insert(lines.count - 1) }
    }
    let seen = lines.indices.filter { !hidden.contains($0) && !bars.contains($0) }
    let state = ScreenState(
      app: Self.name, window: page.title, isBrowser: true, lines: lines,
      inView: seen.first.map { $0..<(seen.last! + 1) }, hidden: hidden, isPartial: page.more, browserLines: bars)
    last = state
    if !page.lines.isEmpty, let url = URL(string: page.url), ["http", "https"].contains(url.scheme?.lowercased()) {
      hostRead = url.host()
    }
    return state
  }

  // MARK: Acting

  private func act(_ body: String, _ arguments: [String: Any]) async throws -> Any? {
    let answer = try await script(body, arguments)
    if let problem = answer as? String, !problem.isEmpty { throw Problem(problem) }
    return answer
  }

  private func go(to url: URL) {
    outcome = nil
    view.load(URLRequest(url: url, timeoutInterval: 30))
  }

  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    outcome = nil
    let state = view.url == nil ? nil : try? await script("return __windwake.state()") as? [String: Any]
    // The task may have ended while the page answered.
    try Task.checkCancellation()
    guard !isClosed else { throw CancellationError() }
    mark = state?["changes"] as? Int ?? 0
    func name(_ id: Int) throws -> String {
      guard screen == last, let control = screen.control(id), id > 0 else {
        throw Problem("That control changed since the page was read.")
      }
      guard !control.isSecure else { throw Problem("Password fields are off limits.") }
      return control.label
    }
    switch step {
    case .search(let query): go(to: try WebSearch.url(for: query))
    case .url(let url): go(to: url)
    case .click(let id), .openItem(let id):
      patience = .milliseconds(600)
      _ = try await act("return __windwake.click(id, name)", ["id": id, "name": try name(id)])
    case .clickText(let text):
      patience = .milliseconds(600)
      _ = try await act("return __windwake.clickText(text)", ["text": text])
    case .type(let id, let text, let submit):
      patience = submit ? .milliseconds(900) : .milliseconds(150)
      _ = try await act(
        "return await __windwake.type(id, name, text, submit)",
        ["id": id, "name": try name(id), "text": text, "submit": submit])
    case .press(let key):
      patience = .milliseconds(400)
      switch key {
      case .back: view.goBack()
      case .reload: view.reload()
      case .newTab, .closeTab, .new, .address, .find: throw Problem("This page has no tabs or menus. Use url or search.")
      default: _ = try await act("return __windwake.press(key)", ["key": key.rawValue])
      }
    case .scroll(let direction, let id):
      let moved = try await script(
        "return __windwake.scroll(id, direction)", ["id": id ?? 0, "direction": direction]) as? Bool ?? false
      try await Task.sleep(for: .milliseconds(moved ? 120 : 0))
      outcome = StepOutcome(moved: moved, note: moved ? nil : "nothing moved: this part is at its end that way or does not scroll")
    case .wait: try await Task.sleep(for: .seconds(1))
    case .open: throw Problem("Apps are out of reach here. Use url or search.")
    case .menu, .show, .showMenu: throw Problem("This page has no menu bar and nobody looks at it. Do it with click, type or url.")
    case .arrange, .draw: throw Problem("Placing windows and drawing need the desktop.")
    case .find, .answer, .ask, .keep: break
    }
  }

  func reveal(line: Int, on screen: ScreenState) async throws {
    let first = screen.lines.count - (try await script("return __windwake.all.length") as? Int ?? screen.lines.count)
    _ = try await script("return __windwake.reveal(index)", ["index": line - first])
  }

  // MARK: The page's own wishes

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
    if action.shouldPerformDownload { return .cancel }
    if ["http", "https", "about", "blob", "data"].contains(scheme) { return .allow }
    // A link to an app would leave this page and reach the user's Mac.
    return .cancel
  }
  func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
    guard response.canShowMIMEType else {
      failure = "it is a file to download, which is not possible here"
      return .cancel
    }
    return .allow
  }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
    if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription }
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
  /// What wants a new window opens here.
  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if action.request.url != nil { webView.load(action.request) }
    return nil
  }
  func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
    said.append(ScreenState.clean(message, 300))
  }
  /// A yes could be to anything, so the page gets a no and the model hears what it was about.
  func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
    said.append("it asked “\(ScreenState.clean(message, 300))” and got no for an answer")
    return false
  }
  func webView(
    _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
    type: WKMediaCaptureType
  ) async -> WKPermissionDecision { .deny }

  /// Reads and presses. It lives apart from the page's own scripts, which cannot see or change it.
  private static let eyes = #"""
    globalThis.__windwake = (() => {
      const w = { all: [], els: [], names: [], changes: 0, last: performance.now() };
      new MutationObserver(() => { w.changes++; w.last = performance.now(); })
        .observe(document, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["class", "style", "hidden", "aria-expanded", "aria-selected", "aria-checked", "open", "value", "disabled"] });
      const clean = text => (text || "").replace(/\s+/g, " ").trim();
      const roles = { button: "button", link: "link", tab: "tab", checkbox: "checkbox", switch: "checkbox", radio: "radio", menuitem: "menu", menuitemcheckbox: "checkbox", menuitemradio: "radio", option: "item", treeitem: "item", textbox: "area", searchbox: "field" };
      const kindOf = el => {
        const tag = el.localName, role = el.getAttribute("role");
        if (tag === "input") {
          const type = el.type;
          if (type === "hidden") return null;
          if (["button", "submit", "image", "reset"].includes(type)) return "button";
          if (type === "file") return null;
          return type === "checkbox" || type === "radio" ? type : "field";
        }
        if (tag === "textarea") return "area";
        if (tag === "select") return "field";
        if (el.isContentEditable && !el.parentElement?.isContentEditable) return "area";
        if (roles[role]) return roles[role];
        if (tag === "button" || tag === "summary") return "button";
        if (tag === "a" && el.hasAttribute("href")) return "link";
        if (el.isContentEditable) return null;
        if (el.hasAttribute("onclick") || el.tabIndex >= 0 && el.hasAttribute("tabindex") && getComputedStyle(el).cursor === "pointer") return "item";
        return null;
      };
      const byIDs = (el, ids) => clean(ids.split(/\s+/).map(id => el.getRootNode().getElementById?.(id)?.textContent || "").join(" "));
      // The button that Return presses in this field: the first one of its form that sends it.
      const sender = el => el.localName === "input" && el.form ? [...el.form.elements].find(b => !b.disabled && (b.type === "submit" || b.type === "image")) : null;
      const pressedBy = el => {
        if (el.localName !== "input" || !el.form) return undefined;
        const button = sender(el);
        return button ? nameOf(button, "button") : "";
      };
      const focused = () => { let el = document.activeElement; while (el?.shadowRoot?.activeElement) el = el.shadowRoot.activeElement; return el; };
      const isSecret = el => el?.type === "password";
      const nameOf = (el, kind) => {
        let name = clean(el.getAttribute("aria-label")) || (el.getAttribute("aria-labelledby") ? byIDs(el, el.getAttribute("aria-labelledby")) : "");
        if (!name && el.labels?.length) name = clean([...el.labels].map(l => l.contains(el) && el.innerText ? l.innerText.replace(el.innerText, "") : l.innerText).join(" "));
        if (!name && kind === "button" && el.localName === "input") name = clean(el.value || el.alt);
        if (!name && kind !== "field" && kind !== "area") name = clean(el.innerText) || clean(el.querySelector("img[alt]")?.alt) || clean(el.querySelector("title")?.textContent);
        if (!name) name = clean(el.getAttribute("placeholder") || el.title || el.name);
        if (el.localName === "select") name = (name || "Choice") + ", one of: " + [...el.options].slice(0, 40).map(o => clean(o.text)).filter(Boolean).join("; ");
        return name.slice(0, el.localName === "select" ? 600 : 200);
      };
      const valueOf = (el, kind) => {
        if (kind === "checkbox" || kind === "radio") return el.checked || el.getAttribute("aria-checked") === "true" ? "on" : "";
        if (el.localName === "select") return clean(el.selectedOptions[0]?.text);
        if (kind === "tab") return el.getAttribute("aria-selected") === "true" ? "selected" : "";
        return kind === "field" || kind === "area" ? (el.value ?? el.innerText ?? "").slice(0, 4000) : "";
      };
      const isOut = rect => rect.bottom <= 0 || rect.right <= 0 || rect.top >= innerHeight || rect.left >= innerWidth;
      const skip = new Set(["script", "style", "noscript", "template", "head", "svg", "canvas", "video", "audio", "iframe"]);
      w.state = () => ({ changes: w.changes, idle: performance.now() - w.last, ready: document.readyState !== "loading" });
      w.look = () => {
        const lines = []; w.all = []; w.els = []; w.names = [];
        let more = false, unread = false;
        const active = focused();
        w.focus = active; w.returns = [];
        const put = (line, el) => { if (lines.length >= 4000) { more = true; return; } lines.push(line); w.all.push(el); };
        const walk = node => {
          if (more) return;
          if (node.nodeType === 3) {
            const text = clean(node.data);
            if (!text) return;
            const range = document.createRange(); range.selectNodeContents(node);
            const rect = range.getBoundingClientRect();
            if (rect.width < 1 || rect.height < 1) return;
            put({ t: text.slice(0, 2000), h: isOut(rect) }, node.parentElement);
            return;
          }
          if (node.localName === "iframe") {
            // Another page inside this one, such as a payment form. It cannot be read, so it is named.
            const rect = node.getBoundingClientRect();
            if (rect.width < 20 || rect.height < 12 || !node.checkVisibility({ visibilityProperty: true })) return;
            let host = ""; try { host = new URL(node.src).host; } catch {}
            put({ t: "(another page is embedded here and cannot be read or used: " + (clean(node.title) || host || "no name").slice(0, 100) + ")", h: isOut(rect) }, node);
            unread = true;
            return;
          }
          if (node.nodeType !== 1 || skip.has(node.localName) || node.getAttribute("aria-hidden") === "true") return;
          if (!node.checkVisibility({ visibilityProperty: true })) { if (getComputedStyle(node).display !== "contents") return; }
          const kind = kindOf(node);
          if (kind && !node.disabled && node.getAttribute("aria-disabled") !== "true") {
            const name = nameOf(node, kind), rect = node.getBoundingClientRect(), secure = node.type === "password";
            if (kind !== "item" || name && name.length <= 160) {
              if (rect.width > 0 && rect.height > 0) {
                w.els.push(node); w.names.push(name); w.returns.push(pressedBy(node));
                put({ k: kind, l: name, v: secure ? "" : valueOf(node, kind), s: secure, h: isOut(rect), f: node === active, e: pressedBy(node),
                  q: node.type === "search" || node.getAttribute("role") === "searchbox" || !!node.closest('[role="search"], search') && kind === "field" }, node);
              }
              return;
            }
          }
          if (node.localName === "img") { const alt = clean(node.alt); if (alt) put({ t: alt.slice(0, 200), h: isOut(node.getBoundingClientRect()) }, node); return; }
          for (const child of (node.shadowRoot || node).childNodes) walk(child);
          if (node.shadowRoot) for (const slot of node.shadowRoot.querySelectorAll("slot")) for (const child of slot.assignedNodes()) walk(child);
        };
        if (document.body) walk(document.body);
        return { title: document.title, url: location.href, lines, more: more || unread };
      };
      const find = (id, name) => {
        const el = w.els[id - 1];
        return el?.isConnected && w.names[id - 1] === name && nameOf(el, kindOf(el)) === name ? el : null;
      };
      const gone = "That control changed since the page was read.";
      const press = el => {
        if (isOut(el.getBoundingClientRect())) el.scrollIntoView({ block: "center", inline: "nearest", behavior: "instant" });
        const rect = el.getBoundingClientRect(), x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
        const top = el.getRootNode().elementFromPoint?.(x, y);
        if (top && top !== el && !el.contains(top) && !top.contains(el) && !el.labels?.length && !isOut(rect)) return "Something else covers that control.";
        const at = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, button: 0, view: window };
        el.dispatchEvent(new PointerEvent("pointerdown", { ...at, buttons: 1, pointerId: 1, isPrimary: true }));
        el.dispatchEvent(new MouseEvent("mousedown", { ...at, buttons: 1 }));
        el.focus?.({ preventScroll: true });
        el.dispatchEvent(new PointerEvent("pointerup", { ...at, pointerId: 1, isPrimary: true }));
        el.dispatchEvent(new MouseEvent("mouseup", at));
        el.click();
        return "";
      };
      w.click = (id, name) => { const el = find(id, name); return el ? press(el) : gone; };
      w.clickText = text => {
        const all = [...new Set(w.all)].filter(el => el?.isConnected && clean(el.innerText) === clean(text));
        const inView = all.filter(el => !isOut(el.getBoundingClientRect()));
        const found = (inView.length ? inView : all).filter((el, _, list) => !list.some(other => other !== el && el.contains(other)));
        if (!found.length) return "That exact text is not in view.";
        if (found.length > 1) return "That text is there more than once. Click a control by its id.";
        // What was judged is the text, so it must be the whole name of what is pressed.
        let owner = found[0];
        while (owner && !w.els.includes(owner)) owner = owner.parentElement || owner.getRootNode().host;
        if (owner && nameOf(owner, kindOf(owner)) !== clean(text)) return "That text belongs to a control with another name. Click that one by its id.";
        return press(owner || found[0]);
      };
      const key = (el, name) => {
        const code = { Enter: 13, Escape: 27, Tab: 9, ArrowUp: 38, ArrowDown: 40, ArrowLeft: 37, ArrowRight: 39 }[name];
        const fire = type => el.dispatchEvent(new KeyboardEvent(type, { key: name, code: name, keyCode: code, which: code, bubbles: true, cancelable: true, composed: true }));
        const was = pressedBy(el), called = nameOf(el, kindOf(el));
        const goesOn = fire("keydown") && (name !== "Enter" || fire("keypress"));
        // The page heard the key first, and may have made another button of it.
        const isSame = pressedBy(el) === was && (["input", "textarea"].includes(el.localName) || nameOf(el, kindOf(el)) === called);
        if (goesOn && name === "Enter" && !isSame) return "The button changed just then, so it was not pressed.";
        if (goesOn && name === "Enter") {
          if (el.localName === "input" && el.form) {
            const button = sender(el);
            button ? button.click() : el.form.requestSubmit();
          } else if (["a", "button", "summary"].includes(el.localName)) el.click();
        }
        fire("keyup");
        return "";
      };
      w.type = async (id, name, text, submit) => {
        const el = find(id, name);
        if (!el) return gone;
        if (isSecret(el)) return "Password fields are off limits.";
        if (submit && pressedBy(el) !== w.returns[id - 1]) return gone;
        if (el.localName === "select") {
          const wanted = clean(text).toLowerCase(), options = [...el.options];
          const option = options.find(o => clean(o.text).toLowerCase() === wanted) || options.find(o => clean(o.text).toLowerCase().startsWith(wanted));
          if (!option) return "That is none of the choices.";
          el.value = option.value;
          el.dispatchEvent(new Event("input", { bubbles: true })); el.dispatchEvent(new Event("change", { bubbles: true }));
          return "";
        }
        if (isOut(el.getBoundingClientRect())) el.scrollIntoView({ block: "center", behavior: "instant" });
        el.focus({ preventScroll: true });
        if (el.isContentEditable) document.execCommand("insertText", false, text);
        else {
          const proto = el.localName === "textarea" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          const whole = el.localName === "textarea" ? el.value + text : text;
          Object.getOwnPropertyDescriptor(proto, "value").set.call(el, whole);
          el.dispatchEvent(new InputEvent("input", { bubbles: true, composed: true, inputType: "insertText", data: text }));
          el.dispatchEvent(new Event("change", { bubbles: true }));
          if (el.value !== whole) { await new Promise(r => setTimeout(r, 60)); if (!el.value) return "The field did not take the text."; }
        }
        if (submit) {
          await new Promise(r => setTimeout(r, 40));
          if (pressedBy(el) !== w.returns[id - 1]) return "The form changed while typing, so Return was not pressed.";
          return key(el, "Enter");
        }
        return "";
      };
      w.press = name => {
        const el = focused() || document.body, page = document.scrollingElement;
        const keys = { enter: "Enter", escape: "Escape", up: "ArrowUp", down: "ArrowDown", left: "ArrowLeft", right: "ArrowRight" };
        if (isSecret(el) && name !== "tab") return "Password fields are off limits.";
        if (name === "enter") {
          // Only what was seen, and what Return does there was judged.
          const at = w.els.indexOf(el), known = document.activeElement === document.body || at >= 0;
          if (!known || el !== w.focus || at >= 0 && (pressedBy(el) !== w.returns[at] || nameOf(el, kindOf(el)) !== w.names[at]) && !["field", "area"].includes(kindOf(el))) return "The cursor is somewhere else than when the page was read.";
          if (at >= 0 && pressedBy(el) !== w.returns[at]) return gone;
        }
        if (name === "tab") {
          const open = w.els.filter(other => other.isConnected && !isSecret(other)), at = w.els.indexOf(el);
          (open.find(other => w.els.indexOf(other) > at) || open[0])?.focus();
        } else if (keys[name]) return key(el, keys[name]);
        else if (name === "home") page.scrollTo({ top: 0, behavior: "instant" });
        else if (name === "end") page.scrollTo({ top: page.scrollHeight, behavior: "instant" });
        else page.scrollBy({ top: (name === "pageUp" ? -0.85 : 0.85) * innerHeight, behavior: "instant" });
        return "";
      };
      w.scroll = (id, direction) => {
        const across = direction === "left" || direction === "right", sign = direction === "up" || direction === "left" ? -1 : 1;
        const fits = el => across ? el.scrollWidth > el.clientWidth + 4 && el.clientWidth > 100 : el.scrollHeight > el.clientHeight + 4 && el.clientHeight > 100;
        const rolls = el => /auto|scroll|overlay/.test(across ? getComputedStyle(el).overflowX : getComputedStyle(el).overflowY);
        const main = document.scrollingElement;
        let el = id ? w.els[id - 1] : document.elementFromPoint(innerWidth / 2, innerHeight / 2);
        while (el && el !== main && !(fits(el) && rolls(el))) el = el.parentElement;
        const tries = id ? [el || main] : fits(main) ? [main, el] : [el, main];
        for (const part of tries) {
          if (!part) continue;
          const before = [part.scrollLeft, part.scrollTop];
          part.scrollBy({ left: across ? sign * part.clientWidth * 0.8 : 0, top: across ? 0 : sign * part.clientHeight * 0.8, behavior: "instant" });
          if (part.scrollLeft !== before[0] || part.scrollTop !== before[1]) return true;
        }
        return false;
      };
      w.reveal = index => { w.all[index]?.scrollIntoView?.({ block: "center", behavior: "instant" }); return true; };
      return w;
    })();
    """#
}
