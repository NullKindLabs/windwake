import Foundation

@testable import OpenfallCore

/// The file that keeps the speech model out of memory holds the model's own numbers, or is not there.
struct MappedWeightsTests {
  func all() throws {
    try copiesEveryNumber()
    try refusesWhatItDoesNotKnow()
    try leavesRoomOnTheDisk()
    try followsTheModel()
  }

  private let folder = FileManager.default.temporaryDirectory.appending(path: "weights-\(UUID().uuidString)")

  /// A tiny model in the old ggml layout: name, type, lengths, bytes.
  private func model(_ tensors: [(String, Int32, [Int32], Int)], magic: Int32 = 0x6767_6d6c) -> (Data, [Data]) {
    var data = Data()
    func put(_ value: Int32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    put(magic)
    for value in 0..<11 { put(Int32(value)) }
    put(2)
    put(3)
    data.append(Data(repeating: 7, count: 2 * 3 * 4))
    put(2)
    for word in ["a", "word"] {
      put(Int32(word.utf8.count))
      data.append(Data(word.utf8))
    }
    var bodies: [Data] = []
    for (index, (name, type, lengths, bytes)) in tensors.enumerated() {
      put(Int32(lengths.count))
      put(Int32(name.utf8.count))
      put(type)
      lengths.forEach(put)
      data.append(Data(name.utf8))
      let body = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index &* 7) })
      bodies.append(body)
      data.append(body)
    }
    return (data, bodies)
  }
  private var usual: (Data, [Data]) {
    model([
      ("bias", 0, [5], 20), ("scale", 1, [3, 3], 18), ("weight", 8, [64, 2], 136), ("small", 6, [32], 22),
    ])
  }
  private func save(_ data: Data, _ name: String = "model.bin") throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: name)
    try data.write(to: url)
    return url
  }

  private func copiesEveryNumber() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (data, bodies) = usual
    let url = try save(data)
    let place = folder.appending(path: "copies")
    expect(MappedWeights.ready(for: url, in: place) == nil)
    let copy = try MappedWeights.make(for: url, in: place, minimumFree: 0)
    expect(MappedWeights.ready(for: url, in: place) == copy)
    let bytes = try Data(contentsOf: copy)
    var at = 0
    for body in bodies {
      at = (at + 31) / 32 * 32
      expect(bytes.subdata(in: at..<(at + body.count)) == body)
      at += body.count
    }
    expect(at == bytes.count)
    let mode = try FileManager.default.attributesOfItem(atPath: copy.path(percentEncoded: false))[.posixPermissions]
    expect((mode as? NSNumber)?.intValue == 0o600)
    // Nothing half done stays behind, and a link in its place is not followed.
    let names = try FileManager.default.contentsOfDirectory(atPath: place.path(percentEncoded: false))
    expect(names == [copy.lastPathComponent])
    try FileManager.default.removeItem(at: copy)
    try FileManager.default.createSymbolicLink(at: copy, withDestinationURL: url)
    expect(MappedWeights.ready(for: url, in: place) == nil)
  }

  private func refusesWhatItDoesNotKnow() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let place = folder.appending(path: "copies")
    let (whole, _) = usual
    let wrong: [Data] = [
      model([("a", 0, [5], 20)], magic: 0x4655_4747).0,
      model([("a", 14, [32], 22)]).0,
      model([("a", 8, [33], 34)]).0,
      model([("a", 0, [Int32.max, Int32.max, Int32.max], 20)]).0,
      whole.dropLast(3), whole.prefix(70), Data(), Data(repeating: 0xff, count: 4096),
    ]
    for data in wrong {
      let url = try save(Data(data))
      expect(throws: MappedWeights.Failure.self) {
        try MappedWeights.make(for: url, in: place, minimumFree: 0)
      }
      expect(MappedWeights.ready(for: url, in: place) == nil)
    }
    expect(((try? FileManager.default.contentsOfDirectory(atPath: place.path(percentEncoded: false))) ?? []).isEmpty)
  }

  private func leavesRoomOnTheDisk() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try save(usual.0)
    let place = folder.appending(path: "copies")
    for free: UInt64 in [0, 100, 1200] {
      do {
        try MappedWeights.make(for: url, in: place, minimumFree: 1000, free: free)
        expect(false)
      } catch let failure as MappedWeights.Failure { expect(failure == .noRoom) }
    }
    _ = try MappedWeights.make(for: url, in: place, minimumFree: 1000, free: 2000)
  }

  private func followsTheModel() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try save(usual.0)
    let place = folder.appending(path: "copies")
    let first = try MappedWeights.make(for: url, in: place, minimumFree: 0)
    expect(try MappedWeights.make(for: url, in: place, minimumFree: 0) == first)
    // Another model in the same place never gets the numbers of the old one, and the old copy goes.
    try model([("bias", 0, [6], 24)]).0.write(to: url)
    expect(MappedWeights.ready(for: url, in: place) == nil)
    let second = try MappedWeights.make(for: url, in: place, minimumFree: 0)
    expect(second != first && !FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))
    try FileManager.default.removeItem(at: url)
    expect(MappedWeights.ready(for: url, in: place) == nil)
  }
}
