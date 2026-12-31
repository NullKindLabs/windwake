import AppKit
import Carbon.HIToolbox
import ApplicationServices
import Dispatch
import OpenfallCore

private let axTimeout: Float = AXSupport.messagingTimeout

/// AXUIElement is an immutable, thread-safe reference; Swift does not know that.
struct AXRef: @unchecked Sendable { let element: AXUIElement }

/// One read of a window, and the elements its control ids stand for.
struct ScreenRead: Sendable {
  var state: ScreenState
  let elements: [Int: AXRef]
  /// What each line of `state` stands for, text too.
  var places: [AXRef?] = []
  let pid: pid_t
  let hasPage: Bool
  /// The page says it is loaded.
  var isLoaded = false
  /// The address of the page, to tell a new one from the one before it.
  var address: URL?
  /// The page shows that something is still on its way.
  var isBusy = false
  /// Characters of plain text on the page. Menus and links are often there long before the content.
  var pageText = 0
  /// There was no window to read.
  var isGone = false
  /// A synthetic field that opens search through a verified app shortcut when AX exposes none.
  var searchFallbackID: Int?
  /// True when a search field was readable on this screen.
  var hasSearchField: Bool {
    state.controls.contains { control in
      (control.kind == .field || control.kind == .area)
        && (control.isSearch || AXFocusValidator.looksLikeSearch(role: "", subrole: "", label: control.label))
    }
  }
  /// The controls alone: clocks and live numbers change the text around them forever.
  var shape: [String] { state.controls.map { $0.kind.rawValue + $0.label } }
}

enum ScreenReader {
  static let browsers: Set<String> = AXSupport.browserBundleIDs
  static func isBrowser(_ id: String?) -> Bool { AXSupport.isBrowser(id) }

  static func pageEngine(_ app: NSRunningApplication) -> AXPageEngine? {
    AXSupport.pageEngine(bundleIdentifier: app.bundleIdentifier, bundleURL: app.bundleURL)
  }

  /// Chromium, WebView2 and Electron build the accessibility tree of a page only when asked.
  /// `AXEnhancedUserInterface` is advertised by ordinary apps too (for example Calculator), so
  /// detection keys on the embedded engine and bundle id; the tree read verifies the opt-in.
  static func pageFlag(_ app: NSRunningApplication) -> String? {
    pageEngine(app)?.flag
  }

  private static let keys =
    [
      kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
      kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
      kAXEnabledAttribute, kAXPlaceholderValueAttribute, kAXFocusedAttribute,
      kAXSelectedAttribute,
    ] as [String]
  /// More than this is not read at once; the screen then says that there is more.
  private static let maxElements = 1500
  private static let maxNodes = 15_000

  /// What can be pressed although it is no button by name. Modern pages make tags, tabs and cards from
  /// plain boxes, and Finder has pictures that open.
  static func isPressable(_ element: AXUIElement) -> Bool {
    actions(of: element).contains { $0 == kAXPressAction || $0 == openAction }
  }
  static let openAction = "AXOpen"
  static func actions(of element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return names as? [String] ?? []
  }
  /// A row of a list in an app. Clicking it selects it.
  static func isRow(_ role: String) -> Bool { role == kAXRowRole }
  /// Boxes that hold others, and text, which belongs to the box around it.
  private static let neverItems: Set<String> = [
    "AXStaticText", "AXWindow", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXSplitter", "AXToolbar",
    "AXTabGroup", "AXList", "AXTable", "AXOutline", "AXBrowser", "AXApplication", "AXSheet", "AXMenu",
    "AXProgressIndicator", "AXBusyIndicator", "AXSlider", "AXIncrementor", "AXRadioGroup", "AXUnknown",
  ]
  /// Longer names are cut, and the text stays on lines of its own.
  static let maxItemLabel = 100

