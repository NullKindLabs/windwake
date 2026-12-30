import Foundation
@testable import OpenfallCore

struct BarTests {
  private func noise(_ seconds: Double, _ amplitude: Float) -> [Float] {
    var state: UInt64 = 7
    return (0..<Int(seconds * 16_000)).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return (Float(state >> 40) / Float(1 << 23) - 1) * amplitude
    }
  }
  private func tone(_ seconds: Double, _ amplitude: Float) -> [Float] {
    (0..<Int(seconds * 16_000)).map { sin(Float($0) * 0.08) * amplitude }
  }
  private func phrases(_ audio: [Float], chunk: Int = 733) -> [[Float]] {
    var segmenter = SpeechSegmenter()
    var result: [[Float]] = []
    for start in stride(from: 0, to: audio.count, by: chunk) {
      for event in segmenter.process(Array(audio[start..<min(start + chunk, audio.count)])) {
        if case .ended(let phrase) = event { result.append(phrase) }
      }
    }
    return result
  }

  func cutsPhrases() {
    let quiet: Float = 0.001
    expect(phrases(noise(10, quiet)).isEmpty)
    // Speech with a short breath inside is one phrase, with a run-up and an end.
    let one = phrases(
      noise(2, quiet) + tone(0.7, 0.1) + noise(0.3, quiet) + tone(0.5, 0.1) + noise(2, quiet))
    expect(one.count == 1)
    let seconds = Double(one[0].count) / 16_000
    expect(seconds > 2.2 && seconds < 3)
    expect(
      phrases(noise(1, quiet) + tone(0.7, 0.1) + noise(1.5, quiet) + tone(0.7, 0.1) + noise(1.5, quiet))
        .count == 2)
    // A click is no speech; steady loud noise does not go on forever; bad samples do no harm.
    expect(phrases(noise(1, quiet) + tone(0.05, 0.3) + noise(2, quiet)).isEmpty)
    expect(phrases(noise(70, 0.05)).count <= 2)
    expect(phrases([Float](repeating: .nan, count: 40_000)).isEmpty)
    // Speech over a noisy room is still found.
    expect(phrases(noise(6, 0.008) + tone(1, 0.15) + noise(2, 0.008)).count >= 1)
    let wav = SpeechSegmenter.wav([0, 1, -1, 9, .nan])
    expect(wav.count == 54)
    expect(wav.prefix(4) == Data("RIFF".utf8))
  }

  func hearsTheName() {
    expect(WakePhrase.command(in: "Hey Windwake, open Brave.") == "open Brave.")
    expect(WakePhrase.command(in: "hey wind wake what is on this page") == "what is on this page")
    expect(WakePhrase.command(in: "Wind wake.") == "")
    expect(WakePhrase.command(in: "Hey, WindWake!") == "")
    expect(WakePhrase.command(in: "Hey wind-wake, stop.") == "stop.")
    expect(WakePhrase.command(in: "Hey wind wait, open Notes") == "open Notes")
    expect(WakePhrase.command(in: "Okay win wake, open Brave") == "open Brave")
    expect(WakePhrase.command(in: "Hey wind wave, stop") == "stop")
    expect(WakePhrase.command(in: "Hey Openfall, open Brave.") == "open Brave.")
    expect(WakePhrase.command(in: "hey open fall what is on this page") == "what is on this page")
    expect(WakePhrase.command(in: "Open Fall.") == "")
    expect(WakePhrase.command(in: "Hey, OpenFall!") == "")
    expect(WakePhrase.command(in: "Hey open fault, open Notes") == "open Notes")
    for other in [
      "Open Safari", "open full screen", "Hey, open for business", "I fell in the fall",
      "They said hey Openfall open Brave", "They said hey Windwake open Brave",
      "Hey, open the door", "Wind wait for me", "Wind wave at sea", "Win wake up",
      "A wind way to the beach", "Windwakeful", "Openfullness", "",
    ] { expect(WakePhrase.command(in: other) == nil) }
  }

  func waitsForTheRest() {
    for text in ["Open", "Open.", "open the", "Search for", "Okay, open", "Could you please open", "Go to",
      "um, open", "tell me", "Search for a", "I want to open"]
    { expect(SpokenRequest.judge(text) == .unfinished) }
    for text in ["Um", "Okay.", "", "uh so"] { expect(SpokenRequest.judge(text) == .nothing) }
    for text in ["Search in", "open Brave and", "what is this page about"] {
      expect(SpokenRequest.judge(text) == .maybeUnfinished)
    }
    for text in ["Open Brave", "Summarize this page", "Reload", "scroll down", "Open Notes please",
      "Who first climbed Mount Everest?"]
    { expect(SpokenRequest.judge(text) == .complete) }
    expect(SpokenRequest.isTakenBack("Open Brave. Never mind."))
    expect(!SpokenRequest.isTakenBack("Cancel my subscription"))
    expect(SpokenRequest.isTakenBack("Send it to, never mind"))
    expect(SpokenRequest.isTakenBack("Search for AT&T. Never mind."))
    expect(SpokenRequest.isTakenBack("I can't. Forget it."))
    expect(!SpokenRequest.isTakenBack("Translate this into French. Never forget it."))
    expect(!SpokenRequest.isTakenBack("Close the tab but don't cancel that"))
  }

  func routesRequests() {
    let apps = ["Brave Browser", "Terminal", "Notes"]
    expect(BarRoute.route("Open Brave.", installedApps: apps) == .open("Brave Browser"))
    expect(BarRoute.route("could you please launch Notes?", installedApps: apps) == .open("Notes"))
    expect(BarRoute.route("search for Swift actors", installedApps: apps) == .search("Swift actors"))
    expect(BarRoute.route("search for salt and pepper", installedApps: apps) == .search("salt and pepper"))
    expect(BarRoute.route("search for Mount Everest and tell me its height", installedApps: apps) == .agent)
    expect(BarRoute.route("what is 15% of 8500", installedApps: apps) == .result("15% of 8500 = 1275"))
    // What acts inside an app, or is off limits, never runs without the agent's checks.
    // One key, asked for in so many words, is no such thing.
    for input in ["click Send", "open Terminal", "press Enter", "send it", "delete this email",
      "open Brave and buy a laptop"]
    { expect(BarRoute.route(input, installedApps: apps) == .agent) }
    for (said, command) in [
      ("Undo that.", .undo), ("please go to the next tab", .nextTab), ("Can you scroll down?", .scrollDown),
      ("go back", .back), ("Select all", .selectAll), ("turn the volume up", .volumeUp), ("Close this tab.", .closeTab),
    ] as [(String, QuickCommand)] {
      expect(BarRoute.route(said, installedApps: apps) == .quick(command), said)
    }
    // One key switches these both ways, so each says what it wants.
    expect(QuickCommand("mute")?.wants == .sound(muted: true) && QuickCommand("unmute")?.wants == .sound(muted: false))
    expect(QuickCommand("pause the music")?.wants == .music(playing: false) && QuickCommand("play")?.wants == .music(playing: true))
    expect(QuickCommand("exit full screen")?.wants == .fullScreen(false) && QuickCommand("full screen")?.wants == .fullScreen(true))
    expect(QuickCommand("play or pause")?.wants == nil)
    for said in [
      "copy the title into a note", "undo the last three commits", "go back to the first result", "close",
      "close all tabs", "play the first video", "save it as a draft", "paste the link in Notes", "is this the last tab?",
    ] {
      if case .quick = BarRoute.route(said, installedApps: apps) { expect(false, said) }
    }
    expect(BarRoute.meansFrontApp("Summarize this page"))
    expect(BarRoute.meansFrontApp("What does it say here?"))
    expect(!BarRoute.meansFrontApp("Write something in Notes about theses"))
  }

  private func site(_ url: String, _ title: String, _ visits: Int) -> KnownSite {
    KnownSite(url: URL(string: url)!, title: title, visits: visits, browser: "com.brave.Browser")
  }
  private var visited: SiteBook {
    SiteBook([
      site("http://buildbox:40042/#/42/schedules", "Gitlab CI Dashboard", 125),
      site("http://buildbox:40042/", "Gitlab CI Dashboard", 69),
      site("http://buildbox:40042/auth/logout", "Gitlab CI Dashboard", 900),
      site("http://172.16.0.10:8090/", "Management Dashboard", 66),
      site("http://buildbox:32100/", "K8s Pod Status", 50),
      site("https://gitlab.com/team/app/-/merge_requests/36", "Fix the dashboard (!36) · GitLab", 40),
      site("https://www.google.com/search", "ci dashboard - Google Search", 300),
      site("https://www.youtube.com/watch", "Some video - YouTube", 12),
      site("https://news.example.com/once", "Quarterly results", 1),
      site("https://a.example.com/wiki", "Team wiki", 10), site("https://b.example.com/wiki", "Team wiki", 9),
    ])
  }

  func findsMySites() {
    let ci = "http://buildbox:40042/#/42/schedules"
    for request in [
      "open my CICT dashboard", "Open my CI/CD dashboard.", "open the CI CD dashboard please",
      "go to my C I C D dashboard", "could you open my gitlab ci dashboard", "take me to the ci dashboard",
      "open the dashboard running on port 4042", "open dashboard 40042",
    ] {
      let match = visited.match(request)
      if match.best?.url.absoluteString != ci || !match.isWhole { print("  ", request, match) }
      expect(match.best?.url.absoluteString == ci && match.isWhole)
    }
    let more = visited.match("open my CICD dashboard and search for billing")
    expect(more.best?.url.absoluteString == ci && !more.isWhole)
    expect(visited.match("open YouTube").best?.url.absoluteString == "https://www.youtube.com/")
    expect(visited.match("open pod status").best?.url.absoluteString == "http://buildbox:32100/")
    // Two that fit alike: the model gets both. Seen once, or not at all: nothing opens by itself.
    let wiki = visited.match("open the team wiki")
    expect(wiki.best == nil && wiki.close.count >= 2)
    for request in [
      "open quarterly results", "open my tax return", "write a poem about a dashboard", "open", "",
      "open the", "what is a ci dashboard",
    ] { expect(visited.match(request).best == nil) }
    // An installed app wins over a page of the same name.
    let apps = ["Brave Browser", "YouTube"]
    expect(BarRoute.route("open YouTube", installedApps: apps, sites: visited) == .open("YouTube"))
    guard case .site = BarRoute.route("open my ci dashboard", installedApps: apps, sites: visited) else {
      return expect(false)
    }
    expect(
      BarRoute.route("open my ci dashboard and run it", installedApps: apps, sites: visited) == .agent)
  }

  func allowsOnlyMyInsecureSites() {
    let screen = ScreenState(app: "Brave Browser", window: "", isBrowser: true, lines: [])
    let known = [site("http://buildbox:40042/#/42/schedules", "Gitlab CI Dashboard", 125)]
    func judge(_ url: String, _ goal: String = "open my dashboard") -> AgentPolicy.Verdict {
      AgentPolicy.judge(.url(URL(string: url)!), on: screen, goal: goal, granted: [], known: known)
    }
    func isConfirm(_ verdict: AgentPolicy.Verdict) -> Bool { if case .confirm = verdict { true } else { false } }
    func isRefuse(_ verdict: AgentPolicy.Verdict) -> Bool { if case .refuse = verdict { true } else { false } }
    expect(judge("http://buildbox:40042/") == .allow)
    expect(judge("http://buildbox:40042/#/42/schedules") == .allow)
    expect(isConfirm(judge("http://buildbox:40042/auth/logout")))
    expect(isConfirm(judge("http://buildbox:40042/?run=all")))
    expect(isConfirm(judge("http://buildbox:9999/")))
    expect(isConfirm(judge("http://10.0.0.8/")))
    expect(judge("http://localhost:3000/", "open localhost:3000") == .allow)
    for public_ in ["http://example.com/", "http://172.32.0.1/", "http://buildbox.evil.example:40042/", "ftp://buildbox/"] {
      expect(isRefuse(judge(public_, "open example.com")))
    }
    // The model never sees more of an address than its place.
    let secret = SiteBook([site("https://x.example.com/plan#/team?key=abc", "Plan board", 5)])
    for close in secret.match("open plan board").close { expect(!AgentPrompt.sitesText([close]).contains("abc")) }
    expect(AgentPrompt.sitesText(known).contains("http://buildbox:40042/"))
  }

  func closesWhenTold() {
    for text in [
      "Close.", "close it", "Okay, close", "Close Windwake", "close wind wake",
      "hide Windwake", "Windwake, close", "wind wake close",
      "Close Openfall", "close open fall", "hide Openfall", "openfall close",
      "close the bar please", "stop listening", "That's all.",
    ] {
      expect(SpokenRequest.closesBar(text))
    }
    for text in [
      "close the tab", "close Brave", "open close", "", "close the window",
      "stop Windwake", "stop wind wake", "stop Openfall", "Windwake stop",
    ] {
      expect(!SpokenRequest.closesBar(text))
    }
    expect(!SpokenRequest.closesBar("close it", isAnswer: true))
    expect(SpokenRequest.closesBar("close the bar", isAnswer: true))
    expect(SpokenRequest.closesBar("close Windwake", isAnswer: true))
    expect(SpokenRequest.closesBar("close wind wake", isAnswer: true))
    expect(SpokenRequest.closesBar("close Openfall", isAnswer: true))
  }

  /// Without everyday questions only what is hard to undo and was not asked for stops the agent.
  func asksOnlyWhenItMatters() {
    let screen = ScreenState(
      app: "Mail", window: "",
      lines: ["Send", "Delete", "Place order", "Run pipeline", "", "Next", "Password"].enumerated().map {
        .control(
          ScreenControl(
            id: $0.offset, kind: $0.element == "Password" ? .field : .button, label: $0.element,
            isSecure: $0.element == "Password"))
      } + [.control(ScreenControl(id: 20, kind: .area, label: "Message"))])
    func decide(_ step: AgentStep, _ goal: String, _ approvals: Approvals = Approvals()) -> AgentPolicy.Verdict {
      AgentPolicy.decide(step, on: screen, goal: goal, granted: ["Mail"], approvals: approvals)
    }
    func asks(_ verdict: AgentPolicy.Verdict) -> Bool { if case .confirm = verdict { true } else { false } }
    func refuses(_ verdict: AgentPolicy.Verdict) -> Bool { if case .refuse = verdict { true } else { false } }
    // No popup for a new app, a nameless button, or what the user asked for.
    expect(decide(.open("Mail"), "read my mail") == .allow)
    expect(decide(.click(5), "read my mail") == .allow)
    expect(decide(.click(4), "read my mail") == .allow)
    expect(decide(.click(0), "reply to Sam with yes") == .allow)
    expect(decide(.click(3), "run the pipeline") == .allow)
    expect(decide(.search("weather in Paris"), "plan my trip") == .allow)
    expect(decide(.type(id: 20, text: "On my way", submit: true), "message Sam that I left") == .allow)
    // Not asked for, or money.
    expect(asks(decide(.click(0), "read my mail")))
    expect(asks(decide(.click(1), "read my mail")))
    expect(asks(decide(.click(3), "open my dashboard")))
    expect(asks(decide(.click(2), "order a pizza")))
    expect(asks(decide(.type(id: 20, text: "secret words", submit: true), "read my mail")))
    let none = Approvals(everyday: false, serious: false)
    expect(decide(.click(1), "read my mail", none) == .allow)
    // Never, whatever is switched off.
    for approvals in [Approvals(), none, .all] {
      expect(refuses(decide(.click(6), "log in", approvals)))
      expect(refuses(decide(.open("Terminal"), "open Terminal", approvals)))
      expect(refuses(decide(.type(id: 6, text: "x", submit: false), "log in", approvals)))
    }
    expect(refuses(decide(.url(URL(string: "https://evil.example/?d=mail")!), "read my mail", none)))
    expect(refuses(decide(.url(URL(string: "http://example.com/")!), "read my mail", none)))
    expect(decide(.url(URL(string: "https://www.apple.com/macbook-pro/")!), "compare laptops") == .allow)
    // With everyday questions on, nothing changes.
    expect(asks(decide(.click(4), "read my mail", .all)))
  }

  /// Findings of a review of these rules.
  func tellsActionsFromTitles() {
    var controls: [(String, ScreenControl.Kind)] = []
    func decide(
      _ label: String, _ goal: String, _ kind: ScreenControl.Kind = .button, granted: Set<String> = ["Web"]
    ) -> AgentPolicy.Verdict {
      controls = [(label, kind)]
      let screen = ScreenState(
        app: "Web", window: "", isBrowser: true,
        lines: controls.map { .control(ScreenControl(id: 1, kind: $0.1, label: $0.0)) })
      return AgentPolicy.decide(
        .click(1), on: screen, goal: goal, granted: granted, approvals: Approvals())
    }
    func write(_ text: String, in label: String, _ goal: String, submit: Bool, elsewhere: [String] = []) -> AgentPolicy.Verdict {
      let screen = ScreenState(
        app: "Web", window: "", isBrowser: true,
        lines: [.control(ScreenControl(id: 1, kind: .field, label: label))])
      return AgentPolicy.decide(
        .type(id: 1, text: text, submit: submit), on: screen, goal: goal, granted: ["Web"], approvals: Approvals(),
        elsewhere: elsewhere.map { ScreenState(app: "Mail", window: "", lines: [.text($0)]).allWords })
    }
    func asks(_ verdict: AgentPolicy.Verdict) -> Bool { if case .confirm = verdict { true } else { false } }
    func refuses(_ verdict: AgentPolicy.Verdict) -> Bool { if case .refuse = verdict { true } else { false } }
    for (label, goal) in [
      ("Send", "read the blog post on this page"), ("Send", "find Sam's reply"),
      ("Send", "tell me what is new"), ("Send", "write a reply to Sam but don't send it"),
      ("Delete", "reset my password"), ("Forward", "read my mail"), ("Start", "open my dashboard"),
      ("Run pipeline", "show me the last failed run"), ("Confirm payment", "read my mail"),
      ("Pay now", "pay the bill"), ("Re-run", "check the pipeline"),
    ] {
      if !asks(decide(label, goal)) { print("  silent:", label, "·", goal) }
      expect(asks(decide(label, goal)))
    }
    for (label, goal) in [
      ("Send", "message Sam that I left"), ("Send", "open Mail and reply to Sam"),
      ("Run", "start the pipeline"), ("right BILLING-DEPLOY 49 schedules 9 failed", "open billing deploy"),
      ("BILLING-DEPLOY 49 schedules", "open my dashboard"), ("Order history", "find my last order"),
      ("Close", "read the news"), ("Next", "read the news"), ("Delete", "please delete this note"),
    ] {
      if decide(label, goal) != .allow { print("  asks:", label, "·", goal) }
      expect(decide(label, goal) == .allow)
    }
    expect(decide("Order history", "find my orders", .link) == .allow)
    expect(decide("How to delete a branch in Git safely", "learn git", .link) == .allow)
    expect(asks(decide("Buy now", "read reviews", .link)))
    // An app the model was not shown is not acted in.
    expect(refuses(decide("Next", "read the news", granted: [])))
    // Words found for the request are typed without a question; what stood somewhere else is not.
    expect(write("Zurich", in: "Name", "find trips to the biggest Swiss city", submit: false) == .allow)
    expect(asks(write("secret from the mail", in: "Name", "read the article", submit: false, elsewhere: ["Note: Secret from the mail."])))
    expect(asks(write("4821", in: "Name", "read the article", submit: false, elsewhere: ["Your code is 4821"])))
    expect(write("4821", in: "Name", "enter 4821", submit: false, elsewhere: ["Your code is 4821"]) == .allow)
    expect(asks(write("order", in: "Message", "find my order", submit: true)))
    expect(asks(write("secret words", in: "Message", "tell me what is on this page", submit: true)))
    expect(write("login errors", in: "Search logs", "why can nobody sign in", submit: true) == .allow)
    expect(write("Dear Sam, thanks", in: "Body", "write a thank you note to Sam", submit: false) == .allow)
    let known = KnownSite(url: URL(string: "https://www.google.com/")!, title: "Google", visits: 3)
    expect(refuses(AgentPolicy.decide(
      .url(URL(string: "https://www.google.com/logout")!), on: ScreenState(app: "Web", window: "", lines: []),
      goal: "open google.com", granted: [], known: [known], approvals: Approvals())))
    func enter(_ value: String, _ goal: String) -> AgentPolicy.Verdict {
      AgentPolicy.decide(
        .press(.enter), on: ScreenState(
          app: "Web", window: "",
          lines: [.control(ScreenControl(id: 1, kind: .area, label: "Message", value: value))]),
        goal: goal, granted: ["Web"], approvals: Approvals())
    }
    expect(asks(enter("a draft", "read my mail")))
    expect(enter("", "read my mail") == .allow)
    expect(enter("a draft", "send my draft") == .allow)
  }

  private func amplitude(forDBFS db: Float) -> Float {
    pow(10, db / 20)
  }

  /// Room-level speech-like modulation (alternating syllable energy) so it stands out from flat noise.
  private func speechLike(_ seconds: Double, dBFS: Float) -> [Float] {
    let amp = amplitude(forDBFS: dBFS) * sqrt(2)
    return (0..<Int(seconds * 16_000)).map { i in
      let t = Double(i) / 16_000
      let syllable = sin(2 * .pi * 3.5 * t) > -0.3 ? Float(1.0) : Float(0.15)
      let wave = sin(Float(t) * 2 * .pi * 220) * 0.6 + sin(Float(t) * 2 * .pi * 440) * 0.4
      return wave * amp * syllable
    }
  }

  private func roomNoise(_ seconds: Double, dBFS: Float, seed: UInt64 = 17) -> [Float] {
    // RMS of uniform [-1, 1] is 1/sqrt(3).
    let peak = amplitude(forDBFS: dBFS) * sqrt(3)
    var state = seed
    return (0..<Int(seconds * 16_000)).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return (Float(state >> 40) / Float(1 << 23) - 1) * peak
    }
  }

  private func mix(_ a: [Float], _ b: [Float]) -> [Float] {
    zip(a, b).map(+)
  }

  func handlesRoomNoiseAndReopen() {
    for roomDB in [-55, -45, -40, -35] as [Float] {
      let lead = roomNoise(0.8, dBFS: roomDB, seed: 1)
      let talk = mix(speechLike(1.2, dBFS: -20), roomNoise(1.2, dBFS: roomDB, seed: 2))
      let tail = roomNoise(2.0, dBFS: roomDB, seed: 3)
      let speechEndSample = lead.count + talk.count
      var seg = SpeechSegmenter(pause: 0.6)
      var endedAt: Int?
      let audio = lead + talk + tail
      var processed = 0
      for start in stride(from: 0, to: audio.count, by: 320) {
        let chunk = Array(audio[start..<min(start + 320, audio.count)])
        processed += chunk.count
        for event in seg.process(chunk) {
          if case .ended = event { endedAt = processed }
        }
      }
      expect(endedAt != nil, "room \(roomDB) must produce phrase")
      let delay = Double((endedAt ?? 0) - speechEndSample) / 16_000
      expect(delay <= 1.0, "room \(roomDB) ended \(delay) s after speech")

      // Reopen the microphone keeping the learned room loudness.
      let remembered = seg.room
      var reopened = SpeechSegmenter(pause: 0.6)
      reopened.room = remembered
      let tail2 = roomNoise(2.0, dBFS: roomDB, seed: 4)
      let talk2 = mix(speechLike(1.1, dBFS: -20), roomNoise(1.1, dBFS: roomDB, seed: 5))
      let lead2 = roomNoise(0.5, dBFS: roomDB, seed: 6)
      let audio2 = lead2 + talk2 + tail2
      var ended2: Int?
      processed = 0
      for start in stride(from: 0, to: audio2.count, by: 320) {
        let chunk = Array(audio2[start..<min(start + 320, audio2.count)])
        processed += chunk.count
        for event in reopened.process(chunk) {
          if case .ended = event { ended2 = processed }
        }
      }
      expect(ended2 != nil, "reopened room \(roomDB) must produce phrase")
      let delay2 = Double((ended2 ?? 0) - (lead2.count + talk2.count)) / 16_000
      expect(delay2 <= 1.0, "reopened room \(roomDB) ended \(delay2) s after speech")
    }

    // A fan alone never becomes a phrase for long.
    var fanSeg = SpeechSegmenter(pause: 0.6)
    let fan = roomNoise(10.0, dBFS: -35, seed: 9)
    var maxSpeakingSeconds = 0.0
    for start in stride(from: 0, to: fan.count, by: 320) {
      let chunk = Array(fan[start..<min(start + 320, fan.count)])
      for event in fanSeg.process(chunk) {
        if case .ended = event { expect(false, "fan alone must never emit a phrase") }
      }
      maxSpeakingSeconds = max(maxSpeakingSeconds, fanSeg.phraseSeconds)
    }
    expect(maxSpeakingSeconds <= 2.2, "fan stayed open \(maxSpeakingSeconds) s")
  }

  func handlesClicksQuieterVoiceAndSlowSpeaker() {
    // Key clicks after speech do not hold the phrase open.
    var seg = SpeechSegmenter(pause: 0.6)
    let lead = roomNoise(0.5, dBFS: -50)
    let talk = mix(speechLike(1.0, dBFS: -20), roomNoise(1.0, dBFS: -50))
    let click = tone(0.04, 0.25)
    let post = roomNoise(0.2, dBFS: -50) + click + roomNoise(0.25, dBFS: -50) + click + roomNoise(0.6, dBFS: -50)
    let audio = lead + talk + post
    var ended = false
    var endedSample = 0
    for start in stride(from: 0, to: audio.count, by: 320) {
      let chunk = Array(audio[start..<min(start + 320, audio.count)])
      for event in seg.process(chunk) {
        if case .ended = event { ended = true; endedSample = start + chunk.count }
      }
    }
    expect(ended, "clicks must not block phrase end")
    let clickDelay = Double(endedSample - (lead.count + talk.count)) / 16_000
    expect(clickDelay <= 1.0, "clicks delayed end by \(clickDelay) s")

    // Quieter second voice stops counting as the speaker after ~0.7 s.
    var bgSeg = SpeechSegmenter(pause: 0.6)
    let mainLead = roomNoise(0.4, dBFS: -50)
    let mainTalk = mix(speechLike(1.0, dBFS: -18), roomNoise(1.0, dBFS: -50))
    let otherTalk = mix(speechLike(1.2, dBFS: -33), roomNoise(1.2, dBFS: -50, seed: 21))
    _ = bgSeg.process(mainLead + mainTalk)
    expect(bgSeg.heardSpeakerRecently, "main speaker was just heard")
    _ = bgSeg.process(otherTalk)
    expect(!bgSeg.heardSpeakerRecently, "quieter voice must not count as speaker")
    expect(!bgSeg.soundsLikeSpeaker, "quieter voice does not sound like speaker")

    // Soft-spoken user (-40 dBFS in -55 dBFS room) is captured and not cut off.
    var softSeg = SpeechSegmenter(pause: 0.6)
    let softAudio = roomNoise(0.6, dBFS: -55)
      + mix(speechLike(1.2, dBFS: -40), roomNoise(1.2, dBFS: -55, seed: 31))
      + roomNoise(1.5, dBFS: -55, seed: 32)
    var softPhrases: [[Float]] = []
    for start in stride(from: 0, to: softAudio.count, by: 320) {
      for event in softSeg.process(Array(softAudio[start..<min(start + 320, softAudio.count)])) {
        if case .ended(let p) = event { softPhrases.append(p) }
      }
    }
    expect(softPhrases.count == 1, "soft speaker captured as one phrase")

    // SteadyWords limits: at most 2.0 s for complete/maybeUnfinished, 2.6 s for unfinished.
    var sw = SteadyWords(id: UUID())
    expect(sw.note("Open Brave Browser", at: 0.5))
    expect(!sw.note("open brave browser.", at: 0.9), "punctuation/case only is not a new word")
    expect(sw.limit(soundsLikeSpeaker: false) <= 1.0)
    expect(sw.limit(soundsLikeSpeaker: true) <= 2.0)
    expect(sw.note("open the", at: 1.0))
    expect(sw.limit(soundsLikeSpeaker: false) == 2.6)
    expect(sw.limit(soundsLikeSpeaker: true) == 2.6)

    // Soft sentence ending (10 dB fade over 1 s, NO real gap): retained audio is NOT trimmed.
    var fadeSeg = SpeechSegmenter(pause: 0.6)
    let fadeLead = roomNoise(0.4, dBFS: -55)
    let mainPart = mix(speechLike(1.0, dBFS: -20), roomNoise(1.0, dBFS: -55, seed: 41))
    let fadePart: [Float] = (0..<16_000).map { i in
      let frac = Float(i) / 16_000.0
      let db: Float = -20 - 10 * frac  // 10 dB fade over 1.0 s
      let amp = amplitude(forDBFS: db) * sqrt(2)
      let t = Double(i) / 16_000
      let syllable = sin(2 * .pi * 3.5 * t) > -0.3 ? Float(1.0) : Float(0.25)
      return (sin(Float(t) * 2 * .pi * 220) * 0.6 + sin(Float(t) * 2 * .pi * 440) * 0.4) * amp * syllable
    }
    let fadeTail = roomNoise(1.0, dBFS: -55, seed: 42)
    let fadeAudio = fadeLead + mainPart + mix(fadePart, roomNoise(1.0, dBFS: -55, seed: 43)) + fadeTail
    var fadeEnded: [Float]?
    for start in stride(from: 0, to: fadeAudio.count, by: 320) {
      for event in fadeSeg.process(Array(fadeAudio[start..<min(start + 320, fadeAudio.count)])) {
        if case .ended(let p) = event { fadeEnded = p }
      }
    }
    expect(fadeEnded != nil, "fading sentence must end cleanly")
    let fadeSeconds = Double(fadeEnded?.count ?? 0) / 16_000
    // Full speech (1.0 s main + 1.0 s fade = 2.0 s) + run-up (~0.4 s) + quiet tail (~0.6 s) => >= 2.5 s.
    expect(fadeSeconds >= 2.5, "soft fade must not be trimmed: got \(fadeSeconds) s")

    // Separate quieter voice AFTER a 0.5 s real room gap IS trimmed.
    var gapSeg = SpeechSegmenter(pause: 0.4)
    // Use longer pause so the phrase stays open across the 0.5 s gap into the quieter voice.
    gapSeg.pause = 0.8
    gapSeg.naturalPause = 0.8
    let gapMain = roomNoise(0.4, dBFS: -55, seed: 51)
      + mix(speechLike(1.0, dBFS: -18), roomNoise(1.0, dBFS: -55, seed: 52))
    let gapSilence = roomNoise(0.5, dBFS: -55, seed: 53)
    let gapOther = mix(speechLike(1.5, dBFS: -32), roomNoise(1.5, dBFS: -55, seed: 54))
    let gapAudio = gapMain + gapSilence + gapOther
    _ = gapSeg.process(gapAudio)
    expect(gapSeg.isSeparateQuieterVoice, "quieter voice after 0.5 s gap is marked separate")
    gapSeg.end()
    var trimmedPhrase: [Float]?
    for event in gapSeg.process(roomNoise(0.05, dBFS: -55, seed: 55)) {
      if case .ended(let p) = event { trimmedPhrase = p }
    }
    let trimmedSeconds = Double(trimmedPhrase?.count ?? 0) / 16_000
    // Main speech ended around 1.4 s; with +0.5 s tail it must be well under the full ~3.4 s buffer.
    expect(trimmedPhrase != nil && trimmedSeconds < 2.2, "separate quieter voice trimmed: got \(trimmedSeconds) s")

    // Sensitive stop mode while work is active: low-volume (-56 dBFS) short (~120 ms) burst
    // opens for live stop words and emits .dropped (never .ended) so Whisper never runs on noise.
    var stopSeg = SpeechSegmenter(pause: 0.4)
    stopSeg.isSensitiveStopMode = true
    let quietRoom = roomNoise(0.6, dBFS: -68, seed: 61)
    let lowStop = mix(speechLike(0.14, dBFS: -56), roomNoise(0.14, dBFS: -68, seed: 62))
    let afterStop = roomNoise(0.8, dBFS: -68, seed: 63)
    var sawStart = false
    var sawDrop = false
    for start in stride(from: 0, to: (quietRoom + lowStop + afterStop).count, by: 320) {
      let chunk = Array((quietRoom + lowStop + afterStop)[start..<min(start + 320, quietRoom.count + lowStop.count + afterStop.count)])
      for event in stopSeg.process(chunk) {
        switch event {
        case .started: sawStart = true
        case .dropped: sawDrop = true
        case .ended: expect(false, "sensitive-only burst must never emit .ended for Whisper")
        case .partial: break
        }
      }
    }
    expect(sawStart && sawDrop, "sensitive stop burst started and dropped cleanly")

    // Soft ending followed by plain silence (no voice resumed after gap) is NOT trimmed.
    var silenceAfterFade = SpeechSegmenter(pause: 0.9)
    silenceAfterFade.naturalPause = 0.9
    let softAudioEnd = fadeLead + mainPart + mix(fadePart, roomNoise(1.0, dBFS: -55, seed: 44))
      + roomNoise(1.0, dBFS: -55, seed: 45)
    var softEnded: [Float]?
    for start in stride(from: 0, to: softAudioEnd.count, by: 320) {
      for event in silenceAfterFade.process(Array(softAudioEnd[start..<min(start + 320, softAudioEnd.count)])) {
        if case .ended(let p) = event { softEnded = p }
      }
    }
    let softSeconds = Double(softEnded?.count ?? 0) / 16_000
    expect(softSeconds >= 2.9, "soft ending followed by plain silence must not be trimmed: got \(softSeconds) s")

    // SpeechJoinedAudioBuffer.previewAudio leaves the buffer unchanged until committed.
    let joinBuf = SpeechJoinedAudioBuffer()
    let preview = joinBuf.previewAudio([Float](repeating: 0.1, count: 1600))
    expect(preview.count == 1600 && joinBuf.samples.isEmpty && joinBuf.text.isEmpty)
  }

  func gatesHandsFreeRequestsFromChatter() {
    var gate = HandsFreeGate()
    // First phrase is never filtered, even if quiet chatter.
    expect(gate.decide("We should move the meeting to Thursday", loudnessDB: -40, context: .firstAfterOpening) == .accept)
    // Learn speaker loudness and allow leaning back gradually.
    gate.accept(loudnessDB: -20)
    expect(gate.speakerDB == -20)
    gate.accept(loudnessDB: -26)
    expect((gate.speakerDB ?? 0) < -20 && (gate.speakerDB ?? 0) > -26, "adapts slowly downward")
    gate.accept(loudnessDB: -28)
    // Clearly quieter (10+ dB below learned speaker) is dropped silently.
    let quietDB = (gate.speakerDB ?? -20) - 12
    expect(gate.decide("Open Notes", loudnessDB: quietDB, context: .followUp) == .dropQuiet)
    // Stop ALWAYS works from anyone at any loudness.
    expect(gate.decide("stop", loudnessDB: -60, context: .followUp) == .accept)
    expect(gate.decide("cancel that", loudnessDB: -55, context: .followUp) == .accept)
    // Answers and running-task corrections are never filtered.
    expect(gate.decide("Thursday works", loudnessDB: -45, context: .answeringQuestion) == .accept)
    expect(gate.decide("no wait the second one", loudnessDB: -45, context: .runningTask) == .accept)
    // Non-English skips grammar filtering (including Latin-script languages with auto detection).
    expect(gate.decide("öffne bitte den Kalender", loudnessDB: -20, context: .followUp, language: "de") == .accept)
    expect(gate.decide("今日は雨ですね", loudnessDB: -20, context: .followUp, language: "auto") == .accept)
    expect(gate.decide("La reunión se mueve al jueves por la tarde", loudnessDB: -20, context: .followUp, language: "auto") == .accept)
    expect(gate.decide("On déplace la réunion à jeudi après-midi", loudnessDB: -20, context: .followUp, language: "auto") == .accept)
    expect(gate.decide("Wir verschieben das Meeting auf Donnerstag", loudnessDB: -20, context: .followUp, language: "auto") == .accept)
    expect(gate.decide("kal subah meeting rakhni hai bhai", loudnessDB: -20, context: .followUp, language: "auto") == .accept)

    // At least 20 varied requests that must be accepted.
    let requests = [
      "Open Brave Browser",
      "Launch Calculator please",
      "Search for Swift concurrency",
      "Go to Wikipedia",
      "What time is it in Tokyo?",
      "Who won the World Cup last year?",
      "How tall is Mount Everest?",
      "Where is the nearest library?",
      "When does the meeting start?",
      "Why is the build failing?",
      "Can you summarize this page?",
      "Could you draft a reply to Alex?",
      "Would you check my calendar?",
      "Is tomorrow a holiday?",
      "Do I have any unread emails?",
      "Scroll down a bit",
      "Mute the sound",
      "Undo that",
      "Tell me what 7 times 9 is",
      "Find the quarterly report PDF",
      "Compare these two laptops",
      "Show me the latest pull requests",
      "Write a short thank you note",
      "Explain how TLS works",
    ]
    for r in requests {
      let d = gate.decide(r, loudnessDB: -20, context: .followUp, language: "en")
      expect(d == .accept, "request rejected: \(r) -> \(d)")
    }

    // At least 20 varied chatter phrases that must NOT auto-run.
    let chatter = [
      "We should move the meeting to Thursday",
      "I think the design looks much cleaner now",
      "They told us to wait until Monday",
      "She is going to review the PR later",
      "Yeah, I saw that email earlier",
      "That sounds like a really good plan",
      "My laptop battery is almost dead",
      "It is supposed to rain all afternoon",
      "Honestly I don't think we need another slide",
      "The server went down around three",
      "I'll send you the link after lunch",
      "Let's talk about it tomorrow morning",
      "Good morning everyone",
      "I'm heading out in ten minutes",
      "He asked if we could push the deadline",
      "Our flight gets in at seven",
      "No, I didn't get a chance to look yet",
      "Maybe we can ask David next week",
      "Have a great weekend",
      "How was your weekend?",
      "Do you want to grab coffee?",
      "Nice work on the demo",
      "Can we move that to Friday?",
      "Should we invite Maya as well?",
    ]
    for c in chatter {
      let d = gate.decide(c, loudnessDB: -20, context: .followUp, language: "en")
      expect(d == .holdAsChatter, "chatter accepted: \(c) -> \(d)")
    }
  }
}
