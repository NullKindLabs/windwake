import AVFoundation
import CoreAudio

/// Which microphone listens. As long as the user chooses none, it is the one macOS uses.
@MainActor enum Microphones {
  static let key = "windwake.microphone"

  static var all: [(id: String, name: String)] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
      .devices.map { ($0.uniqueID, $0.localizedName) }
  }

  /// One that is not connected right now is passed over, and used again when it is back.
  static func useChosen(for engine: AVAudioEngine) {
    guard let chosen = UserDefaults.standard.string(forKey: key), !chosen.isEmpty, var device = device(chosen),
      let unit = engine.inputNode.audioUnit
    else { return }
    AudioUnitSetProperty(
      unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
      UInt32(MemoryLayout<AudioDeviceID>.size))
  }

  private static func device(_ id: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var name = id as CFString
    var device = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafePointer(to: &name) {
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
    }
    return status == noErr && device != kAudioObjectUnknown ? device : nil
  }
}
