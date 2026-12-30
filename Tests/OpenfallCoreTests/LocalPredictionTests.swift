import Foundation
@testable import OpenfallCore

struct LocalPredictionTests {
  private let apps = [
    "Brave Browser": "com.brave.Browser", "Notes": "com.apple.Notes",
    "Calculator": "com.apple.calculator",
  ]
  private let sites = SiteBook([
    KnownSite(url: URL(string: "https://ci.example.test/board")!, title: "CI Dashboard", visits: 40)
  ])
  private let id = UUID()
  private var context: LocalPrediction.Context { .init(apps: apps, namesRevision: 1) }
  private var names: SpokenNames {
    SpokenNames(apps: Array(apps.keys), browsers: ["Brave Browser"], sites: sites)
  }

  func all() {
    waitsForStableWords()
    reusesWhatWasRead()
    readsTheSameAsAFreshReading()
    keepsFreeTextExact()
    dropsOtherWords()
    dropsCorrections()
    dropsAnotherContext()
    routesOnlyTheSameWords()
    forgetsPhrases()
  }

  private func hearing(
    _ words: String, steady: Double = 0.2, quiet: Double = 0, isLast: Bool = false, id: UUID? = nil
  ) -> LocalPrediction.Hearing {
    .init(
      utteranceID: id ?? self.id, words: words, steadySeconds: steady, quietSeconds: quiet,
      isLast: isLast)
  }

  @discardableResult
  private func follow(
    _ predictor: inout LocalPredictor, _ hearing: LocalPrediction.Hearing,
    scene: SpokenScene = SpokenScene()
  ) -> Bool {
    predictor.follow(
      hearing, steps: SpokenSteps(hearing.words, names: names, scene: scene),
      corrected: SpokenSteps.corrected(hearing.words, names: names, scene: scene),
      scene: scene, context: context, sites: sites)
  }

  private func predictor(_ words: String, scene: SpokenScene = SpokenScene()) -> LocalPredictor {
    var result = LocalPredictor()
    follow(&result, hearing(words), scene: scene)
    return result
  }

  private func reads(_ predictor: LocalPredictor, _ text: String) -> Bool {
    predictor.reading(of: text, scene: SpokenScene(), context: context) != nil
  }

  func waitsForStableWords() {
    var predictor = LocalPredictor()
    expect(!follow(&predictor, hearing("open Notes", steady: 0)))
    expect(!follow(&predictor, hearing("open Notes", steady: 0.1, quiet: 0.2)))
    expect(predictor.prepared == nil)
    expect(follow(&predictor, hearing("open Notes", steady: 0.15)))
    // What is prepared stays while the same words are told again.
    expect(follow(&predictor, hearing("open Notes", steady: 0)))
    var quiet = LocalPredictor()
    expect(follow(&quiet, hearing("open Notes", steady: 0, quiet: 0.3)))
    var last = LocalPredictor()
    expect(follow(&last, hearing("open Notes", steady: 0, isLast: true)))
    // It is about to go on.
    var open = LocalPredictor()
    expect(!follow(&open, hearing("open Notes and then", steady: 1)))
    expect(!follow(&open, hearing("  ", steady: 1)))
  }

  func reusesWhatWasRead() {
    let ready = predictor("open brave browser and then go to wikipedia")
    expect(reads(ready, "open brave browser and then go to wikipedia"))
    // Whisper writes capitals and a full stop where the live words have none.
    expect(reads(ready, " Open Brave Browser and then go to Wikipedia. "))
    // A comma inside may part the words in another way.
    expect(!reads(ready, "Open Brave Browser, and then go to Wikipedia."))
    expect(ready.prepared?.steps.items.count == 2)
  }

