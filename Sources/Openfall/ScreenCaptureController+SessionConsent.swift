import Foundation
import OpenfallCore

/// Safe extension on `ScreenCaptureController` exposing session-consent inspection,
/// instant revoke, and selection/policy expiration hooks. See `docs/v005-consent.md`.
@MainActor extension ScreenCaptureController {
  /// Currently stored visual consent record (`.none` / `nil` when remote upload is off).
  var activeVisualConsent: VisualConsentRecord? {
    guard let record = consentStore.current(), record.isActive else { return nil }
    return record
  }

  /// True whenever any remote visual upload consent (`.once`, `.task`, `.session`, `.provider`, or `.persistent`) is active.
  var hasActiveVisualConsent: Bool {
    activeVisualConsent != nil
  }

  /// True when the visible sharing pill should be displayed (active capture or active consent).
  var shouldShowSharingIndicator: Bool {
    visualSharingDescriptor.showsIndicator
  }

  /// Truthful sharing status descriptor combining local capture state and active upload consent.
  var visualSharingDescriptor: VisualSharingDescriptor {
    // Touch the observable consent summary so SwiftUI views re-evaluate visibility on consent changes.
    _ = consentSummary
    return VisualSharingDescriptor.make(
      consent: consentStore.current(),
      status: status,
      policy: policy,
      lastExpiration: consentStore.lastExpirationReason()
    )
  }

  /// Immediately revokes ALL remote visual upload consent (`.once`, `.task`, `.session`, `.provider`)
  /// and stops any active capture or local replay recording.
  func instantRevokeAllSharing(reason: String = "Sharing revoked by user.") {
    revokeAllConsent()
    if status.isCapturing || status.isRecording {
      emergencyStop(reason: reason)
    }
  }

  /// Permanently expires active consent (including explicit provider opt-in) immediately when
  /// the active provider, account, or model changes so switching back cannot resurrect it.
  @discardableResult
  func handleProviderSelectionChange(to selection: ModelSelection?) -> Bool {
    let expired = consentStore.expireIfSelectionChanged(to: selection, includeProvider: true)
    if expired {
      dismissPendingPreview()
    }
    return expired
  }

  /// Permanently expires consent when capture policy transitions to Accessibility, switches
  /// observation mode (including escalating to Live), or changes target selection/exclusions.
  @discardableResult
  func handleCapturePolicyChange(to newPolicy: CapturePolicy) -> Bool {
    let expired = consentStore.expireIfPolicyChanged(to: newPolicy)
    if expired {
      dismissPendingPreview()
    }
    return expired
  }

  /// Full policy-transition hook comparing old and new policy. Expires `.once`, `.task`,
  /// `.session`, and (on Accessibility) `.provider` consent, pruning session apps on
  /// exclusion changes while preserving explicit `.provider` opt-in across mode/target changes.
  @discardableResult
  func handleCapturePolicyChange(from oldPolicy: CapturePolicy, to newPolicy: CapturePolicy) -> Bool {
    // Evaluate the new policy first so Accessibility reports `.accessibilityMode` and
    // session binding mismatches report their exact reason. Then cover task/once scopes
    // whose records do not store a mode/target snapshot.
    var expired = handleCapturePolicyChange(to: newPolicy)
    if newPolicy.mode.usesScreenCapture {
      if oldPolicy.mode != newPolicy.mode {
        expired = consentStore.expireForModeChange() || expired
      }
      if oldPolicy.target != newPolicy.target {
        expired = consentStore.expireForTargetChange() || expired
      }
    }
    return expired
  }

  /// Permanently expires task/session-scoped consent on observation-mode changes (including
  /// escalation to Live) without destroying an explicit `.provider` opt-in.
  @discardableResult
  func handleObservationModeChange() -> Bool {
    let expired = consentStore.expireForModeChange()
    if expired {
      dismissPendingPreview()
    }
    return expired
  }

  /// Permanently expires task/session-scoped consent on a capture target selection change.
  @discardableResult
  func handleCaptureTargetChange() -> Bool {
    let expired = consentStore.expireForTargetChange()
    if expired {
      dismissPendingPreview()
    }
    return expired
  }

  /// Active `.session` consent only when it matches `sessionID` (nil for other scopes or sessions).
  func activeSessionVisualConsent(sessionID: UUID?) -> VisualConsentRecord? {
    guard let sessionID, let record = activeVisualConsent,
      case .session(let activeID, _, _, _, _, _) = record.scope,
      activeID == sessionID
    else { return nil }
    return record
  }

  /// Permanently expires `.session` consent for `sessionID` (or any session when nil) with the
  /// supplied reason. `endVisualSession(id:)` also clears `activeSessionID` and the authorized frame.
  @discardableResult
  func expireVisualSession(
    _ sessionID: UUID? = nil,
    reason: VisualConsentExpirationReason = .sessionEnded
  ) -> Bool {
    let expired = consentStore.revokeSession(sessionID, reason: reason)
    if expired {
      dismissPendingPreview()
    }
    return expired
  }
}
