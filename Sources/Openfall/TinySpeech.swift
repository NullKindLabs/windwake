import Foundation

/// Only use the ASR/VAD pairs from the pinned Afterquill catalog. Never trust paths in a
/// user-editable receipt. A pack is an explicit single-language override, not auto detection.
struct TinySpeechPack: Sendable {
  let languages: [String]
  let weights: SpeechWorkerFileStamp
  let detector: SpeechWorkerFileStamp

  static func installed(in directory: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/dev.nullkind.hewn/models/blobs/sha256")
  ) -> [Self] {
    func verified(_ digest: String) -> SpeechWorkerFileStamp? {
      let file = directory.appendingPathComponent(digest)
      guard let stamp = SpeechWorkerFileStamp.read(file),
        stamp.size < 48 * 1024 * 1024,
        (try? SpeechSHA256.hashFile(at: file)) == digest else { return nil }
      return stamp
    }
    guard let detector = verified("4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13") else { return [] }
    let known: [([String], String)] = [
      (["ar"], "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
      (["bn"], "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791"),
      (["gu", "pa"], "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
      (["hi", "mr", "ur"], "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
      (["ta", "te", "kn", "ml"], "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
    ]
    return known.compactMap { languages, digest in
      guard let weights = verified(digest) else { return nil }
      return Self(languages: languages, weights: weights, detector: detector)
    }
  }

  var unchanged: Bool {
    [weights, detector].allSatisfy { SpeechWorkerFileStamp.read(URL(fileURLWithPath: $0.path)) == $0 }
  }
}

struct TinySpeechRunner: SpeechTranscribing {
  let pack: TinySpeechPack
  let code: String
  let runtime: SpeechRuntimePaths
  let pool: SpeechWarmWorkerPool
  let sandbox: Bool
  let metrics: SpeechWorkerMetrics

  func transcribe(wavURL: URL, modelID: String, language: String, timeout: Duration) async throws -> SpeechTranscript {
    guard pack.unchanged, pack.languages.contains(code) else { throw SpeechError.modelUnavailable(code) }
    try SpeechWAVValidator.validateFile(at: wavURL)
    return try await pool.transcribe(
      runtimePaths: runtime, modelURL: URL(fileURLWithPath: pack.weights.path), modelID: "tinyasr-" + code,
      wavURL: wavURL, language: code, threads: 4, timeout: timeout, totalStart: .now,
      requireSandbox: sandbox, metrics: metrics, detector: pack.detector)
  }
}
