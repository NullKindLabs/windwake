import Foundation
import OpenfallCore

/// A cached catalog of regular, locally installed apps and the fixed built-ins.
enum InstalledApps {
  struct Entry: Sendable, Equatable {
    let name: String
    let bundleID: String
    let url: URL
    let container: URL
    /// What else it is called: its other bundle name, and the name of its file, which Finder and the
    /// Dock show.
    let aliases: [String]
  }

  struct Catalog: Sendable {
    let entries: [String: Entry]
    let apps: [String: String]
  }

  private struct Candidate {
    let entry: Entry
    let priority: Int
  }

  static let builtinBundleIDs: [String: String] = [
    "Safari": "com.apple.Safari",
    "Notes": "com.apple.Notes",
    "TextEdit": "com.apple.TextEdit",
    "Finder": "com.apple.finder",
    "Calculator": "com.apple.calculator",
  ]

  private static let lock = NSLock()
  nonisolated(unsafe) private static var current: (catalog: Catalog, dates: [Date])?

  static var catalog: Catalog {
    lock.withLock {
      if let current { return current.catalog }
      let dates = folderDates()
      let catalog = discover()
      current = (catalog, dates)
      return catalog
    }
  }
  static var apps: [String: String] { catalog.apps }

  /// Reads the folders again when an app was added, removed or renamed since. True when it did.
  @discardableResult static func refresh() -> Bool {
    lock.withLock {
      let dates = folderDates()
      guard current?.dates != dates else { return false }
      current = (discover(), dates)
      return true
    }
  }
  private static func folderDates() -> [Date] {
    searchRoots.flatMap(containers).map {
      (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        ?? .distantPast
    }
  }

  private static let openfallBundleID = "app.openfall.desktop"
  private static let selfNames = ["Openfall", "Windwake"]

  // System apps outrank admin-writable /Applications, which outranks user Applications.
  private static let searchRoots: [URL] = {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [
      URL(fileURLWithPath: "/System/Applications", isDirectory: true),
      URL(fileURLWithPath: "/Applications", isDirectory: true),
      home.appendingPathComponent("Applications", isDirectory: true),
    ]
  }()

  /// A root and the folders right in it: "Utilities", "Chrome Apps", "Adobe Photoshop 2026".
  private static func containers(in root: URL) -> [URL] {
    let items =
      (try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    let folders = items.filter { $0.pathExtension.lowercased() != "app" && isRealDirectory($0) }
    return [root] + folders.sorted { $0.path < $1.path }.prefix(100)
  }

  /// Rechecks the exact cached URL and bundle ID immediately before launching it.
  static func revalidatedURL(for entry: Entry) throws -> URL {
    let url = entry.url.standardizedFileURL
    guard let current = inspectApp(at: url, in: entry.container), current == entry else {
      throw Problem("\(entry.name) changed or is unavailable. Preview it again.")
    }
    return url
  }

  private static func discover() -> Catalog {
    var candidates: [Candidate] = []
    for (priority, root) in searchRoots.enumerated() {
      for container in containers(in: root) {
        guard isRealDirectory(container),
          let items = try? FileManager.default.contentsOfDirectory(
            at: container, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { continue }
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
          guard item.lastPathComponent.lowercased().hasSuffix(".app") else { continue }
          if let entry = inspectApp(at: item, in: container) {
            candidates.append(Candidate(entry: entry, priority: priority))
          }
        }
      }
    }

    let reservedNames = Set(builtinBundleIDs.keys.map { normalized($0) })
    let reservedIDs = Set(builtinBundleIDs.values.map { normalized($0) })
    candidates.removeAll {
      reservedNames.contains(normalized($0.entry.name))
        || reservedIDs.contains(normalized($0.entry.bundleID))
    }

    // Lower-trust containers must not shadow a higher-trust app. Equal-trust collisions are ambiguous.
    func winner(in group: [Candidate]) -> Entry? {
      guard let priority = group.map({ $0.priority }).min() else { return nil }
      let best = group.filter { $0.priority == priority }
      return best.count == 1 ? best[0].entry : nil
    }
    let byName = Dictionary(grouping: candidates, by: { normalized($0.entry.name) })
    let byID = Dictionary(grouping: candidates, by: { normalized($0.entry.bundleID) })
    let nameWinners = byName.compactMapValues { winner(in: $0) }
    let idWinners = byID.compactMapValues { winner(in: $0) }

    var entries: [String: Entry] = [:]
    for candidate in candidates {
      let entry = candidate.entry
      guard nameWinners[normalized(entry.name)] == entry,
        idWinners[normalized(entry.bundleID)] == entry
      else { continue }
      entries[entry.name] = entry
    }

    var apps = builtinBundleIDs
    for entry in entries.values {
      apps[entry.name] = entry.bundleID
    }
    AppNames.register(
      aliases: entries.mapValues(\.aliases),
      blocked: Set(
        entries.values.filter { entry in
          AgentPolicy.isBlocked(bundleID: entry.bundleID)
            || entry.aliases.contains(where: AgentPolicy.isBlocked(app:))
        }.map(\.name)))
    return Catalog(entries: entries, apps: apps)
  }

  private static func inspectApp(at url: URL, in container: URL) -> Entry? {
    let url = url.standardizedFileURL
    let container = container.standardizedFileURL
    guard isAllowedContainer(container),
      isRealDirectory(container),
      url.deletingLastPathComponent().path == container.path,
      url.pathExtension.lowercased() == "app",
      fileType(url) == .typeDirectory,
      noSymlinksInPath(url),
      let info = infoPlist(at: url),
      let bundleID = bundleID(from: info),
      let name = canonicalName(for: url, info: info),
      isRegularApp(info),
      !isBackgroundAgent(info),
      !isOpenfall(url: url, name: name, bundleID: bundleID),
      hasExecutable(at: url, info: info)
    else { return nil }
    return Entry(
      name: name, bundleID: bundleID, url: url, container: container,
      aliases: aliases(of: name, for: url, info: info))
  }

  private static func isAllowedContainer(_ container: URL) -> Bool {
    let container = container.standardizedFileURL
    return searchRoots.map(\.standardizedFileURL.path).contains {
      $0 == container.path || $0 == container.deletingLastPathComponent().path
    }
  }

  private static func isRealDirectory(_ url: URL) -> Bool {
    fileType(url) == .typeDirectory && noSymlinksInPath(url)
  }

  private static func noSymlinksInPath(_ url: URL) -> Bool {
    let standard = url.standardizedFileURL
    return standard.path == standard.resolvingSymlinksInPath().standardizedFileURL.path
  }

  private static func fileType(_ url: URL) -> FileAttributeType? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
      return nil
    }
    return attributes[.type] as? FileAttributeType
  }

