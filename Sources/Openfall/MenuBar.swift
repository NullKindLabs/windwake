import AppKit
import ApplicationServices
import OpenfallCore

/// The menu bar of an app, by the names in it. Its commands can be chosen while the menus stay closed,
/// which is the quickest way there is.
enum MenuBar {
  /// The items of a path that was found, from the menu down.
  struct Path: Sendable {
    let items: [AXRef]
    let names: [String]
    let pid: pid_t
  }

  private static func items(in menu: AXUIElement) -> [(element: AXUIElement, name: String)] {
    ((ScreenReader.attribute(menu, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(300).compactMap {
      let name = ScreenReader.string(ScreenReader.attribute($0, kAXTitleAttribute))
      return name.isEmpty ? nil : ($0, name)
    }
  }
  private static func menu(of item: AXUIElement) -> AXUIElement? {
    (ScreenReader.attribute(item, kAXChildrenAttribute) as? [AXUIElement])?.first
  }

  /// Finds a command. The Apple menu and "Services" are left out: both reach beyond the app, to shut
  /// the Mac down or to run something in a terminal.
  static func find(_ path: [String], pid: pid_t, app name: String) throws -> Path {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, AXSupport.messagingTimeout)
    guard let bar = ScreenReader.element(ScreenReader.attribute(app, kAXMenuBarAttribute)) else {
      throw Problem("\(name) has no menu bar.")
    }
    var found: [(element: AXUIElement, name: String)] = []
    var here = Array(items(in: bar).dropFirst())
    var place = "the menu bar of \(name)"
    for (depth, step) in path.enumerated() {
      here.removeAll { isOutside($0.name) }
      guard let index = ScreenState.match(step, in: here.map(\.name)) else {
        let names = here.prefix(40).map { ScreenState.clean($0.name, 40) }.joined(separator: ", ")
        throw Problem("There is no “\(ScreenState.clean(step, 60))” in \(place). It has: \(names).")
      }
      found.append(here[index])
      place = "the menu “\(ScreenState.clean(here[index].name, 40))”"
      guard depth < path.count - 1 else { break }
      guard let menu = menu(of: here[index].element) else {
        throw Problem("“\(ScreenState.clean(here[index].name, 60))” has no menu.")
      }
      here = items(in: menu)
    }
    return Path(items: found.map { AXRef(element: $0.element) }, names: found.map(\.name), pid: pid)
  }
  private static func isOutside(_ name: String) -> Bool {
    ["services", "dienste", "servicios", "servizi", "serviços", "सेवाएँ"].contains(name.lowercased())
  }

  /// The command that has these keys.
  static func command(_ key: String, isShift: Bool, isOption: Bool, isControl: Bool, pid: pid_t) -> [String]? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, AXSupport.messagingTimeout)
    guard !key.isEmpty, let bar = ScreenReader.element(ScreenReader.attribute(app, kAXMenuBarAttribute)) else { return nil }
    // Command is meant unless the last bit says that it is not.
    let wanted = (isShift ? 1 : 0) + (isOption ? 2 : 0) + (isControl ? 4 : 0)
    let end = ContinuousClock.now + .seconds(2)
    func search(_ menu: AXUIElement, _ path: [String]) -> [String]? {
      for item in (ScreenReader.attribute(menu, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(200) {
        guard ContinuousClock.now < end else { return nil }
        let about = ScreenReader.attributes(
          item, [kAXTitleAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute, kAXChildrenAttribute])
        let name = ScreenReader.string(about[0])
        guard !name.isEmpty, !isOutside(name) else { continue }
        if ScreenReader.string(about[1]).lowercased() == key, about[2] as? Int ?? 0 == wanted { return path + [name] }
        if path.count < 3, let inside = (about[3] as? [AXUIElement])?.first, let found = search(inside, path + [name]) { return found }
      }
      return nil
    }
    for (item, name) in items(in: bar).dropFirst() {
      if let menu = menu(of: item), let found = search(menu, [name]) { return found }
    }
    return nil
  }

  static func isEnabled(_ item: AXUIElement) -> Bool {
    ScreenReader.attribute(item, kAXEnabledAttribute) as? Bool ?? true
  }
  static func opensMenu(_ item: AXUIElement) -> Bool { menu(of: item) != nil }

  /// The deepest item of the path that can be seen now, and whether it is the last one.
  static func shown(_ path: Path) -> (rect: CGRect, isLast: Bool)? {
    for (index, item) in path.items.enumerated().reversed() {
      if index > 0, let menu = ScreenReader.element(ScreenReader.attribute(item.element, kAXParentAttribute)),
        !isOpen(menu, pid: path.pid)
      {
        continue
      }
      let place = ScreenReader.attributes(item.element, [kAXPositionAttribute, kAXSizeAttribute])
      guard let rect = ScreenReader.frame(place[0], place[1]), rect.width > 1, rect.height > 1 else { continue }
      return (rect, index == path.items.count - 1)
    }
    return nil
  }
  /// A closed menu keeps the size it had. Only the one that is open is a window on the screen.
  private static func isOpen(_ menu: AXUIElement, pid: pid_t) -> Bool {
    let place = ScreenReader.attributes(menu, [kAXPositionAttribute, kAXSizeAttribute])
    guard let rect = ScreenReader.frame(place[0], place[1]), rect.width > 1, rect.height > 1 else { return false }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains { window in
      guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
        window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)),
        let bounds = window[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds)
      else { return false }
      let both = frame.intersection(rect)
      return !both.isNull && both.width * both.height > rect.width * rect.height * 0.5
    }
  }
}
