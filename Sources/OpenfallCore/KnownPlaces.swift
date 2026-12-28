import Foundation

/// A few sites everyone names by heart, so that "go to Wikipedia" needs neither a model nor a visit
/// in the past. Everything else comes from the user's own browser history.
struct KnownPlace: Equatable, Sendable {
  let name: String
  let home: URL
  /// The site's own search, with `%@` for the words. Without one, searching there is a task.
  let search: String?
  let spoken: [String]

  func searchURL(_ query: String) -> URL? {
    guard let search, let words = try? WebSearch.encoded(query) else { return nil }
    return URL(string: search.replacingOccurrences(of: "%@", with: words))
  }

  private static let shops = [
    "IN": "in", "GB": "co.uk", "DE": "de", "FR": "fr", "IT": "it", "ES": "es", "CA": "ca",
    "JP": "co.jp", "AU": "com.au", "NL": "nl", "BR": "com.br", "MX": "com.mx",
  ]

  /// Sites with a search address, for the model to know.
  static let searchable = all(region: nil).filter { $0.search != nil }.map(\.name)

  /// True for the address of one of these sites' own search, with nothing in it but the user's words.
  static func isSearch(_ url: URL, for goal: String) -> Bool {
    guard url.scheme == "https", url.user() == nil, url.fragment() == nil,
      let asked = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return false }
    return (["US"] + shops.keys).lazy.flatMap { all(region: $0) }.contains { place in
      guard let search = place.search,
        let known = URLComponents(string: search.replacingOccurrences(of: "%@", with: "QUERY")),
        known.host == asked.host, known.port == asked.port
      else { return false }
      // Some have the words in the path.
      let (path, askedPath) = (known.path.split(separator: "/"), asked.path.split(separator: "/"))
      guard path.count == askedPath.count,
        zip(path, askedPath).allSatisfy({
          $0 == "QUERY" ? AgentPolicy.comesFromGoal(String($1), goal: goal) : $0 == $1
        })
      else { return false }
      let (items, askedItems) = (known.queryItems ?? [], asked.queryItems ?? [])
      return items.count == askedItems.count
        && items.allSatisfy { item in
          askedItems.contains { other in
            other.name == item.name
              && (item.value == "QUERY"
                ? AgentPolicy.comesFromGoal(
                  (other.value ?? "").replacingOccurrences(of: "+", with: " "), goal: goal)
                : other.value == item.value)
          }
        }
    }
  }

  private static func place(_ name: String, _ home: String, _ search: String?, _ spoken: String...)
    -> KnownPlace
  {
    KnownPlace(
      name: name, home: URL(string: home)!, search: search, spoken: [name.lowercased()] + spoken)
  }

  static func all(region: String?) -> [KnownPlace] {
    let shop = "https://www.amazon." + (shops[region ?? ""] ?? "com")
    return [
      place(
        "Wikipedia", "https://en.wikipedia.org/",
        "https://en.wikipedia.org/w/index.php?search=%@", "wiki", "wiki pedia"),
      place(
        "YouTube", "https://www.youtube.com/", "https://www.youtube.com/results?search_query=%@",
        "you tube"),
      place("Google", "https://www.google.com/", "https://www.google.com/search?q=%@"),
      place(
        "Google Maps", "https://www.google.com/maps", "https://www.google.com/maps/search/?api=1&query=%@"),
      place("Gmail", "https://mail.google.com/", nil, "google mail", "g mail"),
      place("Google Docs", "https://docs.google.com/document/", nil),
      place("Google Sheets", "https://docs.google.com/spreadsheets/", nil),
      place("Google Slides", "https://docs.google.com/presentation/", nil),
      place("Google Drive", "https://drive.google.com/", "https://drive.google.com/drive/search?q=%@"),
      place("Google Calendar", "https://calendar.google.com/", nil),
      place("Google Translate", "https://translate.google.com/", nil),
      place("Google News", "https://news.google.com/", "https://news.google.com/search?q=%@"),
      place(
        "GitHub", "https://github.com/", "https://github.com/search?type=repositories&q=%@",
        "git hub"),
      place("Reddit", "https://www.reddit.com/", "https://www.reddit.com/search/?q=%@"),
      place("Amazon", shop + "/", shop + "/s?k=%@"),
      place("LinkedIn", "https://www.linkedin.com/", nil, "linked in"),
      place("Twitter", "https://x.com/", "https://x.com/search?q=%@"),
      place(
        "Stack Overflow", "https://stackoverflow.com/", "https://stackoverflow.com/search?q=%@",
        "stackoverflow"),
      place("ChatGPT", "https://chatgpt.com/", nil, "chat gpt", "chat g p t"),
      place("DeepSeek", "https://chat.deepseek.com/", nil, "deep seek"),
      place("Netflix", "https://www.netflix.com/", nil),
      place("Instagram", "https://www.instagram.com/", nil),
      place("Facebook", "https://www.facebook.com/", nil),
      place("WhatsApp Web", "https://web.whatsapp.com/", nil),
      place("Hacker News", "https://news.ycombinator.com/", "https://hn.algolia.com/?q=%@"),
      place("IMDb", "https://www.imdb.com/", "https://www.imdb.com/find/?q=%@", "i m d b"),
      place("Bing", "https://www.bing.com/", "https://www.bing.com/search?q=%@"),
      place("DuckDuckGo", "https://duckduckgo.com/", "https://duckduckgo.com/?q=%@", "duck duck go"),
    ]
  }
}
