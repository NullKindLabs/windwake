import OpenfallCore
import SwiftUI

/// The address of the user's own server, with the usual ones to pick from.
struct OwnServerRow: View {
  let providers: ProviderController
  @State private var typed = ""
  @State private var problem: String?

  var body: some View {
    LabeledContent {
      HStack(spacing: 6) {
        TextField("Address", text: $typed, prompt: Text("https://…"))
          .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 200)
          .onSubmit(use)
        Menu {
          ForEach(OwnServer.usual, id: \.address) { server in
            Button(server.name) {
              typed = server.address
              use()
            }
          }
        } label: {
          Image(systemName: "chevron.up.chevron.down")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Ollama, LM Studio or llama.cpp on this Mac")
        .accessibilityLabel("Usual addresses")
        if typed != providers.ownServer { Button("Use", action: use) }
      }
    } label: {
      Text("Address")
      Text(problem ?? "Any server that speaks Chat Completions, on this Mac or behind https.")
        .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Look.amber))
    }
    .onAppear { typed = providers.ownServer }
  }

  private func use() {
    problem = providers.setOwnServer(typed)
    if problem == nil { typed = providers.ownServer }
  }
}

extension Provider {
  /// One line under the name of the chosen provider.
  var summary: String {
    switch self {
    case .go: "Uses your OpenCode Go plan."
    case .console: "Each request uses paid credits."
    case .chatGPT: "Optional ChatGPT plan usage via browser sign-in."
    case .own: "Ollama, LM Studio, or a server you have the address of."
    default: "Each request is paid for with your \(keyName)."
    }
  }

  var advice: String {
    switch self {
    case .go: "Go is designed for coding workflows. Check your plan’s balance fallback setting."
    case .console: "Console requests use paid credits."
    case .chatGPT: "Optional ChatGPT plan usage via Sign in with ChatGPT."
    case .own: "What Windwake reads of a task goes to this address only. Its cost is not counted below."
    default: "What Windwake reads of a task goes to \(shortName), under the terms of your account there."
    }
  }
}
