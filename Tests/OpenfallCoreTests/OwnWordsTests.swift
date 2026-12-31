import Foundation
@testable import OpenfallCore

/// Words, names and languages of the user's own, and the voice that reads answers.
struct OwnWordsTests {
  func all() {
    words()
    names()
    hindi()
    echo()
    speed()
  }

  private func taught(_ words: [(String, String)], names: [String] = []) -> OwnWords {
    let own = OwnWords()
    own.set(words.map { .init(said: $0.0, meant: $0.1) }, names: names)
    return own
  }

  private func words() {
    let none = OwnWords()
    expect(none.applied(to: "open Notes") == "open Notes", "nothing taught changes nothing")
    expect(none.vocabulary.isEmpty && none.command(in: "hey computer open Notes") == nil, "nothing taught, nothing expected")

    let own = taught([
      ("Jon Smit", "John Smith"), ("my work", "Acme"), ("my work mail", "me@example.com"),
      ("cat", "concatenate"), ("c++", "C plus plus"), ("", "x"), ("12", "x"), ("empty", " "),
    ])
    expect(own.applied(to: "Message jon  smit now") == "Message John Smith now", "said in any case and spacing")
    expect(own.applied(to: "write to my work mail") == "write to me@example.com", "the longest wins")
    expect(own.applied(to: "open my work, please") == "open Acme, please", "marks stay")
    expect(own.applied(to: "category") == "category", "only whole words")
    expect(own.applied(to: "learn C++ today") == "learn C plus plus today", "signs are words, not a pattern")
    expect(own.applied(to: "12 empty") == "12 empty", "what cannot be used is left out")
    expect(own.vocabulary.contains("John Smith"), "recognizers are told what to expect")

    let circle = taught([("a", "b"), ("b", "a")])
    expect(circle.applied(to: "a b") == "b a", "what was put in is not looked at again")
    expect(taught([("नमस्ते", "hello")]).applied(to: "नमस्ते दुनिया") == "hello दुनिया", "in any script")
    own.set([])
    expect(own.applied(to: "my work") == "my work", "forgotten at once")
  }

  private func names() {
    let own = taught([], names: ["Jarvis", " hey  my friend ", "x", "a/b", "Computer"])
    expect(own.command(in: "Hey Jarvis, open Notes") == "open Notes", "a name of one's own")
    expect(own.command(in: "okay my friend what is on my screen?") == "what is on my screen?", "two words")
    expect(own.command(in: "hey jarvis") == "", "only the name")
    expect(own.command(in: "Jarvis open Notes") == nil, "never without a greeting")
    expect(own.command(in: "hey computers are slow") == nil, "the whole name")
    expect(own.command(in: "say hey Jarvis") == nil, "only at the start")
    expect(OwnWords.name("x") == nil && OwnWords.name("a/b") == nil && OwnWords.name("Hey Computer") == "Computer", "what may be a name")

    OwnWords.shared.set([], names: ["Computer"])
    expect(WakePhrase.command(in: "Hey computer, open Notes") == "open Notes", "listened for like Windwake")
    expect(WakePhrase.command(in: "Hey Windwake, open Notes") == "open Notes", "Windwake stays")
    OwnWords.shared.set([])
    expect(WakePhrase.command(in: "Hey computer, open Notes") == nil, "and no longer")
  }

  private func hindi() {
    for (said, order) in [
      ("Notes kholo", "open Notes"), ("Google Chrome khol do", "open Google Chrome"), ("Notes ko kholo", "open Notes"),
      ("kholo Notes.", "open Notes"), ("Notes band karo", "close Notes"), ("Notes खोलो", "open Notes"),
      ("Notes बंद कर दो।", "close Notes"),
    ] { expect(HindiOrders.english(said) == order, "\(said) is \(order), not \(HindiOrders.english(said))") }
    for said in [
      "open Notes", "kholo", "Notes kholo aur likho hello", "Notes mat kholo", "Notes band mat karo",
      "write kholo in my note for Asha now please", "close the band",
    ] { expect(HindiOrders.english(said) == said, "\(said) stays") }
    expect(
      BarRoute.route("Notes kholo", installedApps: ["Notes"]) == BarRoute.route("open Notes", installedApps: ["Notes"]),
      "done as fast as in English")
  }

  private func echo() {
    let voice = OwnVoice(reading: "Your next meeting is at three with the design team. Nothing else today.")
    expect(voice.isEcho("your next meeting is at"), "its own words")
    expect(voice.isEcho("next meeting is at free with the design"), "misheard a little")
    expect(voice.isEcho("  "), "nothing is no request")
    expect(!voice.isEcho("open Notes"), "the user's words")
    expect(!voice.isEcho("open the design"), "a short request with one of its words")
    expect(!voice.isEcho("what about tomorrow morning at nine then"), "a question back")
  }

  /// It runs on every word heard.
  private func speed() {
    let own = taught((0..<300).map { ("word number\($0)x", "meaning \($0)") }, names: ["Jarvis"])
    let clock = ContinuousClock()
    let sentence = "open the browser and look for word number250x in my mail from last week please"
    let time = clock.measure {
      for _ in 0..<200 {
        _ = own.applied(to: sentence)
        _ = own.command(in: sentence)
        _ = HindiOrders.english(sentence)
      }
    }
    expect(own.applied(to: sentence).contains("meaning 250"), "found among many")
    expect(time / 200 < .milliseconds(2), "a word costs nothing: \(time / 200)")
  }
}
