import Foundation

/// Builds compact, cache-friendly prompts that ask a model to split numbered words into jobs.
///
/// Static instructions live in `system` so providers can cache the prefix across requests.
/// Kept under ~700 input tokens with one complete made-up example.
public enum JobPrompt {
  public static let system = """
    Split the numbered request into jobs in spoken order. Reply ONLY with compact JSON lines, then {"end":true}. No prose or fences.
    If a condition ("only if","unless","except","but don't") spans multiple jobs, or ALL words are ONE screen job (e.g. only arranging windows or only drawing on the screen), reply only {"whole":true}. When a request mixes arranging windows or drawing with other tasks (lookup, reminder, event, note), keep them as separate jobs in parallel and mark only the arranging/drawing job "k":"screen".

    Keys:
    - id: 1,2,3... in spoken order
    - w: word-number ranges covering every word incl. connectors, e.g. "1-3" or "1-3,8-10" (list jobs may share words)
    - g: goal only when resolving references or making w clear (put answer limits like "without prices" here); omit otherwise
    - c: condition or limit in the user's words when a job only runs under a condition/limit
    - n: ids whose result this job uses; a: ids that must finish first ("then"/"after")
    Choose ONE work form:
    - Tool "t":
      - "openApp", "app":"Name" (use exact name from Apps, else English name)
      - "openAddress", "url":"https://..."
      - "reminder", "title":"...", optional "due":"YYYY-MM-DDTHH:MM" or "YYYY-MM-DD"
      - "event", "title":"...", "start":"...", optional "end":"..."
      - "note", "title":"...", "body":"..." (use {{id}} for every id in n)
    - Lookup: "q":"short query" (public facts, rates, share prices, weather, times, results)
    - Page: "k":"page" (hidden; only for a background answer needing a specific site/live booking page)
    - Screen: "k":"screen" (UI, what user wants to see/open & search, send/pay/delete/book/settings, repeating events, conditions)
    - Ask: "ask":"short question" ONLY when a wrong guess harms or nothing can start (no t/q/k)

    Example (Now: 2027-03-10T10:00 (Wed), "1:Open 2:Notes 3:find 4:weather 5:in 6:Rome 7:remind 8:me 9:tomorrow 10:at 11:9 12:to 13:pack 14:then 15:note 16:it"):
    {"id":1,"w":"1-2","t":"openApp","app":"Notes"}
    {"id":2,"w":"3-6","q":"weather in Rome"}
    {"id":3,"w":"7-13","t":"reminder","title":"pack","due":"2027-03-11T09:00"}
    {"id":4,"w":"14-16","g":"note the weather in Rome","n":[2],"a":[3],"t":"note","title":"Rome weather","body":"{{2}}"}
    {"end":true}

    Rules: resolve dates locally from Now (time without am/pm = next sensible one, never ask; guess "the match"/"the library" and look it up); copy argument text from the request; blocked apps are never tools; keep the user's language in g/titles/query.
    """

  /// Builds the per-request message with plain request, numbered words, local time, mentioned apps,
  /// and optional already-done word indices.
  public static func user(
    request: String,
    now: Date,
    timeZone: TimeZone = .current,
    apps: [String] = [],
    done: Set<Int> = []
  ) -> String {
    let words = JobWords(request)
    var lines = ["Now: \(formatNow(now, timeZone: timeZone)) (\(timeZone.identifier))", nextDays(after: now, timeZone: timeZone)]
    let mentioned = mentionedApps(in: request, installed: apps)
    if !mentioned.isEmpty { lines.append("Apps: \(mentioned.joined(separator: ", "))") }
    if !done.isEmpty { lines.append("Done already: words \(formatRanges(done))") }
    lines.append("Request: \(request.trimmingCharacters(in: .whitespacesAndNewlines))")
    lines.append("Words: \(words.numbered)")
    return lines.joined(separator: "\n")
  }

