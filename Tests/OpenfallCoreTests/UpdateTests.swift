import CryptoKit
import Foundation

@testable import OpenfallCore

struct UpdateTests {
  func all() throws {
    versions()
    try feeds()
    try foreignFeeds()
    hosts()
    pace()
    holds()
    phases()
    problems()
    orders()
  }

  private func version(_ text: String) -> AppVersion {
    guard let version = AppVersion(text) else { fatalError("no version: \(text)") }
    return version
  }

  func versions() {
    let rising = ["0.0.1-dev", "0.0.1", "0.0.6", "0.0.10", "0.1", "0.9.9", "1.0.0-beta.1", "1.0.0-beta.2", "1.0.0-beta.10", "1.0.0", "1.0.1", "10.0"]
    for (index, text) in rising.enumerated() {
      for (other, later) in rising.enumerated() {
        expect((version(text) < version(later)) == (index < other), "\(text) < \(later)")
        expect((version(text) == version(later)) == (index == other), "\(text) == \(later)")
      }
    }
    expect(version("v1.2.3") == version("1.2.3") && version("v1.2.3").description == "1.2.3")
    expect(version("1.0") == version("1.0.0"))
    for text in ["", "1", "v", "1.", "1..2", "latest", "1.2.3/..", "1.2.3 ", "1.2.3-", "1.2.3+4", "-1.2", "1.2.3.4.5", "99999999.1"] {
      expect(AppVersion(text) == nil, text)
    }
  }

  private static let bundle = "app.openfall.desktop"
  private func content(
    version: String = "0.0.7", url: String? = nil, bundle: String = UpdateTests.bundle, items: Int = 1, size: String = "1234",
    notes: String = "Faster start\n\n  Two\u{7} fixes &amp; more  \n"
  ) -> String {
    let url = url ?? "https://github.com/NullKindLabs/windwake/releases/download/v\(version)/Windwake-\(version)-arm64.zip"
    let signature = Data(repeating: 7, count: 64).base64EncodedString()
    let item = """
      <item><title>Windwake \(version)</title><sparkle:version>\(version)</sparkle:version>
      <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <description sparkle:format="plain-text">\(notes)</description>
      <enclosure url="\(url)" length="\(size)" type="application/octet-stream" sparkle:edSignature="\(signature)"/></item>
      """.replacing("\u{7}", with: "")
    return """
      <?xml version="1.0" encoding="utf-8"?>
      <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
      <title>Windwake</title><sparkle:bundleIdentifier>\(bundle)</sparkle:bundleIdentifier>
      \(String(repeating: item, count: items))
      </channel></rss>

      """
  }
  private func signed(_ content: String, by key: Curve25519.Signing.PrivateKey) throws -> Data {
    let data = Data(content.utf8)
    let signature = try key.signature(for: data).base64EncodedString()
    return data + Data("<!-- sparkle-signatures:\nedSignature: \(signature)\nlength: \(data.count)\n-->\n".utf8)
  }
  private func problem(_ data: Data, _ key: Curve25519.Signing.PrivateKey) -> UpdateFeed.Problem? {
    do {
      _ = try UpdateFeed.read(data, key: key.publicKey.rawRepresentation, bundleID: Self.bundle)
      return nil
    } catch { return error }
  }

  func feeds() throws {
    let key = Curve25519.Signing.PrivateKey()
    let good = try signed(content(), by: key)
    let update = try UpdateFeed.read(good, key: key.publicKey.rawRepresentation, bundleID: Self.bundle)
    expect(update.version == version("0.0.7") && update.size == 1234 && update.system == version("26.0"))
    expect(update.notes == ["Faster start", "Two fixes & more"], "\(update.notes)")
    // Whatever stands behind the signature is not looked at.
    expect(problem(good + Data("<item/>".utf8), key) == nil)

    let many = (1...40).map { "Line \($0)" }.joined(separator: "\n")
    let long = try UpdateFeed.read(
      signed(content(notes: many), by: key), key: key.publicKey.rawRepresentation, bundleID: Self.bundle)
    expect(long.notes.count == 20)
  }

