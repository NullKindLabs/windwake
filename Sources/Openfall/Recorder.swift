import AppKit
import ApplicationServices
import OpenfallCore

/// Watches the user do something once, so that it can be done for them later. It runs only between
/// "watch me" and "done", says so on screen all that time, and keeps what things are called and what
/// stood in a field when it was left. Which keys were pressed is never kept.
@MainActor @Observable final class Recorder {
  private(set) var isOn = false
  private(set) var name = ""
  /// One time of watching. What is still being read when it ends belongs to it and to no later one.
  @MainActor @Observable final class Session {
    fileprivate(set) var lesson = Lesson()
    @ObservationIgnored fileprivate var isCancelled = false
  }
  private(set) var session = Session()
  var lesson: Lesson { session.lesson }

  /// Keeps what was shown. Returns what the user is told.
  @ObservationIgnored var save: (String, [TaughtStep]) throws -> String = { _, _ in "" }
  @ObservationIgnored var tell: (String) -> Void = { _ in }
  @ObservationIgnored var onChange: () -> Void = {}

  @ObservationIgnored private var monitor: Any?
  @ObservationIgnored private var observer: NSObjectProtocol?
  /// What was read goes into the lesson in the order in which it was done.
  @ObservationIgnored private var line: Task<Void, Never>?
  /// The field the user is in, as it was when they came.
  @ObservationIgnored private var field: LessonReader.Field?
  @ObservationIgnored private var keys = 0
  @ObservationIgnored private var hasPasted = false
  @ObservationIgnored private var looking: Task<LessonReader.Field?, Never>?
  /// Whether there is a field is not known yet.
  @ObservationIgnored private var isLooking = false
  /// The field the cursor was in already when the app came to the front, and the keys until then.
  @ObservationIgnored private var entry: (field: Task<LessonReader.Field?, Never>?, keys: UInt32)?
  /// The field that was left last.
  @ObservationIgnored private var lastVisit: Task<LessonReader.Field?, Never>?
  @ObservationIgnored private var reading: Task<LessonReader.Text?, Never>?
  /// A reading that has not begun yet takes later keys along.
  @ObservationIgnored private var willRead = false
  /// The menu bar is open, so letting go of the button may choose something.
  @ObservationIgnored private var isInMenu = false
  @ObservationIgnored private var woken: [pid_t: String] = [:]
  @ObservationIgnored private var ending: Task<Void, Never>?