  /// The text inside an element, for one that has no name of its own.
  static func innerText(_ element: AXUIElement, limit: Int = 80) -> String {
    var left = limit
    func text(_ node: AXUIElement) -> String {
      guard left > 0 else { return "" }
      left -= 1
      // The value comes after the check that this is no password field.
      let known = attributes(
        node, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute])
      let role = string(known[0])
      if isSecure(role: role, subrole: string(known[1])) { return "" }
      if role == "AXStaticText" || kind(role) == .field {
        let value = string(attribute(node, kAXValueAttribute))
        if !value.isEmpty { return value }
      }
      let name = label(title: string(known[2]), detail: string(known[3]), placeholder: "")
      if !name.isEmpty { return name }
      return ((known[4] as? [AXUIElement]) ?? []).map(text)
        .filter { !$0.isEmpty }.joined(separator: " ")
    }
    return text(element)
  }

  static func kind(_ role: String) -> ScreenControl.Kind? {
    switch role {
    case "AXButton", "AXDisclosureTriangle": .button
    case "AXLink": .link
    case "AXTextField", "AXComboBox", "AXSearchField": .field
    case "AXTextArea": .area
    case "AXCheckBox", "AXSwitch": .checkbox
    case "AXRadioButton": .radio
    case "AXPopUpButton", "AXMenuButton", "AXMenuItem": .menu
    case "AXTab": .tab
    default: nil
    }
  }

  static func isSecure(role: String, subrole: String) -> Bool {
    subrole == "AXSecureTextField" || role == "AXSecureTextField"
  }

  /// Only indeterminate spinners count as busy; determinate bars (disk usage, playback position,
  /// long downloads) expose a numeric value and do not stall observation.
  static func isBusyIndicator(role: String, subrole: String, value: Any?) -> Bool {
    if role == kAXBusyIndicatorRole { return true }
    guard role == kAXProgressIndicatorRole, subrole != "AXRelevanceIndicator" else { return false }
    if let value {
      if value is NSNull { return true }
      let ref = value as CFTypeRef
      if CFGetTypeID(ref) == AXValueGetTypeID() && AXValueGetType(ref as! AXValue) == .axError {
        return true
      }
      if value is NSNumber { return false }
      if let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return false
      }
    }
    return true
  }

  static func label(title: String, detail: String, placeholder: String) -> String {
    let primary = title.isEmpty ? detail : title
    return primary.isEmpty ? placeholder : primary
  }

  static func string(_ value: Any?) -> String {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
  }
  static func frame(_ position: Any?, _ size: Any?) -> CGRect? {
    guard let position, let size,
      CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
      CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
      AXValueGetValue(size as! AXValue, .cgSize, &extent)
    else { return nil }
    return CGRect(origin: origin, size: extent)
  }
  static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
  }
  /// Several at once: every question to an app is a trip to it and back. One it does not know is nil.
  static func attributes(_ element: AXUIElement, _ keys: [String]) -> [Any?] {
    var raw: CFArray?
    guard
      AXUIElementCopyMultipleAttributeValues(
        element, keys as CFArray, AXCopyMultipleAttributeOptions(), &raw) == .success,
      let values = raw as? [Any], values.count == keys.count
    else { return keys.map { attribute(element, $0) } }
    return values.map { value in
      // An error stands where a value is missing.
      let ref = value as CFTypeRef
      return CFGetTypeID(ref) == AXValueGetTypeID() && AXValueGetType(ref as! AXValue) == .axError || value is NSNull
        ? nil : value
    }
  }
  static func element(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
  }
  static func window(of pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, axTimeout)
    // While the screen is locked an app names itself as its window, without an end.
    let window = element(attribute(app, kAXFocusedWindowAttribute)) ?? element(attribute(app, kAXMainWindowAttribute))
    return window.flatMap { CFEqual($0, app) ? nil : $0 }
  }

  /// Walks the front window depth first, which is reading order, keeping what is in view.
  /// The titles of other tabs and the bookmarks bar are left out unless the task is about them.
  /// `window` is one that is read wherever it is; without it, the one in front.
  static func read(
    pid: pid_t, app: String, browser: Bool, tabs: Bool = true, window wanted: AXUIElement? = nil
  ) -> ScreenRead {
    var lines: [ScreenLine] = []
    var elements: [Int: AXRef] = [:]
    var hasPage = false
    var isLoaded = true
    var address: URL?
    var isBusy = false
    var pageText = 0
    if let wanted { AXUIElementSetMessagingTimeout(wanted, axTimeout) }
    let known = wanted.flatMap { string(attribute($0, kAXRoleAttribute)).isEmpty ? nil : $0 }
    guard let window = wanted == nil ? window(of: pid) : known else {
      return ScreenRead(
        state: ScreenState(
          app: app, window: "", isBrowser: browser,
          lines: [.text("(no window is open or exposed to Accessibility)")]),
        elements: [:], pid: pid, hasPage: false, isGone: true)
    }
    let about = attributes(window, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute])
    let title = string(about[0])
    let bounds = frame(about[1], about[2])
    let deadline = ContinuousClock.now + .seconds(3)
    var visited = 0
    var lastText = ""
    var hiddenLinks = 0
    var isPartial = false
    /// One for every line: what it stands for, and where it is.
    struct Mark {
      let ref: AXRef
      let isPage: Bool
      let isVisible: Bool
    }
    var marks: [Mark] = []
    func put(_ line: ScreenLine, _ node: AXUIElement, page: Bool, visible: Bool) {
      lines.append(line)
      marks.append(Mark(ref: AXRef(element: node), isPage: page, isVisible: visible))
    }

    func add(_ text: String, _ node: AXUIElement, page: Bool, visible: Bool) {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed != lastText else { return }
      lastText = trimmed
      put(.text(trimmed), node, page: page, visible: visible)
    }
    /// Keeps only the controls among the lines from `start` on: their text is a name now.
    func keepControls(from start: Int) {
      let kept = lines.indices[start...].filter { if case .control = lines[$0] { true } else { false } }
      let (controls, places) = (kept.map { lines[$0] }, kept.map { marks[$0] })
      lines.replaceSubrange(start..., with: controls)
      marks.replaceSubrange(start..., with: places)
    }

    /// Without a name of its own, a box that holds nothing, very much, or only one control is no item.
    func couldBeItem(label: String, inner: String, after slot: Int) -> Bool {
      guard label.isEmpty else { return true }
      let name = inner.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty, name.count <= 400 else { return false }
      let nested = lines[slot...].compactMap { if case .control(let control) = $0 { control.label } else { nil } }
      return nested.count <= 6 && nested != [name]
    }

    func walk(_ node: AXUIElement, depth: Int, inPage: Bool) -> String {
      guard visited < maxNodes, elements.count < maxElements, ContinuousClock.now < deadline else {
        isPartial = true
        return ""
      }
      guard depth < 90 else { return "" }
      visited += 1
      var raw: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(
          node, keys as CFArray, AXCopyMultipleAttributeOptions(), &raw) == .success,
        let values = raw as? [Any], values.count == keys.count
      else { return "" }
      let role = string(values[0])
      let subrole = string(values[1])
      if role == "AXMenuBar" || role == "AXScrollBar" { return "" }
      // Tables list their cells by row and then all over again for every column.
      if role == "AXColumn" { return "" }
      if browser, !inPage, !tabs {
        if role == "AXTabGroup" || subrole == "AXTabButton" || role == "AXTab" { return "" }
        if role == "AXToolbar", string(values[2]).isEmpty, string(values[3]).lowercased().contains("bookmark") {
          return ""
        }
      }
      let rect = frame(values[5], values[6])
      let page = inPage || role == "AXWebArea"
      let isInside = bounds.map { bounds in rect.map { $0.intersects(bounds) } ?? true } ?? true
      // Native lists are skipped where they are scrolled away, but not containers without a size.
      if !page, let rect, rect.width > 0, rect.height > 0, !isInside { return "" }
      if role == "AXWebArea" {
        hasPage = true
        // Absent in some browsers, which then count as still loading.
        if !inPage {
          let state = attributes(node, ["AXLoaded", kAXURLAttribute])
          isLoaded = isLoaded && state[0] as? Bool == true
          if address == nil { address = state[1] as? URL }
        }
      }
      // Chromium gives what is scrolled away no size, other browsers a place outside the window.
      let isVisible = isInside && (rect.map { $0.width > 1 && $0.height > 1 } ?? !page)
      let isSecure = Self.isSecure(role: role, subrole: subrole)
      let label = Self.label(
        title: string(values[2]), detail: string(values[3]), placeholder: string(values[9]))
      if isSecure {
        // Never read the value or descend into children of a secure control.
        let enabled = (values[8] as? Bool) ?? true
        if let kind = kind(role), enabled, isVisible || page {
          let id = elements.count + 1
          elements[id] = AXRef(element: node)
          put(
            .control(
              ScreenControl(
                id: id, kind: kind, label: label, value: "", isSecure: true,
                isAddressBar: false, isBrowserUI: browser && !page, isSearch: false)),
            node, page: page, visible: isVisible)
          lastText = label
        }
        return label
      }
      var children = (values[7] as? [AXUIElement]) ?? []
      // A long list names every row it has. Each costs a question to the app only to be left out,
      // so take the rows in view when the list can tell them.
      if !page, children.count > 60, role == kAXTableRole || role == kAXOutlineRole,
        let rows = attribute(node, kAXVisibleRowsAttribute) as? [AXUIElement], !rows.isEmpty
      {
        children = (element(attribute(node, kAXHeaderAttribute)).map { [$0] } ?? []) + rows
      }

      if isVisible, Self.isBusyIndicator(role: role, subrole: subrole, value: values[4]) { isBusy = true }
      if role == "AXStaticText" {
        guard isVisible || page else { return "" }
        let text = string(values[4]).isEmpty ? label : string(values[4])
        add(text, node, page: page, visible: isVisible)
        if page { pageText += text.utf8.count }
        return text
      }
      var kind = kind(role)
      // Hundreds of links in a long article are plain text until they are in view.
      if kind == .link, page, !isVisible {
        hiddenLinks += 1
        if hiddenLinks > 60 { kind = nil }
      }
      let enabled = (values[8] as? Bool) ?? true
      if let kind, enabled, isVisible || page {
        let id = elements.count + 1
        let slot = lines.count
        elements[id] = AXRef(element: node)
        put(.text(""), node, page: page, visible: isVisible)
        let isText = kind == .field || kind == .area
        var inner = ""
        var label = label
        // Links and buttons are named by what is inside them when they have no name.
        if !isText, label.isEmpty {
          let mark = lines.count
          let before = pageText
          inner = children.prefix(40).map { walk($0, depth: depth + 1, inPage: page) }
            .filter { !$0.isEmpty }.joined(separator: " ")
          // Text inside is the name now, not a line of its own.
          keepControls(from: mark)
          pageText = before
          label = inner
        }
        let isSelected = kind == .tab && values[11] as? Bool == true
        let value =
          isText || kind == .checkbox || kind == .radio ? string(values[4]) : isSelected ? "selected" : ""
        let isSearch =
          isText
          && (AXFocusValidator.isSearchRole(role: role, subrole: subrole)
            || (page
              && AXFocusValidator.looksLikeSearch(role: role, subrole: subrole, label: label)))
        lines[slot] = .control(
          ScreenControl(
            id: id, kind: kind, label: label, value: value, isSecure: isSecure,
            isAddressBar: browser && isText && !page
              && label.lowercased().contains(/address|search|url|location/),
            isBrowserUI: browser && !page,
            isSearch: isSearch, isFocused: isText && values[10] as? Bool == true))
        lastText = label
        // A file in a list is a field with its name in it.
        return isText && label.isEmpty ? String(value.prefix(maxItemLabel)) : label
      }
      let slot = lines.count
      let inner = children.map { walk($0, depth: depth + 1, inPage: page) }.filter { !$0.isEmpty }
        .joined(separator: " ")
      let isRow = !page && Self.isRow(role)
      // Whether it can be pressed is one more question to the app, and most boxes hold nothing or far
      // too much to be one thing to press. So it comes last, and only where the answer matters.
      if kind == nil, enabled, isVisible || page, !(browser && !page), !neverItems.contains(role),
        couldBeItem(label: label, inner: inner, after: slot), isRow || isPressable(node)
      {
        lines.insert(.text(""), at: slot)
        marks.insert(Mark(ref: AXRef(element: node), isPage: page, isVisible: isVisible), at: slot)
        let name = (label.isEmpty ? inner : label).trimmingCharacters(in: .whitespacesAndNewlines)
        let nested = lines[(slot + 1)...].compactMap {
          if case .control(let control) = $0 { control.label } else { nil }
        }
        // Whole pages and large parts have click handlers too, and a box around one button is that
        // button.
        guard !name.isEmpty, name.count <= 400, nested.count <= 6, nested != [name] else {
          lines.remove(at: slot)
          marks.remove(at: slot)
          return name
        }
        let id = elements.count + 1
        elements[id] = AXRef(element: node)
        lines[slot] = .control(
          ScreenControl(
            id: id, kind: .item, label: String(name.prefix(maxItemLabel)),
            value: values[11] as? Bool == true ? "selected" : ""))
        if name.count <= maxItemLabel, label.isEmpty || inner.isEmpty || label.contains(inner) {
          keepControls(from: slot + 1)
        }
        lastText = name
        return name
      }
      // An image or a group that is only described by its label.
      if inner.isEmpty, children.isEmpty, !label.isEmpty, isVisible || page {
        add(label, node, page: page, visible: isVisible)
      }
      return inner.isEmpty ? label : inner
    }
    _ = walk(window, depth: 0, inPage: false)
    if lines.isEmpty && elements.isEmpty {
      lines.append(
        .text(
          "(insufficient Accessibility context: no readable controls or text were exposed; do not guess visual details or coordinates — ask the user for guidance or stop)"
        ))
    }
    if let address, OwnLimits.shared.blocks(address) {
      return ScreenRead(
        state: .offLimits(app: app, site: address.host() ?? "this site"), elements: [:], pid: pid, hasPage: hasPage,
        isLoaded: hasPage && isLoaded, address: address)
    }
    let seen = marks.indices.filter { marks[$0].isPage && marks[$0].isVisible }
    return ScreenRead(
      state: ScreenState(
        app: app, window: title, isBrowser: browser, lines: lines,
        inView: seen.first.map { $0..<(seen.last! + 1) },
        hidden: Set(marks.indices.filter { marks[$0].isPage && !marks[$0].isVisible }),
        isPartial: isPartial,
        browserLines: browser ? Set(marks.indices.filter { !marks[$0].isPage }) : []),
      elements: elements, places: marks.map(\.ref), pid: pid, hasPage: hasPage, isLoaded: hasPage && isLoaded,
      address: address, isBusy: isBusy, pageText: pageText)
  }

  /// Puts a critical limitation/fallback at the start of the read so page rendering cannot truncate
  /// it behind unrelated shell text.
  private static func prepending(
    _ prefix: [ScreenLine], to read: ScreenRead
  ) -> (lines: [ScreenLine], inView: Range<Int>?, hidden: Set<Int>) {
    var lines = read.state.lines
    lines.insert(contentsOf: prefix, at: 0)
    let inView: Range<Int>?
    if let view = read.state.inView {
      let upper = min(view.upperBound + prefix.count, lines.count)
      inView = 0..<upper
    } else {
      inView = nil
    }
    return (lines, inView, Set(read.state.hidden.map { $0 + prefix.count }))
  }

  static func addingNotice(to read: ScreenRead, notice: String) -> ScreenRead {
    var updated = read
    let (lines, inView, hidden) = prepending([.text(notice)], to: read)
    updated.places.insert(nil, at: 0)
    updated.state = ScreenState(
      app: read.state.app, window: read.state.window, isBrowser: read.state.isBrowser,
      lines: lines, inView: inView, hidden: hidden, isPartial: read.state.isPartial)
    return updated
  }

  /// Adds the only fallback control: a search field whose text is entered only after the fallback
  /// shortcut has been sent and the focused control has been verified as that app's search field.
  static func addingSearchFallback(
    to read: ScreenRead, notice: String?, value: String = ""
  ) -> ScreenRead {
    var updated = read
    let id = (read.state.controls.map(\.id).max() ?? 0) + 1
    var prefix: [ScreenLine] = []
    if let notice, !notice.isEmpty { prefix.append(.text(notice)) }
    prefix.append(
      .control(
        ScreenControl(id: id, kind: .field, label: "Search", value: value, isSearch: true)))
    let (lines, inView, hidden) = prepending(prefix, to: read)
    updated.places.insert(contentsOf: prefix.map { _ in nil }, at: 0)
    updated.state = ScreenState(
      app: read.state.app, window: read.state.window, isBrowser: read.state.isBrowser,
      lines: lines, inView: inView, hidden: hidden, isPartial: read.state.isPartial)
    updated.searchFallbackID = id
    return updated
  }
}

/// The real Mac behind the agent loop.
@MainActor final class DesktopWorld: AgentWorld {
  /// Marks the agent's own events, so that its Escape is not taken for the user's.
  nonisolated static let eventTag: Int64 = 0x4F50_454E
  /// The app the task works in: the last one opened, or the one in front when it started.
  private var current: NSRunningApplication?
  private var last: ScreenRead?
  private var woken: [pid_t: String] = [:]
  private struct PageAccess {
    var tracker: AXInitializationTracker
  }
  private var pageAccess: [pid_t: PageAccess] = [:]
  /// Last query entered through the verified search fallback, shown read-only until AX exposes it.
  private var fallbackSearchValues: [pid_t: String] = [:]

  /// macOS ignores activation asked for by an app that is not in front; Accessibility is not.
  static func bringForward(_ app: NSRunningApplication) {
    if app.isHidden { app.unhide() }
    _ = app.activate()
    let element = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(element, axTimeout)
    AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
  }

