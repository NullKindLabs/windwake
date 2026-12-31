import Foundation

/// Truthful, centralized privacy copy explaining Live mode and local replay vs sampled frames.
public enum VisualPrivacyCopy {
  public static let localReplayVsSampledFramesTitle = "Local replay video vs sampled frames"

  public static let localReplayVsSampledFramesBody =
    "Local replay video (MP4) is off by default, contains no audio, stays strictly on this Mac, and is never uploaded to any AI provider. Sampled still frames are separate individual in-memory images (JPEG/PNG/WebP) selected when the screen changes or you capture a still preview; only those sampled still frames can be sent, and only to an AI provider whose “see my screen” switch is on."

  public static let localReplayDetail =
    "Off by default. Writes MP4 strictly on this Mac with no audio. Never uploaded to any AI provider."

  public static let liveModeNoImplicitUploadNote =
    "Live mode alone sends nothing. Pictures go only to an AI provider whose “see my screen” switch is on."

  public static let expirationRulesSummary =
    "Session upload permission expires immediately when the session ends, you click Revoke/Stop, or the AI provider, account, model, observation mode, or capture target selection changes."

  public static let persistentExpirationSummary =
    "Persists across tasks and sessions for the selected apps only; expires when you revoke, switch provider/account/model/mode/target, add exclusions that remove all selected apps, or use Accessibility-only mode."
}

/// Pure view model driving the visible sharing indicator and instant revoke controls.
/// Always communicates state with distinct symbol + text (never color alone).
public struct VisualSharingDescriptor: Equatable, Sendable {
  public let isSharingEnabled: Bool
  public let isCapturing: Bool
  public let isRecordingLocalReplay: Bool
  public let showsIndicator: Bool
  public let scopeKind: VisualConsentScopeKind
  public let symbol: String
  public let shortLabel: String
  public let label: String
  public let destinationLabel: String?
  public let approvedAppsLabel: String?
  public let detail: String
  public let expirationSummary: String
  public let canRevokeImmediately: Bool
  public let canStopCapture: Bool
  public let accessibilityLabel: String

