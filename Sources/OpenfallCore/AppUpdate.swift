import CryptoKit
import Foundation

/// A version as the releases are named: 1.2.3, or 1.2.3-beta.1 before it.
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
  public let description: String
  private let numbers: [Int]
  private let early: [String]

  public init?(_ text: String) {
    let plain = text.hasPrefix("v") ? String(text.dropFirst()) : text
    guard let match = plain.wholeMatch(of: /(\d{1,6}(?:\.\d{1,6}){1,3})(?:-([0-9A-Za-z.\-]{1,40}))?/) else { return nil }
    description = plain
    numbers = match.1.split(separator: ".").compactMap { Int($0) }
    early = match.2.map { $0.split(separator: ".").map(String.init) } ?? []
  }

  private func compared(to other: AppVersion) -> ComparisonResult {
    for index in 0..<max(numbers.count, other.numbers.count) {
      let left = index < numbers.count ? numbers[index] : 0
      let right = index < other.numbers.count ? other.numbers[index] : 0
      if left != right { return left < right ? .orderedAscending : .orderedDescending }
    }
    // 1.2.3-beta.1 comes before 1.2.3.
    if early.isEmpty || other.early.isEmpty {
      if early.isEmpty == other.early.isEmpty { return .orderedSame }
      return early.isEmpty ? .orderedDescending : .orderedAscending
    }
    let left = early.joined(separator: "."), right = other.early.joined(separator: ".")
    return left.compare(right, options: [.numeric, .caseInsensitive])
  }
  public static func < (left: AppVersion, right: AppVersion) -> Bool { left.compared(to: right) == .orderedAscending }
  public static func == (left: AppVersion, right: AppVersion) -> Bool { left.compared(to: right) == .orderedSame }
}

/// Where releases come from. Everything else is derived from the one address, so nothing in a feed can
/// point anywhere else.
public struct UpdateSource: Sendable {
  public static let official = UpdateSource(root: "https://github.com/NullKindLabs/windwake/releases")
  public let root: String
  public init(root: String) { self.root = root }

  public var feed: String { root + "/latest/download/appcast.xml" }
  public var page: String { root + "/latest" }
  public func feed(of version: AppVersion) -> String { "\(root)/download/v\(version)/appcast.xml" }
  public func archive(of version: AppVersion) -> String { "\(root)/download/v\(version)/Windwake-\(version)-arm64.zip" }

  /// GitHub passes a download on to a host of its own. A request goes to no other place.
  public static func mayFollow(_ url: URL?) -> Bool {
    guard let url, url.scheme == "https", let host = url.host()?.lowercased() else { return false }
    return host == "github.com" || host.hasSuffix(".githubusercontent.com")
  }
}

/// A release that is offered.
public struct AppUpdate: Equatable, Sendable {
  public let version: AppVersion
  /// What is new, one thing a line.
  public let notes: [String]
  /// Of the download, in bytes.
  public let size: Int64
  /// The macOS it needs.
  public let system: AppVersion

  public init(version: AppVersion, notes: [String], size: Int64, system: AppVersion) {
    (self.version, self.notes, self.size, self.system) = (version, notes, size, system)
  }
}

/// The signed list that comes with a release. Nothing in it is looked at before its signature is right.
public enum UpdateFeed {
  public enum Problem: Error { case signature, content }
  public static let longest = 256 * 1024

  /// `key` is the public half of the pair the releases are signed with.
  public static func read(
    _ data: Data, key: Data, bundleID: String, source: UpdateSource = .official
  ) throws(Problem) -> AppUpdate {
    guard data.count <= longest else { throw .content }
    let content = try signed(data, key: key)
    let reader = FeedReader()
    let parser = XMLParser(data: content)
    parser.delegate = reader
    // Exactly one release is in it, and it is for this app.
    guard parser.parse(), reader.items == 1, reader.values["sparkle:bundleIdentifier"] == bundleID,
      let version = AppVersion(reader.values["sparkle:shortVersionString"] ?? ""),
      let system = AppVersion(reader.values["sparkle:minimumSystemVersion"] ?? ""),
      let size = Int64(reader.archive["length"] ?? ""), size > 0,
      reader.archive["url"] == source.archive(of: version),
      Data(base64Encoded: reader.archive["sparkle:edSignature"] ?? "")?.count == 64
    else { throw .content }
    return AppUpdate(version: version, notes: notes(reader.values["description"] ?? ""), size: size, system: system)
  }

  /// The part that is signed. The signature stands in a comment behind it, the way Sparkle does it.
  static func signed(_ data: Data, key: Data) throws(Problem) -> Data {
    guard let mark = data.range(of: Data("<!-- sparkle-signatures:\n".utf8), options: .backwards) else { throw .signature }
    let content = Data(data[data.startIndex..<mark.lowerBound])
    var fields: [Substring: String] = [:]
    for line in String(decoding: data[mark.upperBound...], as: UTF8.self).split(separator: "\n") {
      let parts = line.split(separator: ":", maxSplits: 1)
      if parts.count == 2 { fields[parts[0]] = parts[1].trimmingCharacters(in: .whitespaces) }
    }
    guard let signature = Data(base64Encoded: fields["edSignature"] ?? ""), fields["length"] == "\(content.count)",
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key), key.isValidSignature(signature, for: content)
    else { throw .signature }
    return content
  }

  private static func notes(_ text: String) -> [String] {
    let lines = text.split(whereSeparator: \.isNewline).map { line in
      String(String.UnicodeScalarView(line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        .trimmingCharacters(in: .whitespaces)
    }
    return lines.filter { !$0.isEmpty }.prefix(20).map { String($0.prefix(200)) }
  }
}

private final class FeedReader: NSObject, XMLParserDelegate {
  var values: [String: String] = [:]
  var archive: [String: String] = [:]
  var items = 0
  private var text = ""

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String]
  ) {
    text = ""
    if name == "item" { items += 1 }
    if name == "enclosure" { archive = attributes }
  }
  func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    values[name] = text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