  /// Where addresses open: the browser the request names, or the one that knows the site.
  private var browser: URL?
  /// What was on screen before a step that should change it.
  private var before: ScreenState?
  /// How long the last step may take to show anything. A key works at once or not at all; a page that
  /// was asked for has to come from far away.
  private var patience = Duration.milliseconds(900)
  /// The page just asked for. It is empty at first, and calls itself loaded before its data is there.
  private var newPage: URL?
  /// The page that was there before it.
  private var oldPage: URL?
  private var changes: ScreenChanges?
  /// Changes heard before the last step, so that only what the step did counts.
  private var heard = 0
  /// Nothing has been done yet, so what is on screen has been there all along.
  private var isUntouched = false
  private var tabs = true
  /// What kind of wait policy applies to the next `observe()`.
  private var restTrigger: ScreenRestTrigger = .untouched
  /// Optional stopwatch owned by the world; the bar/loop mark milestones on it.
  let stepClock = StepClock()
  /// Optional predicate returning the control id of a planned next target on `screen`.
  /// Cleared after each `observe()`.
  var plannedTargetCheck: ((ScreenState) -> Int?)?
  /// Optional predicate returning true when a planned finish proof text is newly visible.
  /// Cleared after each `observe()`.
  var finishCheck: ((ScreenState) -> Bool)?
  /// Set to true only when the next step is already planned; enables shorter unchanged-click patience.
  /// Cleared after each `observe()`.
  var nextIsPlanned = false

  var canvas: CGSize { Sketch.shared.canvas }
  var streamsSketch: Bool { true }
  func addSketch(_ shapes: [SketchShape], to id: String) { Sketch.shared.add(shapes, to: id) }
  func removeSketch(_ id: String) { Sketch.shared.remove(id) }
  func clearSketch(except id: String?) { Sketch.shared.clear(except: id) }
  func finishSketch(_ id: String) async -> ScreenToolResult { await Sketch.shared.finish(id) }
  func setNextIsPlanned(_ isPlanned: Bool) { nextIsPlanned = isPlanned }
  func setPlannedTargetCheck(_ check: ((ScreenState) -> Int?)?) { plannedTargetCheck = check }
  func setFinishCheck(_ check: ((ScreenState) -> Bool)?) { finishCheck = check }

  /// The user is using the Mac: nothing may be posted or brought forward.
  private var userHasControl = false
  func setUserHasControl(_ hasControl: Bool) {
    userHasControl = hasControl
    if hasControl { pointer?.remove() }
  }
  private func requireControl() throws {
    guard !userHasControl else { throw Problem("The user took control.") }
  }

  /// Shows where each step happens. Checks run without it.
  var pointer: AgentPointer?

  /// Optional truthful observation status for UI surfaces (for example, "Reading Finder controls").
  var onStatus: ((String) -> Void)?

  /// Starts in the app selected in Windwake when the task may use it. Otherwise that app is only
  /// mentioned, and opening it asks first.
  func begin(with target: String, allowed: Bool, tabs: Bool = true, browser: URL? = nil) {
    self.browser = browser
    before = nil
    self.tabs = tabs
    current = allowed ? Desktop.running(target) : nil
    lastClick = nil
    outcome = nil
    last = nil
    newPage = nil
    oldPage = nil
    fallbackSearchValues = [:]
    isUntouched = true
    restTrigger = .untouched
    plannedTargetCheck = nil
    finishCheck = nil
    nextIsPlanned = false
    stepClock.resetIfEnded()
    listen(to: current)
  }

  /// Works in an app that is in front already.
  func begin(in app: NSRunningApplication) {
    begin(with: "", allowed: false)
    current = app
    listen(to: app)
  }
  var isInFront: Bool { current?.isActive == true }

  /// Where the controls of the last read are, and their window, in Accessibility coordinates.
  func places() async -> (items: [(control: ScreenControl, frame: CGRect)], window: CGRect) {
    guard let last else { return ([], .zero) }
    return await Task.detached(priority: .userInitiated) {
      let items: [(ScreenControl, CGRect)] = last.state.controls.compactMap { control in
        guard let element = last.elements[control.id]?.element else { return nil }
        AXUIElementSetMessagingTimeout(element, axTimeout)
        return Self.frame(of: element).map { (control, $0) }
      }
      return (items, ScreenReader.window(of: last.pid).flatMap(Self.frame(of:)) ?? .infinite)
    }.value
  }

  func end() {
    pointer?.finish()
    guide?.finish(.left)
    last = nil
    fallbackSearchValues = [:]
    plannedTargetCheck = nil
    finishCheck = nil
    nextIsPlanned = false
    stepClock.markEnd(kind: .done)
    #if DEBUG
      appendTrace(stepClock.traceText())
    #endif
    listen(to: nil)
    onStatus?("")
  }

  #if DEBUG
    private func appendTrace(_ text: String) {
      guard let flag = CommandLine.arguments.firstIndex(of: "--trace"),
        CommandLine.arguments.indices.contains(flag + 1),
        let file = FileHandle(forWritingAtPath: CommandLine.arguments[flag + 1])
      else { return }
      file.seekToEndOfFile()
      file.write(Data(text.utf8))
    }
  #endif

  private func listen(to app: NSRunningApplication?) {
    guard changes?.pid != app?.processIdentifier else { return }
    changes?.stop()
    changes = app.map { ScreenChanges(pid: $0.processIdentifier) }
    heard = 0
  }

  /// Gives every app back the accessibility flag it had. Called when Windwake quits: building the
  /// tree again takes Chromium several seconds.
  func restore() {
    for (pid, flag) in woken where NSRunningApplication(processIdentifier: pid) != nil {
      let element = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(element, axTimeout)
      AXUIElementSetAttributeValue(element, flag as CFString, kCFBooleanFalse)
    }
    woken = [:]
    pageAccess = [:]
    fallbackSearchValues = [:]
    last = nil
  }

  func resolveApp(_ name: String) -> String? {
    func found() -> String? {
      Desktop.apps[name] != nil ? name : AppNames.openTarget(name, installedApps: Array(Desktop.apps.keys))
    }
    // It may have been installed while Windwake was running.
    return found() ?? (InstalledApps.refresh() ? found() : nil)
  }
  /// The window and, in a browser, the site the task last read are still what is in front. The user may
  /// have gone to read something else in the same app.
  func isWhereTaskWas() async -> Bool {
    // Nothing was read yet, so nothing can have changed.
    guard let app = current, let last, last.pid == app.processIdentifier else { return true }
    let pid = app.processIdentifier
    guard last.state.isBrowser else {
      switch (seenWindow, ScreenReader.window(of: pid)) {
      case (nil, nil): return true
      case (let seen?, let now?): return CFEqual(seen, now)
      default: return false
      }
    }
    let name = last.state.app
    let now = await Task.detached(priority: .userInitiated) {
      ScreenReader.read(pid: pid, app: name, browser: true, tabs: false)
    }.value
    // Another tab of the same site has another address, and mostly another title. A page that only
    // counts its mails anew, or notes something behind the address, is still the same.
    func page(_ url: URL?) -> String? { url.map { ($0.host() ?? "") + $0.path() } }
    guard let was = page(last.address), let there = page(now.address), was == there else { return false }
    return last.address?.query() == now.address?.query() && last.address?.fragment() == now.address?.fragment()
      || ScreenState.topic(last.state.window) == ScreenState.topic(now.state.window)
  }
  private var seenWindow: AXUIElement?

  /// The app the task works in now.
  var currentPID: pid_t? { current?.processIdentifier }
  func installedApps() -> [String] { Desktop.apps.keys.sorted() }

  private var outcome: StepOutcome?
  func takeOutcome() -> StepOutcome? {
    defer { outcome = nil }
    return outcome
  }
  /// The control clicked last, and the screen it was clicked on.
  private var lastClick: (element: AXUIElement, screen: ScreenState)?

  private func name(of app: NSRunningApplication) -> String {
    Desktop.apps.first { $0.value.caseInsensitiveCompare(app.bundleIdentifier ?? "") == .orderedSame }?
      .key ?? app.localizedName ?? "Unknown app"
  }