  public static func make(
    consent: VisualConsentRecord?,
    status: CaptureStatus,
    policy: CapturePolicy,
    lastExpiration: VisualConsentExpirationReason? = nil
  ) -> VisualSharingDescriptor {
    let activeConsent = (consent?.isActive == true) ? consent : nil
    let isSharing = activeConsent != nil
    let isCapturing = status.isCapturing
    let isRecording = status.isRecording
    let showsIndicator = status.showsPill || isSharing
    let destination = activeConsent?.destinationLabel

    let approvedAppsLabel: String? = {
      guard let activeConsent, let binding = activeConsent.targetBinding else {
        return nil
      }
      if !binding.approvedDisplayScopeKeys.isEmpty && binding.approvedApps.isEmpty {
        return "Selected display"
      }
      let names = binding.sortedAppNames
      return names.isEmpty ? nil : names.joined(separator: ", ")
    }()

    let symbol: String
    let shortLabel: String
    let label: String
    let detail: String
    let expirationSummary: String

    if let activeConsent {
      let isPaused: String? = {
        switch status {
        case .pausedSensitive(let reason): reason
        case .permissionDenied(let reason): reason
        case .failed(let reason): reason
        default: nil
        }
      }()
      switch activeConsent.scope {
      case .none:
        symbol = status.symbol
        shortLabel = status.shortLabel
        label = status.label
        detail = lastExpiration?.message ?? "Remote visual upload is off."
        expirationSummary = VisualPrivacyCopy.expirationRulesSummary
      case .once(_, _, _, let provider, let modelID, _, _):
        symbol = isPaused != nil ? "pause.circle.fill" : (isRecording ? "record.circle.fill" : "1.circle.fill")
        shortLabel = isPaused != nil ? "Paused · 1 frame" : "1 frame approved"
        label = isPaused != nil
          ? "Paused · 1-frame consent armed → \(provider.shortName) · \(modelID)"
          : "Sharing 1 frame → \(provider.shortName) · \(modelID)"
        detail = isPaused ?? "Consumed automatically after sending this previewed frame. Replay video stays local."
        expirationSummary = "Expires after 1 upload, revoke, or task/selection change."
      case .task(_, _, let provider, let modelID, _):
        symbol = isPaused != nil ? "pause.circle.fill" : (isRecording ? "record.circle.fill" : "checkmark.shield.fill")
        shortLabel = isPaused != nil ? "Paused · Task" : "Sharing · Task"
        label = isPaused != nil
          ? "Paused · Task consent armed → \(provider.shortName) · \(modelID)"
          : "Sharing task frames → \(provider.shortName) · \(modelID)"
        detail = isPaused ?? "Covers the current task target only. Replay video stays local; audio is off."
        expirationSummary = "Expires when this task ends, you revoke, or provider/account/model/target changes."
      case .session(_, _, let provider, let modelID, let binding, let mode):
        symbol = isPaused != nil ? "pause.circle.fill" : (isRecording ? "record.circle.fill" : "eye.circle.fill")
        let names = binding.sortedAppNames
        let scopeShort: String
        if names.isEmpty {
          scopeShort = "Selected display"
        } else if names.count <= 2 {
          scopeShort = names.joined(separator: ", ")
        } else {
          scopeShort = "\(names.prefix(2).joined(separator: ", ")) +\(names.count - 2)"
        }
        shortLabel = isPaused != nil ? "Paused · Session" : "Sharing · Session (\(scopeShort))"
        if isPaused != nil {
          label = "Paused · Session (\(scopeShort)) → \(provider.shortName) · \(modelID)"
        } else if isRecording {
          label = "Sharing session · \(scopeShort) + Local MP4 → \(provider.shortName) · \(modelID)"
        } else {
          label = "Sharing session · \(scopeShort) (\(mode.shortLabel)) → \(provider.shortName) · \(modelID)"
        }
        detail = isPaused ?? "Sampled still frames from approved apps only. Local replay video is never uploaded; audio is off."
        expirationSummary = VisualPrivacyCopy.expirationRulesSummary
      case .provider(_, let provider, let modelID):
        symbol = isPaused != nil ? "pause.circle.fill" : (isRecording ? "record.circle.fill" : "shield.lefthalf.filled")
        shortLabel = isPaused != nil ? "Paused · Model" : "Sharing · Model"
        label = isPaused != nil
          ? "Paused · Model opt-in armed → \(provider.shortName) · \(modelID)"
          : "Allowed across tasks → \(provider.shortName) · \(modelID)"
        detail = isPaused ?? "The “see my screen” switch is on for \(provider.shortName). Excluded apps and password fields are never sent."
        expirationSummary = "Stays on until you switch it off."
      case .persistent(_, let provider, let modelID, let binding, let mode):
        symbol = isPaused != nil ? "pause.circle.fill" : (isRecording ? "record.circle.fill" : "pin.circle.fill")
        let names = binding.sortedAppNames
        let scopeShort: String
        if names.isEmpty {
          scopeShort = "Selected display"
        } else if names.count <= 2 {
          scopeShort = names.joined(separator: ", ")
        } else {
          scopeShort = "\(names.prefix(2).joined(separator: ", ")) +\(names.count - 2)"
        }
        shortLabel = isPaused != nil ? "Paused · Persistent" : "Sharing · Persistent (\(scopeShort))"
        if isPaused != nil {
          label = "Paused · Persistent (\(scopeShort)) → \(provider.shortName) · \(modelID)"
        } else if isRecording {
          label = "Sharing persistently · \(scopeShort) + Local MP4 → \(provider.shortName) · \(modelID)"
        } else {
          label = "Sharing persistently · \(scopeShort) (\(mode.shortLabel)) → \(provider.shortName) · \(modelID)"
        }
        detail = isPaused ?? "Selected apps only, scoped to this provider/account/model/mode/target. Local replay video is never uploaded; audio is off."
        expirationSummary = VisualPrivacyCopy.persistentExpirationSummary
      }
    } else {
      symbol = status.symbol
      shortLabel = status.shortLabel
      if case .live(let target, let sampled, _, let rec, let secs) = status {
        label = rec
          ? "Live + Local MP4 (\(secs)s) · \(target) · Upload off"
          : "Live local · \(target) · \(sampled) sampled · Upload off"
      } else {
        label = status.label
      }
      detail = lastExpiration?.message ?? (
        policy.mode == .live
          ? VisualPrivacyCopy.liveModeNoImplicitUploadNote
          : "Remote visual upload is off. Replay video stays strictly on this Mac."
      )
      expirationSummary = VisualPrivacyCopy.expirationRulesSummary
    }

    var a11yParts = [label]
    if let approvedAppsLabel {
      a11yParts.append("Approved apps: \(approvedAppsLabel)")
    }
    if isSharing {
      a11yParts.append("Revoke available immediately")
    }
    if isCapturing || isRecording {
      a11yParts.append("Stop available immediately")
    }

    return VisualSharingDescriptor(
      isSharingEnabled: isSharing,
      isCapturing: isCapturing,
      isRecordingLocalReplay: isRecording,
      showsIndicator: showsIndicator,
      scopeKind: activeConsent?.scopeKind ?? .none,
      symbol: symbol,
      shortLabel: shortLabel,
      label: label,
      destinationLabel: destination,
      approvedAppsLabel: approvedAppsLabel,
      detail: detail,
      expirationSummary: expirationSummary,
      canRevokeImmediately: isSharing,
      canStopCapture: isCapturing || isRecording,
      accessibilityLabel: a11yParts.joined(separator: ". ")
    )
  }
}