  /// Whatever is given back must be what the final text would have been read as.
  func readsTheSameAsAFreshReading() {
    let live = [
      "open notes", "open notes and then calculator", "go to wikipedia", "open my ci dashboard",
      "open brave and search for cats", "what is the weather", "open notes actually open calculator",
    ]
    let endings: [(String) -> String] = [
      { $0 }, { $0 + "." }, { $0.capitalized }, { $0.uppercased() + "!" }, { $0 + "?" },
      { $0 + " please" }, { $0.replacingOccurrences(of: " and", with: ", and") },
    ]
    for words in live {
      let ready = predictor(words)
      expect(ready.prepared != nil, words)
      for ending in endings {
        let final = ending(words)
        let fresh = SpokenSteps(final, names: names)
        if let reading = ready.reading(of: final, scene: SpokenScene(), context: context) {
          expect(
            reading.steps.items.map(\.step) == fresh.items.map(\.step)
              && reading.steps.rest == fresh.rest && reading.steps.scene == fresh.scene
              && reading.steps.isRevised == fresh.isRevised
              && reading.steps.isOpenEnded == fresh.isOpenEnded, final)
        }
        if let route = ready.route(of: final, apps: apps, sites: { sites }) {
          expect(
            route == BarRoute.route(final, installedApps: Array(apps.keys), sites: sites), final)
        }
      }
    }
  }

  func keepsFreeTextExact() {
    let search = predictor("search for black holes")
    expect(reads(search, "search for black holes"))
    expect(!reads(search, "Search for Black Holes."))
    let question = predictor("open notes and tell me a joke")
    expect(reads(question, "open notes and tell me a joke"))
    expect(!reads(question, "Open Notes and tell me a joke."))
  }

  func dropsOtherWords() {
    var predictor = predictor("open notes")
    expect(!reads(predictor, "open calculator"))
    expect(!reads(predictor, "open notes and calculator"))
    expect(!reads(predictor, "open"))
    expect(!reads(predictor, ""))
    // New words void the old reading before they are stable themselves.
    expect(!follow(&predictor, hearing("open notes and calculator", steady: 0)))
    expect(!reads(predictor, "open notes"))
  }

  func dropsCorrections() {
    var predictor = predictor("open notes")
    expect(!follow(&predictor, hearing("open notes actually", steady: 1)))
    expect(!reads(predictor, "open notes"))
    expect(!follow(&predictor, hearing("don't open notes", steady: 1)))
    expect(follow(&predictor, hearing("open notes actually open calculator", steady: 1)))
    let reading = predictor.reading(
      of: "open notes actually open calculator", scene: SpokenScene(), context: context)
    expect(reading?.steps.isRevised == true)
    expect(reading?.corrected?.items.map(\.step) == [.open("Calculator")])
    expect(!reads(predictor, "open notes"))
  }

  func dropsAnotherContext() {
    let ready = predictor("open notes")
    let other = SpokenScene(browser: "Brave Browser")
    expect(ready.reading(of: "open notes", scene: other, context: context) == nil)
    var fewer = apps
    fewer["Notes"] = nil
    for changed in [
      LocalPrediction.Context(apps: fewer, namesRevision: 1), .init(apps: apps, namesRevision: 2),
    ] {
      expect(ready.reading(of: "open notes", scene: SpokenScene(), context: changed) == nil)
    }
    expect(ready.route(of: "open notes", apps: fewer, sites: { sites }) == nil)
    // Another place the phrase begins in is prepared anew.
    var again = ready
    expect(follow(&again, hearing("open notes"), scene: other))
    expect(again.prepared?.scene == other)
  }

  func routesOnlyTheSameWords() {
    let notes = predictor("open notes")
    expect(notes.route(of: "open notes", apps: apps, sites: { sites }) == .open("Notes"))
    expect(notes.route(of: "Open Notes.", apps: apps, sites: { sites }) == nil)
    let board = predictor("open my ci dashboard")
    guard case .site? = board.route(of: "open my ci dashboard", apps: apps, sites: { sites }) else {
      return expect(false, "the user's own site")
    }
    // As many sites as before, but not the same ones.
    let moved = SiteBook([
      KnownSite(url: URL(string: "https://new.example.test/")!, title: "CI Dashboard", visits: 40)
    ])
    expect(board.route(of: "open my ci dashboard", apps: apps, sites: { moved }) == nil)
  }

  func forgetsPhrases() {
    var predictor = predictor("open notes")
    predictor.invalidate(UUID())
    expect(predictor.prepared != nil)
    predictor.invalidate(id)
    expect(predictor.prepared == nil)
    follow(&predictor, hearing("open notes"))
    expect(follow(&predictor, hearing("open notes", id: UUID())))
    expect(predictor.prepared?.utteranceID != id)
    predictor.invalidate()
    expect(predictor.prepared == nil)
  }
}
