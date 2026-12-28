import OpenfallCore
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
  case general = "General"
  case voice = "Voice"
  case ai = "AI"
  case permissions = "Permissions"
  case screen = "Screen"
  case saved = "Saved"

  var id: Self { self }
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .voice: "waveform"
    case .ai: "sparkle"
    case .permissions: "hand.raised"
    case .screen: "macwindow"
    case .saved: "bookmark"
    }
  }
}

/// The settings window, ⌘,. Pages on the left, the chosen one on the right. A page scrolls: the
/// window never grows with what is on it, so it fits every screen.
struct SettingsView: View {
  @Bindable var model: AppModel
  static let size = CGSize(width: 780, height: 560)
  static let smallest = CGSize(width: 640, height: 400)

  var body: some View {
    NavigationSplitView(columnVisibility: .constant(.all)) {
      List(
        selection: Binding<SettingsPage?>(
          get: { model.settingsPage }, set: { if let page = $0 { model.settingsPage = page } })
      ) {
        ForEach(SettingsPage.allCases) { page in
          Label(page.rawValue, systemImage: page.symbol).tag(page)
        }
      }
      .toolbar(removing: .sidebarToggle)
      .navigationSplitViewColumnWidth(180)
    } detail: {
      SettingsForm(model: model, page: model.settingsPage)
        // Each page starts at its top.
        .id(model.settingsPage)
        .navigationTitle(model.settingsPage.rawValue)
    }
    .frame(
      minWidth: Self.smallest.width, idealWidth: Self.size.width, maxWidth: .infinity,
      minHeight: Self.smallest.height, idealHeight: Self.size.height, maxHeight: .infinity)
    .tint(Look.falls)
    .onAppear { model.checkPermissions() }
  }
}

