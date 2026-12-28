import AppKit
import ApplicationServices
import OpenfallCore

/// Knows what the user means by "this". It notes where the pointer was when the word was said or typed
/// and reads that one place while they go on speaking, so that a task never waits for it. Without such a
/// word it does nothing at all.
@MainActor final class Finger {
  struct Found: Sendable {
    let pointed: Pointed
    let pid: pid_t
    let rect: CGRect?
  }
  /// In Accessibility coordinates, and how long ago the pointer had come there.
  private struct Spot {
    let point: CGPoint
    let rested: Double
  }
  /// A pointer that has lain still for longer was left there, and points at nothing.
  private static let longestRest = 12.0

  private var opening: Spot?
  private var seen = 0
  private var reading: Task<Found?, Never>?
  /// Where to look, the pointer first. Empty when it was only left lying.
  private var places: [CGPoint] = []
  private(set) var found: Found?
  /// The task that runs has asked, so an older "this" in its request is known already.
  private var wasAsked = false

  /// The bar opens. The pointer may go to it before the first word.
  func begin() {
    forget()
    opening = Self.now()
  }

  func forget() {
    reading?.cancel()
    (opening, reading, places, found, seen, wasAsked) = (nil, nil, [], nil, 0, false)
  }

  /// The words so far. Each new "this" counts from where the pointer is then.
  func heard(_ text: String) {
    let count = Pointed.count(in: text)
    defer { seen = count }
    guard count > seen else { return }
    look(at: Self.now())
  }

  /// The app the pointer is on, once that is known.
  var app: NSRunningApplication? { found.flatMap { NSRunningApplication(processIdentifier: $0.pid) } }

  /// A new request begins; what was said for it is known already.
  func taskBegins() { wasAsked = false }

  /// What the user points at. Mostly read long ago; never waits for more than a moment.
  func read(_ request: String) async -> Pointed? {
    if reading == nil {
      guard !wasAsked, Pointed.isMeant(by: request) else { return nil }
      look(at: Self.now())
    }
    wasAsked = true
    guard let reading else { return nil }
    let places = places
    defer { (self.reading, seen) = (nil, 0) }
    var it = await Self.within(.milliseconds(450)) { await reading.value }
    // An app such as a browser may have had nothing to tell until the task woke it.
    if it?.pointed.name.isEmpty ?? true, it?.pointed.selected.isEmpty ?? true {
      let again = Task.detached(priority: .userInitiated) { PointedReader.read(places, own: getpid()) }
      it = await Self.within(.milliseconds(450)) { await again.value } ?? it
      again.cancel()
    }
    found = it
    if let rect = it?.rect { Marks.shared.flash(rect) }
    return it?.pointed
  }

  private func look(at spot: Spot) {
    reading?.cancel()
    let isPointing = spot.rested < Self.longestRest || opening.map { $0.rested < Self.longestRest } == true
    // The bar and the window of Windwake lie over what was meant.
    places = isPointing ? [spot, opening].compactMap { $0?.point } : []
    let places = places
    let work = Task.detached(priority: .userInitiated) { PointedReader.read(places, own: getpid()) }
    reading = work
    Task { [weak self] in
      let it = await work.value
      if let self, self.reading == work { self.found = it }
    }
  }

  private static func now() -> Spot {
    let moved = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
    let dragged = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDragged)
    return Spot(point: CGEvent(source: nil)?.location ?? .zero, rested: min(moved, dragged))
  }

  /// Goes on after `time` even while an app that hangs still owes its answer.
  private static func within<T: Sendable>(_ time: Duration, _ work: @escaping @Sendable () async -> T?) async -> T? {
    let (answers, answer) = AsyncStream.makeStream(of: T?.self, bufferingPolicy: .bufferingOldest(1))
    Task { answer.yield(await work()) }
    let clock = Task {
      try? await Task.sleep(for: time)
      answer.yield(nil)
    }
    defer { clock.cancel() }
    for await first in answers { return first }
    return nil
  }
}

