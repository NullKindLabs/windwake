import Foundation

/// Tells from the words of a phrase that nothing more is being said. Loudness alone cannot: with a
/// fan, music or other people in the room it never gets quiet.
public struct SteadyWords: Sendable {
  public private(set) var id: UUID?
  private var words: [Substring] = []
  private var text = ""
  /// Where in the phrase the last new word came.
  private var changedAt: Double?

  public init(id: UUID? = nil) { self.id = id }

  public var hasWords: Bool { !words.isEmpty }

  /// Returns true for new words. Another comma or capital letter is no new word.
  public mutating func note(_ text: String, at seconds: Double) -> Bool {
    let words = text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }
    guard !words.isEmpty, words != self.words else { return false }
    (self.words, self.text, changedAt) = (words, text, seconds)
    return true
  }

  public func seconds(at now: Double) -> Double { changedAt.map { max(0, now - $0) } ?? 0 }

  /// The time without a new word that ends the phrase. A request that sounds complete is taken as
  /// that; "open the" waits for the rest. While someone is as loud as before, their words may only be late.
  public func limit(soundsLikeSpeaker: Bool) -> Double {
    let limit: Double
    switch SpokenRequest.judge(text) {
    case .complete: limit = 0.9
    case .maybeUnfinished: limit = 1.6
    case .unfinished, .nothing: limit = 2.6
    }
    return soundsLikeSpeaker ? max(2, limit) : limit
  }
}
