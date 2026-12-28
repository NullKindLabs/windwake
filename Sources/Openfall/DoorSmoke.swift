#if DEBUG
  import AppKit
  import OpenfallCore

  /// `--door-check`: a made-up coding agent starts the small program and uses a made-up app through it.
  /// It meets the door at a socket of its own; no app, network or keychain is touched.
  @MainActor enum DoorSmoke {
    private final class World: AgentWorld {
      var turn = 0
      var app = ScreenState.noApp
      func resolveApp(_ name: String) -> String? { name }
      func observe() async throws -> ScreenState {
        ScreenState(
          app: app, window: "Inbox",
          lines: app == ScreenState.noApp
            ? [.text("(no app is open for this task yet)")]
            : [.text("turn \(turn)"), .control(ScreenControl(id: 1, kind: .button, label: "Next")), .control(ScreenControl(id: 2, kind: .button, label: "Send"))])
      }
      func perform(_ step: AgentStep, on screen: ScreenState) async throws {
        turn += 1
        if case .open(let name) = step { app = name }
      }
    }

    /// The other end, as a coding agent has it.
    private final class Client: @unchecked Sendable {
      let process = Process()
      private let input = Pipe(), output = Pipe()
      private let lock = NSLock()
      private var lines = AgentWay.Lines(), got: [[String: Any]] = [], next = 0
      init() throws {
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--mcp"]
        (process.standardInput, process.standardOutput) = (input, output)
        output.fileHandleForReading.readabilityHandler = { [weak self] file in
          let data = file.availableData
          guard let self, !data.isEmpty else { return file.readabilityHandler = nil }
          lock.withLock {
            for line in lines.take(data) ?? [] {
              got.append((try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? ["bad": true])
            }
          }
        }
        try process.run()
      }
      func say(_ value: [String: Any]) {
        input.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: value.merging(["jsonrpc": "2.0"]) { $1 }) + Data([10]))
      }
      func ask(_ method: String, _ parameters: [String: Any] = [:]) -> Int {
        next += 1
        say(["id": next, "method": method, "params": parameters])
        return next
      }
      func call(_ tool: String, _ arguments: [String: Any] = [:]) -> Int { ask("tools/call", ["name": tool, "arguments": arguments]) }
      func answer(_ id: Int, within seconds: Double = 5) async -> [String: Any]? {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
          if let found = lock.withLock({ got.first { $0["id"] as? Int == id } }) { return found["result"] as? [String: Any] ?? found }
          try? await Task.sleep(for: .milliseconds(1))
        }
        return nil
      }
      func text(_ id: Int, within seconds: Double = 5) async -> String {
        guard let answer = await answer(id, within: seconds) else { return "(nothing)" }
        let content = (answer["content"] as? [[String: Any]])?.first?["text"] as? String ?? "\(answer)"
        return (answer["isError"] as? Bool == true ? "ERROR " : "") + content
      }
      func leave() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
      }
      var megabytes: Double {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) {
          $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process.processIdentifier, RUSAGE_INFO_V4, $0) }
        }
        return Double(info.ri_phys_footprint) / 1_048_576
      }
    }

    private static var failed = false
    private static func check(_ isGood: Bool, _ what: String, _ seen: @autoclosure () -> String = "") {
      print(isGood ? "PASS" : "FAIL", what, isGood ? "" : seen())
      if !isGood { failed = true }
    }
    private static func ms(_ begin: ContinuousClock.Instant) -> String {
      String(format: "%.1f ms", Double((ContinuousClock.now - begin).components.attoseconds) / 1e15 + Double((ContinuousClock.now - begin).components.seconds) * 1000)
    }

    static func runIfAsked() async {
      guard CommandLine.arguments.contains("--door-check") else { return }
      AppDelegate.hide()
      setvbuf(stdout, nil, _IOLBF, 0)
      let path = NSTemporaryDirectory() + "ww-\(getpid()).sock"
      setenv("WINDWAKE_CHECK_SOCKET", path, 1)
      let world = World(), loop = AgentLoop(world: world), door = AgentDoor()
      loop.approvals = { Approvals() }
      loop.onChange = { door.changed($0) }
      door.loop = { loop }
      door.stop = { loop.stop($0) }
      var isLocked = false
      door.isLocked = { isLocked }
      door.start = { goal, guest, isKnown, brain in
        loop.onForeignAllowed = { door.allowed(guest) }
        world.app = ScreenState.noApp
        loop.start(goal: goal, granted: Array(guest.apps), brain: brain, from: guest.name, isKnownProgram: isKnown, mayBrowse: guest.mayBrowse)
        return nil
      }
      func question() async -> String {
        for _ in 0..<2_000 {
          if case .confirming(let step, let reason) = loop.state { return step + " / " + reason }
          try? await Task.sleep(for: .milliseconds(1))
        }
        return "(no question)"
      }
      func ended() async -> Bool {
        for _ in 0..<2_000 where loop.state.isActive { try? await Task.sleep(for: .milliseconds(1)) }
        return !loop.state.isActive
      }
      func number(_ text: String) -> Int { Int(text.split(separator: "\n").first { $0.hasPrefix("screen: ") }?.dropFirst(8) ?? "") ?? 0 }
      do {
        door.isOpen = true
        defer { UserDefaults.standard.removeObject(forKey: AgentWay.settingKey) }
        let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(door.problem.isEmpty && mode & 0o077 == 0, "the door is only for this user", "\(door.problem) \(String(mode, radix: 8))")

        var began = ContinuousClock.now
        let one = try Client()
        let hello = await one.answer(one.ask("initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "check-agent"]]))
        print("INFO  start to first answer", ms(began))
        check(hello?["protocolVersion"] as? String == "2025-06-18", "initialize")
        one.say(["method": "notifications/initialized"])
        let list = await one.answer(one.ask("tools/list"))
        check((list?["tools"] as? [Any])?.count == 3, "tools/list")
        print("INFO  memory of the small program", String(format: "%.1f MB", one.megabytes))

        check(await one.text(one.call("act", ["screen": 1, "steps": [["do": "wait"]]])).hasPrefix("ERROR Call look first"), "act needs a look")
        check(await one.text(one.call("look")).hasPrefix("ERROR Say in"), "look needs a goal")
        var look = one.call("look", ["goal": "tidy up the inbox"])
        var asked = await question()
        check(asked.contains("check-agent"), "the user is asked about the program", asked)
        check(await one.answer(one.ask("ping")) != nil, "a ping is answered meanwhile")
        loop.respond(true)
        var text = await one.text(look)
        check(text.hasPrefix("screen: 1\n") && door.guests.count == 1, "the first screen", text)

        var act = one.call("act", ["screen": 1, "steps": [["do": "open", "app": "Mail"], ["do": "click", "name": "Next"]]])
        asked = await question()
        check(asked.contains("Mail"), "the user is asked about the app", asked)
        loop.respond(true)
        text = await one.text(act)
        check(text.contains("SCREEN of Mail") && world.turn == 2, "two steps in one call", text)

        began = .now
        act = one.call("act", ["screen": 1, "steps": [["do": "click", "id": 1]]])
        text = await one.text(act)
        check(text.hasPrefix("ERROR Those numbers are from an older screen") && world.turn == 2, "an old screen is refused", text)
        print("INFO  one call there and back", ms(began))
        let now = number(text)
        began = .now
        act = one.call("act", ["screen": now, "steps": [["do": "click", "id": 1]]])
        text = await one.text(act)
        check(text.hasPrefix("screen: \(now + 1)") && text.contains("turn 3"), "a step on the screen of now", text)
        print("INFO  one step and the screen after it", ms(began))

        // A second program meanwhile, and then one that is none of ours.
        let two = try Client()
        check(await two.text(two.call("look", ["goal": "b"])).contains("using Windwake"), "one at a time")
        two.leave()
        let stranger = Process(), said = Pipe()
        stranger.executableURL = URL(filePath: "/usr/bin/nc")
        stranger.arguments = ["-U", path]
        (stranger.standardInput, stranger.standardOutput) = (Pipe(), said)
        try stranger.run()
        try await Task.sleep(for: .milliseconds(300))
        check(!stranger.isRunning, "another program is not let in")
        if stranger.isRunning { stranger.terminate() }

        act = one.call("act", ["screen": now + 1, "steps": [["do": "click", "id": 2]]])
        asked = await question()
        check(asked.contains("Send"), "sending is asked about", asked)
        one.say(["method": "notifications/cancelled", "params": ["requestId": act]])
        check(await ended() && world.turn == 3, "taken back while the user is asked: nothing is sent")
        check(await one.answer(act, within: 0.3) == nil, "and nothing is answered")

        look = one.call("look", ["goal": "again"])
        text = await one.text(look)
        let again = number(text)
        check(again == now + 2, "a program that is known is asked nothing, and old numbers never come back", text)
        act = one.call("act", ["screen": again, "steps": [["do": "open", "app": "Notes"], ["do": "click", "name": "Next"]]])
        _ = await question()
        loop.stop("Stopped with Esc.")
        text = await one.text(act)
        check(text.contains("Stopped with Esc") && world.app == ScreenState.noApp, "Esc is told, and what was planned is gone", text)

        look = one.call("look", ["goal": "third"])
        _ = await one.text(look)
        check(await one.text(one.call("done", ["summary": "All tidy."])) == "Finished." && loop.state == .finished("All tidy."), "done", "\(loop.state)")

        look = one.call("look", ["goal": "locked"])
        _ = await one.text(look)
        isLocked = true
        text = await one.text(one.call("look"))
        check(text.contains("screen is locked") && !loop.state.isActive, "a locked screen ends it", text)
        check(await one.text(one.call("look", ["goal": "locked"])).contains("screen is locked"), "and lets nobody begin")
        isLocked = false

        // One that asks much at once.
        for _ in 0..<40 { _ = one.call("act") }
        check(await one.text(one.call("done")) == "Nothing was under way.", "many calls at once are answered in turn")

        look = one.call("look", ["goal": "fourth"])
        text = await one.text(look)
        _ = one.call("act", ["screen": number(text), "steps": [["do": "open", "app": "Notes"]]])
        _ = await question()
        one.leave()
        check(await ended(), "a program that is gone leaves nothing behind", "\(loop.state)")

        door.forgetGone()
        check(door.guests.count == 1, "the program itself still runs")
        door.dismiss(door.guests[0])
        let three = try Client()
        look = three.call("look", ["goal": "c"])
        _ = await question()
        loop.respond(false)
        check(await three.text(look).hasPrefix("ERROR It ended"), "a no is told")
        door.isOpen = false
        try await Task.sleep(for: .milliseconds(50))
        check(!FileManager.default.fileExists(atPath: path) && door.guests.isEmpty, "a closed door leaves nothing")
        three.leave()
      } catch { check(false, "\(error)") }
      print(failed ? "FAIL door check" : "PASS door check")
      exit(failed ? 1 : 0)
    }
  }
#endif
