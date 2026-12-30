import AppKit
import CoreAudio
import OpenfallCore

/// What is on now, for keys that turn something on and off alike. Nil when macOS does not say.
enum SwitchState {
  @MainActor static func isAlready(_ wanted: QuickCommand.Switch, in front: NSRunningApplication?) -> Bool? {
    switch wanted {
    case .sound(let muted): isMuted.map { $0 == muted }
    case .music(let wanted): playing().map { !$0.isEmpty == wanted }
    case .fullScreen(let on): front.flatMap { isFullScreen($0.processIdentifier) }.map { $0 == on }
    }
  }

  private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ value: T) -> T? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = value
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
      AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    return status == noErr ? value : nil
  }

  private static var isMuted: Bool? {
    guard
      let device = read(
        AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, AudioObjectID(0)),
      let muted = read(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, UInt32(0))
    else { return nil }
    return muted != 0
  }

  /// The apps that play sound now. macOS does not say which of them the media key would stop.
  static func playing() -> Set<AudioObjectID>? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
    var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard !processes.isEmpty else { return [] }
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }
    let own = getpid()
    let current = processes.prefix(Int(size) / MemoryLayout<AudioObjectID>.size)
    return Set(current.filter { process in
      read(process, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, UInt32(0)) == 1
        && read(process, kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, pid_t(0)) != own
    })
  }

  private static func isFullScreen(_ pid: pid_t) -> Bool? {
    guard let window = ScreenReader.window(of: pid) else { return nil }
    return ScreenReader.attribute(window, "AXFullScreen") as? Bool
  }
}