/// Reads one place on the screen, off the main thread, with a fixed number of questions to the app.
enum PointedReader {
  /// The first of `places` that belongs to another app counts. Without a place only the selected text of
  /// the app in front is read.
  static func read(_ places: [CGPoint], own: pid_t) -> Finger.Found? {
    var hit: (element: AXUIElement, pid: pid_t, point: CGPoint)?
    for place in places {
      hit = element(at: place, own: own).map { ($0.0, $0.1, place) }
      if hit != nil { break }
    }
    let front = NSWorkspace.shared.frontmostApplication
    guard let app = hit.flatMap({ NSRunningApplication(processIdentifier: $0.pid) }) ?? front,
      app.processIdentifier != own, !Task.isCancelled
    else { return nil }
    let name = name(of: app)
    guard !AgentPolicy.isBlocked(app: name), !AgentPolicy.isBlocked(bundleID: app.bundleIdentifier) else { return nil }
    var (selected, selectedIn) = (selection(in: app.processIdentifier), "")
    guard let hit else {
      guard !selected.isEmpty else { return nil }
      return .init(pointed: Pointed(app: name, kind: "selected text", selected: selected), pid: app.processIdentifier, rect: nil)
    }
    // Text selected in the app in front may be meant as well as what the pointer is on beside it.
    if selected.isEmpty, let front, front != app, front.processIdentifier != own {
      let title = self.name(of: front)
      if !AgentPolicy.isBlocked(app: title), !AgentPolicy.isBlocked(bundleID: front.bundleIdentifier) {
        (selected, selectedIn) = (selection(in: front.processIdentifier), title)
      }
    }
    return describe(hit.element, at: hit.point, app: name, pid: hit.pid, selected: selected, selectedIn: selectedIn)
  }

  /// Which element lies there. Windwake's own windows are looked through.
  static func element(at point: CGPoint, own: pid_t) -> (AXUIElement, pid_t)? {
    func hit(_ root: AXUIElement) -> (AXUIElement, pid_t)? {
      AXUIElementSetMessagingTimeout(root, 0.3)
      var found: AXUIElement?
      var pid: pid_t = 0
      guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found) == .success, let found,
        AXUIElementGetPid(found, &pid) == .success
      else { return nil }
      return (found, pid)
    }
    if let found = hit(AXUIElementCreateSystemWide()), found.1 != own { return found }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in windows {
      guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
        (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
        let bounds = window[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point)
      else { continue }
      return hit(AXUIElementCreateApplication(pid))
    }
    return nil
  }

  static func name(of app: NSRunningApplication) -> String {
    let id = app.bundleIdentifier ?? ""
    return InstalledApps.apps.first { $0.value.caseInsensitiveCompare(id) == .orderedSame }?.key ?? app.localizedName
      ?? "an app"
  }

  /// The text of `element`, asking the app at most `questions` times.
  private static func text(of element: AXUIElement, questions: Int) -> String { ScreenReader.innerText(element, limit: questions) }

  /// The smallest thing with a meaning among an element and those around it: the button, not the picture
  /// in it.
  static func control(in chain: [AXUIElement]) -> AXUIElement {
    chain[index(in: chain)]
  }
  private static func index(in chain: [AXUIElement]) -> Int {
    func role(_ element: AXUIElement) -> String { ScreenReader.string(ScreenReader.attribute(element, kAXRoleAttribute)) }
    let near = chain.prefix(9)
    return near.firstIndex { ScreenReader.kind(role($0)) != nil }
      ?? near.prefix(5).firstIndex { ScreenReader.isRow(role($0)) || ScreenReader.isPressable($0) } ?? 0
  }