  /// More was said while the jobs run. `request` is everything said so far, `done` its older words.
  public static func more(
    request: String, jobs: [JobLedgerEntry], now: Date, timeZone: TimeZone = .current, apps: [String] = [], done: Set<Int>
  ) -> String {
    let list = jobs.map { "\($0.id) [\(stateName($0.state))] \(ScreenState.clean($0.goal, 160))" }
    let first = (jobs.map(\.id).max() ?? 0) + 1
    return user(request: request, now: now, timeZone: timeZone, apps: apps, done: done) + """

      Jobs so far:
      \(list.joined(separator: "\n"))
      Only the words after the done ones are new. Reply first with {"drop":[ids]}: jobs that are not done and that they change, \
      and every open job that uses the result of one of these; {"drop":[]} if there are none. \
      Jobs they take back, that nobody wants in any form now, go in {"gone":[ids]} instead. \
      Then give a job for each new or changed task, and again each dropped job that is still wanted: ids from \(first), w may repeat old words that still hold, n and a may name jobs above. \
      If they change what a done job made, give one "k":"screen" job whose g says what to change it to. \
      Never repeat a job that stays. Then {"end":true}. \
      E.g. "forget the note" with 2 = note it: {"drop":[]} {"gone":[2]}. "no, Oslo" with 1 = find Rome's weather, 2 = note it: drop 1 and 2, give the lookup for Oslo AND the note of it (n: the new lookup).
      """
  }
  /// Added when the first reply took away more than the user did.
  public static func again(_ forgotten: [PlannedJob]) -> String {
    "\n" + forgotten.map { "You dropped job \($0.id) (\(ScreenState.clean($0.job.goal, 160))) and gave nothing for it. Give it again as it is wanted now, or add {\"gone\":[\($0.id)]} if the user no longer wants it at all." }
      .joined(separator: "\n")
  }
  /// Added when the first reply left a job that uses a dropped one.
  public static func left(_ jobs: Set<Int>) -> String {
    "\nYour first reply left job \(jobs.sorted().map(String.init).joined(separator: ", ")), which uses a job you dropped. Drop it as well and give it again with the new job, or put it in \"gone\"."
  }
  private static func stateName(_ state: JobState) -> String {
    switch state {
    case .waiting, .asking: "waiting"
    case .running: "running"
    case .done: "done"
    default: "ended"
    }
  }

  /// The user answered what the job asked.
  public static func answer(
    _ answer: String, to question: String, job: PlannedJob, now: Date, timeZone: TimeZone = .current, apps: [String] = []
  ) -> String {
    user(request: "\(job.job.words) \(answer)", now: now, timeZone: timeZone, apps: apps) + """

      It is ONE job with id \(job.id). You asked "\(question)"; the last words are the answer. Reply with its one line, without "ask".
      """
  }

  public static func formatNow(_ date: Date, timeZone: TimeZone) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.timeZone = timeZone
    f.dateFormat = "yyyy-MM-dd'T'HH:mm (EEE)"
    return f.string(from: date)
  }

  /// Models get "on Friday" wrong by a day when they have to work it out themselves.
  private static func nextDays(after now: Date, timeZone: TimeZone) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.timeZone = timeZone
    f.dateFormat = "EEE yyyy-MM-dd"
    let days = (1...7).compactMap { f.calendar.date(byAdding: .day, value: $0, to: now) }
    return "Next days: " + days.map(f.string).joined(separator: ", ")
  }

  private static func formatRanges(_ indices: Set<Int>) -> String {
    let sorted = indices.sorted()
    guard let first = sorted.first else { return "" }
    var spans: [String] = []
    var start = first, end = first
    for idx in sorted.dropFirst() {
      if idx == end + 1 { end = idx }
      else { spans.append(start == end ? "\(start)" : "\(start)-\(end)"); start = idx; end = idx }
    }
    spans.append(start == end ? "\(start)" : "\(start)-\(end)")
    return spans.joined(separator: ",")
  }

  private static func mentionedApps(in request: String, installed: [String]) -> [String] {
    var seen: Set<String> = []
    return AgentPolicy.appsNamed(in: request, installed: installed).filter {
      seen.insert($0.lowercased()).inserted
    }
  }
}
