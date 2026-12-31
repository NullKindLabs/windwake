import OpenfallCore
import SwiftUI

/// What the user asked Windwake to remember about them. It stays on this Mac, and goes along with
/// their own requests only.
@MainActor @Observable final class MyFacts {
  static let shared = MyFacts()
  private static let key = "windwake.facts.v1"
  @ObservationIgnored private let defaults: UserDefaults
  private(set) var list: OwnFacts

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    list = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(OwnFacts.self, from: $0) } ?? OwnFacts()
  }

  func follow(_ order: FactOrder) -> ScreenToolResult {
    switch order {
    case .keep(let fact):
      change { $0.keep(fact) }
      return ScreenToolResult(isDone: true, text: "I remember that: \(fact)")
    case .secret:
      return ScreenToolResult(isDone: false, text: "I don’t keep passwords or codes. A password manager does that safely.")
    case .forget(let text):
      var gone: [OwnFacts.Fact] = []
      change { gone = $0.forget(text) }
      return ScreenToolResult(
        isDone: !gone.isEmpty,
        text: gone.isEmpty ? "I know nothing about that." : "Forgotten: " + gone.map(\.text).joined(separator: "; "))
    case .forgetAll:
      let count = list.items.count
      change { $0 = OwnFacts() }
      return ScreenToolResult(isDone: true, text: count == 0 ? "There was nothing to forget." : "Everything about you is forgotten.")
    case .list:
      return ScreenToolResult(
        isDone: true,
        text: list.items.isEmpty ? "Nothing yet. Say “remember that…”." : list.items.map(\.text).joined(separator: "\n"))
    }
  }

  func remove(_ id: UUID) { change { $0.remove(id) } }

  private func change(_ edit: (inout OwnFacts) -> Void) {
    edit(&list)
    defaults.set(try? JSONEncoder().encode(list), forKey: Self.key)
  }
}

struct OwnFactsSection: View {
  private var facts: MyFacts { .shared }

  var body: some View {
    Section {
      ForEach(facts.list.items) { fact in
        LabeledContent(fact.text) { Button("Forget") { facts.remove(fact.id) }.controlSize(.small) }
      }
      if facts.list.items.isEmpty {
        Text("Say “remember that my sister is Asha”, and later “write to my sister”.").foregroundStyle(.secondary)
      }
    } header: {
      Text("About you")
    } footer: {
      Text("Kept on this Mac, and sent to your AI provider with your requests. Never to coding agents, and never a password.")
        .foregroundStyle(.secondary)
    }
  }
}

/// Apps and sites the user keeps from Windwake, and whether it may change anything at all.
@MainActor @Observable final class MyLimits {
  static let shared = MyLimits()
  private static let appsKey = "windwake.ownLimits.apps", sitesKey = "windwake.ownLimits.sites", lookKey = "windwake.looksOnly"
  @ObservationIgnored private let defaults: UserDefaults
  /// Names of apps, with their bundle identifiers.
  private(set) var apps: [String: String]
  private(set) var sites: [String]
  var looksOnly: Bool { didSet { keep() } }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    apps = defaults.dictionary(forKey: Self.appsKey) as? [String: String] ?? [:]
    sites = defaults.stringArray(forKey: Self.sitesKey) ?? []
    looksOnly = defaults.bool(forKey: Self.lookKey)
  }

  func teach() { OwnLimits.shared.set(apps: apps.map { ($0.key, $0.value.isEmpty ? nil : $0.value) }, sites: sites, looksOnly: looksOnly) }
  func add(app: String) {
    apps[app] = Desktop.apps[app] ?? ""
    keep()
  }
  func remove(app: String) {
    apps[app] = nil
    keep()
  }
  /// False when that is no site.
  func add(site: String) -> Bool {
    guard let site = OwnLimits.site(site) else { return false }
    if !sites.contains(site) { sites.append(site) }
    keep()
    return true
  }
  func remove(site: String) {
    sites.removeAll { $0 == site }
    keep()
  }
  private func keep() {
    teach()
    defaults.set(apps, forKey: Self.appsKey)
    defaults.set(sites, forKey: Self.sitesKey)
    defaults.set(looksOnly, forKey: Self.lookKey)
  }
}

struct OwnLimitsSection: View {
  @Bindable private var limits = MyLimits.shared
  @State private var site = ""

  var body: some View {
    Section {
      Toggle(isOn: $limits.looksOnly) {
        Text("Only look")
        Text("Windwake opens, reads and searches, but does not type, send, save or delete.")
      }
      ForEach(limits.apps.keys.sorted(), id: \.self) { app in
        LabeledContent(app) { Button("Remove") { limits.remove(app: app) }.controlSize(.small) }
      }
      ForEach(limits.sites, id: \.self) { site in
        LabeledContent(site) { Button("Remove") { limits.remove(site: site) }.controlSize(.small) }
      }
      LabeledContent {
        HStack(spacing: 8) {
          TextField("Site", text: $site, prompt: Text("bank.example")).labelsHidden().textFieldStyle(.roundedBorder)
            .frame(width: 130).onSubmit(add)
          Button("Add", action: add).disabled(site.isEmpty)
          Menu("App…") {
            ForEach(Desktop.apps.keys.filter { !AgentPolicy.isBlocked(app: $0) }.sorted(), id: \.self) { app in
              Button(app) { limits.add(app: app) }
            }
          }
          .fixedSize()
        }
        .controlSize(.small)
      } label: {
        Text("Off limits")
        Text("Apps and sites Windwake never reads, pictures or uses.")
      }
    }
  }

  private func add() { if limits.add(site: site) { site = "" } }
}