  func start(_ name: String, in app: NSRunningApplication?) throws {
    guard !isOn else { throw Problem("I am watching you already. Say “done” first.") }
    guard AXIsProcessTrusted() else { throw Problem("Windwake needs Accessibility access to see what you do.") }
    self.name = name
    session = Session()
    isOn = true
    let front = NSWorkspace.shared.frontmostApplication
    enter(front == .current ? app ?? front : front)
    observer = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      MainActor.assumeIsolated { self?.enter(app) }
    }
    monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown]) {
      [weak self] event in
      guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != DesktopWorld.eventTag else { return }
      let spot = event.cgEvent?.location ?? .zero
      MainActor.assumeIsolated { self?.heard(event, at: spot) }
    }
    // Forgotten recordings end by themselves.
    ending = Task { [weak self] in
      try? await Task.sleep(for: .seconds(900), tolerance: .seconds(10))
      if !Task.isCancelled { self?.finish() }
    }
    onChange()
  }

  #if DEBUG
    /// For pictures: looks like watching, and hears nothing.
    func pretend(_ name: String, _ lesson: Lesson) {
      (self.name, isOn) = (name, true)
      session.lesson = lesson
    }
    func endPretending() { isOn = false }
  #endif

  func cancel() {
    guard isOn else { return }
    session.isCancelled = true
    stop()
    session = Session()
    tell("I kept nothing.")
  }

  /// Keeps it, once the last thing is read.
  func finish() {
    guard isOn else { return }
    leaveField(isSubmit: false)
    let (last, session, name) = (line, session, name)
    stop()
    Task { [weak self] in
      await last?.value
      guard let self else { return }
      let steps = session.lesson.steps
      if self.session === session { self.session = Session() }
      do {
        guard !steps.allSatisfy({ if case .open = $0 { true } else { false } }) || steps.count > 1 else {
          throw Problem("I saw nothing that I could do again, so I kept nothing.")
        }
        tell(try save(name, steps))
      } catch { tell(error.localizedDescription) }
    }
  }

  private func stop() {
    isOn = false
    if let monitor { NSEvent.removeMonitor(monitor) }
    if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    (monitor, observer) = (nil, nil)
    ending?.cancel()
    looking?.cancel()
    (field, looking, reading, line, keys, hasPasted, isInMenu) = (nil, nil, nil, nil, 0, false, false)
    (isLooking, willRead, lastVisit, entry) = (false, false, nil, nil)
    let asleep = woken.filter { NSRunningApplication(processIdentifier: $0.key) != nil }
    woken = [:]
    if !asleep.isEmpty { Task.detached(priority: .utility) { for (pid, flag) in asleep { LessonReader.wake(pid, flag, false) } } }
    onChange()
  }

  /// Takes a result into the lesson after all that came before it.
  private func add(_ read: @escaping @Sendable () async -> (@Sendable (inout Lesson) -> Void)?) {
    // The reading begins now, while the thing is still there; only its result waits.
    let now = Task.detached(priority: .userInitiated) { await read() }
    let before = line, session = session
    line = Task { [weak self] in
      await before?.value
      guard let change = await now.value, !session.isCancelled else { return }
      change(&session.lesson)
      if let self, self.isOn, self.session === session, session.lesson.isFull { self.finish() }
    }
  }

  // MARK: What happens

  private func enter(_ app: NSRunningApplication?) {
    guard let app, app != .current, app.activationPolicy == .regular else { return }
    leaveField(isSubmit: false)
    let name = PointedReader.name(of: app)
    guard !Self.isOffLimits(app, name) else {
      return add { { $0.did("Do your part in \(name).") } }
    }
    add { { $0.went(to: name) } }
    // Browsers tell what is on a page only once they are asked to.
    if let flag = ScreenReader.pageFlag(app), woken[app.processIdentifier] == nil {
      let pid = app.processIdentifier, session = session
      Task { [weak self] in
        guard await Task.detached(priority: .userInitiated, operation: { LessonReader.wake(pid, flag, true) }).value else { return }
        if let self, self.isOn, self.session === session { return self.woken[pid] = flag }
        Task.detached(priority: .utility) { LessonReader.wake(pid, flag, false) }
      }
    }
    lookForField()
    entry = (looking, Self.allKeys)
  }
  /// How many keys were pressed on this Mac, and never which. It counts on in password fields too.
  private static var allKeys: UInt32 { CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) }

  private static func isOffLimits(_ app: NSRunningApplication, _ name: String) -> Bool {
    AgentPolicy.isBlocked(app: name) || AgentPolicy.isBlocked(bundleID: app.bundleIdentifier)
  }
  private var front: (pid: pid_t, isBrowser: Bool)? {
    guard let app = NSWorkspace.shared.frontmostApplication, app != .current,
      !Self.isOffLimits(app, PointedReader.name(of: app))
    else { return nil }
    return (app.processIdentifier, ScreenReader.isBrowser(app.bundleIdentifier))
  }

  private func heard(_ event: NSEvent, at spot: CGPoint) {
    switch event.type {
    case .leftMouseDown: pressed(at: spot, isDouble: event.clickCount == 2)
    case .leftMouseUp:
      // One long press opens a menu and chooses in it.
      if isInMenu { chosen(at: spot) }
    case .rightMouseDown:
      leaveField(isSubmit: false)
      let own = getpid()
      add {
        guard let hit = LessonReader.hit(at: spot, own: own), !hit.isOffLimits else { return nil }
        return { $0.did("Right-click \(hit.name.isEmpty ? "here" : "“\(hit.name)”").") }
      }
    case .keyDown: typed(event)
    default: break
    }
  }

  private func pressed(at spot: CGPoint, isDouble: Bool) {
    leaveField(isSubmit: false)
    let own = getpid()
    let hit = Task.detached(priority: .userInitiated) { LessonReader.hit(at: spot, own: own) }
    add {
      guard let hit = await hit.value, !hit.isOffLimits else { return nil }
      if hit.isMenuBar { return nil }
      if let path = hit.menu { return { $0.chose(path) } }
      if hit.isBesidePage {
        // Tabs, bookmarks and buttons of the browser itself lead to a page, and that is what counts.
        guard hit.kind != .field, let page = await LessonReader.newPage(of: hit.pid, after: hit.page) else { return nil }
        return { $0.arrived(at: page) }
      }
      return { $0.clicked(hit.name, kind: hit.kind, isDouble: isDouble) }
    }
    Task { [weak self, session] in
      let isInMenu = await hit.value?.isMenuBar == true
      if let self, self.session === session { self.isInMenu = isInMenu }
    }
    lookForField()
  }

  private func chosen(at spot: CGPoint) {
    let own = getpid()
    add {
      guard let hit = LessonReader.hit(at: spot, own: own), !hit.isOffLimits, let path = hit.menu else { return nil }
      return { if $0.steps.last != .menu(path) { $0.chose(path) } }
    }
  }

  private func typed(_ event: NSEvent) {
    guard let front else { return }
    let isCommand = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control)
    let code = event.keyCode
    if isCommand { return shortcut(event, front) }
    switch code {
    case 36, 76:
      if keys > 0 || hasPasted { return leaveField(isSubmit: true) }
      let field = field
      if field == nil { add { { $0.pressed(.enter) } } } else { leaveField(isSubmit: true) }
      lookForField()
    case 48:
      leaveField(isSubmit: false)
      lookForField()
    case 53: add { { $0.pressed(.escape) } }
    default:
      if field == nil, looking == nil { lookForField(after: .zero) }
      keys += 1
      readField()
      // Keys outside of a field move about in a list or a page.
      let step: AgentKey? = switch code {
        case 126: .up
        case 125: .down
        case 123: .left
        case 124: .right
        case 116: .pageUp
        case 121: .pageDown
        case 115: .home
        case 119: .end
        default: nil
      }
      guard let step, let looking else { return }
      add {
        guard await looking.value == nil else { return nil }
        return { $0.pressed(step) }
      }
    }
  }

  private func shortcut(_ event: NSEvent, _ front: (pid: pid_t, isBrowser: Bool)) {
    let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
    let isShift = event.modifierFlags.contains(.shift), isOption = event.modifierFlags.contains(.option)
    let isPlain = !isShift && !isOption && !event.modifierFlags.contains(.control)
    let isEditing = isPlain && ["c", "x", "a", "z", "v"].contains(key)
    if isEditing, field != nil || keys > 0 || isLooking && key == "v" {
      if key == "v" { hasPasted = true }
      return
    }
    // Whether this was in a field is known in a moment.
    let place = isLooking ? looking : nil
    if !isEditing { leaveField(isSubmit: false) }
    if front.isBrowser, isPlain, key == "l" { return lookForField() }
    let pid = front.pid, isControl = event.modifierFlags.contains(.control)
    if front.isBrowser, isPlain, let known: AgentKey = ["t": .newTab, "w": .closeTab, "r": .reload, "[": .back][key] {
      add { { $0.pressed(known) } }
      return lookForField()
    }
    // Its keys are only another way to a command of the menu bar.
    add {
      if isEditing, await place?.value != nil { return nil }
      guard let path = MenuBar.command(key, isShift: isShift, isOption: isOption, isControl: isControl, pid: pid) else {
        return nil
      }
      return { $0.chose(path) }
    }
    if !isEditing { lookForField() }
  }

  // MARK: The field

  /// Notes which field has the cursor and what stands in it, before anything is typed.
  private func lookForField(after pause: Duration = .milliseconds(120)) {
    looking?.cancel()
    guard let front else { return (looking, isLooking) = (nil, false) }
    isLooking = true
    let work = Task.detached(priority: .userInitiated) { () -> LessonReader.Field? in
      if pause > .zero { try? await Task.sleep(for: pause) }
      return Task.isCancelled ? nil : LessonReader.field(of: front.pid, isBrowser: front.isBrowser)
    }
    looking = work
    Task { [weak self] in
      let found = await work.value
      guard let self, self.looking == work else { return }
      self.isLooking = false
      self.field = found
      // A password is typed unseen: not even that keys were pressed is told then.
      if self.keys > 0 { self.readField() }
    }
  }

  /// What stands in it now, a moment after the last key. Return may empty it at once, as in a chat.
  private func readField() {
    guard let field, !field.isSecure, !willRead else { return }
    let before = reading
    willRead = true
    reading = Task { [weak self] in
      // The key is on its way to the app as well.
      try? await Task.sleep(for: .milliseconds(30))
      guard let self, self.field == field else { return await before?.value }
      self.willRead = false
      let key = self.keys
      let value = await Task.detached(priority: .userInitiated) { LessonReader.value(of: field) }.value
      return value.isEmpty ? await before?.value : LessonReader.Text(value: value, key: key)
    }
  }

  private func leaveField(isSubmit: Bool) {
    let untouched = entry?.keys == Self.allKeys && !hasPasted ? entry?.field : nil
    // One that is still being looked for is waited for, not given up.
    let visit = LessonReader.Visit(
      field: field, looking: looking, last: reading, keys: keys, hasPasted: hasPasted, isSubmit: isSubmit,
      pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0, untouched: untouched, before: lastVisit)
    (field, looking, reading, keys, hasPasted) = (nil, nil, nil, 0, false)
    (isLooking, willRead) = (false, false)
    guard visit.field != nil || visit.looking != nil else { return }
    lastVisit = Task.detached { await visit.isUntouched ? nil : await visit.seen }
    add { await LessonReader.left(visit) }
  }
}

