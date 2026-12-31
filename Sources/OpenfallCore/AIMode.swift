import Foundation

/// Who does the thinking.
public enum AIMode: String, CaseIterable, Sendable {
  /// Everything on this Mac. Nothing is ever sent to an AI provider.
  case local
  /// Simple requests on this Mac, harder ones with the provider.
  case adaptive
  /// Everything with the provider.
  case cloud
}

/// The one door to the AI providers. While it is closed no request to one of them leaves this Mac,
/// whichever part of the app wants to send it.
public final class CloudGate: @unchecked Sendable {
  public static let shared = CloudGate()
  public static let explanation =
    "Windwake is set to “This Mac only”, so nothing is sent to an AI provider. You can change that in Settings → AI."

  private let lock = NSLock()
  private var closed = false

  public var isClosed: Bool { lock.withLock { closed } }

  /// Closing it also ends what is under way.
  public func set(isClosed: Bool) {
    lock.withLock { closed = isClosed }
    guard isClosed else { return }
    for transport in [Planner.defaultTransport, Planner.patientTransport] {
      (transport as? EphemeralHTTPTransport)?.cancelAll()
    }
  }

  func check(_ url: URL?) throws {
    guard isClosed else { return }
    let host = url?.host()?.lowercased() ?? ""
    let providers = [
      TrustedEndpointPolicy.openCodeHost, TrustedEndpointPolicy.openAIAPIHost, TrustedEndpointPolicy.openAIAuthHost,
    ]
    if providers.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { throw Problem(Self.explanation) }
  }
}