struct SettingsForm: View {
  @Bindable var model: AppModel
  let page: SettingsPage
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Form {
      switch page {
      case .general: general
      case .voice: voice
      case .ai: ai
      case .permissions:
        permissions
        DoorSection(door: model.door)
      case .screen: screen
      case .saved: SavedPage(kept: model.kept, miniApps: model.miniApps, recorder: model.recorder)
      }
    }
    .formStyle(.grouped)
  }

  private func toggle(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
    Toggle(isOn: value) {
      Text(title)
      Text(detail)
    }
  }

  @ViewBuilder private var general: some View {
    @Bindable var bar = model.bar
    @Bindable var visited = model.visited
    Section {
      toggle(
        "Open the bar with ⌥Space",
        bar.usesHotKey && !bar.hotKeyWorks
          ? "Another app already uses ⌥Space."
          : "Works over any app. The bar stays until you dismiss it.",
        $bar.usesHotKey)
      toggle(
        "Find my sites in the browser history",
        "“Open my dashboard” is matched on this Mac. For longer tasks the closest page names and addresses go to your AI provider.",
        $visited.isUsed)
      toggle(
        "Show Windwake’s pointer",
        "A second pointer shows where Windwake clicks, types and scrolls. Yours stays free.",
        Binding(get: { AgentPointer.shared.isOn }, set: { AgentPointer.shared.isOn = $0 }))
    }
    Section {
      LabeledContent {
        Button("Open") { openWindow(id: "steps") }
      } label: {
        Text("Step by step")
        Text("Preview and approve single steps, and save them as workflows.")
      }
    }
  }

  @ViewBuilder private var voice: some View {
    @Bindable var bar = model.bar
    Section {
      toggle(
        "Listen for “Hey Windwake”",
        "Keeps the microphone on while Windwake runs. Anything without the name is thrown away.",
        $bar.listensForName)
      toggle(
        "Wait longer before starting",
        bar.isPatient
          ? "Patient mode is on: Windwake waits longer before starting so you can finish or correct a thought."
          : "Windwake starts soon after you pause. Turn this on if it cuts you off.",
        $bar.isPatient)
    } footer: {
      Text("While the bar is listening, talk nearby that sounds like a request can start one. Windwake opens apps, sites and searches as you say them, using the speech recognizer of macOS on this Mac. It types, sends or answers nothing until you finish. Partial words are shown only as a draft. In patient mode nothing starts until you finish. Dismiss hides the bar without stopping a task; Stop halts the task.")
        .foregroundStyle(.secondary)
    }
    SpeechSettingsSection(service: model.speech)
  }

  @ViewBuilder private var ai: some View {
    @Bindable var providers = model.providers
    if !providers.activeKeychainNotices.isEmpty {
      Section {
        ForEach(providers.activeKeychainNotices) {
          KeychainNoticeCard(notice: $0, providers: providers)
        }
      }
    }
    Section {
      Picker(selection: $providers.provider) {
        ForEach(Provider.allCases) { Text($0.rawValue).tag($0) }
      } label: {
        Text("Provider")
        Text(providerSummary)
      }
      if model.providers.provider.isOpenCode {
        LabeledContent {
          HStack(spacing: 8) {
            SecureField("OpenCode key", text: $providers.key, prompt: Text("Paste key"))
              .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 170)
            if model.providers.hasSavedKey, model.providers.isKeySaved || model.providers.key.isEmpty {
              Button("Remove") { model.providers.forgetKey() }
            } else {
              Button("Save") { model.providers.saveKey() }.disabled(model.providers.key.isEmpty)
            }
          }
        } label: {
          Text("OpenCode key")
          Text(
            model.providers.key.isEmpty
              ? "Tasks need a key. Opening apps and sites works without one."
              : model.providers.isKeySaved
                ? "Saved in your Keychain."
                : "In use until Windwake quits. Save keeps it in your Keychain.")
        }
        if !model.providers.key.isEmpty {
          LabeledContent {
            Button("Clear session key", role: .destructive) {
              model.providers.clearOpenCodeSessionKey()
            }
            .controlSize(.small)
          } label: {
            Text("Session access")
            Text("Cancels active OpenCode requests and removes the key from memory and Keychain.")
          }
        }
      } else {
        ChatGPTConnectionView(providers: model.providers, showsKeychainNotices: false)
      }
    } footer: {
      if model.providers.provider == .go {
        Text("Go is designed for coding workflows. Check your plan’s balance fallback setting.")
          .foregroundStyle(.secondary)
      } else if model.providers.provider == .console {
        Text("Console requests use paid credits.")
          .foregroundStyle(.secondary)
      }
    }

    Section("Model") {
      ModelPickerView(
        providers: model.providers,
        isTaskRunning: model.agent.loop.state.isActive,
        showsKeychainNotices: false
      )
    }

    Section("Connection test") {
      LabeledContent {
        HStack(spacing: 10) {
          if let conn = model.providers.connection {
            Status(isGood: conn.isGood, text: conn.isGood ? "Ready" : "Needs attention")
          }
          Button(model.providers.isTesting ? "Testing…" : "Test") {
            model.providers.testConnection()
          }
          .disabled(model.providers.selectionSnapshot() == nil || model.providers.isTesting)
        }
      } label: {
        Text(model.providers.activeSourceLabel)
        Text(testStatusDetail)
      }
      LabeledContent("Tokens this session", value: model.tokens.formatted())
    }

    Section {
      LabeledContent {
        Text(Spending.money(model.spent.paid)).monospacedDigit()
      } label: {
        Text("Used today")
        Text(todayDetail)
      }
      Picker(selection: $model.dailyLimit) {
        Text("No limit").tag(Double?.none)
        ForEach(limits, id: \.self) { Text("$\($0.formatted())").tag(Double?.some($0)) }
      } label: {
        Text("Stop at, each day")
        Text("Windwake then asks before it uses more. Nothing is sent until you say so.")
      }
      toggle(
        "Count what a plan covers too",
        "ChatGPT and OpenCode Go cost you nothing extra. Turn this on to save their allowance.", $model.limitsPlans)
    } header: {
      Text("Spending")
    } footer: {
      Text("Worked out on this Mac from the tokens of each reply and list prices. The bill of your provider is what counts.")
        .foregroundStyle(.secondary)
    }
  }

  private var limits: [Double] {
    let usual: [Double] = [1, 2, 5, 10, 20, 50, 100]
    guard let own = model.dailyLimit, !usual.contains(own) else { return usual }
    return (usual + [own]).sorted()
  }
  private var todayDetail: String {
    let day = model.spent
    var parts = ["\(day.replies.formatted()) repl\(day.replies == 1 ? "y" : "ies"), \(day.tokens.formatted()) tokens"]
    if day.planned > 0 { parts.append("your plan covered about \(Spending.money(day.planned))") }
    if day.extra > 0 { parts.append("\(Spending.money(day.extra)) more allowed for today") }
    if day.isGuess { parts.append("one price is not known, so this is a careful guess") }
    return parts.joined(separator: " · ")
  }

  private var providerSummary: String {
    switch model.providers.provider {
    case .go: "Uses your OpenCode Go plan."
    case .console: "Each request uses paid credits."
    case .chatGPT: "Optional ChatGPT plan usage via browser sign-in."
    }
  }

  private var testStatusDetail: String {
    if let result = model.providers.testResult {
      if let detail = result.detail, !detail.isEmpty {
        return "\(result.summary). \(detail)"
      }
      return result.summary
    }
    if let conn = model.providers.connection { return conn.text }
    return "Sends one small made-up TextEdit task to check auth and action JSON format. May use plan allowance or credits."
  }

  @ViewBuilder private var permissions: some View {
    Section {
      toggle(
        "Ask before each new app or site",
        "When off, Windwake uses the apps and pages your request needs without asking.",
        $model.approvals.everyday)
      toggle(
        "Ask before sending, deleting or paying",
        "Only when your request did not ask for it, and always before paying. When off, Windwake never stops to ask.",
        Binding { model.approvals.serious || model.approvals.everyday } set: { model.approvals.serious = $0 })
        .disabled(model.approvals.everyday)
    } footer: {
      Text("Password fields, password managers, terminals and System Settings stay off limits either way.")
        .foregroundStyle(.secondary)
    }
    if model.approvals.serious, !model.approvals.standing.isEmpty {
      Section("Always allowed") {
        ForEach(
          model.approvals.standing.sorted { ($0.app, $0.kind.rawValue) < ($1.app, $1.kind.rawValue) },
          id: \.self
        ) { approval in
          LabeledContent {
            Button("Remove") { model.approvals.standing.remove(approval) }.controlSize(.small)
          } label: {
            Text(approval.app)
            Text(approval.kind.title.prefix(1).uppercased() + approval.kind.title.dropFirst())
          }
        }
      }
    }
    Section {
      LabeledContent {
        if model.canControl { Status(isGood: true, text: "Allowed") } else {
          Button("Allow…") { model.allowControl() }
        }
      } label: {
        Text("Accessibility")
        Text("Lets Windwake read and use your apps.")
      }
      LabeledContent {
        if model.microphone == .authorized { Status(isGood: true, text: "Allowed") } else {
          Button("Allow…") { model.allowMicrophone() }
        }
      } label: {
        Text("Microphone")
        Text("Used while the bar listens.")
      }
    }
  }

  @ViewBuilder private var screen: some View {
    if model.capture.activeSessionID != nil {
      CaptureSettingsSection(
        capture: model.capture,
        providers: model.providers,
        activeSessionID: model.capture.activeSessionID,
        candidateSessionApps: model.capture.candidateVisualSessionApps,
        onGrantSession: { apps in
          model.capture.grantConsentForActiveSession(
            approvedApps: apps,
            sessionID: model.capture.activeSessionID,
            approveCurrentDisplay: {
              if case .display = model.capture.policy.target { return true }
              return false
            }()
          )
        },
        onRevokeSessionApp: { app in
          _ = model.capture.revokeSessionApp(app, sessionID: model.capture.activeSessionID)
        }
      )
    } else {
      CaptureSettingsSection(capture: model.capture, providers: model.providers)
    }
  }
}