  static func describe(
    _ hit: AXUIElement, at point: CGPoint, app: String, pid: pid_t, selected: String, selectedIn: String = ""
  ) -> Finger.Found? {
    var chain = [hit]
    while chain.count < 9, let parent = ScreenReader.element(ScreenReader.attribute(chain[chain.count - 1], kAXParentAttribute)) {
      let role = ScreenReader.string(ScreenReader.attribute(parent, kAXRoleAttribute))
      if ["AXWebArea", kAXWindowRole, "AXApplication", "AXScrollArea", ""].contains(role) { break }
      chain.append(parent)
    }
    let index = index(in: chain)
    let element = chain[index]
    let about = ScreenReader.attributes(
      element,
      [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
        kAXHelpAttribute, kAXRoleDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXURLAttribute,
      ])
    let isSecure = ScreenReader.isSecure(role: ScreenReader.string(about[0]), subrole: ScreenReader.string(about[1]))
    let kind = ScreenReader.kind(ScreenReader.string(about[0]))
    let isText = kind == .field || kind == .area || ScreenReader.string(about[0]) == "AXStaticText"
    var value = ""
    if !isSecure, isText || kind == .checkbox || kind == .radio || kind == nil {
      value = ScreenReader.string(ScreenReader.attribute(element, kAXValueAttribute))
    }
    var name = ScreenReader.label(
      title: ScreenReader.string(about[2]), detail: ScreenReader.string(about[3]), placeholder: ScreenReader.string(about[4]))
    if name.isEmpty, !isSecure, kind != .field, kind != .area { name = text(of: element, questions: 40) }
    if name.isEmpty, kind == nil { (name, value) = (value, "") }
    var around = ""
    if !isSecure {
      for box in chain.dropFirst(index + 1).prefix(3) {
        let inside = text(of: box, questions: 40)
        guard inside.count <= 1_500 else { break }
        around = inside
        if inside.count > name.count + 60 { break }
      }
    }
    let rect = ScreenReader.frame(about[7], about[8])
    var place: (Double, Double)?
    if let window = ScreenReader.window(of: pid) {
      let frame = ScreenReader.attributes(window, [kAXPositionAttribute, kAXSizeAttribute])
      if let frame = ScreenReader.frame(frame[0], frame[1]), frame.contains(point), frame.width > 0, frame.height > 0 {
        place = (Double((point.x - frame.minX) / frame.width), Double((point.y - frame.minY) / frame.height))
      }
    }
    return Finger.Found(
      pointed: Pointed(
        app: app, kind: kind?.rawValue ?? ScreenReader.string(about[6]), name: String(name.prefix(400)),
        help: String(ScreenReader.string(about[5]).prefix(300)), value: String(value.prefix(400)),
        link: kind == .link ? (about[9] as? URL).map { ($0.host() ?? "") + $0.path() } ?? "" : "",
        around: String(around.prefix(300)), selected: selected, selectedIn: selectedIn, isSecure: isSecure, place: place),
      pid: pid, rect: rect.flatMap { $0.width > 1 && $0.height > 1 && $0.width < 1_400 ? $0 : nil })
  }

  /// The selected text of an app, but never of a password field.
  private static func selection(in pid: pid_t) -> String {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.3)
    guard let focused = ScreenReader.element(ScreenReader.attribute(app, kAXFocusedUIElementAttribute)) else { return "" }
    let about = ScreenReader.attributes(focused, [kAXRoleAttribute, kAXSubroleAttribute])
    guard !ScreenReader.isSecure(role: ScreenReader.string(about[0]), subrole: ScreenReader.string(about[1])) else { return "" }
    var text = ScreenReader.string(ScreenReader.attribute(focused, kAXSelectedTextAttribute))
    // Web pages keep it elsewhere.
    if text.isEmpty, let range = ScreenReader.attribute(focused, "AXSelectedTextMarkerRange") {
      var value: CFTypeRef?
      if AXUIElementCopyParameterizedAttributeValue(focused, "AXStringForTextMarkerRange" as CFString, range, &value) == .success {
        text = value as? String ?? ""
      }
    }
    return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3_000))
  }
}