  func observe() async throws -> ScreenState {
    guard let app = current, !app.isTerminated else {
      last = nil
      onStatus?("")
      return ScreenState(
        app: ScreenState.noApp, window: "",
        lines: [.text("(no app is open for this task yet: use open, search or url)")])
    }
    let label = name(of: app)
    guard !AgentPolicy.isBlocked(app: label), !AgentPolicy.isBlocked(bundleID: app.bundleIdentifier) else {
      last = nil
      onStatus?("Blocked: \(label) is off limits")
      return ScreenState(app: label, window: "", lines: [])
    }
    guard AXIsProcessTrusted() else {
      onStatus?("Waiting for Accessibility access for \(label)")
      throw Problem("Windwake needs Accessibility access to read \(label). Turn it on in Settings.")
    }
    // A window that is covered or on another Space often has no readable page.
    let wasInFront = app.isActive
    try await bringToFront(app, within: .milliseconds(1500))
    listen(to: app)
    let browser = ScreenReader.isBrowser(app.bundleIdentifier)
    let engine = ScreenReader.pageEngine(app)
    let embeddedWebApp = AXSupport.isEmbeddedWebApp(
      engine: engine, bundleIdentifier: app.bundleIdentifier)
    let expectsWebContent = browser || embeddedWebApp
    let pageFlag = ScreenReader.pageFlag(app)
    let initialActivation = activatePageAccessibility(app, flag: pageFlag)
    let isFirst = initialActivation.attempted
    onStatus?(expectsWebContent ? "Reading \(label) page text and controls" : "Reading \(label) controls")
    let pid = app.processIdentifier
    let tabs = tabs
    func read() async -> ScreenRead {
      await Task.detached(priority: .userInitiated) {
        ScreenReader.read(pid: pid, app: label, browser: browser, tabs: tabs)
      }.value
    }

    let clock = ContinuousClock()
    let start = clock.now
    let before = self.before
    let newPage = self.newPage
    let oldPage = self.oldPage
    let patience = self.patience
    let plannedCheck = self.plannedTargetCheck
    let finishCheck = self.finishCheck
    let nextIsPlanned = self.nextIsPlanned
    let wasBusyBefore = last?.isBusy ?? false
    let wasUnloadedBefore = last.map { $0.hasPage && !$0.isLoaded } ?? false
    let wasFinishCheck = finishCheck != nil
    let trigger: ScreenRestTrigger = wasFinishCheck ? .finishCheck : self.restTrigger
    self.before = nil
    self.newPage = nil
    self.plannedTargetCheck = nil
    self.finishCheck = nil
    self.nextIsPlanned = false
    defer {
      self.plannedTargetCheck = nil
      self.finishCheck = nil
      self.nextIsPlanned = false
    }
    // The first look at an app that was already in front: there is nothing to wait for.
    let isUntouched = isUntouched && wasInFront && !isFirst && before == nil && newPage == nil && !wasFinishCheck
    self.isUntouched = false
    self.restTrigger = .navigationOrDefault

    let hasObserver = changes?.observerInstalled ?? false
    let reportsChangesWell = hasObserver && (changes?.hasEverChanged ?? false)
    let restConfig = ScreenRestConfig(
      trigger: trigger,
      isFirstActivation: isFirst,
      expectsWebContent: expectsWebContent,
      embeddedWebApp: embeddedWebApp,
      hasObserver: hasObserver,
      reportsChangesWell: reportsChangesWell,
      expectsNewPage: newPage != nil,
      wasBusyBefore: wasBusyBefore,
      wasUnloadedBefore: wasUnloadedBefore,
      nextIsPlanned: nextIsPlanned,
      heardBeforeStep: heard,
      isUntouched: isUntouched,
      patienceMs: StepClock.milliseconds(patience),
      deadlineMs: isFirst ? 12_000 : expectsWebContent ? 5_000 : 1_500,
      restMs: newPage != nil ? 350 : expectsWebContent ? 120 : 60,
      pauseMs: wasFinishCheck ? 80 : (expectsWebContent ? 250 : 120))
    let end = start + .milliseconds(restConfig.deadlineMs)
    var restMachine = ScreenRest(config: restConfig)
    let readKind: StepClock.ReadKind = wasFinishCheck ? .finishCheck : (isUntouched ? .initial : .settle)

    func waitReason(for reason: ScreenRestReason) -> StepClock.WaitReason {
      switch reason {
      case .waitForSettle: .settle
      case .waitForLoading, .waitForPageArrival: .pageLoad
      case .waitForPatience: .postClick
      case .waitForChange: .changeNotify
      default: wasFinishCheck ? .finishCheck : .poll
      }
    }

    struct TargetSighting {
      let label: String
      let kind: ScreenControl.Kind
      let frame: CGRect
      let window: String
      let address: URL?
    }

    func plannedTargetFrame(in snapshot: ScreenRead) async -> TargetSighting? {
      guard let plannedCheck, let id = plannedCheck(snapshot.state),
        let control = snapshot.state.control(id), !control.isSecure,
        let ref = snapshot.elements[id]
      else { return nil }
      let rect = await Task.detached(priority: .userInitiated) {
        Self.frame(of: ref.element)
      }.value
      guard let rect, rect.width > 1, rect.height > 1 else { return nil }
      return TargetSighting(
        label: control.label,
        kind: control.kind,
        frame: rect,
        window: snapshot.state.window,
        address: snapshot.address)
    }

    func isSameSighting(_ a: TargetSighting?, _ b: TargetSighting?) -> Bool {
      guard let a, let b else { return false }
      return a.label == b.label && a.kind == b.kind
        && a.window == b.window && a.address == b.address
        && abs(a.frame.minX - b.frame.minX) <= 1
        && abs(a.frame.minY - b.frame.minY) <= 1
        && abs(a.frame.width - b.frame.width) <= 1
        && abs(a.frame.height - b.frame.height) <= 1
    }

    let initialTargetSighting: TargetSighting? =
      if let last { await plannedTargetFrame(in: last) } else { nil }
    var previousTargetSighting = initialTargetSighting
    var previous: ScreenRead?
    var retries = 0

    // Pre-read settle wait only when ScreenRest says not to overlap the first read.
    let startAction = restMachine.startAction()
    if !startAction.startReadImmediately, let settleForMs = startAction.settleForMs {
      let waitStart = clock.now
      let until = min(end, start + .milliseconds(startAction.untilMs ?? restConfig.pauseMs))
      try await changes?.settle(for: .milliseconds(settleForMs), until: until)
      stepClock.recordWait(
        reason: waitReason(for: startAction.reason),
        durationMs: StepClock.milliseconds(clock.now - waitStart),
        endedByEvent: false)
    }

    outer: while true {
      if pageFlag != nil, !isUntouched {
        _ = activatePageAccessibility(app, flag: pageFlag)
      }
      let markBefore = changes?.count
      let readStart = clock.now
      let next = await read()
      let readDone = clock.now
      let readMs = StepClock.milliseconds(readDone - readStart)
      // Another app can take the front while this one comes forward. Try again, but do not
      // fight a user who went elsewhere.
      if !app.isActive, !userHasControl, retries < 3, next.elements.isEmpty, clock.now < end {
        stepClock.recordRead(kind: .poll, durationMs: readMs, isSameAsPrevious: false, isSettled: false)
        retries += 1
        Self.bringForward(app)
        let waitStart = clock.now
        try await Task.sleep(for: .milliseconds(400))
        stepClock.recordWait(
          reason: .retryFocus,
          durationMs: StepClock.milliseconds(clock.now - waitStart),
          endedByEvent: false)
        continue
      }
      _ = recordPageRead(app, flag: pageFlag, read: next)
      let matchesPrev = previous.map { $0.state == next.state } ?? false
      let matchesPrevShape = previous.map { $0.shape == next.shape } ?? false
      let matchesPrevAddress = previous.map { $0.address == next.address } ?? true
      let currentTargetSighting = await plannedTargetFrame(in: next)
      let targetStable = isSameSighting(previousTargetSighting, currentTargetSighting)
      previousTargetSighting = currentTargetSighting
      // Sample events AFTER awaiting `plannedTargetFrame` so nothing arriving in between escapes.
      let sampledAt = clock.now
      let atMs = StepClock.milliseconds(sampledAt - start)
      let markAfter = changes?.count
      let lastEventMs: Int? = changes.flatMap { ch in
        ch.count > 0 && ch.last >= start ? StepClock.milliseconds(ch.last - start) : nil
      }
      let finishSeen = finishCheck?(next.state) ?? false
      let hasArrived = newPage.map { Self.hasArrived(next, at: $0, from: oldPage) } ?? true
      let trackerExhausted = embeddedWebApp && pageAccess[pid]?.tracker.isExhausted == true

      let evalRead = ScreenRestRead(
        atMs: atMs,
        readDurationMs: readMs,
        markBeforeRead: markBefore,
        markAfterRead: markAfter,
        lastEventMs: lastEventMs,
        matchesBefore: before == next.state,
        matchesPrevious: matchesPrev,
        matchesPreviousShape: matchesPrevShape,
        matchesPreviousAddress: matchesPrevAddress,
        hasPage: next.hasPage,
        hasSearchField: next.hasSearchField,
        isLoaded: next.isLoaded,
        isBusy: next.isBusy,
        isGone: next.isGone,
        hasArrived: hasArrived,
        isPageTrackerExhausted: trackerExhausted,
        plannedTargetStable: targetStable,
        finishTextSeen: finishSeen)
      let wasFirstRead = previous == nil
      previous = next
      var decision = restMachine.evaluate(evalRead)
      let tookImmediately: Bool = if case .takeIt = decision { true } else { false }
      stepClock.recordRead(
        kind: wasFirstRead ? readKind : (matchesPrev ? .poll : readKind),
        durationMs: readMs,
        isSameAsPrevious: matchesPrev,
        isSettled: tookImmediately)

      while true {
        switch decision {
        case .takeIt:
          break outer
        case .giveUp:
          break outer
        case .readAgain(let wakeMs, let waitMark, let canSkip, let reason):
          let again = min(end, start + .milliseconds(wakeMs))
          let waitStart = clock.now
          let gotEvent: Bool
          if let waitMark, let changes {
            gotEvent = try await changes.waitForChange(after: waitMark, until: again)
          } else {
            if again > clock.now {
              try await Task.sleep(until: again, clock: .continuous)
            }
            gotEvent = false
          }
          stepClock.recordWait(
            reason: waitReason(for: reason),
            durationMs: StepClock.milliseconds(clock.now - waitStart),
            endedByEvent: gotEvent)
          if !gotEvent && canSkip {
            stepClock.recordSkippedRead(kind: .poll)
            let nowMs = max(wakeMs, StepClock.milliseconds(clock.now - start))
            let evMs: Int? = changes.flatMap { ch in
              ch.count > 0 && ch.last >= start ? StepClock.milliseconds(ch.last - start) : nil
            }
            decision = restMachine.evaluateUnchanged(
              atMs: nowMs, mark: changes?.count, lastEventMs: evMs)
            continue
          }
          break
        }
        break
      }
    }
    guard var previous else {
      onStatus?("")
      throw CancellationError()
    }
    guard AXIsProcessTrusted() else {
      last = nil
      onStatus?("Waiting for Accessibility access for \(label)")
      throw Problem("Windwake needs Accessibility access to read \(label). Turn it on in Settings.")
    }
    if embeddedWebApp, !previous.hasSearchField {
      let shortcut = AXSearchNavigation.shortcut(forBundleIdentifier: app.bundleIdentifier)
      let fallbackValue = fallbackSearchValues[pid] ?? ""
      if !previous.hasPage {
        let attempts = pageAccess[pid]?.tracker.totalAttempts ?? 0
        let limitation = AXSupport.observationNotice(
          appName: label, flag: pageFlag, attempts: attempts, hasWebArea: false,
          hasSearchField: false, fallbackAvailable: shortcut != nil)
        if let shortcut {
          let notice = [limitation, AXSupport.searchFallbackNotice(appName: label, shortcutLabel: shortcut.label)]
            .compactMap { $0 }.joined(separator: "\n")
          previous = ScreenReader.addingSearchFallback(
            to: previous, notice: notice, value: fallbackValue)
        } else if let limitation {
          previous = ScreenReader.addingNotice(to: previous, notice: limitation)
        }
      } else if let shortcut {
        previous = ScreenReader.addingSearchFallback(
          to: previous,
          notice: AXSupport.searchFallbackNotice(appName: label, shortcutLabel: shortcut.label),
          value: fallbackValue)
      } else {
        previous = ScreenReader.addingNotice(
          to: previous, notice: AXSupport.missingSearchFieldNotice(appName: label))
      }
    } else if previous.hasSearchField {
      fallbackSearchValues[pid] = nil
    }
    last = previous
    seenWindow = ScreenReader.window(of: pid)
    onStatus?("")
    self.oldPage = previous.address
    heard = changes?.count ?? 0
    #if DEBUG
      appendTrace(
        "=== \(previous.state.window) loaded \(previous.isLoaded)\n\(previous.state.rendered)\n"
          + stepClock.traceText())
    #endif
    return previous.state
  }

