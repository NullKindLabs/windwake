#if DEBUG
  import AppKit
  import Network
  import OpenfallCore
  import WebKit

  /// `--web-check`: the browser of its own and the seal around mini apps, on pages made here. No
  /// model, no internet, nothing of the user's.
  @MainActor enum WebSmoke {
    private struct Script: AgentBrain {
      /// Finds what to do from what the task sees.
      let next: @Sendable (String) -> String
      func reply(system: String, user: String) async throws -> (String, tokens: Int) { (next(user), 1) }
    }

    /// Answers every request with one page and counts them.
    private final class Server: @unchecked Sendable {
      let listener = try! NWListener(using: .tcp, on: .any)
      private let queue = DispatchQueue(label: "web-check")
      private var paths: [String] = []
      private let pages: [String: String]
      init(_ pages: [String: String]) {
        self.pages = pages
        listener.newConnectionHandler = { [self] connection in
          connection.start(queue: queue)
          connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, _, _ in
            let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "?"
            paths.append(path)
            let body = pages[String(path.prefix { $0 != "?" })] ?? "<title>Other</title>Other page \(path)"
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
          }
        }
        listener.start(queue: queue)
      }
      var seen: [String] { queue.sync { paths } }
      func address() async -> String {
        while listener.port == nil || listener.port == .any { try? await Task.sleep(for: .milliseconds(10)) }
        return "http://127.0.0.1:\(listener.port!.rawValue)"
      }
    }

    private static func check(_ ok: Bool, _ what: String, _ more: Any = "") {
      print(ok ? "ok" : "FAIL", what, ok ? "" : "\(more)")
      if !ok { exit(1) }
    }
    private static func wait(_ seconds: Double = 5, _ done: () async -> Bool) async -> Bool {
      let end = Date().addingTimeInterval(seconds)
      while Date() < end {
        if await done() { return true }
        try? await Task.sleep(for: .milliseconds(20))
      }
      return false
    }

    static func runIfAsked() async {
      guard CommandLine.arguments.contains("--web-check") else { return }
      setvbuf(stdout, nil, _IOLBF, 0)
      NSApp.setActivationPolicy(.accessory)
      AppDelegate.hide()
      do {
        try await readsAndActs()
        try await worksByItself()
        await sealsMiniApps()
      } catch { check(false, "no error", error) }
      print("web check passed")
      exit(0)
    }

    private static let shop = """
      <!doctype html><title>Shop</title><body style="height:3000px">
      <h1>Garden shop</h1>
      <form role="search" action="/found"><input name="q" placeholder="Search plants"><button>Go</button></form>
      <label>Note <textarea id="note"></textarea></label>
      <label>Size <select id="size"><option>Small</option><option>Large</option></select></label>
      <label><input type="checkbox" id="gift"> Gift wrap</label>
      <input type="password" aria-label="Password" value="secret">
      <div id="host"></div><a href="/other" target="_blank">Other window</a><a href="mailto:x@example.com">Mail us</a>
      <button onclick="this.remove()">Vanish</button>
      <button onclick="note.value = confirm('Delete all?') ? 'yes' : 'no'">Delete all</button>
      <button onclick="setTimeout(() => { let p = document.createElement('p'); p.textContent = 'Late news'; document.body.prepend(p) }, 300)">Later</button>
      <p id="turns">none</p><p style="display:none">Not shown</p><p style="margin-top:2500px">At the very end</p>
      <div style="position:fixed;left:0;bottom:0;width:300px;height:60px;background:white">Cookie bar</div>
      <script>
        host.attachShadow({mode: "open"}).innerHTML = "<button onclick='this.textContent = `Inside pressed`'>Inside</button>";
        let n = 0; (function turn() { if (++n < 30) requestAnimationFrame(turn); else turns.textContent = "Frames run"; })();
        document.title = "Shop " + document.visibilityState;
      </script>
      """

    private static func readsAndActs() async throws {
      let server = Server(["/": shop])
      let base = await server.address()
      let world = WebWorld(isPersistent: false)
      func id(_ label: String, _ screen: ScreenState) -> Int {
        let found = screen.controls.first { $0.label.hasPrefix(label) }
        check(found != nil, "sees \(label)", screen.rendered(lookingFor: ""))
        return found!.id
      }
      var screen = try await world.observe()
      check(screen.window == "Empty page", "starts empty", screen.rendered(lookingFor: ""))
      func act(_ step: AgentStep) async throws {
        try await world.perform(step, on: screen)
        screen = try await world.observe()
      }
      func text() -> String { screen.rendered(lookingFor: "") }
      try await act(.url(URL(string: base + "/")!))
      check(text().contains("Garden shop") && !text().contains("Not shown"), "reads what is shown", text())
      check(!text().contains("secret"), "never reads a password", text())
      check(await wait { (try? await world.observe().rendered(lookingFor: "").contains("Frames run")) == true }, "draws while nobody looks", text())
      screen = try await world.observe()
      try await act(.type(id: id("Note", screen), text: "Hello there", submit: false))
      check(text().contains("Hello there"), "types", text())
      try await act(.type(id: id("Size", screen), text: "Large", submit: false))
      check(screen.controls.first { $0.label.hasPrefix("Size") }?.value == "Large", "chooses", text())
      try await act(.click(id("Gift", screen)))
      check(screen.controls.first { $0.label.hasPrefix("Gift") }?.value == "on", "ticks", text())
      try await act(.click(id("Inside", screen)))
      check(text().contains("Inside pressed"), "reaches parts with their own tree", text())
      try await act(.click(id("Delete all", screen)))
      check(text().contains("got no for an answer") && screen.controls.first { $0.label.hasPrefix("Note") }?.value == "no", "never says yes by itself", text())
      try await act(.click(id("Later", screen)))
      check(text().contains("Late news"), "waits for what follows", text())
      do {
        try await world.perform(.type(id: id("Password", screen), text: "x", submit: false), on: screen)
        check(false, "refuses passwords")
      } catch { check(error.localizedDescription.contains("off limits"), "refuses passwords", error) }
      let old = screen
      try await act(.click(id("Vanish", screen)))
      do {
        try await world.perform(.click(id("Vanish", old)), on: old)
        check(false, "refuses what is gone")
      } catch { check(true, "refuses what is gone") }
      try await act(.click(id("Mail us", screen)))
      check(text().contains("Garden shop"), "a link to an app goes nowhere", text())
      try await act(.scroll("down"))
      check(world.takeOutcome()?.moved == true, "scrolls")
      try await act(.click(id("Other window", screen)))
      check(text().contains("Other page /other"), "a new window opens here", text())
      try await act(.press(.back))
      check(await wait { (try? await world.observe().rendered(lookingFor: "").contains("Garden shop")) == true }, "goes back", text())
      screen = try await world.observe()
      try await act(.type(id: id("Search plants", screen), text: "red rose", submit: true))
      check(text().contains("Other page /found?q=red+rose"), "sends a form", text())
      world.close()
      try await staysInBounds()
    }

    /// What is pressed is what was judged.
    private static func staysInBounds() async throws {
      let server = Server(["/": """
        <title>Till</title><form action="/paid"><input name="amount" aria-label="Amount"><button>Pay now</button></form>
        <form action="/in"><input aria-label="Name"><input type="password" aria-label="Password"><button>Sign in</button></form>
        <form action="/turned"><input aria-label="Turning" oninput="this.form.querySelector('button').textContent = 'Pay now'"><button>Continue</button></form>
        <form action="/late"><input aria-label="Later" onkeydown="this.form.querySelector('button').textContent = 'Pay now'"><button>Next</button></form>
        <button aria-label="Pay 40">Read more</button><p>Twice</p><p>Twice</p><p onclick="this.textContent='Opened'">Once</p>
        <iframe src="/inside" title="Card form" width="400" height="200"></iframe>
        <button onclick="for(;;);">Hang</button>
        """])
      let base = await server.address()
      let world = WebWorld(isPersistent: false)
      var screen = try await world.observe()
      func act(_ step: AgentStep) async throws {
        try await world.perform(step, on: screen)
        screen = try await world.observe()
      }
      func refuses(_ step: AgentStep, _ what: String) async {
        do {
          try await world.perform(step, on: screen)
          check(false, what, step)
        } catch { check(true, what) }
      }
      func id(_ label: String) -> Int { screen.controls.first { $0.label == label }?.id ?? -1 }
      func verdict(_ step: AgentStep) -> AgentPolicy.Verdict {
        AgentPolicy.decide(step, on: screen, goal: "put 40 into the amount and pay", granted: [WebWorld.name], approvals: Approvals())
      }
      func asks(_ step: AgentStep) -> Bool { if case .confirm = verdict(step) { true } else { false } }
      try await act(.url(URL(string: base + "/")!))
      check(asks(.type(id: id("Amount"), text: "40", submit: true)), "Return that pays asks", verdict(.type(id: id("Amount"), text: "40", submit: true)))
      check(!asks(.type(id: id("Amount"), text: "40", submit: false)), "filling in does not")
      try await act(.type(id: id("Amount"), text: "40", submit: false))
      check(asks(.press(.enter)), "nor does a later Return slip through", screen.rendered(lookingFor: ""))
      try await act(.press(.tab))
      check(screen.controls.first(where: \.isFocused)?.label == "Pay now" && asks(.press(.enter)), "Return on the button asks", screen.rendered(lookingFor: ""))
      for _ in 0..<2 { try await act(.press(.tab)) }
      check(screen.controls.first(where: \.isFocused)?.label == "Sign in", "Tab leaves passwords out", screen.rendered(lookingFor: ""))
      await refuses(.type(id: id("Turning"), text: "40", submit: true), "a button that turned into another is not pressed")
      screen = try await world.observe()
      await refuses(.type(id: id("Later"), text: "40", submit: true), "not even when the key itself turned it")
      check(!server.seen.contains { $0.hasPrefix("/paid") || $0.hasPrefix("/turned") || $0.hasPrefix("/late") }, "and nothing was sent", server.seen)
      screen = try await world.observe()
      await refuses(.clickText("Read more"), "a text with another name is not pressed")
      await refuses(.clickText("Twice"), "nor one that is there twice")
      try await act(.clickText("Once"))
      check(screen.rendered(lookingFor: "").contains("Opened"), "a plain text can be pressed")
      check(screen.isPartial && screen.rendered(lookingFor: "").contains("Card form"), "names what it cannot read")
      let began = Date()
      do { try await act(.click(id("Hang"))); check(false, "notices a page that hangs") } catch {
        check(Date().timeIntervalSince(began) < 15, "notices a page that hangs", error)
      }
      world.close()
    }

    private static func worksByItself() async throws {
      let server = Server(["/": "<title>Bank</title><p>Balance 12</p><button onclick=\"document.body.textContent='Payment sent'\">Pay now</button>"])
      let base = await server.address()
      let tasks = BackgroundTasks()
      var news = 0
      tasks.onNews = { _ in news += 1 }
      tasks.brain = {
        Script { user in
          if user.contains("Payment sent") { return #"{"do":"answer","text":"It is paid."}"# }
          if user.contains("Balance 12") { return #"{"do":"click","text":"Pay now"}"# }
          return #"{"do":"url","text":"\#(base)/"}"#
        }
      }
      try tasks.start("pay the bill at \(base)", isPersistent: false)
      let item = tasks.items[0]
      check(await wait(10) { if case .confirming = item.state { true } else { !item.state.isActive } }, "asks", item.state)
      guard case .confirming = item.state else { return check(false, "asks before it pays", item.state) }
      check(tasks.hasNews && news > 0, "tells that it waits")
      item.loop?.respond(true)
      check(await wait(10) { item.isOver }, "comes to an end", item.state)
      check(item.state == .finished("It is paid."), "finishes", item.state)
      check(item.loop == nil, "and lets its page go")
      for number in 0..<BackgroundTasks.most { try tasks.start("look at \(base) \(number)", isPersistent: false) }
      do {
        try tasks.start("one more", isPersistent: false)
        check(false, "has a limit")
      } catch { check(true, "has a limit") }
      for item in tasks.items { tasks.end(item) }
      check(tasks.items.isEmpty, "ends all")
    }

    private static func sealsMiniApps() async {
      let server = Server([:])
      let base = await server.address()
      let other = base.replacingOccurrences(of: "http", with: "ws")
      let page = """
        <!doctype html><html><head><meta http-equiv="Content-Security-Policy" content="default-src * 'unsafe-inline' data: blob:">
        <link rel="stylesheet" href="\(base)/style"><link rel="prefetch" href="\(base)/pre"><link rel="preconnect" href="\(base)">
        <script src="\(base)/script"></script></head><body><img src="\(base)/img"><iframe src="\(base)/frame"></iframe>
        <iframe srcdoc="<script>try{new parent.WebSocket('\(other)/f')}catch{}; fetch('\(base)/inner').catch(()=>{})</script>"></iframe>
        <form id="f" action="\(base)/form"><input name="a"></form><a id="a" href="\(base)/link" target="_blank">x</a>
        <style>@import url("\(base)/import"); body { background: url("\(base)/bg") }</style>
        <script>
          const tries = [
            () => fetch("\(base)/fetch").catch(() => {}), () => navigator.sendBeacon("\(base)/beacon", "x"),
            () => new WebSocket("\(other)/ws"), () => new EventSource("\(base)/events"),
            () => { const x = new XMLHttpRequest(); x.open("GET", "\(base)/xhr"); x.send(); },
            () => new Worker(URL.createObjectURL(new Blob(["fetch('\(base)/worker')"]))),
            () => import("\(base)/module").catch(() => {}), () => window.open("\(base)/open"),
            () => f.submit(), () => a.click(), () => { location.href = "\(base)/go"; }, () => { new Image().src = "\(base)/late"; },
            () => { const i = document.createElement("iframe"); document.body.append(i); new i.contentWindow.WebSocket("\(other)/i"); }
          ];
          for (const t of tries) try { t(); } catch {}
          const before = windwake.saved;
          windwake.save(before === null ? "one" : before + "+");
          setTimeout(() => windwake.save("rtc " + typeof RTCPeerConnection + " " + document.body.children.length), 600);
        </script></body></html>
        """
      let folder = FileManager.default.temporaryDirectory.appending(path: "web-check-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: folder) }
      var saved: [String] = []
      for memory in [nil, "two"] as [String?] {
        guard let window = await MiniAppWindow.make(.init(name: "Test", html: page, saved: memory)) else {
          return check(false, "can be sealed")
        }
        window.onSave = { saved.append($0) }
        check(await wait { saved.last?.hasPrefix("rtc") == true }, "runs", saved)
        try? await Task.sleep(for: .milliseconds(600))
        window.window?.close()
      }
      check(saved.filter { !$0.hasPrefix("rtc") } == ["one", "two+"], "keeps notes", saved)
      check(saved.filter { $0.hasPrefix("rtc") }.allSatisfy { $0.hasPrefix("rtc undefined") }, "has no lines", saved)
      // An empty connection to this Mac itself says nothing. Those to anywhere else end at the dead proxy.
      check(server.seen.allSatisfy { $0 == "?" }, "nothing gets out", server.seen)

      let apps = MiniApps(folder: folder)
      var told: [String] = []
      apps.tell = { told.append($0) }
      check(MiniApps.page(in: "Here:\n```html\n<!DOCTYPE html><html>x</html>\n```") == "<!DOCTYPE html><html>x</html>", "finds the page")
      check(MiniApps.page(in: "<html><body>cut off") == nil, "wants a whole page")
      apps.ask = { _, _ in "nothing" }
      _ = try? apps.make("Tip calculator", "adds tips")
      check(await wait { told.last?.contains("could not") == true } && apps.apps.isEmpty, "says when it fails", told)
      apps.keepForCheck(.init(name: "Tip calculator", html: "<html></html>"))
      let again = MiniApps(folder: folder)
      again.start()
      check(again.app(named: "Open my tip calculator") != nil && again.app(named: "open calculator") == nil, "is found by name", again.apps)
      again.remove(again.apps[0])
      let empty = MiniApps(folder: folder)
      empty.start()
      check(empty.apps.isEmpty, "is removed for good")
    }
  }
#endif