/// One switch per provider: may it see pictures of this screen? Whoever uses this Mac account owns the
/// screen, so the key is the provider and never a person, an account or a sign-in. Never set means off.
public struct ScreenPictureSwitches: Equatable, Sendable {
  static let key = "windwake.capture.screenPicturesByProvider.v1"
  /// Earlier versions kept "yes" and "no" under a hash of the signed-in person.
  static let personKey = "windwake.capture.visualPermissionByPerson.v1"
  /// Before that, one account's profile key meant "yes".
  static let accountKey = "windwake.capture.alwaysSharesWith.v1"

  public private(set) var stored: [String: Bool]

  public init(stored: [String: Bool] = [:]) {
    self.stored = stored
  }

  public func isOn(_ provider: Provider?) -> Bool {
    guard let provider else { return false }
    return stored[provider.rawValue] ?? false
  }

  public mutating func set(_ isOn: Bool, for provider: Provider) {
    stored[provider.rawValue] = isOn
  }

  /// Reads the switches. Answers from earlier versions become switches once, then their keys go.
  public static func load(from defaults: UserDefaults) -> ScreenPictureSwitches {
    let saved = defaults.dictionary(forKey: key) ?? [:]
    var switches = ScreenPictureSwitches(stored: saved.compactMapValues { $0 as? Bool })
    let answers = defaults.dictionary(forKey: personKey)?.compactMapValues { $0 as? String } ?? [:]
    let account = defaults.string(forKey: accountKey)
    if !answers.isEmpty || account != nil {
      switches.carryOver(answers, sharedAccount: account)
      switches.save(to: defaults)
    }
    defaults.removeObject(forKey: personKey)
    defaults.removeObject(forKey: accountKey)
    return switches
  }

  public func save(to defaults: UserDefaults) {
    defaults.set(stored, forKey: Self.key)
  }

  /// Any "no" keeps a provider off, otherwise any "yes" switches it on. OpenCode has one known
  /// account for each plan, so its hash can be made again; every other hash was a ChatGPT person.
  mutating func carryOver(_ answers: [String: String], sharedAccount: String?) {
    var found: [Provider: Bool] = [:]
    if let sharedAccount {
      let owner = Self.openCode.first {
        ProviderAccountRef.openCodeDefault(provider: $0).profileKey == sharedAccount
      }
      found[owner ?? .chatGPT] = true
    }
    for (hash, answer) in answers where answer == "yes" || answer == "no" {
      let owner = Self.openCode.first { PKCE.sha256Hex("\($0.rawValue):default") == hash }
      let provider = owner ?? .chatGPT
      found[provider] = answer == "yes" && found[provider] != false
    }
    // A switch the user has already set in this version wins.
    for (provider, isOn) in found where stored[provider.rawValue] == nil {
      set(isOn, for: provider)
    }
  }

  private static let openCode = Provider.allCases.filter(\.isOpenCode)

  /// One short line beside the switch when it and the observation mode do not fit together.
  public static func hint(isOn: Bool, mode: ObservationMode) -> String? {
    if mode.usesScreenCapture {
      return isOn ? nil : "This mode needs pictures. While this is off, Windwake uses only what apps say in words."
    }
    return isOn ? "Accessibility takes no pictures. Choose another observation mode to use them." : nil
  }
}
