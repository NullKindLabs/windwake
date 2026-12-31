import OpenfallCore
import SwiftUI

/// Keeps what the user taught Windwake about how they talk, and hands it to those who listen.
@MainActor @Observable final class MyWords {
  static let shared = MyWords()
  private static let wordsKey = "windwake.myWords.v1", namesKey = "windwake.myNames.v1"
  @ObservationIgnored private let defaults: UserDefaults

  var words: [OwnWords.Word] { didSet { keep() } }
  /// Names beside "Windwake", split by commas.
  var names: String { didSet { keep() } }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    words = defaults.data(forKey: Self.wordsKey).flatMap { try? JSONDecoder().decode([OwnWords.Word].self, from: $0) } ?? []
    names = defaults.string(forKey: Self.namesKey) ?? ""
    teach()
  }

  var ownNames: [String] { names.split(separator: ",").map(String.init) }

  private func teach() { OwnWords.shared.set(words, names: ownNames) }
  private func keep() {
    teach()
    defaults.set(try? JSONEncoder().encode(words), forKey: Self.wordsKey)
    defaults.set(names, forKey: Self.namesKey)
  }
}

/// Voice settings: which microphone, how to call Windwake, words of one's own, and answers aloud.
struct OwnVoiceSection: View {
  let bar: QuickBar
  @Bindable private var mine = MyWords.shared
  @AppStorage(Microphones.key) private var microphone = ""
  @AppStorage(ReadAloud.key) private var readsAloud = false
  @State private var microphones: [(id: String, name: String)] = []
  @State private var said = ""
  @State private var meant = ""

  var body: some View {
    Section {
      Picker(selection: $microphone) {
        Text("The one macOS uses").tag("")
        if !microphone.isEmpty, !microphones.contains(where: { $0.id == microphone }) {
          Text("Not connected").tag(microphone)
        }
        ForEach(microphones, id: \.id) { Text($0.name).tag($0.id) }
      } label: {
        Text("Microphone")
      }
      .onChange(of: microphone) { bar.mic.changeInput() }
      .task { microphones = Microphones.all }
      Toggle(isOn: $readsAloud) {
        Text("Read answers aloud")
        Text("Only what you asked for by voice. Say something or “stop”, and it is quiet.")
      }
      .onChange(of: readsAloud) { if !readsAloud { ReadAloud.shared.stop() } }
      LabeledContent {
        TextField("Other names", text: $mine.names, prompt: Text("Computer, Jarvis"))
          .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 200)
      } label: {
        Text("Other names for Windwake")
        Text(namesDetail)
      }
    }
    Section {
      ForEach($mine.words) { $word in
        HStack(spacing: 8) {
          TextField("Said", text: $word.said).labelsHidden()
          Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel("means")
          TextField("Meant", text: $word.meant).labelsHidden()
          Button("Remove", systemImage: "minus.circle") { mine.words.removeAll { $0.id == word.id } }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
      }
      HStack(spacing: 8) {
        TextField("When I say", text: $said, prompt: Text("When I say…")).labelsHidden()
        Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
        TextField("I mean", text: $meant, prompt: Text("I mean…")).labelsHidden().onSubmit(add)
        Button("Add", action: add).disabled(said.isEmpty || meant.isEmpty)
      }
    } header: {
      Text("My words")
    } footer: {
      Text("For names that are often misheard, and short words for long ones, such as “my work mail”. Stays on this Mac.")
        .foregroundStyle(.secondary)
    }
  }

  private var namesDetail: String {
    let names = mine.ownNames.compactMap(OwnWords.name)
    if names.isEmpty { return mine.names.isEmpty ? "“Hey …” with one of them works like “Hey Windwake”." : "Use letters and numbers only." }
    return "Say " + names.map { "“Hey \($0)”" }.joined(separator: " or ") + "."
  }

  private func add() {
    guard !said.isEmpty, !meant.isEmpty else { return }
    mine.words.append(.init(said: said, meant: meant))
    (said, meant) = ("", "")
  }
}
