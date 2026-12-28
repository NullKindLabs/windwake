import Foundation
#if canImport(OpenfallCore)
  import OpenfallCore
#endif

/// Prepares, once per speech model and in the background, the file that lets the speech helper keep
/// the model out of its memory. The helper that is running is left alone; the next one uses it.
enum MappedModel {
  static let folder: URL? = Bundle.main.bundleIdentifier.flatMap { id in
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appending(path: id).appending(path: "speech")
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var tried: Set<String> = []

  static func prepare(_ model: URL, in folder: URL) {
    #if os(macOS)
      guard let stamp = SpeechWorkerFileStamp.read(model), stamp.size >= MappedWeights.minimumModelBytes
      else { return }
      let isNew = lock.withLock {
        tried.insert("\(stamp.path) \(stamp.size) \(stamp.modifiedSeconds)").inserted
      }
      guard isNew else { return }
      // Behind everything else, reading and writing too: speech goes on meanwhile.
      DispatchQueue.global(qos: .background).async {
        _ = try? MappedWeights.make(for: model, in: folder)
      }
    #endif
  }
}
