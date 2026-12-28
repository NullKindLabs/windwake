import Foundation

/// A second copy of a Whisper model's numbers, laid out so that the speech helper can map the file
/// instead of reading it into memory of its own (`scripts/patches/whisper-map-weights.patch`). The
/// numbers are the same ones, bit for bit. Without the copy the helper loads the model as before.
public enum MappedWeights {
  public enum Failure: Error, Equatable {
    /// Not a Whisper model in the old ggml layout, or one with a kind of number not known here.
    case unsupported
    case noRoom
    case changed
    case system(Int32)
  }

  /// What the helper expects between two tensors.
  static let alignment: UInt64 = 32
  /// Small models are not worth a file.
  public static let minimumModelBytes: UInt64 = 100_000_000
  /// Never fill the user's disk.
  public static let minimumFreeBytes: UInt64 = 10_000_000_000
  private static let prefix = "weights-"
  private static let version = 1

  /// The finished copy for this very model file, if there is one.
  public static func ready(for model: URL, in folder: URL) -> URL? {
    guard let name = name(for: model) else { return nil }
    let url = folder.appending(path: name)
    var info = stat()
    guard lstat(url.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
      info.st_size > 0, info.st_uid == getuid()
    else { return nil }
    return url
  }

  /// Writes the copy, reads it back, and only then gives it its name. Takes seconds and blocks.
  @discardableResult
  public static func make(
    for model: URL, in folder: URL, minimumFree: UInt64 = minimumFreeBytes,
    free: UInt64? = nil
  ) throws -> URL {
    if let url = ready(for: model, in: folder) { return url }
    guard let name = name(for: model) else { throw Failure.system(ENOENT) }
    let source = try File(reading: model)
    let parts = try layout(of: source)
    let size = parts.last.map { $0.target + $0.count } ?? 0
    guard size > 0 else { throw Failure.unsupported }

    let files = FileManager.default
    try files.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let room = try free ?? freeBytes(at: folder)
    guard room >= size, room - size >= minimumFree else { throw Failure.noRoom }

    let temporary = folder.appending(path: ".\(prefix)\(UUID().uuidString)")
    defer { try? files.removeItem(at: temporary) }
    let target = try File(creating: temporary)
    var end: UInt64 = 0
    for part in parts {
      try target.write([UInt8](repeating: 0, count: Int(part.target - end)), at: end)
      try each(part) { offset, count in
        try target.write(source.read(at: part.source + offset, count: count), at: part.target + offset)
      }
      end = part.target + part.count
    }
    try target.sync()
    // Once, and from the disk where the system allows it: what the helper maps must be the model.
    let written = try File(reading: temporary, cached: false)
    guard written.size == size else { throw Failure.changed }
    for part in parts {
      try each(part) { offset, count in
        guard
          try written.read(at: part.target + offset, count: count)
            == source.read(at: part.source + offset, count: count)
        else { throw Failure.changed }
      }
    }
    // The model may have been replaced meanwhile.
    guard self.name(for: model) == name else { throw Failure.changed }
    let url = folder.appending(path: name)
    guard rename(temporary.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else {
      throw Failure.system(errno)
    }
    removeOthers(than: url, in: folder)
    return url
  }

  /// One model at a time is in use. A helper that still maps an old copy keeps it until it ends.
  static func removeOthers(than url: URL, in folder: URL) {
    let files = FileManager.default
    for name in (try? files.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
    where name != url.lastPathComponent && (name.hasPrefix(prefix) || name.hasPrefix("." + prefix)) {
      try? files.removeItem(at: folder.appending(path: name))
    }
  }

  /// Another file, size or date is another model.
  static func name(for model: URL) -> String? {
    var info = stat()
    guard stat(model.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      return nil
    }
    #if canImport(Darwin)
      let time = info.st_mtimespec
    #else
      let time = info.st_mtim
    #endif
    return "\(prefix)\(version)-\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(time.tv_sec)-\(time.tv_nsec)"
  }

  private static func freeBytes(at folder: URL) throws -> UInt64 {
    #if canImport(Darwin)
      if let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage
      {
        return UInt64(max(0, free))
      }
    #endif
    let values = try FileManager.default.attributesOfFileSystem(forPath: folder.path(percentEncoded: false))
    return (values[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
  }

  // MARK: The model file

  struct Part: Equatable {
    let source: UInt64
    let target: UInt64
    let count: UInt64
  }

  /// Numbers in a block and bytes in a block, by ggml's type.
  private static let blocks: [Int32: (numbers: UInt64, bytes: UInt64)] = [
    0: (1, 4), 1: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22), 7: (32, 24), 8: (32, 34),
  ]

  static func layout(of file: File) throws -> [Part] {
    var at: UInt64 = 0
    func int() throws -> Int32 {
      let bytes = try file.read(at: at, count: 4)
      at += 4
      return bytes.withUnsafeBytes { Int32(littleEndian: $0.loadUnaligned(as: Int32.self)) }
    }
    /// A count that is only a count when it leads to somewhere inside the file.
    func skip(_ count: Int32, times size: UInt64 = 1) throws {
      guard count >= 0 else { throw Failure.unsupported }
      let (length, isTooLong) = UInt64(count).multipliedReportingOverflow(by: size)
      guard !isTooLong, length <= file.size, at <= file.size - length else { throw Failure.unsupported }
      at += length
    }
    guard file.size > 64, try int() == 0x6767_6d6c else { throw Failure.unsupported }
    try skip(11, times: 4)
    let (bands, bins) = (try int(), try int())
    guard bands > 0, bins > 0, bands < 1024, bins < 65_536 else { throw Failure.unsupported }
    try skip(bands * bins, times: 4)
    let words = try int()
    guard words >= 0, words < 1_000_000 else { throw Failure.unsupported }
    for _ in 0..<words { try skip(try int()) }

    var parts: [Part] = []
    var target: UInt64 = 0
    while at < file.size {
      let (dimensions, nameLength, type) = (try int(), try int(), try int())
      guard (1...4).contains(dimensions), let block = blocks[type], parts.count < 10_000 else {
        throw Failure.unsupported
      }
      var count: UInt64 = 1
      for index in 0..<dimensions {
        let length = try int()
        guard length > 0, index > 0 || UInt64(length) % block.numbers == 0 else { throw Failure.unsupported }
        let (next, isTooLong) = count.multipliedReportingOverflow(by: UInt64(length))
        guard !isTooLong, next <= file.size else { throw Failure.unsupported }
        count = next
      }
      try skip(nameLength)
      let bytes = count / block.numbers * block.bytes
      guard bytes <= file.size, at <= file.size - bytes else { throw Failure.unsupported }
      target = (target + alignment - 1) / alignment * alignment
      parts.append(Part(source: at, target: target, count: bytes))
      at += bytes
      target += bytes
    }
    return parts
  }

  private static func each(_ part: Part, _ body: (UInt64, Int) throws -> Void) throws {
    var offset: UInt64 = 0
    while offset < part.count {
      let count = min(part.count - offset, 4 << 20)
      try body(offset, Int(count))
      offset += count
    }
  }

  final class File {
    let size: UInt64
    private let descriptor: Int32

    init(reading url: URL, cached: Bool = true) throws {
      descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
      guard descriptor >= 0 else { throw Failure.system(errno) }
      var info = stat()
      guard fstat(descriptor, &info) == 0 else {
        close(descriptor)
        throw Failure.system(errno)
      }
      size = UInt64(max(0, info.st_size))
      #if canImport(Darwin)
        if !cached { _ = fcntl(descriptor, F_NOCACHE, 1) }
      #endif
    }
    init(creating url: URL) throws {
      size = 0
      descriptor = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw Failure.system(errno) }
    }
    deinit { close(descriptor) }

    func read(at offset: UInt64, count: Int) throws -> [UInt8] {
      try [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
        while filled < count {
          let got = pread(descriptor, buffer.baseAddress! + filled, count - filled, off_t(offset) + off_t(filled))
          if got < 0, errno == EINTR { continue }
          guard got > 0 else { throw got < 0 ? Failure.system(errno) : Failure.unsupported }
          filled += got
        }
      }
    }
    func write(_ bytes: [UInt8], at offset: UInt64) throws {
      var done = 0
      while done < bytes.count {
        let wrote = bytes.withUnsafeBytes {
          pwrite(descriptor, $0.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
        }
        if wrote < 0, errno == EINTR { continue }
        guard wrote > 0 else { throw Failure.system(errno) }
        done += wrote
      }
    }
    func sync() throws {
      guard fsync(descriptor) == 0 else { throw Failure.system(errno) }
    }
  }
}