  private static func infoPlist(at appURL: URL) -> [String: Any]? {
    let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
    guard isRealDirectory(contents) else { return nil }
    let plistURL = contents.appendingPathComponent("Info.plist", isDirectory: false)
    guard fileType(plistURL) == .typeRegular,
      let data = try? Data(contentsOf: plistURL),
      !data.isEmpty, data.count <= 4 * 1024 * 1024,
      let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
      let info = plist as? [String: Any]
    else { return nil }
    return info
  }

  private static func isRegularApp(_ info: [String: Any]) -> Bool {
    (info["CFBundlePackageType"] as? String)?.uppercased() == "APPL"
  }

  private static func isBackgroundAgent(_ info: [String: Any]) -> Bool {
    // An app that lives in the menu bar can still be opened by name.
    truthy(info["LSBackgroundOnly"])
  }

  private static func truthy(_ value: Any?) -> Bool {
    if let string = value as? String {
      switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "1", "true", "yes": return true
      default: return false
      }
    }
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    return false
  }

  private static func bundleID(from info: [String: Any]) -> String? {
    guard let raw = info["CFBundleIdentifier"] as? String else { return nil }
    let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard id == raw, !id.isEmpty, id.count <= 255,
      !id.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0)
          || CharacterSet.controlCharacters.contains($0)
      })
    else { return nil }
    return id
  }

  private static func canonicalName(for url: URL, info: [String: Any]) -> String? {
    for key in ["CFBundleDisplayName", "CFBundleName"] {
      guard let raw = info[key] as? String else { continue }
      let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if isValidName(candidate) { return candidate }
    }
    let fallback =
      url.deletingPathExtension().lastPathComponent
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return isValidName(fallback) ? fallback : nil
  }

  private static func aliases(of name: String, for url: URL, info: [String: Any]) -> [String] {
    var result: [String] = []
    let file = url.deletingPathExtension().lastPathComponent
    for raw in [file, info["CFBundleDisplayName"] as? String, info["CFBundleName"] as? String] {
      guard let other = raw?.trimmingCharacters(in: .whitespacesAndNewlines), isValidName(other),
        other != name, !result.contains(other)
      else { continue }
      result.append(other)
    }
    return result
  }

  private static func isValidName(_ name: String) -> Bool {
    !name.isEmpty && name.count <= 120
      && !name.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
      })
  }

  static func isOpenfall(url: URL, name: String, bundleID: String) -> Bool {
    let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let bundleName = url.deletingPathExtension().lastPathComponent
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedID.caseInsensitiveCompare(openfallBundleID) == .orderedSame
      || selfNames.contains {
        trimmedName.caseInsensitiveCompare($0) == .orderedSame
          || bundleName.caseInsensitiveCompare($0) == .orderedSame
      }
  }

  private static func hasExecutable(at appURL: URL, info: [String: Any]) -> Bool {
    guard let raw = info["CFBundleExecutable"] as? String else { return false }
    let executable = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard executable == raw, !executable.isEmpty,
      executable != ".", executable != "..",
      !executable.contains("/"), !executable.contains("\\"),
      !executable.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return false }
    let macos =
      appURL
      .appendingPathComponent("Contents", isDirectory: true)
      .appendingPathComponent("MacOS", isDirectory: true)
    guard isRealDirectory(macos) else { return false }
    let executableURL = macos.appendingPathComponent(executable, isDirectory: false)
    return fileType(executableURL) == .typeRegular
      && FileManager.default.isExecutableFile(atPath: executableURL.path)
  }

  private static func normalized(_ value: String) -> String {
    value.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    )
  }
}
