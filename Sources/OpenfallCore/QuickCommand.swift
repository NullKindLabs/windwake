import Foundation

/// A few words that mean one key or button, such as "undo" or "next tab". They work at once: no model
/// is asked, nothing is read from the screen, and each is easily taken back.
public enum QuickCommand: String, CaseIterable, Sendable {
  case copy, paste, cut, undo, redo, selectAll, save
  case newTab, closeTab, reopenTab, nextTab, previousTab, back, forward, reload
  case scrollUp, scrollDown, top, bottom, zoomIn, zoomOut, actualSize
  case newWindow, minimize, hide, fullScreen
  case volumeUp, volumeDown, mute, playPause, nextTrack, previousTrack

  /// What is pressed: a key with ⌘ and others in the app in front, or a media key of the Mac.
  public enum Press: Equatable, Sendable {
    case key(UInt16, command: Bool = true, shift: Bool = false, control: Bool = false)
    case media(Int32)
  }

  public var press: Press {
    switch self {
    case .copy: .key(8)
    case .paste: .key(9)
    case .cut: .key(7)
    case .undo: .key(6)
    case .redo: .key(6, shift: true)
    case .selectAll: .key(0)
    case .save: .key(1)
    case .newTab: .key(17)
    case .closeTab: .key(13)
    case .reopenTab: .key(17, shift: true)
    case .nextTab: .key(48, command: false, control: true)
    case .previousTab: .key(48, command: false, shift: true, control: true)
    case .back: .key(33)
    case .forward: .key(30)
    case .reload: .key(15)
    case .scrollUp: .key(116, command: false)
    case .scrollDown: .key(121, command: false)
    case .top: .key(115, command: false)
    case .bottom: .key(119, command: false)
    case .zoomIn: .key(24)
    case .zoomOut: .key(27)
    case .actualSize: .key(29)
    case .newWindow: .key(45)
    case .minimize: .key(46)
    case .hide: .key(4)
    case .fullScreen: .key(3, control: true)
    case .volumeUp: .media(0)
    case .volumeDown: .media(1)
    case .mute: .media(7)
    case .playPause: .media(16)
    case .nextTrack: .media(17)
    case .previousTrack: .media(18)
    }
  }

  /// Means something else, or worse, outside a browser: ⌘W closes a document there.
  public var needsBrowser: Bool {
    switch self {
    case .closeTab, .reopenTab, .back, .forward, .reload: true
    default: false
    }
  }

  public var title: String {
    switch self {
    case .copy: "Copied"
    case .paste: "Pasted"
    case .cut: "Cut"
    case .undo: "Undone"
    case .redo: "Redone"
    case .selectAll: "All selected"
    case .save: "Saved"
    case .newTab: "New tab"
    case .closeTab: "Tab closed"
    case .reopenTab: "Tab opened again"
    case .nextTab: "Next tab"
    case .previousTab: "Previous tab"
    case .back: "Back"
    case .forward: "Forward"
    case .reload: "Reloaded"
    case .scrollUp: "Scrolled up"
    case .scrollDown: "Scrolled down"
    case .top: "Top"
    case .bottom: "Bottom"
    case .zoomIn: "Zoomed in"
    case .zoomOut: "Zoomed out"
    case .actualSize: "Actual size"
    case .newWindow: "New window"
    case .minimize: "Minimized"
    case .hide: "Hidden"
    case .fullScreen: "Full screen"
    case .volumeUp: "Louder"
    case .volumeDown: "Quieter"
    case .mute: "Sound on or off"
    case .playPause: "Play or pause"
    case .nextTrack: "Next track"
    case .previousTrack: "Previous track"
    }
  }

  private static let phrases: [String: QuickCommand] = {
    let all: [QuickCommand: [String]] = [
      .copy: ["copy", "copy selection"], .paste: ["paste", "paste here"], .cut: ["cut", "cut selection"],
      .undo: ["undo", "undo last change"], .redo: ["redo"], .selectAll: ["select all", "select everything"],
      .save: ["save", "save file", "save document"],
      .newTab: ["new tab", "open new tab", "open tab"],
      .closeTab: ["close tab", "close current tab"],
      .reopenTab: ["reopen tab", "reopen closed tab", "reopen last tab", "open closed tab"],
      .nextTab: ["next tab", "go to next tab", "switch to next tab"],
      .previousTab: ["previous tab", "last tab", "go to previous tab", "switch to previous tab"],
      .back: ["go back", "back", "previous page", "go to previous page"],
      .forward: ["go forward", "forward"],
      .reload: ["reload", "refresh", "reload page", "refresh page", "reload tab", "refresh tab"],
      .scrollUp: ["scroll up", "page up"], .scrollDown: ["scroll down", "page down", "scroll"],
      .top: ["scroll to top", "go to top", "scroll all way up"],
      .bottom: ["scroll to bottom", "go to bottom", "scroll all way down"],
      .zoomIn: ["zoom in"], .zoomOut: ["zoom out"], .actualSize: ["reset zoom", "actual size"],
      .newWindow: ["new window", "open new window"],
      .minimize: ["minimize", "minimise", "minimize window", "minimise window"],
      .hide: ["hide app", "hide window"],
      .fullScreen: ["full screen", "go full screen", "enter full screen", "exit full screen", "leave full screen"],
      .volumeUp: ["volume up", "louder", "turn up volume", "turn volume up", "increase volume"],
      .volumeDown: ["volume down", "quieter", "turn down volume", "turn volume down", "decrease volume", "lower volume"],
      .mute: ["mute", "unmute", "mute sound", "unmute sound", "mute volume"],
      .playPause: ["play", "pause", "resume music", "play music", "pause music", "pause video", "play video"],
      .nextTrack: ["next track", "next song", "skip song", "skip track"],
      .previousTrack: ["previous track", "previous song"],
    ]
    var result: [String: QuickCommand] = [:]
    for (command, names) in all { for name in names { result[name] = command } }
    return result
  }()

  /// The command, when the words mean nothing else: "please go to the next tab", but not "copy the
  /// title into a note".
  public init?(_ text: String) {
    guard text.count <= 60, !text.contains("?") || text.lowercased().hasPrefix("c") else { return nil }
    var words = text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    for lead in [["can", "you"], ["could", "you"]] where words.starts(with: lead) {
      words.removeFirst(2)
    }
    let small: Set<String> = [
      "please", "the", "a", "this", "that", "it", "now", "just", "okay", "ok", "um", "uh", "my", "one",
    ]
    words.removeAll { small.contains($0) }
    guard let found = Self.phrases[words.joined(separator: " ")] else { return nil }
    self = found
  }
}
