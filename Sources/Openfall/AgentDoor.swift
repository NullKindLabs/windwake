import AppKit
import OpenfallCore

/// Lets coding agents of this Mac use it through Windwake, when the user has turned that on. Each of
/// their steps goes the way of any other task: the same rules, the same questions, the same strip that
/// shows it, and Esc ends it. Until a call comes nothing runs here.
@MainActor @Observable final class AgentDoor {
  /// A program the user has let in, for as long as it runs.
  struct Guest: Identifiable, Equatable {
    /// Its process and when that began.
    let id: String
    var name: String
    var apps: Set<String> = []
    var mayBrowse = false
  }
  private(set) var guests: [Guest] = []
  private(set) var problem = ""

  var isOpen = UserDefaults.standard.bool(forKey: AgentWay.settingKey) {
    didSet {
      UserDefaults.standard.set(isOpen, forKey: AgentWay.settingKey)
      isOpen ? listen() : close()
    }
  }

  @ObservationIgnored var loop: () -> AgentLoop? = { nil }
  /// Begins a task for a program. Returns why it cannot.
  @ObservationIgnored var start: (_ goal: String, _ guest: Guest, _ isKnown: Bool, _ brain: any AgentBrain) -> String? = {
    _, _, _, _ in "Windwake is closing."
  }
  @ObservationIgnored var stop: (String) -> Void = { _ in }
  @ObservationIgnored var isLocked: () -> Bool = { Desktop.isLocked }

  @ObservationIgnored private var listener: (any DispatchSourceRead)?
  @ObservationIgnored private var lines: [Int32: Line] = [:]
  /// The task that is under way for a program.
  @ObservationIgnored private var seat: Seat?
  /// Counts on from task to task, so that a step meant for an earlier one never fits.
  @ObservationIgnored private var screens = 0

  /// A connection.
  private final class Line {
    let socket: Int32
    let source: any DispatchSourceRead
    let guest: String
    let program: String
    var lines = AgentWay.Lines()
    /// Answers go out here, one after another. A program that does not read them holds up nothing else.
    let out: DispatchQueue
    var unsent = 0
    init(socket: Int32, source: any DispatchSourceRead, guest: String, program: String) {
      (self.socket, self.source, self.guest, self.program) = (socket, source, guest, program)
      out = AgentDoor.way(socket)
    }
  }
  private nonisolated static func way(_ socket: Int32) -> DispatchQueue { DispatchQueue(label: "agent-\(socket)", qos: .userInitiated) }

  private final class Seat {
    let line: Int32
    let guest: String
    let brain: RemoteBrain
    /// The call that waits for the next screen.
    var call: (id: String, isLook: Bool)?
    var told: [String] = []
    var screen = 0
    var shownAt = ContinuousClock.now
    /// What the program was shown last, and still has to act on.
    var text: String?
    var limit: Task<Void, Never>?
    var idle: Task<Void, Never>?
    init(line: Int32, guest: String, brain: RemoteBrain) { (self.line, self.guest, self.brain) = (line, guest, brain) }
  }

  // MARK: The way in

  func begin() { if isOpen { listen() } }

