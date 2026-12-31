import Darwin
import Foundation
import OpenfallCore

/// What both ends of the way from a coding agent to Windwake know: where they meet, and who is there.
enum AgentWay {
  static let settingKey = "letsAgentsIn"
  static var bundleID: String { Bundle.main.bundleIdentifier ?? "app.openfall.desktop" }
  static var socketPath: String {
    #if DEBUG
      // Checks meet somewhere else than the app of the user.
      if let path = ProcessInfo.processInfo.environment["WINDWAKE_CHECK_SOCKET"] { return path }
    #endif
    return URL.applicationSupportDirectory.appending(path: bundleID).appending(path: "agents.sock").path(percentEncoded: false)
  }

  /// The address of the socket, or nil when the path is too long for one.
  static func address(_ path: String) -> sockaddr_un? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    return address
  }

  static func path(of pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard count > 0 else { return nil }
    return String(decoding: buffer.prefix(Int(count)).map(UInt8.init(bitPattern:)), as: UTF8.self)
  }
  /// The program that started `pid`, and when `pid` itself began, which tells it from a later one with
  /// the same number.
  static func info(of pid: pid_t) -> (parent: pid_t, began: UInt64)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return (pid_t(info.pbi_ppid), info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
  }

  /// Sends all of it, or says that nobody is there any more.
  static func send(_ data: Data, to socket: Int32, within seconds: Double? = nil) -> Bool {
    let end = seconds.map { ContinuousClock.now + .seconds($0) }
    return data.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        let count = Darwin.write(socket, bytes.baseAddress! + sent, bytes.count - sent)
        if count > 0 { sent += count; continue }
        if count < 0, errno == EINTR { continue }
        guard count < 0, errno == EAGAIN, let end, ContinuousClock.now < end else { return false }
        var room = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        _ = poll(&room, 1, 250)
      }
      return true
    }
  }

  /// Splits what arrives into lines.
  struct Lines {
    private(set) var rest = Data()
    /// The whole lines in it now; nil when somebody sends more than any line may have.
    mutating func take(_ new: Data) -> [Data]? {
      rest.append(new)
      var lines: [Data] = []
      while let end = rest.firstIndex(of: 10) {
        let line = rest[rest.startIndex..<end]
        if line.contains(where: { $0 > 32 }) { lines.append(Data(line)) }
        rest = Data(rest[(end + 1)...])
      }
      return rest.count > MCP.longestLine ? nil : lines
    }
  }
}

/// `--mcp`: the small program that a coding agent starts. It speaks the protocol on its input and output
/// and passes the calls on to the app, which is started only when there is one. It opens no window and
/// reads nothing of the user's.
enum AgentBridge {
  private final class State: @unchecked Sendable {
    let lock = NSLock()
    var client = ""
    var socket: Int32 = -1
    /// Calls that wait for an answer of the app, as they came in.
    var waiting: [(id: String, line: Data)] = []
    /// Held while input is taken in, so that none is lost between two programs.
    let input = NSLock()
    var lines = AgentWay.Lines()