  func foreignFeeds() throws {
    let key = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
    let good = try signed(content(), by: key)
    expect(problem(good, other) == .signature)
    expect(problem(Data(content().utf8), key) == .signature)
    expect(problem(Data(), key) == .signature)
    var changed = good
    changed[changed.startIndex + 60] ^= 1
    expect(problem(changed, key) == .signature)
    // A second, valid looking block changes what the signature is for.
    expect(problem(good + Data("<!-- sparkle-signatures:\nedSignature: AAAA\nlength: 3\n-->".utf8), key) == .signature)
    let short = try UpdateFeed.read(good, key: key.publicKey.rawRepresentation, bundleID: Self.bundle)
    expect(short.version == version("0.0.7"))
    do {
      _ = try UpdateFeed.read(good, key: Data([1, 2, 3]), bundleID: Self.bundle)
      expect(false)
    } catch { expect(error == .signature) }

    // Signed, but not what this app may use.
    let foreign = [
      content(url: "https://github.com/NullKindLabs/windwake/releases/download/v0.0.8/Windwake-0.0.8-arm64.zip"),
      content(url: "https://github.com/somebody/windwake/releases/download/v0.0.7/Windwake-0.0.7-arm64.zip"),
      content(url: "http://github.com/NullKindLabs/windwake/releases/download/v0.0.7/Windwake-0.0.7-arm64.zip"),
      content(bundle: "app.afterquill"), content(items: 2), content(items: 0), content(size: "0"), content(size: "-5"),
      content(version: "../../x"), "<rss>", "",
    ]
    for text in foreign { expect(problem(try signed(text, by: key), key) == .content, text) }
    expect(problem(Data(repeating: 32, count: UpdateFeed.longest + 1), key) == .content)
  }

  func hosts() {
    let source = UpdateSource.official
    expect(source.feed == "https://github.com/NullKindLabs/windwake/releases/latest/download/appcast.xml")
    expect(source.feed(of: version("0.0.7")) == "https://github.com/NullKindLabs/windwake/releases/download/v0.0.7/appcast.xml")
    for good in ["https://github.com/x", "https://release-assets.githubusercontent.com/a?b=c", "https://objects.githubusercontent.com/a"] {
      expect(UpdateSource.mayFollow(URL(string: good)), good)
    }
    for bad in [
      "http://github.com/x", "https://github.com.evil.example/x", "https://evilgithub.com/x", "https://githubusercontent.com.example/x",
      "https://xgithubusercontent.com/", "file:///etc/hosts", "https://gist.github.com/x",
    ] { expect(!UpdateSource.mayFollow(URL(string: bad)), bad) }
    expect(!UpdateSource.mayFollow(nil))
  }