  private func listen() {
    guard listener == nil else { return }
    problem = ""
    let path = AgentWay.socketPath
    guard var address = AgentWay.address(path) else { return problem = "The folder of Windwake has too long a name for this." }
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    // One that was left behind keeps the place taken.
    unlink(path)
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    let old = umask(0o177)
    let isBound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
    }
    umask(old)
    guard socket >= 0, isBound, Darwin.listen(socket, 4) == 0 else {
      Darwin.close(socket)
      return problem = "The door could not be opened: \(String(cString: strerror(errno)))."
    }
    _ = fcntl(socket, F_SETFL, O_NONBLOCK)
    _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
    source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.welcome(socket) } }
    source.setCancelHandler {
      Darwin.close(socket)
      unlink(path)
    }
    source.resume()
    listener = source
  }

  func close() {
    listener?.cancel()
    listener = nil
    lines.keys.forEach { hangUp($0) }
    guests = []
  }

  /// Ends what the user has allowed a program, and what it is doing.
  func dismiss(_ guest: Guest) {
    for line in lines.values where line.guest == guest.id { hangUp(line.socket) }
    guests.removeAll { $0.id == guest.id }
  }

  /// Programs that were closed are no guests any more.
  func forgetGone() {
    guests.removeAll { !Self.isThere($0.id) }
  }
  private static func isThere(_ guest: String) -> Bool {
    let parts = guest.split(separator: "-")
    guard parts.count == 2, let pid = pid_t(parts[0]) else { return false }
    return AgentWay.info(of: pid).map { "\($0.began)" } == String(parts[1])
  }

  private func welcome(_ listener: Int32) {
    forgetGone()
    let socket = accept(listener, nil, nil)
    guard socket >= 0 else { return }
    var pid: pid_t = 0
    var size = socklen_t(MemoryLayout<pid_t>.size)
    var (user, group): (uid_t, gid_t) = (0, 0)
    // Only our own small program may come in, and it belongs to whoever started it.
    guard getpeereid(socket, &user, &group) == 0, user == getuid(),
      getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0,
      let path = AgentWay.path(of: pid), path == AgentWay.path(of: getpid()), lines.count < 8,
      let bridge = AgentWay.info(of: pid)
    else { return _ = Darwin.close(socket) }
    let owner = bridge.parent > 1 ? AgentWay.info(of: bridge.parent).map { (bridge.parent, $0.began) } : nil
    let (who, began) = owner ?? (pid, bridge.began)
    _ = fcntl(socket, F_SETFL, O_NONBLOCK)
    _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    var on: Int32 = 1
    setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
    source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.hear(socket) } }
    let program = owner.flatMap { AgentWay.path(of: $0.0) }.map { ($0 as NSString).lastPathComponent } ?? ""
    let line = Line(socket: socket, source: source, guest: "\(who)-\(began)", program: program)
    // Closed only after the last answer, or its number could belong to somebody else by then.
    source.setCancelHandler { [out = line.out] in out.async { Darwin.close(socket) } }
    lines[socket] = line
    source.resume()
  }

  private func hangUp(_ socket: Int32) {
    guard let line = lines.removeValue(forKey: socket) else { return }
    if seat?.line == socket {
      let name = name(of: line.guest)
      leaveSeat()
      if loop()?.isForeign == true, loop()?.state.isActive == true { stop("\(name) is gone.") }
    }
    // Whatever still waits to be read by the other end is given up.
    if line.unsent > 0 { shutdown(socket, SHUT_RDWR) }
    line.source.cancel()
  }
  private func name(of guest: String) -> String { guests.first { $0.id == guest }?.name ?? "The program" }

  private func hear(_ socket: Int32) {
    guard let line = lines[socket] else { return }
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
      let count = Darwin.read(socket, &buffer, buffer.count)
      if count < 0 { if errno == EAGAIN { return } else if errno == EINTR { continue } }
      guard count > 0, let new = line.lines.take(Data(buffer.prefix(count))) else { return hangUp(socket) }
      for message in new {
        guard let request = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else { return hangUp(socket) }
        if let id = request["cancel"] as? String {
          if seat?.line == socket, seat?.call?.id == id { stop("\(name(of: line.guest)) took it back.") }
          continue
        }
        guard let id = request["id"] as? String, let tool = request["tool"] as? String else { continue }
        take(id, tool, request["arguments"] as? String ?? "{}", from: line, client: request["client"] as? String ?? "")
      }
    }
  }

  private func answer(_ id: String, _ text: String, isError: Bool = false, on socket: Int32) {
    guard let line = lines[socket], var data = try? JSONSerialization.data(withJSONObject: ["id": id, "text": text, "isError": isError]) else { return }
    data.append(10)
    guard line.unsent < 32 else { return hangUp(socket) }
    line.unsent += 1
    line.out.async { [weak self, weak line] in
      let isThere = AgentWay.send(data, to: socket, within: 5)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let line else { return }
          line.unsent -= 1
          if !isThere, let self, self.lines[socket] === line { self.hangUp(socket) }
        }
      }
    }
  }

  // MARK: Calls

  private func take(_ id: String, _ tool: String, _ arguments: String, from line: Line, client: String) {
    // Whoever was let in must still be the one who asks.
    guard Self.isThere(line.guest) else { return hangUp(line.socket) }
    let own = seat?.line == line.socket ? seat : nil
    if let own, own.call != nil { return answer(id, "Wait for the answer to the call before.", isError: true, on: line.socket) }
    if isLocked() {
      let why = "The screen is locked, so no app can be used. Try again once the user is back."
      guard let own else { return answer(id, why, isError: true, on: line.socket) }
      own.call = (id, false)
      return stop(why)
    }
    let given = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
    switch tool {
    case "done":
      guard let own else { return answer(id, "Nothing was under way.", on: line.socket) }
      let words = ScreenState.clean(given["summary"] as? String ?? "", 300)
      own.call = (id, false)
      if own.text == nil { stop("Finished by \(name(of: line.guest)).") } else { own.brain.act(Self.final(words.isEmpty ? "Done." : words)) }
    case "look":
      if let own {
        own.call = (id, true)
        wait(own)
        // What was read a moment ago is still true.
        if let text = own.text, ContinuousClock.now - own.shownAt < .milliseconds(700) { return show(text, own) }
        if own.text != nil {
          own.text = nil
          loop()?.lookAgain()
        }
        return
      }
      let goal = ScreenState.clean(given["goal"] as? String ?? "", 200)
      guard !goal.isEmpty else {
        return answer(id, "Say in \"goal\" what you want to do, in a few words. The user reads it.", isError: true, on: line.socket)
      }
      sit(id, goal, line, client)
    case "act":
      guard let own, let text = own.text else {
        return answer(
          id, own == nil ? "Call look first." : "The last step is still under way. Call look.", isError: true, on: line.socket)
      }
      do {
        let (screen, plan) = try MCP.plan(arguments)
        guard screen == own.screen else {
          return answer(id, "Those numbers are from an older screen. This is the one now.\n\n" + numbered(text, own), isError: true, on: line.socket)
        }
        own.call = (id, false)
        own.text = nil
        wait(own)
        own.brain.act(plan)
      } catch { answer(id, error.localizedDescription, isError: true, on: line.socket) }
    default: answer(id, "There is no such tool.", isError: true, on: line.socket)
    }
  }
  private static func final(_ text: String) -> String {
    (try? JSONSerialization.data(withJSONObject: ["do": "answer", "text": text])).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  private func sit(_ id: String, _ goal: String, _ line: Line, _ client: String) {
    guard loop()?.state.isActive != true, seat == nil else {
      return answer(id, "The user, or another program, is using Windwake now. Try again in a minute.", isError: true, on: line.socket)
    }
    let known = guests.first { $0.id == line.guest }
    // What a program calls itself is only half of the truth.
    let said = client.isEmpty ? "A program" : client
    // Some programs are files called after their version, which tells the user nothing.
    let program = line.program.lowercased().filter(\.isLetter)
    let isSame = program.isEmpty || said.lowercased().filter(\.isLetter).contains(program)
    let guest = known ?? Guest(id: line.guest, name: isSame ? said : "\(said) (\(line.program))")
    let new = Seat(line: line.socket, guest: guest.id, brain: RemoteBrain())
    new.call = (id, true)
    new.brain.onTurn = { [weak self, weak new] prompt in
      guard let self, let new else { return }
      turn(prompt, new)
    }
    seat = new
    if let problem = start(goal, guest, known != nil, new.brain) {
      leaveSeat()
      return answer(id, problem, isError: true, on: line.socket)
    }
    wait(new)
  }

  /// The user has let it in.
  func allowed(_ guest: Guest) {
    if !guests.contains(where: { $0.id == guest.id }) { guests.append(guest) }
  }

  /// The task asks what to do on a new screen.
  private func turn(_ prompt: String, _ seat: Seat) {
    guard self.seat === seat else { return }
    screens += 1
    seat.screen = screens
    seat.shownAt = .now
    let text = MCP.news(in: prompt, told: &seat.told)
    seat.text = text
    show(text, seat)
    // A program that has forgotten its task must not keep the user's Windwake.
    seat.idle?.cancel()
    seat.idle = Task { [weak self] in
      try? await Task.sleep(for: .seconds(600), tolerance: .seconds(10))
      guard !Task.isCancelled, let self else { return }
      stop("\(name(of: seat.guest)) did nothing more for ten minutes.")
    }
  }
  private func numbered(_ text: String, _ seat: Seat) -> String { "screen: \(seat.screen)\n\n" + text }
  private func show(_ text: String, _ seat: Seat) {
    guard let call = seat.call else { return }
    seat.call = nil
    seat.limit?.cancel()
    answer(call.id, numbered(text, seat), on: seat.line)
  }

  /// Many programs give up on a call after a minute. Before that they hear what it waits for.
  private func wait(_ seat: Seat) {
    seat.limit?.cancel()
    seat.limit = Task { [weak self, weak seat] in
      try? await Task.sleep(for: .seconds(50))
      guard !Task.isCancelled, let self, let seat, self.seat === seat, let call = seat.call else { return }
      seat.call = nil
      let what = switch loop()?.state {
        case .confirming(let step, _): "The user has not answered yet whether you may: \(ScreenState.clean(step, 200))."
        case .asking: "The user has not answered yet."
        default: loop()?.isPaused == true ? "The user is using the Mac now." : "It is still under way."
      }
      answer(call.id, what + " Call look to go on waiting.", on: seat.line)
    }
  }

  /// The state of the task changed.
  func changed(_ state: AgentLoop.State) {
    guard let seat, let loop = loop(), loop.isForeign else { return }
    if let index = guests.firstIndex(where: { $0.id == seat.guest }) {
      let now = loop.foreignGrants
      guests[index].apps.formUnion(now.apps)
      if now.browser { guests[index].mayBrowse = true }
    }
    guard !state.isActive else { return }
    let call = seat.call, socket = seat.line
    leaveSeat()
    guard let call else { return }
    switch state {
    case .finished: answer(call.id, "Finished.", on: socket)
    case .stopped(let reason): answer(call.id, "It ended: \(ScreenState.clean(reason, 300))", isError: true, on: socket)
    default: answer(call.id, "It ended.", isError: true, on: socket)
    }
  }

  private func leaveSeat() {
    seat?.limit?.cancel()
    seat?.idle?.cancel()
    seat?.brain.onTurn = nil
    seat = nil
  }
}

/// The program at the other end, as the model of a task. It answers when it likes.
@MainActor final class RemoteBrain: AgentBrain {
  nonisolated var takesItsTime: Bool { true }
  var onTurn: ((String) -> Void)?
  private var waiting: CheckedContinuation<(String, tokens: Int), any Error>?
  private var turns = 0

  nonisolated func reply(system: String, user: String) async throws -> (String, tokens: Int) { try await turn(user) }

  private func turn(_ prompt: String) async throws -> (String, tokens: Int) {
    turns += 1
    let own = turns
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { next in
        guard !Task.isCancelled else { return next.resume(throwing: CancellationError()) }
        waiting?.resume(throwing: CancellationError())
        waiting = next
        onTurn?(prompt)
      }
    } onCancel: {
      Task { @MainActor in
        // A later turn is not meant.
        guard self.turns == own else { return }
        self.waiting?.resume(throwing: CancellationError())
        self.waiting = nil
      }
    }
  }

  func act(_ plan: String) {
    waiting?.resume(returning: (plan, tokens: 0))
    waiting = nil
  }
}