/// Reads what the user used, off the main thread.
enum LessonReader {
  struct Hit: Sendable {
    let pid: pid_t
    let name: String
    let kind: ScreenControl.Kind?
    /// The names from the menu bar down, for a command in it.
    var menu: [String]?
    /// A menu that only opens.
    var isMenuBar = false
    /// Part of the browser and not of the page in it.
    var isBesidePage = false
    var page: URL?
    let isOffLimits: Bool
  }
  struct Field: Sendable, Equatable {
    let ref: AXRef
    let pid: pid_t
    let name: String
    let kind: ScreenControl.Kind
    let before: String
    let isSecure: Bool
    /// The system hides what is typed here, and even that something is typed.
    let isHidden: Bool
    let isAddress: Bool
    let page: URL?
    static func == (a: Field, b: Field) -> Bool { CFEqual(a.ref.element, b.ref.element) }
  }

  private static func roleName(_ element: AXUIElement) -> String {
    ScreenReader.string(ScreenReader.attribute(element, kAXRoleAttribute))
  }
  /// The element and all around it, and whether a page is among them.
  private static func chain(_ element: AXUIElement) -> (elements: [AXUIElement], isInPage: Bool) {
    var chain = [element]
    while chain.count < 70, let parent = ScreenReader.element(ScreenReader.attribute(chain[chain.count - 1], kAXParentAttribute)) {
      let role = roleName(parent)
      if role == "AXWebArea" { return (chain, true) }
      if role == "AXApplication" || role.isEmpty { break }
      chain.append(parent)
    }
    return (chain, roleName(element) == "AXWebArea")
  }