  func pace() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let first = start.addingTimeInterval(UpdatePace.afterStart)
    func next(_ last: Date?, _ failures: Int = 0, now: Date) -> Date {
      UpdatePace.next(last: last, failures: failures, started: start, now: now)
    }
    // Never right after the start, not even when it is long overdue.
    expect(next(nil, now: start) == first)
    expect(next(start.addingTimeInterval(-90_000), now: start) == first)
    // Started again soon after a look: that one still counts.
    expect(next(start.addingTimeInterval(-3600), now: start) == start.addingTimeInterval(UpdatePace.interval - 3600))
    // Later on, four times a day.
    let later = start.addingTimeInterval(50_000)
    expect(next(later, now: later) == later.addingTimeInterval(UpdatePace.interval))
    expect(86_400 / UpdatePace.interval == 4)
    // The clock was set back.
    expect(next(later.addingTimeInterval(86_400 * 400), now: later) == later)
    // Without an answer it is tried again sooner, then less and less often.
    let pauses = (1...8).map { next(start, $0, now: later).timeIntervalSince(later) }
    expect(pauses == [1800, 3600, 7200, 14_400, 21_600, 21_600, 21_600, 21_600], "\(pauses)")
  }

  func holds() {
    var moment = QuietMoment()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func isHere(_ seconds: Double, _ holds: Set<UpdateHold> = [], input: Double = 60) -> Bool {
      moment.isHere(holds: holds, withoutInput: input, now: start.addingTimeInterval(seconds))
    }
    expect(!isHere(0) && !isHere(2) && isHere(3))
    // Whatever begins meanwhile starts the wait anew.
    for (index, hold) in UpdateHold.allCases.enumerated() {
      let at = Double(100 * (index + 1))
      expect(!isHere(at, [hold]) && !isHere(at + 1) && !isHere(at + 3) && isHere(at + 4), "\(hold)")
      expect(!hold.text.isEmpty)
    }
    // Somebody is typing or moving the pointer, in whatever app.
    expect(!isHere(2000, input: 0.5) && !isHere(2010, input: 2.9) && isHere(2011, input: 3))
    // A clock that goes back does not count as quiet.
    expect(!isHere(50) && !isHere(52) && isHere(53))
  }

  func phases() {
    let update = AppUpdate(version: version("0.0.7"), notes: [], size: 5, system: version("26.0"))
    let quiet: [UpdatePhase] = [.unknown, .checking, .current(.now), .failed(.offline, nil)]
    for phase in quiet { expect(phase.line == nil && phase.offer == nil && !phase.mayStart && !phase.isUnderWay, "\(phase)") }
    let running: [UpdatePhase] = [
      .downloading(update), .checkingDownload(update), .waiting(update, nil), .waiting(update, .task), .restarting(update),
    ]
    for phase in running { expect(phase.line != nil && phase.offer == update && !phase.mayStart && phase.isUnderWay, "\(phase)") }
    // Every failure can be tried again.
    for phase in [UpdatePhase.available(update), .failed(.download, update), .failed(.refused, update)] {
      expect(phase.mayStart && !phase.isUnderWay && phase.line != nil, "\(phase)")
    }
    expect(UpdatePhase.available(update).line == "Windwake 0.0.7 is out")
    expect(UpdatePhase.waiting(update, .task).line == "The update waits until your task is done")
    // Only GitHub's answer makes it the newest.
    for phase in quiet + running { expect(phase.line?.contains("newest") != true && phase.line?.contains("updated") != true) }
  }

  func problems() {
    let cases: [([Int], UpdateProblem)] = [
      ([4005, 4005, 3002, 3001], .refused), ([3001], .refused), ([1000, 0], .signature), ([1001], .content), ([1002], .content),
      ([1003], .diskImage), ([1005], .translocated), ([4012], .notWritable), ([4001], .notWritable),
      ([2001, -1009], .offline), ([2001, -1005], .download), ([2001], .download), ([4005, 640], .diskFull(800)),
      ([4005], .notInstalled), ([], .notInstalled),
    ]
    for (codes, problem) in cases { expect(UpdateProblem(codes: codes, size: 100) == problem, "\(codes)") }
    let all: [UpdateProblem] = cases.map(\.1) + [.noFeed, .server, .missingInstaller]
    for problem in all { expect(problem.text.hasSuffix(".") && problem.text.count < 130, problem.text) }
  }

  func orders() {
    for text in [
      "Check for updates", "check for updates.", "Please check for updates", "Can you check for updates?", "check for a new version",
      "Check for Windwake updates", "Is Windwake up to date?", "is there a new version of wind wake", "Check for updates, please.",
      "look for updates now",
    ] { expect(UpdateOrder(text) == .check, text) }
    for text in [
      "Update Windwake", "update windwake!", "Update Wind Wake.", "Please update Windwake now", "Could you update Windwake?",
      "Update yourself", "Install the new version of Windwake", "update Openfall", "update wind-wake",
    ] { expect(UpdateOrder(text) == .install, text) }
    // Somebody else's updates, or no order at all.
    for text in [
      "update my notes", "update my notes about Windwake", "update the spreadsheet", "update", "updates", "update Slack",
      "check for updates in the App Store", "check for updates on my order", "don't update Windwake", "do not check for updates",
      "Upgrade Windwake to", "tell me when Windwake has an update", "check for updates and open Mail", "install the update",
      "install update", "write “update Windwake” in the note", "is there an update", "check the updates page", "",
      "update Windwake’s readme on GitHub", "never check for updates",
    ] { expect(UpdateOrder(text) == nil, text) }
    // Clear only while there is one.
    for text in ["install the update", "Install update.", "please install the new version"] {
      expect(UpdateOrder(text, hasOffer: true) == .install, text)
    }
    expect(UpdateOrder("update my notes", hasOffer: true) == nil)
    // Said while the bar listens, they are taken for a request and not for talk in the room.
    for text in ["Check for updates", "Update Windwake", "Is Windwake up to date?"] {
      expect(HandsFreeGate().decide(text, loudnessDB: -30, context: .followUp, language: "en") == .accept, text)
    }
  }
}