  /// True when this is the page that was asked for, with something to read on it and nothing on its
  /// way. A page that fetches its content shows only its menus at first; it gets the full time.
  static func hasArrived(_ read: ScreenRead, at asked: URL, from old: URL?) -> Bool {
    guard read.isLoaded, !read.isBusy, let address = read.address, read.pageText >= 200 else {
      return false
    }
    func bare(_ url: URL) -> String {
      let host = url.host()?.lowercased() ?? ""
      return (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
    }
    func whole(_ url: URL) -> String {
      let path = url.path()
      return bare(url) + (path.hasSuffix("/") ? String(path.dropLast()) : path) + "?" + (url.query() ?? "")
        + "#" + (url.fragment() ?? "")
    }
    if whole(address) == whole(asked) { return true }
    // Sites often send a visitor on to another page of theirs.
    guard let old else { return false }
    return bare(address) == bare(asked) && whole(address) != whole(old)
  }

  /// Asks for the front every half second and returns as soon as the app has it, or when time is up.
  @discardableResult private func bringToFront(_ app: NSRunningApplication, within time: Duration)
    async throws -> Bool
  {
    let start = ContinuousClock.now
    let end = start + time
    let wasActive = app.isActive
    var asked: ContinuousClock.Instant?
    while !app.isActive {
      let now = ContinuousClock.now
      if now >= end || userHasControl {
        if !wasActive {
          stepClock.recordWait(
            reason: .bringToFront,
            durationMs: StepClock.milliseconds(now - start),
            endedByEvent: false)
        }
        return false
      }
      if asked.map({ now - $0 > .milliseconds(500) }) ?? true {
        Self.bringForward(app)
        asked = now
      }
      try await Task.sleep(for: .milliseconds(15))
    }
    if !wasActive {
      stepClock.recordWait(
        reason: .bringToFront,
        durationMs: StepClock.milliseconds(ContinuousClock.now - start),
        endedByEvent: true)
    }
    return true
  }

  private static func uptimeMilliseconds() -> Int {
    Int(DispatchTime.now().uptimeNanoseconds / 1_000_000)
  }

  /// Enables the page accessibility opt-in when due, within the bounded tracker policy.
  /// WebView2/Teams can return an AX error yet still honor the opt-in, so the next tree reads
  /// (not the setter's return code) decide whether initialization succeeded.
  @discardableResult
  private func activatePageAccessibility(
    _ app: NSRunningApplication, flag: String?
  ) -> (attempted: Bool, exhausted: Bool, attempts: Int) {
    guard let flag else { return (false, false, 0) }
    let pid = app.processIdentifier
    var access = pageAccess[pid] ?? PageAccess(tracker: AXInitializationTracker(flag: flag))
    if access.tracker.flag != flag {
      access = PageAccess(tracker: AXInitializationTracker(flag: flag))
    }
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, axTimeout)
    let current = ScreenReader.attribute(element, flag) as? Bool
    var attempted = false
    switch access.tracker.activation(
      nowMilliseconds: Self.uptimeMilliseconds(), flagIsOn: current)
    {
    case .set(let flagToSet):
      let wasOn = current == true
      AXUIElementSetAttributeValue(element, flagToSet as CFString, kCFBooleanTrue)
      if !wasOn { woken[pid] = flagToSet }
      attempted = true
    case .alreadyEnabled, .wait, .exhausted:
      break
    }
    pageAccess[pid] = access
    return (attempted, access.tracker.isExhausted, access.tracker.totalAttempts)
  }

  private func recordPageRead(
    _ app: NSRunningApplication, flag: String?, read: ScreenRead
  ) -> AXVerificationDecision? {
    guard flag != nil else { return nil }
    let pid = app.processIdentifier
    guard var access = pageAccess[pid] else { return nil }
    let decision = access.tracker.recordRead(
      nowMilliseconds: Self.uptimeMilliseconds(),
      materialized: read.hasPage || read.hasSearchField)
    pageAccess[pid] = access
    return decision
  }

  func perform(_ step: AgentStep, on screen: ScreenState) async throws {
    if step.isShow { return try await show(step, on: screen) }
    try requireControl()
    // What was pointed out must not lie over what is clicked now.
    if Marks.shared.isVisible { Marks.shared.remove() }
    switch step {
    case .click, .clickText, .openItem, .menu, .search, .url, .press, .type(_, _, true): before = last?.state
    default: before = nil
    }
    patience =
      switch step {
      case .click, .clickText, .openItem, .menu: .milliseconds(650)
      case .press(let key) where key != .enter: .milliseconds(350)
      default: .milliseconds(900)
      }
    restTrigger =
      switch step {
      case .menu: .menu
      case .click(let id):
        last?.state.control(id)?.kind == .menu ? .menu : .click
      case .clickText, .openItem: .click
      case .press(let key) where key != .enter: .keyPress
      default: .navigationOrDefault
      }
    isUntouched = false
    outcome = nil
    let clicked = lastClick
    lastClick = nil
    switch step {
    case .open(let name):
      try await Desktop.perform(.open(name), target: "", pid: nil, expected: nil)
      let end = ContinuousClock.now + .seconds(5)
      while ContinuousClock.now < end {
        if let app = Desktop.running(name), app.isFinishedLaunching {
          current = app
          listen(to: app)
          if ScreenReader.isBrowser(app.bundleIdentifier) { browser = nil }
          if try await bringToFront(app, within: .milliseconds(500)) {
            pointer?.arrive(in: app, doing: "Open \(name)")
            return
          }
          // Apps of the menu bar need not come to the front.
          if app.activationPolicy != .regular { return }
        }
        try await Task.sleep(for: .milliseconds(25))
      }
      guard current == Desktop.running(name), current != nil else {
        throw Problem("\(name) did not open.")
      }
    case .search(let query): try await browse(to: try WebSearch.url(for: query))
    case .url(let url): try await browse(to: url)
    case .wait: try await Task.sleep(for: .seconds(1))
    case .click(let id):
      if last?.searchFallbackID == id {
        try await focusSearchFallback(id, on: screen)
      } else {
        let (app, element) = try await target(id, on: screen)
        let label = screen.control(id)?.label ?? ""
        // Some controls accept the press and do nothing with it. Asked for again on the very same
        // screen, they get a real click, but never one that could do something twice.
        let isAgain =
          clicked.map { CFEqual($0.element, element) && $0.screen == screen } ?? false
          && !label.isEmpty && !AgentPolicy.isRisky(label)
        try await click(
          element, in: app, doing: Self.verb("Click", screen.control(id)), withMouse: isAgain)
        lastClick = (element, screen)
      }
    case .openItem(let id):
      let (app, element) = try await target(id, on: screen)
      pointer?.point(at: Self.frame(of: element), doing: Self.verb("Open", screen.control(id)), presses: true)
      if ScreenReader.actions(of: element).contains(ScreenReader.openAction),
        AXUIElementPerformAction(element, ScreenReader.openAction as CFString) == .success
      {
        return
      }
      try await clickWithMouse(element, in: app, times: 2)
    case .clickText(let text): try await click(text, on: screen)
    case .menu(let path): try await choose(path, on: screen)
    case .find: break
    case .type(let id, let text, let submit):
      if last?.searchFallbackID == id {
        try await typeViaSearchFallback(text, submit: submit, into: id, on: screen)
      } else {
        let (app, element) = try await target(id, on: screen)
        pointer?.point(
          at: Self.frame(of: element), doing: Self.verb("Type in", screen.control(id)), presses: true)
        try await type(text, submit: submit, into: element, of: app, screen.control(id)!)
      }
    case .press(let key):
      let app = try await front(screen)
      guard let (code, flags) = Self.codes[key] else { throw Problem("That key is not available.") }
      pointer?.point(at: Self.focusFrame(in: app), doing: "Press \(key.rawValue)")
      try post(code, flags, to: app)
    case .scroll(let direction, let id):
      let app = try await front(screen)
      try await scroll(direction, at: id, in: app)
    case .arrange(let arrangement):
      let result = await WindowArranger.shared.arrange(arrangement)
      outcome = StepOutcome(moved: nil, note: result.text, didWork: result.isDone)
    case .draw(let shapes, let clear):
      if clear { _ = Sketch.shared.clear() }
      if shapes.isEmpty {
        outcome = StepOutcome(moved: nil, note: clear ? "Drawing cleared." : "Nothing to draw.", didWork: true)
      } else {
        let id = "step-\(UUID().uuidString)"
        Sketch.shared.add(shapes, to: id)
        let result = await Sketch.shared.finish(id)
        outcome = StepOutcome(moved: nil, note: result.text, didWork: result.isDone)
      }
    case .answer, .ask, .keep, .show, .showMenu: break
    }
  }

  /// A web address opens in the browser of the task, else in the default one.
  private func browse(to url: URL) async throws {
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let inUse = current.flatMap { ScreenReader.isBrowser($0.bundleIdentifier) ? $0.bundleURL : nil }
    guard let browser = browser ?? inUse ?? NSWorkspace.shared.urlForApplication(toOpen: url) else {
      throw Problem("No browser is available.")
    }
    current = try await NSWorkspace.shared.open(
      [url], withApplicationAt: browser, configuration: config)
    newPage = url
    listen(to: current)
    if let current {
      pointer?.arrive(in: current, doing: "Go to \(url.host() ?? "page")", atAddress: true)
    }
  }

  /// Brings the task's app forward and proves it is the one the step was decided for.
  private func front(_ screen: ScreenState) async throws -> NSRunningApplication {
    guard AXIsProcessTrusted() else {
      throw Problem("Windwake needs Accessibility access to act in \(screen.app). Turn it on in Settings.")
    }
    guard let app = current, let last, last.state == screen, last.pid == app.processIdentifier,
      !app.isTerminated
    else { throw Problem("The app changed since the screen was read.") }
    if try await bringToFront(app, within: .seconds(2)) { return app }
    throw Problem("\(screen.app) could not be brought to the front.")
  }

  /// Finds the control again and refuses it when it is no longer what the model saw.
  private func target(_ id: Int, on screen: ScreenState) async throws
    -> (NSRunningApplication, AXUIElement)
  {
    let app = try await front(screen)
    if last?.searchFallbackID == id {
      throw Problem("That search fallback only accepts typing; use type with its id.")
    }
    guard let element = last?.elements[id]?.element, let shown = screen.control(id) else {
      throw Problem("That control is gone.")
    }
    AXUIElementSetMessagingTimeout(element, axTimeout)
    var elementPid: pid_t = 0
    guard AXUIElementGetPid(element, &elementPid) == .success, elementPid == app.processIdentifier
    else { throw Problem("That control changed since the screen was read.") }
    let about = ScreenReader.attributes(
      element,
      [
        kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXPlaceholderValueAttribute,
      ])
    let role = ScreenReader.string(about[0])
    guard !role.isEmpty else {
      throw Problem("That control is gone.")
    }
    let subrole = ScreenReader.string(about[1])
    guard !ScreenReader.isSecure(role: role, subrole: subrole) else {
      throw Problem("Password fields are off limits.")
    }
    let kind = ScreenReader.kind(role)
    let isItem = kind == nil && (ScreenReader.isRow(role) || ScreenReader.isPressable(element))
    guard kind == shown.kind || (isItem && shown.kind == .item) else {
      throw Problem("That control changed since the screen was read.")
    }
    guard (about[2] as? Bool) ?? true else {
      throw Problem("That control is no longer available.")
    }
    let now = ScreenReader.label(
      title: ScreenReader.string(about[3]), detail: ScreenReader.string(about[4]),
      placeholder: ScreenReader.string(about[5]))
    guard now.isEmpty || now == shown.label || (isItem && now.hasPrefix(shown.label)) else {
      throw Problem("That control changed since the screen was read.")
    }
    // A row of a list can be filled with another entry at any time.
    if isItem, now.isEmpty {
      func letters(_ text: String) -> String { text.filter { !$0.isWhitespace } }
      let (inside, name) = (letters(ScreenReader.innerText(element)), letters(shown.label))
      guard inside.hasPrefix(name) || name.hasPrefix(inside) && !inside.isEmpty else {
        throw Problem("That control changed since the screen was read.")
      }
    }
    return (app, element)
  }

  private static func verb(_ verb: String, _ control: ScreenControl?) -> String {
    guard let label = control?.label, !label.isEmpty else { return verb.split(separator: " ").first.map(String.init) ?? verb }
    return verb + " " + label
  }