  static func hit(at point: CGPoint, own: pid_t) -> Hit? {
    guard let (element, pid) = PointedReader.element(at: point, own: own), let app = NSRunningApplication(processIdentifier: pid) else {
      return nil
    }
    let title = PointedReader.name(of: app)
    guard !AgentPolicy.isBlocked(app: title), !AgentPolicy.isBlocked(bundleID: app.bundleIdentifier) else {
      return Hit(pid: pid, name: "", kind: nil, isOffLimits: true)
    }
    AXUIElementSetMessagingTimeout(element, 0.4)
    let (chain, isInPage) = chain(element)
    let first = roleName(element)
    if first == "AXMenuBarItem" { return Hit(pid: pid, name: "", kind: nil, isMenuBar: true, isOffLimits: false) }
    if first == "AXMenuItem", chain.contains(where: { roleName($0) == "AXMenuBarItem" }) {
      let names = chain.filter { ["AXMenuItem", "AXMenuBarItem"].contains(roleName($0)) }
        .map { ScreenReader.string(ScreenReader.attribute($0, kAXTitleAttribute)) }
      // A submenu only opens.
      guard !MenuBar.opensMenu(element) else { return Hit(pid: pid, name: "", kind: nil, isMenuBar: true, isOffLimits: false) }
      return Hit(pid: pid, name: names.first ?? "", kind: .menu, menu: names.reversed(), isOffLimits: false)
    }
    let control = PointedReader.control(in: chain)
    let isBrowser = ScreenReader.isBrowser(app.bundleIdentifier)
    let about = ScreenReader.attributes(control, [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXRoleAttribute, kAXSubroleAttribute])
    let role = ScreenReader.string(about[3])
    var name = ScreenReader.label(title: ScreenReader.string(about[0]), detail: ScreenReader.string(about[1]), placeholder: ScreenReader.string(about[2]))
    let kind = ScreenReader.kind(role)
    if name.isEmpty, kind != .field, kind != .area, !ScreenReader.isSecure(role: role, subrole: ScreenReader.string(about[4])) {
      name = ScreenReader.innerText(control, limit: 60)
      // A whole part of a page is no name.
      if kind == nil, name.count > 400 { name = "" }
    }
    var known: ScreenControl.Kind? = kind
    if known == nil, ScreenReader.isRow(role) || ScreenReader.isPressable(control) { known = .item }
    let address: URL? = isBrowser ? page(of: pid) : nil
    return Hit(
      pid: pid, name: String(name.prefix(ScreenReader.maxItemLabel)), kind: known, isBesidePage: isBrowser && !isInPage,
      page: address, isOffLimits: false)
  }