private struct Status: View {
  let isGood: Bool
  let text: String
  var body: some View {
    Label(text, systemImage: isGood ? "checkmark" : "exclamationmark.triangle")
      .foregroundStyle(isGood ? Look.moss : Look.amber)
  }
}

/// Lets coding agents in, and says how to tell them.
private struct DoorSection: View {
  @Bindable var door: AgentDoor
  @State private var copied = ""

  private var program: String { Bundle.main.executablePath ?? "/Applications/Windwake.app/Contents/MacOS/Openfall" }
  private var ways: [(name: String, text: String)] {
    [
      ("Claude Code", "claude mcp add --scope user windwake -- \"\(program)\" --mcp"),
      ("Codex", "codex mcp add windwake -- \"\(program)\" --mcp"),
      ("Others", "{\"mcpServers\":{\"windwake\":{\"command\":\"\(program)\",\"args\":[\"--mcp\"]}}}"),
    ]
  }

  var body: some View {
    Section {
      Toggle(isOn: $door.isOpen) {
        Text("Let coding agents use this Mac")
        Text("Such as Claude Code or Codex. You see every step, and Esc ends it.")
      }
      .onAppear { door.forgetGone() }
      if door.isOpen {
        if !door.problem.isEmpty { Status(isGood: false, text: door.problem) }
        ForEach(ways, id: \.name) { way in
          LabeledContent {
            Button(copied == way.name ? "Copied" : "Copy") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(way.text, forType: .string)
              copied = way.name
            }
            .controlSize(.small)
            .accessibilityLabel("Copy the setup for \(way.name)")
          } label: {
            Text(way.name)
            Text(way.text).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
          }
        }
        ForEach(door.guests) { guest in
          LabeledContent {
            Button("End") { door.dismiss(guest) }.controlSize(.small)
          } label: {
            Text(guest.name)
            Text(guest.apps.isEmpty && !guest.mayBrowse ? "Allowed until it closes" : "May use " + (guest.apps.sorted() + (guest.mayBrowse ? ["the browser"] : [])).joined(separator: ", ") + " until it closes")
          }
        }
      }
    } header: {
      Text("Coding agents")
    } footer: {
      if door.isOpen {
        Text("Run the command for yours once. Each new one asks you first, then before each app, and always before anything serious. What it sees goes to its own AI provider.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

/// Everything Windwake keeps for later, to look at and to end.
private struct SavedPage: View {
  let kept: KeptRequests
  let miniApps: MiniApps
  let recorder: Recorder
  @State private var newName = ""
  @State private var problem = ""

  var body: some View {
    Section {
      LabeledContent {
        HStack(spacing: 8) {
          if recorder.isOn {
            Button("Done") { recorder.finish() }
            Button("Cancel") { recorder.cancel() }
          } else {
            TextField("Name", text: $newName, prompt: Text("Weekly report"))
              .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 150).onSubmit(record)
            Button("Show it", action: record).disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
          }
        }
        .controlSize(.small)
      } label: {
        Text(recorder.isOn ? "Watching: \(recorder.name)" : "Teach by doing")
        Text(problem.isEmpty ? "Give it a name and do it once. Then say the name and Windwake does it." : problem)
      }
    }
    if !kept.watches.isEmpty {
      Section("Watching now") {
        ForEach(kept.watches) { watch in
          LabeledContent {
            Button("End") { kept.endWatch(watch.id) }.controlSize(.small)
          } label: {
            Text("\(watch.app): \(watch.sight)")
            Text(watch.then.map { "Then: \($0)" } ?? "Then I tell you.")
          }
        }
      }
    }
    if !miniApps.apps.isEmpty {
      Section("Mini apps") {
        ForEach(miniApps.apps) { app in
          LabeledContent(app.name) {
            HStack(spacing: 8) {
              Button("Open") { Task { await miniApps.open(app) } }
              Button("Remove") { miniApps.remove(app) }
            }
            .controlSize(.small)
          }
        }
      }
    }
    if kept.list.items.isEmpty {
      Section {
        VStack(alignment: .leading, spacing: 6) {
          Text("Nothing saved yet. Say or type, for example:")
          Text("“When I say good morning, open Mail and then the calendar”")
          Text("“Every weekday at 9, open my dashboard”")
          Text("“In 20 minutes, remind me to call back”")
          Text("“Tell me when the download is done”")
          Text("“In the background, find the cheapest flight to Lisbon”")
          Text("“Make me a tip calculator”")
          Text("“Watch me and learn this as weekly report”")
        }
        .foregroundStyle(.secondary)
      }
    } else {
      Section {
        ForEach(kept.list.items) { item in
          if let steps = item.order.taught {
            DisclosureGroup {
              ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                LabeledContent {
                  Button("Remove") { kept.removeStep(index, of: item.id) }.controlSize(.small)
                } label: {
                  Text("\(index + 1). \(step.title)")
                }
              }
            } label: {
              Text("What you showed: \(steps.count) step\(steps.count == 1 ? "" : "s")").foregroundStyle(.secondary)
            }
          }
          LabeledContent {
            HStack(spacing: 8) {
              if !item.order.isReminder {
                Button("Run now") { kept.runNow(item) }
              }
              if !item.wasMissed {
                Button(item.isPaused ? "Resume" : "Pause") { kept.setPaused(item.id, !item.isPaused) }
              }
              Button("Remove") { kept.remove(item.id) }
            }
            .controlSize(.small)
          } label: {
            Text(item.order.request ?? "")
            Text(
              item.order.title() + (item.order.isReminder ? " · reminder" : "")
                + (item.wasMissed ? " · missed" : item.isPaused ? " · paused" : ""))
          }
        }
      } footer: {
        Text("Timed requests run while Windwake is open, as soon as you pause. They ask before anything serious, as always.")
          .foregroundStyle(.secondary)
      }
    }
  }

  private func record() {
    let name = newName.trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty else { return }
    do {
      try recorder.start(name, in: nil)
      (newName, problem) = ("", "")
    } catch { problem = error.localizedDescription }
  }
}