  /// Where the keys go: the field with the focus, else the window.
  private static func focusFrame(in app: NSRunningApplication) -> CGRect? {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, axTimeout)
    if let focused = ScreenReader.element(
      ScreenReader.attribute(root, kAXFocusedUIElementAttribute)), let rect = frame(of: focused),
      rect.width > 0, rect.height > 0, rect.height < 400
    {
      return rect
    }
    return ScreenReader.window(of: app.processIdentifier).flatMap(frame(of:))
  }

  private func click(
    _ element: AXUIElement, in app: NSRunningApplication, doing label: String? = nil,
    withMouse: Bool = false
  ) async throws {
    try requireControl()
    if let label { pointer?.point(at: Self.frame(of: element), doing: label, presses: true) }
    if !withMouse, AXUIElementPerformAction(element, kAXPressAction as CFString) == .success { return }
    try await clickWithMouse(element, in: app)
  }

  /// Clicks the middle of a control's Accessibility frame, never guessed coordinates, and only if
  /// that very control is what lies there.
  private func clickWithMouse(_ element: AXUIElement, in app: NSRunningApplication, times: Int = 1)
    async throws
  {
    func middle() -> CGPoint? {
      Self.frame(of: element).flatMap { $0.width > 1 && $0.height > 1 ? CGPoint(x: $0.midX, y: $0.midY) : nil }
    }
    var point = middle()
    if point.map({ !isAt($0, element, app) }) ?? true {
      AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
      // Until it is there and stays there.
      _ = try await Self.wait(.milliseconds(200)) {
        let now = middle()
        defer { point = now }
        return now != nil && now == point && isAt(now!, element, app)
      }
      point = middle()
    }
    guard let point else { throw Problem("That control cannot be clicked.") }
    try requireControl()
    try requireOwner(of: point, app)
    guard isAt(point, element, app) else { throw Problem("Something else covers that control.") }
    for time in 1...times {
      for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard
          let event = CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        else { throw Problem("That control cannot be clicked.") }
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event.setIntegerValueField(.mouseEventClickState, value: Int64(time))
        event.post(tap: .cghidEventTap)
      }
    }
  }

  /// True when `element`, something in it, or a box right around it is what lies at `point`.
  private func isAt(_ point: CGPoint, _ element: AXUIElement, _ app: NSRunningApplication) -> Bool {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, axTimeout)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success, let hit
    else { return false }
    return Self.chain(hit, 14).contains { CFEqual($0, element) }
      || Self.chain(element, 3).contains { CFEqual($0, hit) }
  }

  /// An element and the ones around it, from the inside out.
  private static func chain(_ element: AXUIElement, _ limit: Int) -> [AXUIElement] {
    var result = [element]
    while result.count < limit,
      let parent = ScreenReader.element(ScreenReader.attribute(result[result.count - 1], kAXParentAttribute))
    {
      result.append(parent)
    }
    return result
  }

  /// Clicks text that is no control as far as the page says.
  private func click(_ text: String, on screen: ScreenState) async throws {
    let app = try await front(screen)
    guard let line = screen.line(named: text), let last, last.places.indices.contains(line),
      let element = last.places[line]?.element
    else { throw Problem("That exact text is not in view, or it is there more than once.") }
    // What it says must still be there, and a control around it has a name and rules of its own.
    guard ScreenState.isSame(ScreenReader.innerText(element), text) else {
      throw Problem("That text changed since the screen was read.")
    }
    for box in Self.chain(element, 14) {
      let role = ScreenReader.string(ScreenReader.attribute(box, kAXRoleAttribute))
      guard role != "AXWebArea", role != kAXWindowRole else { break }
      let isControl = ScreenReader.kind(role) != nil
      guard isControl || ScreenReader.isPressable(box) else { continue }
      let inside = ScreenReader.innerText(box)
      if isControl || inside.count <= 400 {
        throw Problem("That text belongs to the control “\(ScreenState.clean(inside, 60))”. Click that by its id.")
      }
    }
    pointer?.point(at: Self.frame(of: element), doing: "Click \(text)", presses: true)
    try await clickWithMouse(element, in: app)
  }

  // MARK: The menu bar

  private func menu(_ path: [String], of app: NSRunningApplication) async throws -> MenuBar.Path {
    let (pid, name) = (app.processIdentifier, name(of: app))
    return try await Task.detached(priority: .userInitiated) { try MenuBar.find(path, pid: pid, app: name) }.value
  }

  func menuNames(_ path: [String], on screen: ScreenState) async throws -> [String] {
    guard let app = current, name(of: app) == screen.app else { return path }
    return try await menu(path, of: app).names
  }

  private func choose(_ path: [String], on screen: ScreenState) async throws {
    let app = try await front(screen)
    let found = try await menu(path, of: app)
    try Task.checkCancellation()
    // The names were judged, so only a command with just these names is chosen.
    guard found.names == path else {
      throw Problem("That menu changed. It has “\(ScreenState.clean(found.names.joined(separator: " > "), 100))” now.")
    }
    guard let item = found.items.last, let top = found.items.first else { return }
    let (isMenu, isEnabled, place) = await Task.detached(priority: .userInitiated) {
      (MenuBar.opensMenu(item.element), MenuBar.isEnabled(item.element), Self.frame(of: top.element))
    }.value
    try Task.checkCancellation()
    guard !isMenu else {
      throw Problem("“\(ScreenState.clean(found.names.last ?? "", 60))” is a menu. Name the command in it too.")
    }
    guard isEnabled else {
      throw Problem("“\(ScreenState.clean(found.names.joined(separator: " > "), 100))” is greyed out now.")
    }
    try requireControl()
    guard app.isActive else { throw Problem("\(screen.app) is not in front any more.") }
    pointer?.point(at: place, doing: "Choose \(found.names.last ?? "")", presses: true)
    let result = await Task.detached(priority: .userInitiated) {
      AXUIElementSetMessagingTimeout(item.element, 1)
      return AXUIElementPerformAction(item.element, kAXPressAction as CFString)
    }.value
    // An app that opens a question at once answers only when that is closed.
    guard result == .success || result == .cannotComplete else { throw Problem("That command could not be chosen.") }
  }

  // MARK: Showing instead of doing

  private var guide: Guide?
  /// The user did nothing for so long that the task has no use any more.
  var onIdleGuide: (() -> Void)?

  /// What the user said while the place was still being looked up.
  private var earlyEnd: Guide.End?

  func endShow(isDone: Bool) {
    let end: Guide.End = isDone ? .next : .left
    if let guide { guide.finish(end) } else { earlyEnd = end }
  }

  private func show(_ step: AgentStep, on screen: ScreenState) async throws {
    outcome = nil
    before = nil
    isUntouched = false
    lastClick = nil
    earlyEnd = nil
    let app = try await front(screen)
    let (text, waits): (String, Bool)
    let takesText: Bool
    let look: @Sendable () -> Guide.Place?
    switch step {
    case .show(let id, let words, let isWaiting):
      guard let element = last?.elements[id]?.element, let control = screen.control(id) else {
        throw Problem("That control is gone.")
      }
      (text, waits, takesText) = (words, isWaiting, control.acceptsText)
      AXUIElementSetMessagingTimeout(element, axTimeout)
      let ref = AXRef(element: element)
      let pid = app.processIdentifier, isField = takesText
      let window = await Task.detached(priority: .userInitiated) {
        ScreenReader.window(of: pid).map { AXRef(element: $0) }
      }.value
      look = {
        guard var rect = Self.frame(of: ref.element), rect.width > 1, rect.height > 1 else { return nil }
        // Scrolled out of its window it is still there, but not to be seen.
        if let frame = window.flatMap({ Self.frame(of: $0.element) }) {
          rect = rect.intersection(frame)
          guard !rect.isNull, rect.width >= 2, rect.height >= 2 else { return nil }
        }
        return Guide.Place(rect: rect, isFocused: isField && Self.hasCursor(ref.element, rect, pid))
      }
      if await Task.detached(operation: look).value == nil {
        await Task.detached { _ = AXUIElementPerformAction(ref.element, "AXScrollToVisible" as CFString) }.value
        for _ in 0..<10 {
          try await Task.sleep(for: .milliseconds(50))
          if await Task.detached(operation: look).value != nil { break }
        }
      }
    case .showMenu(let path, let words):
      let found = try await menu(path, of: app)
      (text, waits, takesText) = (words, true, false)
      look = { MenuBar.shown(found).map { Guide.Place(rect: $0.rect, isLast: $0.isLast) } }
    default: return
    }
    guard let place = await Task.detached(operation: look).value else { throw Problem("That is not to be seen now.") }
    try Task.checkCancellation()
    pointer?.remove()
    guard waits else {
      guard Marks.shared.show(at: place.rect, saying: text, keepsOthers: true) else { throw Problem("That is not to be seen now.") }
      Marks.shared.leave(after: .seconds(25))
      outcome = StepOutcome(note: "shown to the user", didWork: true)
      return
    }
    let guide = Guide(app: app, text: text, takesText: takesText, look: look)
    self.guide = guide
    if let earlyEnd { guide.finish(earlyEnd) }
    before = last?.state
    listen(to: app)
    changes?.onChange = { [weak guide] in guide?.screenChanged() }
    let end = await guide.wait(from: place)
    changes?.onChange = nil
    self.guide = nil
    try Task.checkCancellation()
    patience = end == .done ? .milliseconds(900) : .milliseconds(200)
    switch end {
    case .done: outcome = StepOutcome(note: "the user did it", didWork: true)
    case .next: outcome = StepOutcome(note: "the user says that it is done", didWork: true)
    case .gone: outcome = StepOutcome(note: "it went away before the user did it; show what fits the screen now", didWork: false)
    case .left: outcome = StepOutcome(note: "the user said something else instead", didWork: true)
    case .idle: onIdleGuide?()
    }
    // What they did may have led to another app.
    guard end == .done || end == .next else { return }
    try await Task.sleep(for: .milliseconds(150))
    if let front = NSWorkspace.shared.frontmostApplication, front != app, front != .current, front.activationPolicy == .regular {
      current = front
      before = nil
    }
  }

  func reveal(line: Int, on screen: ScreenState) async throws {
    let app = try await front(screen)
    try requireControl()
    guard let last, last.places.indices.contains(line), let element = last.places[line]?.element else {
      throw Problem("That is gone.")
    }
    AXUIElementSetMessagingTimeout(element, axTimeout)
    AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
    _ = try await Self.wait(.milliseconds(400)) {
      Self.frame(of: element).map { $0.width > 1 && $0.height > 1 } ?? false
    }
    pointer?.point(at: Self.frame(of: element), doing: "Found in \(name(of: app))")
  }

  /// Whether typing goes into this field. On some pages the cursor is in a part of it.
  nonisolated private static func hasCursor(_ element: AXUIElement, _ rect: CGRect, _ pid: pid_t) -> Bool {
    if ScreenReader.attribute(element, kAXFocusedAttribute) as? Bool == true { return true }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.3)
    guard let focused = ScreenReader.element(ScreenReader.attribute(app, kAXFocusedUIElementAttribute)) else { return false }
    if CFEqual(focused, element) { return true }
    guard let inside = frame(of: focused), inside.width > 1, inside.height > 1 else { return false }
    return rect.insetBy(dx: -4, dy: -4).contains(inside)
  }

  nonisolated private static func frame(of element: AXUIElement) -> CGRect? {
    let place = ScreenReader.attributes(element, [kAXPositionAttribute, kAXSizeAttribute])
    return ScreenReader.frame(place[0], place[1])
  }

  private func requireOwner(of point: CGPoint, _ app: NSRunningApplication) throws {
    func owner() -> pid_t? {
      var hit: AXUIElement?
      var pid: pid_t = 0
      guard
        AXUIElementCopyElementAtPosition(
          AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
        let hit, AXUIElementGetPid(hit, &pid) == .success
      else { return nil }
      return pid
    }
    var found = owner()
    // The pointer lets every click through, but Accessibility may still find its window first.
    if found == ProcessInfo.processInfo.processIdentifier, let pointer, pointer.isVisible {
      found = pointer.whileHidden(owner)
    }
    guard found == app.processIdentifier else {
      throw Problem("Another window covers that control.")
    }
  }

  /// Opens a known app's search with its bounded shortcut, waits for a control to focus, and
  /// accepts it only when it is a non-secure, enabled search text field owned by the same pid.
  private func focusedSearchField(
    in app: NSRunningApplication, shortcut: AXSearchShortcut
  ) async throws -> (element: AXUIElement, snapshot: AXFocusedControl) {
    let appName = name(of: app)
    let pid = app.processIdentifier
    func currentFocus() -> (
      element: AXUIElement, snapshot: AXFocusedControl, verdict: AXFocusVerdict
    )? {
      guard let found = Desktop.focusedControl(pid: pid) else { return nil }
      return (
        found.element, found.snapshot,
        AXFocusValidator.validate(found.snapshot, expectedPID: pid, appName: appName)
      )
    }
    if let current = currentFocus(), current.verdict == .verifiedSearchField {
      return (current.element, current.snapshot)
    }
    guard !IsSecureEventInputEnabled() else {
      throw Problem("A password prompt is open; nothing was typed.")
    }
    try post(shortcut.keyCode, shortcut.usesCommand ? .maskCommand : [], to: app)
    let deadline = ContinuousClock.now + .milliseconds(AXSearchNavigation.focusTimeoutMilliseconds)
    var lastReason = "Focus did not move to a search field."
    var checks = 0
    while ContinuousClock.now < deadline, checks < AXSearchNavigation.maximumFocusChecks {
      try await Task.sleep(for: .milliseconds(AXSearchNavigation.focusPollIntervalMilliseconds))
      try Task.checkCancellation()
      guard app.isActive else {
        throw Problem("Focus moved away from \(appName) before search opened; nothing was typed.")
      }
      guard !IsSecureEventInputEnabled() else {
        throw Problem("A password prompt is open; nothing was typed.")
      }
      if let found = currentFocus() {
        switch found.verdict {
        case .verifiedSearchField:
          return (found.element, found.snapshot)
        case .rejected(let reason):
          lastReason = reason
        }
      } else {
        lastReason = "No control has focus in \(appName)."
      }
      checks += 1
    }
    throw Problem(AXSupport.searchFallbackFailure(appName: appName, reason: lastReason))
  }

  /// Navigates to the known app search field with its shortcut and verifies focus, without typing.
  private func focusSearchFallback(_ id: Int, on screen: ScreenState) async throws {
    let app = try await front(screen)
    guard last?.searchFallbackID == id, let control = screen.control(id), control.isSearch else {
      throw Problem("That search fallback is gone; read the screen again.")
    }
    guard let shortcut = AXSearchNavigation.shortcut(forBundleIdentifier: app.bundleIdentifier)
    else {
      throw Problem(AXSupport.missingSearchFieldNotice(appName: screen.app))
    }
    guard !IsSecureEventInputEnabled() else {
      throw Problem("A password prompt is open; nothing was typed.")
    }
    _ = try await focusedSearchField(in: app, shortcut: shortcut)
  }

  /// Safe fallback when AX exposes no search field: navigate with the app's known shortcut, verify
  /// that focus really is on a search text field, then type. Never presses Return or sends.
  private func typeViaSearchFallback(
    _ text: String, submit: Bool, into id: Int, on screen: ScreenState
  ) async throws {
    let app = try await front(screen)
    guard last?.searchFallbackID == id, let control = screen.control(id), control.isSearch else {
      throw Problem("That search fallback is gone; read the screen again.")
    }
    guard let shortcut = AXSearchNavigation.shortcut(forBundleIdentifier: app.bundleIdentifier)
    else {
      throw Problem(AXSupport.missingSearchFieldNotice(appName: screen.app))
    }
    guard !submit else {
      throw Problem(AXSupport.searchFallbackSubmitRefusal(appName: screen.app))
    }
    guard !text.isEmpty else {
      throw Problem("Enter a search query.")
    }
    guard !text.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) else {
      throw Problem(AXSupport.searchFallbackNewlineRefusal(appName: screen.app))
    }
    guard !IsSecureEventInputEnabled() else {
      throw Problem("A password prompt is open; nothing was typed.")
    }
    let (element, snapshot) = try await focusedSearchField(in: app, shortcut: shortcut)
    guard app.isActive, !IsSecureEventInputEnabled() else {
      throw Problem("Focus moved before typing; nothing was typed.")
    }
    let verdict = AXFocusValidator.validate(
      snapshot, expectedPID: app.processIdentifier, appName: screen.app)
    guard verdict == .verifiedSearchField else {
      let reason: String
      if case .rejected(let rejection) = verdict { reason = rejection } else { reason = "Focus changed." }
      throw Problem(AXSupport.searchFallbackFailure(appName: screen.app, reason: reason))
    }
    guard let current = Desktop.focusedControl(pid: app.processIdentifier),
      CFEqual(current.element, element)
    else {
      throw Problem(
        AXSupport.searchFallbackFailure(
          appName: screen.app, reason: "Focus changed just before typing."))
    }
    let fallbackControl = ScreenControl(
      id: id, kind: .field, label: control.label, isSearch: true)
    try await type(text, submit: false, into: element, of: app, fallbackControl)
    fallbackSearchValues[app.processIdentifier] = text
  }

  private func type(
    _ text: String, submit: Bool, into element: AXUIElement, of app: NSRunningApplication,
    _ control: ScreenControl
  ) async throws {
    AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let hasFocus = { ScreenReader.attribute(element, kAXFocusedAttribute) as? Bool == true }
    if try await !Self.wait(.milliseconds(120), until: hasFocus) {
      try await click(element, in: app)
      _ = try await Self.wait(.milliseconds(200), until: hasFocus)
    }
    // Keys go to whatever has focus, so it must be this very field.
    let root = AXUIElementCreateApplication(app.processIdentifier)
    func focused() -> AXUIElement? {
      ScreenReader.element(ScreenReader.attribute(root, kAXFocusedUIElementAttribute))
    }
    guard let now = focused(), CFEqual(now, element) else {
      // Many search boxes only open a larger one. The rules must see that one first.
      if let now = focused(),
        let kind = ScreenReader.kind(ScreenReader.string(ScreenReader.attribute(now, kAXRoleAttribute))),
        kind == .field || kind == .area
      {
        throw FieldMoved()
      }
      throw Problem("The field did not take focus.")
    }
    guard !IsSecureEventInputEnabled() else { throw Problem("A password prompt is open.") }

    // A single-line field is replaced; a longer text only gets more, so nothing is lost.
    let value = { ScreenReader.string(ScreenReader.attribute(element, kAXValueAttribute)) }
    let old = control.kind == .field ? value() : ""
    if !old.isEmpty, old == text {
      if submit { try post(36, [], to: app) }
      return
    }
    if !old.isEmpty { try await empty(element, old, of: app) }
    for chunk in Self.chunks(text) {
      try Task.checkCancellation()
      try requireControl()
      guard app.isActive else { throw Problem("Focus moved away while typing.") }
      if chunk == "\n" {
        // In a chat, Return alone would send the first line.
        try post(36, AgentPolicy.isMessage(control) ? .maskShift : [], to: app)
      } else {
        let units = Array(chunk.utf16)
        for down in [true, false] {
          guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else {
            throw Problem("Typing is unavailable.")
          }
          event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
          event.flags = []
          event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
          event.postToPid(app.processIdentifier)
        }
      }
      try await Task.sleep(for: .milliseconds(12))
    }
    // The keys are on their way; the field shows when they have arrived. Return comes only then: a
    // slow page would search for half of the words, or for the old ones.
    let end = String(text.suffix(60))
    let hasArrived = try await Self.wait(.milliseconds(submit ? 1200 : 150)) {
      ScreenState.contains(value(), end) && (old.isEmpty || value() != old + text)
    }
    // Never send or search for the old text and the new one run together.
    if !old.isEmpty, value() == old + text {
      let preview = String((old + text).prefix(120))
      throw Problem("The old text could not be replaced; the field now has “\(preview)”.")
    }
    guard submit else { return }
    guard hasArrived else {
      throw Problem("The text did not show up in the field, so Return was not pressed. Check the field.")
    }
    guard let now = focused(), CFEqual(now, element) else {
      throw Problem("The cursor left the field while typing, so Return was not pressed.")
    }
    try post(36, [], to: app)
  }

  /// Looks again every few milliseconds, for at most `time`.
  private static func wait(_ time: Duration, until isDone: () -> Bool) async throws -> Bool {
    let end = ContinuousClock.now + time
    while !isDone() {
      if ContinuousClock.now >= end { return false }
      try await Task.sleep(for: .milliseconds(10))
    }
    return true
  }

  /// Selects what a field holds, so that typing replaces it. Browsers ignore ⌘A sent to them this
  /// way in some pages, so the selection is checked and the text deleted if need be.
  private func empty(_ element: AXUIElement, _ old: String, of app: NSRunningApplication)
    async throws
  {
    let length = old.utf16.count
    var range = CFRange(location: 0, length: length)
    if let all = AXValueCreate(.cfRange, &range) {
      AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, all)
    }
    let isSelected = try await Self.wait(.milliseconds(150)) {
      var now = CFRange()
      guard let raw = ScreenReader.attribute(element, kAXSelectedTextRangeAttribute),
        CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cfRange, &now)
      else { return false }
      return now.location == 0 && now.length >= length
    }
    if isSelected { return }
    guard old.count <= 200 else { throw Problem("The text in that field could not be replaced.") }
    try post(124, .maskCommand, to: app)
    for _ in 0..<old.count {
      try post(51, [], to: app)
      try await Task.sleep(for: .milliseconds(5))
    }
    _ = try await Self.wait(.milliseconds(80)) {
      ScreenReader.string(ScreenReader.attribute(element, kAXValueAttribute)).isEmpty
    }
  }

  /// Key events carry about 20 UTF-16 units; characters are never split.
  static func chunks(_ text: String) -> [String] {
    var result: [String] = []
    var part = ""
    for character in text {
      if character.isNewline {
        if !part.isEmpty { result.append(part) }
        result.append("\n")
        part = ""
        continue
      }
      if !part.isEmpty, part.utf16.count + character.utf16.count > 18 {
        result.append(part)
        part = ""
      }
      part.append(character)
    }
    if !part.isEmpty { result.append(part) }
    return result
  }

  /// Moves the part of the window that holds control `id`, or the part in its middle, by most of what
  /// that part shows, and tells whether anything moved.
  private func scroll(_ direction: String, at id: Int?, in app: NSRunningApplication) async throws {
    try requireControl()
    guard let last, let window = ScreenReader.window(of: app.processIdentifier),
      let bounds = Self.frame(of: window), bounds.width > 0, bounds.height > 0
    else { throw Problem("Nothing to scroll.") }
    let isSideways = direction == "left" || direction == "right"
    let isBack = direction == "up" || direction == "left"
    func length(_ rect: CGRect) -> CGFloat { isSideways ? rect.width : rect.height }

    var part: CGRect?
    var spots: [CGPoint] = []
    let anchor = id.flatMap { last.elements[$0]?.element }
    if let id {
      guard let anchor else { throw Problem("Control \(id) is gone.") }
      if Self.frame(of: anchor).map({ $0.width < 2 || $0.height < 2 }) ?? true {
        AXUIElementPerformAction(anchor, "AXScrollToVisible" as CFString)
        _ = try await Self.wait(.milliseconds(150)) {
          Self.frame(of: anchor).map { $0.width >= 2 && $0.height >= 2 } ?? false
        }
      }
      // The smallest box around it that is large enough to be what scrolls.
      part = Self.chain(anchor, 14).lazy.compactMap(Self.frame(of:)).map { $0.intersection(bounds) }
        .first { !$0.isEmpty && self.isPart($0, length: length($0)) }
      if let rect = Self.frame(of: anchor)?.intersection(bounds), !rect.isEmpty {
        spots.append(CGPoint(x: rect.midX, y: rect.midY))
      }
      if let part { spots.append(CGPoint(x: part.midX, y: part.midY)) }
    } else {
      // Windwake itself floats over a corner, so try more than the middle.
      spots = [(0.5, 0.5), (0.35, 0.6), (0.65, 0.75), (0.25, 0.8)].map {
        CGPoint(x: bounds.minX + bounds.width * $0.0, y: bounds.minY + bounds.height * $0.1)
      }
    }
    guard let point = spots.first(where: { (try? requireOwner(of: $0, app)) != nil }) else {
      throw Problem("Another window covers \(app.localizedName ?? "the app").")
    }
    if part == nil {
      let root = AXUIElementCreateApplication(app.processIdentifier)
      AXUIElementSetMessagingTimeout(root, axTimeout)
      var hit: AXUIElement?
      if AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success, let hit {
        part = Self.chain(hit, 14).lazy.compactMap(Self.frame(of:)).map { $0.intersection(bounds) }
          .first { !$0.isEmpty && self.isPart($0, length: length($0)) }
      }
    }
    let area = part ?? bounds
    let before = samples(in: area, of: last)
    pointer?.point(at: point, doing: "Scroll \(direction)")
    // A little less than it shows, so that nothing is skipped.
    let distance = Int32(length(area) * 0.8) * (isBack ? 1 : -1)
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
        wheel1: isSideways ? 0 : distance, wheel2: isSideways ? distance : 0, wheel3: 0)
    else { throw Problem("Nothing to scroll.") }
    event.location = point
    event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
    event.post(tap: .cghidEventTap)
    if try await hasMoved(before) {
      outcome = StepOutcome(moved: true, note: nil)
      return
    }
    try requireControl()
    // Not every part listens to the wheel. What comes next in that direction can be asked for.
    if let next = hiddenNeighbor(isBack: isBack, isSideways: isSideways, anchor: anchor, id: id, in: last) {
      AXUIElementPerformAction(next, "AXScrollToVisible" as CFString)
      if try await hasMoved(before + [Sample(next)]) {
        outcome = StepOutcome(moved: true, note: nil)
        return
      }
    }
    outcome = StepOutcome(
      moved: false,
      note: "nothing moved: this part is at its end that way or does not scroll. For another part give the id of a control in it")
  }

  private func isPart(_ rect: CGRect, length: CGFloat) -> Bool {
    length >= 200 && min(rect.width, rect.height) >= 20
  }

  /// Where something was and what it said, to see whether it moved. Long lists reuse their rows: they
  /// stay in place and say something else.
  @MainActor private struct Sample {
    let element: AXUIElement
    let frame: CGRect?
    let text: String
    init(_ element: AXUIElement) {
      self.element = element
      frame = DesktopWorld.frame(of: element)
      text = ScreenReader.innerText(element, limit: 6)
    }
    var isSame: Bool {
      let now = Sample(element)
      guard let old = frame, let new = now.frame else { return frame == now.frame && text == now.text }
      return abs(old.minX - new.minX) < 2 && abs(old.minY - new.minY) < 2
        && abs(old.width - new.width) < 2 && abs(old.height - new.height) < 2 && text == now.text
    }
  }

  /// Up to 10 things in view inside `area`, from its start to its end.
  private func samples(in area: CGRect, of read: ScreenRead) -> [Sample] {
    let shown = read.places.indices.filter { !read.state.hidden.contains($0) }.compactMap { read.places[$0]?.element }
    let step = max(1, shown.count / 60)
    let inside = stride(from: 0, to: shown.count, by: step).map { shown[$0] }.filter {
      Self.frame(of: $0).map { $0.width > 1 && $0.height > 1 && area.contains(CGPoint(x: $0.midX, y: $0.midY)) }
        ?? false
    }
    let gap = max(1, inside.count / 10)
    return stride(from: 0, to: inside.count, by: gap).prefix(10).map { Sample(inside[$0]) }
  }

  /// Waits for a move to begin, at most 400 ms, and then for it to end.
  private func hasMoved(_ before: [Sample]) async throws -> Bool {
    guard !before.isEmpty else {
      try await Task.sleep(for: .milliseconds(300))
      return true
    }
    guard try await Self.wait(.milliseconds(400), until: { before.contains { !$0.isSame } }) else { return false }
    var last = before.map { Self.frame(of: $0.element) }
    for _ in 0..<12 {
      try await Task.sleep(for: .milliseconds(40))
      let now = before.map { Self.frame(of: $0.element) }
      if now == last { break }
      last = now
    }
    return true
  }

  /// The first thing out of view after what is in view, or before it.
  private func hiddenNeighbor(
    isBack: Bool, isSideways: Bool, anchor: AXUIElement?, id: Int?, in read: ScreenRead
  ) -> AXUIElement? {
    let state = read.state
    var from: Int?
    if let id { from = state.lines.firstIndex { if case .control(let c) = $0 { c.id == id } else { false } } }
    guard let start = from ?? (isBack ? state.inView?.lowerBound : state.inView.map { $0.upperBound - 1 }) else {
      return nil
    }
    // Sideways without a part to do it in means nothing.
    if isSideways, anchor == nil { return nil }
    let around = anchor.map { Array(Self.chain($0, 4).dropFirst()) } ?? []
    let order = isBack ? Array(stride(from: start, through: 0, by: -1)) : Array(start..<state.lines.count)
    for index in order.prefix(anchor == nil ? 2000 : 200) where state.hidden.contains(index) {
      guard let element = read.places[index]?.element else { continue }
      guard !around.isEmpty else { return element }
      if Self.chain(element, 4).contains(where: { box in around.contains { CFEqual($0, box) } }) { return element }
    }
    return nil
  }

  private func post(_ code: CGKeyCode, _ flags: CGEventFlags, to app: NSRunningApplication) throws {
    try requireControl()
    guard app.isActive else { throw Problem("Focus moved away.") }
    for down in [true, false] {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
        throw Problem("That key is unavailable.")
      }
      event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
      event.flags = flags
      event.postToPid(app.processIdentifier)
    }
  }

  /// One key in the app in front, or a media key of the Mac, asked for in so many words.
  static func press(_ command: QuickCommand, in front: NSRunningApplication?) async throws {
    if let wanted = command.wants {
      guard let isAlready = SwitchState.isAlready(wanted, in: front) else {
        throw Problem("Your Mac does not say whether that is on, so I left it as it is.")
      }
      if isAlready {
        if command == .play { throw Problem("Something is playing already. Say “play or pause” to press the key anyway.") }
        return
      }
    }
    let playing = command == .pause ? SwitchState.playing() : nil
    try await send(command, to: front)
    // The key goes to one player, and what was heard may have been another app: then it has just
    // started something, and is pressed once more.
    if let playing {
      // A short sound of another app is over by then, and music that did stop is not started again.
      try? await Task.sleep(for: .milliseconds(1200))
      if let now = SwitchState.playing(), now.isStrictSuperset(of: playing) {
        try await send(command, to: front)
        throw Problem("What is playing does not listen to the pause key.")
      }
    }
  }

  private static func send(_ command: QuickCommand, to front: NSRunningApplication?) async throws {
    switch command.press {
    case .media(let key):
      for state in [0xA, 0xB] {
        guard
          let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)), timestamp: 0,
            windowNumber: 0, context: nil, subtype: 8, data1: Int(key) << 16 | state << 8, data2: -1)?
            .cgEvent
        else { throw Problem("That key is unavailable.") }
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event.post(tap: .cghidEventTap)
      }
    case .key(let code, let holdsCommand, let shift, let control):
      guard let front, !front.isTerminated else { throw Problem("No app is in front.") }
      let name = front.localizedName ?? "This app"
      guard !AgentPolicy.isBlocked(app: name), !AgentPolicy.isBlocked(bundleID: front.bundleIdentifier) else {
        throw Problem("\(name) is off limits for Windwake.")
      }
      guard AXIsProcessTrusted() else { throw Problem("Windwake needs Accessibility access for that.") }
      if command.needsBrowser, !ScreenReader.isBrowser(front.bundleIdentifier) {
        // The Finder and others go back too, but their tabs and pages are something else.
        guard command == .back || command == .forward else { throw Problem("\(name) is no browser.") }
      }
      // The bar gives the keyboard back a moment before.
      for _ in 0..<20 where !front.isActive { try await Task.sleep(for: .milliseconds(25)) }
      guard front.isActive else { throw Problem("Focus moved away.") }
      var flags: CGEventFlags = []
      if holdsCommand { flags.insert(.maskCommand) }
      if shift { flags.insert(.maskShift) }
      if control { flags.insert(.maskControl) }
      for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
          throw Problem("That key is unavailable.")
        }
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event.flags = flags
        event.postToPid(front.processIdentifier)
      }
    }
  }

  private static let codes: [AgentKey: (CGKeyCode, CGEventFlags)] = [
    .enter: (36, []), .escape: (53, []), .tab: (48, []), .up: (126, []), .down: (125, []),
    .left: (123, []), .right: (124, []), .newTab: (17, .maskCommand), .closeTab: (13, .maskCommand),
    .find: (3, .maskCommand), .reload: (15, .maskCommand), .back: (33, .maskCommand),
    .address: (37, .maskCommand), .new: (45, .maskCommand), .pageUp: (116, []), .pageDown: (121, []),
    .home: (115, []), .end: (119, []),
  ]
}
