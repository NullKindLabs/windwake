import Foundation

/// A few words that mean one key or button, such as "undo" or "next tab". They work at once: no model
/// is asked, nothing is read from the screen, and each is easily taken back.
public enum QuickCommand: String, CaseIterable, Sendable {
  case copy, paste, cut, undo, redo, selectAll, save
  case newTab, closeTab, reopenTab, nextTab, previousTab, back, forward, reload
  case scrollUp, scrollDown, top, bottom, zoomIn, zoomOut, actualSize
  case newWindow, minimize, hide, fullScreen, leaveFullScreen
  case volumeUp, volumeDown, mute, unmute, play, pause, playPause, nextTrack, previousTrack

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
    case .fullScreen, .leaveFullScreen: .key(3, control: true)
    case .volumeUp: .media(0)
    case .volumeDown: .media(1)
    case .mute, .unmute: .media(7)
    case .play, .pause, .playPause: .media(16)
    case .nextTrack: .media(17)
    case .previousTrack: .media(18)
    }
  }

  /// One key turns these on and off alike, so what is on now has to be known first: "pause" must not
  /// start the music. Nil when the key is right whatever is on.
  public enum Switch: Equatable, Sendable { case sound(muted: Bool), music(playing: Bool), fullScreen(Bool) }
  public var wants: Switch? {
    switch self {
    case .mute: .sound(muted: true)
    case .unmute: .sound(muted: false)
    case .play: .music(playing: true)
    case .pause: .music(playing: false)
    case .fullScreen: .fullScreen(true)
    case .leaveFullScreen: .fullScreen(false)
    default: nil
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
    case .copy: "Pressed Copy"
    case .paste: "Pressed Paste"
    case .cut: "Pressed Cut"
    case .undo: "Pressed Undo"
    case .redo: "Pressed Redo"
    case .selectAll: "Pressed Select All"
    case .save: "Pressed Save"
    case .newTab: "New tab"
    case .closeTab: "Pressed Close Tab"
    case .reopenTab: "Pressed Reopen Tab"
    case .nextTab: "Next tab"
    case .previousTab: "Previous tab"
    case .back: "Back"
    case .forward: "Forward"
    case .reload: "Reloading"
    case .scrollUp: "Up"
    case .scrollDown: "Down"
    case .top: "Top"
    case .bottom: "Bottom"
    case .zoomIn: "Zoom in"
    case .zoomOut: "Zoom out"
    case .actualSize: "Actual size"
    case .newWindow: "New window"
    case .minimize: "Minimize"
    case .hide: "Hide"
    case .fullScreen: "Full screen"
    case .volumeUp: "Louder"
    case .volumeDown: "Quieter"
    case .leaveFullScreen: "Full screen off"
    case .mute: "Muted"
    case .unmute: "Sound on"
    case .play: "Playing"
    case .pause: "Paused"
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
      .fullScreen: ["full screen", "go full screen", "enter full screen"],
      .leaveFullScreen: ["exit full screen", "leave full screen", "close full screen"],
      .volumeUp: ["volume up", "louder", "turn up volume", "turn volume up", "increase volume"],
      .volumeDown: ["volume down", "quieter", "turn down volume", "turn volume down", "decrease volume", "lower volume"],
      .mute: ["mute", "mute sound", "mute volume"], .unmute: ["unmute", "unmute sound", "unmute volume"],
      .play: ["play", "resume music", "play music", "play video", "resume video"],
      .pause: ["pause", "pause music", "pause video", "stop music"],
      .playPause: ["play pause", "play or pause"],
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