  static func field(of pid: pid_t, isBrowser: Bool) -> Field? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.4)
    guard let focused = ScreenReader.element(ScreenReader.attribute(app, kAXFocusedUIElementAttribute)) else { return nil }
    AXUIElementSetMessagingTimeout(focused, 0.4)
    let about = ScreenReader.attributes(
      focused, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute])
    let role = ScreenReader.string(about[0]), subrole = ScreenReader.string(about[1])
    guard let kind = ScreenReader.kind(role), kind == .field || kind == .area else { return nil }
    let name = ScreenReader.label(
      title: ScreenReader.string(about[2]), detail: ScreenReader.string(about[3]), placeholder: ScreenReader.string(about[4]))
    // A code for signing in stands in an ordinary field. Nothing in such a one is even read.
    let isHidden = ScreenReader.isSecure(role: role, subrole: subrole)
    let isSecure = isHidden || Lesson.isSensitive(field: name)
    let isBeside = isBrowser && !chain(focused).isInPage
    let ref = AXRef(element: focused)
    return Field(
      ref: ref, pid: pid, name: ScreenState.clean(name, 100), kind: kind,
      before: isSecure ? "" : ScreenReader.string(ScreenReader.attribute(focused, kAXValueAttribute)), isSecure: isSecure,
      isHidden: isHidden, isAddress: isBeside && name.lowercased().contains(/address|search|url|location|adress|suche|dirección|rechercher/),
      page: isBrowser ? page(of: pid) : nil)
  }

  /// What stood in a field after that many keys.
  struct Text: Sendable {
    let value: String
    let key: Int
  }
  /// The time the user spent in one field.
  struct Visit: Sendable {
    let field: Field?
    let looking: Task<Field?, Never>?
    /// What stood in it a moment after the last key.
    let last: Task<Text?, Never>?
    let keys: Int
    var hasTyped: Bool { keys > 0 }
    let hasPasted: Bool
    let isSubmit: Bool
    let pid: pid_t
    /// The field the cursor was in from the start, when no key was pressed since.
    let untouched: Task<Field?, Never>?
    /// The visit before this one. It tells whether that was to the same password field.
    let before: Task<Field?, Never>?
    /// The cursor was only left there.
    var isUntouched: Bool {
      get async {
        guard let first = await untouched?.value, let field = await seen else { return false }
        return first == field
      }
    }
    var isKnownPassword: Bool {
      get async {
        if await isUntouched { return true }
        guard let field = await seen, field.isHidden, let last = await before?.value else { return false }
        return last == field
      }
    }
    var seen: Field? { get async { if let field { field } else { await looking?.value } } }
  }

  /// Asks an app to tell what is on its pages, or to stop that. False when it did so already.
  @discardableResult static func wake(_ pid: pid_t, _ flag: String, _ isOn: Bool) -> Bool {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    if isOn, ScreenReader.attribute(app, flag) as? Bool == true { return false }
    AXUIElementSetAttributeValue(app, flag as CFString, isOn ? kCFBooleanTrue : kCFBooleanFalse)
    return true
  }

  static func left(_ visit: Visit) async -> (@Sendable (inout Lesson) -> Void)? {
    let isSubmit = visit.isSubmit
    guard let field = await visit.seen else {
      // Something was pasted where nothing is typed, such as a file into a folder.
      let paste = visit.hasPasted ? MenuBar.command("v", isShift: false, isOption: false, isControl: false, pid: visit.pid) : nil
      guard isSubmit || paste != nil else { return nil }
      return { @Sendable lesson in
        if let paste { lesson.chose(paste) }
        if isSubmit { lesson.pressed(.enter) }
      }
    }
    if field.isSecure {
      // Buttons and menus leave the cursor in it, so it is left again and again.
      guard field.isHidden ? await !visit.isKnownPassword : visit.hasTyped || visit.hasPasted || isSubmit else { return nil }
      return { @Sendable lesson in
        lesson.typed("", before: "", in: field.name, kind: field.kind, submit: isSubmit, isSecure: true)
      }
    }
    if visit.hasPasted {
      // What is pasted is another text each time.
      let paste = visit.hasTyped ? nil : MenuBar.command("v", isShift: false, isOption: false, isControl: false, pid: field.pid)
      return { @Sendable lesson in
        guard let paste else { return lesson.did("Fill in “\(field.name)”.") }
        lesson.clicked(field.name, kind: field.kind)
        lesson.chose(paste)
        if isSubmit { lesson.pressed(.enter) }
      }
    }
    guard visit.hasTyped || isSubmit else { return nil }
    let last = await visit.last?.value, now = value(of: field)
    // Sent or searched for, it may be gone already. Then what was read last counts, if nothing came after it.
    let isThere = last.map { now.hasPrefix($0.value) } ?? !now.isEmpty
    guard isThere || last?.key == visit.keys || !visit.hasTyped else {
      return { @Sendable lesson in lesson.did("Type the text in “\(field.name)”.") }
    }
    let text = isThere ? now : last?.value ?? now
    let page = field.isAddress && isSubmit ? await newPage(of: field.pid, after: field.page) : nil
    return { @Sendable lesson in
      lesson.typed(
        text, before: field.isAddress ? "" : field.before, in: field.name, kind: field.kind, submit: isSubmit,
        isAddress: field.isAddress)
      if let page { lesson.arrived(at: page) }
    }
  }

  static func value(of field: Field) -> String {
    guard !field.isSecure else { return "" }
    // A page can turn a field into one for passwords while it has the cursor.
    let now = ScreenReader.attributes(field.ref.element, [kAXRoleAttribute, kAXSubroleAttribute])
    guard !ScreenReader.isSecure(role: ScreenReader.string(now[0]), subrole: ScreenReader.string(now[1])) else { return "" }
    return ScreenReader.string(ScreenReader.attribute(field.ref.element, kAXValueAttribute))
  }

  /// The address of the page in the front window.
  static func page(of pid: pid_t) -> URL? {
    guard let window = ScreenReader.window(of: pid) else { return nil }
    if let address = ScreenReader.attribute(window, kAXDocumentAttribute) as? String, let url = URL(string: address) { return url }
    // Not all browsers put it on the window. The page is mostly the largest thing in it.
    var level = [window], asked = 0
    while !level.isEmpty, asked < 400 {
      var next: [AXUIElement] = []
      for element in level {
        guard asked < 400 else { return nil }
        asked += 1
        let about = ScreenReader.attributes(element, [kAXRoleAttribute, kAXChildrenAttribute])
        let role = ScreenReader.string(about[0])
        if role == "AXWebArea" { return ScreenReader.attribute(element, kAXURLAttribute) as? URL }
        if ["AXToolbar", "AXButton", "AXMenuBar"].contains(role) { continue }
        next += ((about[1] as? [AXUIElement]) ?? []).prefix(30)
      }
      level = next
    }
    return nil
  }

  /// The page that is there once it is another one than before, or nil when it stays the same.
  static func newPage(of pid: pid_t, after old: URL?) async -> URL? {
    var last: URL?
    for _ in 0..<16 {
      try? await Task.sleep(for: .milliseconds(250))
      guard let now = page(of: pid), now != old, now.scheme?.hasPrefix("http") == true else { continue }
      // Sites often send a visitor on.
      if now == last { return now }
      last = now
    }
    return last
  }
}