    func waits(_ id: String) -> Bool { lock.withLock { waiting.contains { $0.id == id } } }
    /// False when nobody waits for it any more.
    func finish(_ id: String) -> Bool {
      lock.withLock {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return false }
        waiting.remove(at: index)
        return true
      }
    }
    /// One line at a time goes out.
    let out = NSLock()
    /// A call goes to the app before the word that takes it back, or not at all.
    let wire = NSLock()
  }

  static func run() -> Never {
    signal(SIGPIPE, SIG_IGN)
    _ = origin
    let state = State()
    // One call after another; a ping is answered meanwhile.
    let calls = DispatchQueue(label: "calls")
    var isOpen = true
    if let left = takeOver() {
      state.client = left.client
      isOpen = state.input.withLock { hear(left.input, state, calls) }
    }
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while isOpen {
      var input = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
      if poll(&input, 1, -1) < 0, errno == EINTR { continue }
      isOpen = state.input.withLock {
        let count = Darwin.read(0, &buffer, buffer.count)
        if count < 0, errno == EINTR { return true }
        return count > 0 && hear(Data(buffer.prefix(count)), state, calls)
      }
    }
    // The agent is gone. What it asked for ends with the connection, but what is on its way out arrives.
    exit(0)
  }

  /// False when it is nothing that can be answered.
  private static func hear(_ data: Data, _ state: State, _ calls: DispatchQueue) -> Bool {
    guard let new = state.lines.take(data) else { return false }
    for line in new {
      switch MCP.read(line) {
      case .nothing: break
      case .answer(let data): say(data, state)
      case .hello(let client, let answer):
        state.lock.withLock { state.client = client }
        say(answer, state)
      case .cancel(let id): cancel(id, state)
      case .call(let id, let tool, let arguments):
        state.lock.withLock { state.waiting.append((id, line)) }
        calls.async { pass(id, tool, arguments, state) }
      }
    }
    return true
  }

  // MARK: After an update

  /// The file this program was started from.
  private static let origin = (path: AgentWay.path(of: getpid()) ?? "", file: file(AgentWay.path(of: getpid()) ?? ""))
  private static func file(_ path: String) -> UInt64? {
    var info = stat()
    return stat(path, &info) == 0 ? info.st_ino : nil
  }
  private struct Left: Codable {
    let client: String
    let input: Data
  }

  /// An update has put a new Windwake where this one was, which talks only to its own kind. So the new
  /// program goes on in this very process: it keeps the coding agent and gets what is not answered yet.
  private static func handOver(_ state: State) {
    guard let new = file(origin.path), new != origin.file else { return }
    state.input.lock()
    defer { state.input.unlock() }
    let left = state.lock.withLock {
      Left(client: state.client, input: Data(state.waiting.map { $0.line + Data([10]) }.joined()) + state.lines.rest)
    }
    // In a file without a name, because every program can read arguments.
    var name = Array((NSTemporaryDirectory() + "windwake.XXXXXX").utf8CString)
    let store = mkstemp(&name)
    guard store >= 0, let data = try? JSONEncoder().encode(left) else { return }
    unlink(name)
    guard AgentWay.send(data, to: store), lseek(store, 0, SEEK_SET) == 0 else { return _ = close(store) }
    state.lock.withLock {
      if state.socket >= 0 { close(state.socket) }
      state.socket = -1
    }
    let words = [origin.path, "--mcp", "--go-on", String(store)]
    var arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
    execv(origin.path, &arguments)
    // It did not start. This one goes on as it is.
    arguments.forEach { free($0) }
    close(store)
  }

  private static func takeOver() -> Left? {
    let words = CommandLine.arguments
    guard words.count == 4, words[2] == "--go-on", let store = Int32(words[3]) else { return nil }
    let data = FileHandle(fileDescriptor: store, closeOnDealloc: true).readDataToEndOfFile()
    return try? JSONDecoder().decode(Left.self, from: data)
  }

  private static func say(_ data: Data, _ state: State) { state.out.withLock { _ = AgentWay.send(data, to: 1) } }

  private static func cancel(_ id: String, _ state: State) {
    let socket = state.finish(id) ? state.lock.withLock { state.socket } : -1
    if socket >= 0 { state.wire.withLock { _ = AgentWay.send(line(["cancel": id]), to: socket) } }
  }
  private static func line(_ value: [String: Any]) -> Data {
    ((try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)) + Data("\n".utf8)
  }

  private static func pass(_ id: String, _ tool: String, _ arguments: String, _ state: State) {
    guard state.waits(id) else { return }
    handOver(state)
    let client = state.lock.withLock { state.client }
    let request = line(["id": id, "tool": tool, "arguments": arguments, "client": client])
    var text = "Windwake is not there. Ask the user to open it.", isError = true
    for _ in 0..<2 {
      var socket = state.lock.withLock { state.socket }
      if socket < 0 {
        switch connect() {
        case .success(let new):
          socket = new
          state.lock.withLock { state.socket = new }
        case .failure(let problem):
          (text, isError) = (problem.localizedDescription, true)
          socket = -1
        }
      }
      guard socket >= 0 else { break }
      // Taken back while the app was starting.
      let isSent = state.wire.withLock {
        state.waits(id) ? AgentWay.send(request, to: socket) : nil
      }
      guard let isSent else { return }
      if isSent, let answer = answer(on: socket) {
        text = answer["text"] as? String ?? ""
        isError = answer["isError"] as? Bool ?? false
        break
      }
      // The app was closed or started anew meanwhile.
      close(socket)
      state.lock.withLock { state.socket = -1 }
      // A step may have been done already, so only a look is asked for again.
      guard tool == "look" else {
        text = "Windwake was closed meanwhile. Call look to see how far it got."
        break
      }
    }
    // Whoever gave up on a call wants no answer to it.
    guard state.finish(id) else { return }
    say(MCP.reply(id, text, isError: isError), state)
  }

  private static func answer(on socket: Int32) -> [String: Any]? {
    var lines = AgentWay.Lines()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
      let count = Darwin.read(socket, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count > 0, let new = lines.take(Data(buffer.prefix(count))) else { return nil }
      if let line = new.first { return try? JSONSerialization.jsonObject(with: line) as? [String: Any] }
    }
  }

  private static func open() -> Int32 {
    guard var address = AgentWay.address(AgentWay.socketPath) else { return -1 }
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard socket >= 0 else { return -1 }
    let isThere = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
      }
    }
    if isThere { return socket }
    close(socket)
    return -1
  }

  /// Starts the app when it is not running, but never one that does not let agents in.
  private static func connect() -> Result<Int32, Problem> {
    let first = open()
    if first >= 0 { return .success(first) }
    CFPreferencesAppSynchronize(AgentWay.bundleID as CFString)
    guard CFPreferencesCopyAppValue(AgentWay.settingKey as CFString, AgentWay.bundleID as CFString) as? Bool == true else {
      return .failure(
        Problem("The user has not let coding agents use the Mac. They can turn it on in Windwake → Settings → Permissions."))
    }
    let start = Process()
    start.executableURL = URL(filePath: "/usr/bin/open")
    start.arguments = ["-g", Bundle.main.bundlePath]
    (start.standardOutput, start.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
    guard Bundle.main.bundleURL.pathExtension == "app", (try? start.run()) != nil else {
      return .failure(Problem("Windwake is not running. Ask the user to open it."))
    }
    for _ in 0..<150 {
      usleep(100_000)
      let socket = open()
      if socket >= 0 { return .success(socket) }
    }
    return .failure(Problem("Windwake did not start. Ask the user to open it."))
  }
}
