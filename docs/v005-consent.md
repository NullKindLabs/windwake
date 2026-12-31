# v0.0.5 Scoped Session Visual Consent & Wiring Contract

Date: 2026-12-26

Where it lives:

- `Sources/OpenfallCore/VisualConsent.swift` — consent scopes, store, the one upload gate, multimodal request builders.
- `Sources/OpenfallCore/VisualSessionConsent.swift` — the switch per provider (`ScreenPictureSwitches`), privacy copy, visible sharing descriptor.
- `Sources/Openfall/ScreenCaptureController.swift` (and `+SessionConsent.swift`) — lifecycle, planning, gate and upload checks, instant revoke.
- `Sources/Openfall/ScreenCaptureViews.swift` — the switch in Settings → Permissions, the sharing pill, local preview and replay.
- Tests: `VisualConsentSessionTests`, `VisualSpeedAndTimingTests`, and `Openfall --check-screen-switch` in a debug build.

---

## 1. Product/privacy contract

### What session sharing permits

`VisualConsentScope.session` authorizes sending **sampled still frames** (JPEG/PNG/WebP, never video/audio) from only the explicitly user-approved, non-excluded apps in `VisualSessionTargetBinding`, during one active session (`sessionID`), to one exact account/provider/model, in the authorized observation mode and capture target selection.

- Front task window (`policy.target == .frontTaskWindow`): user may approve multiple apps; switching between those approved apps does not re-prompt. Any unapproved, excluded, or sensitive app is blocked.
- Fixed window/application target: pinned to that exact `scopeKey`; only the target app is accepted into the binding. Approving other apps cannot widen the target and is rejected/ignored as appropriate.
- Display target (`policy.target == .display(id)`): requires explicit matching `approvedDisplayScopeKeys == ["display:<id>"]`; apps cannot substitute for display approval. Display scope keys are normalized to match `policyTargetScopeKey` only.
- Bundle IDs are pinned when known (`VisualApprovedApp` normalizes case/whitespace). An unpinned candidate cannot weaken an existing pinned app name; adding a pinned bundle replaces an older unpinned entry for the same app name.
- `VisualApprovedApp` and `VisualSessionTargetBinding` normalize/filter during `Codable` decode (tampered extra display keys, whitespace/case, or missing normalized fields cannot widen scope).

### One switch per provider, and no question

**Let ChatGPT see my screen** (Settings → Permissions → Screen observation, right under the observation mode) is the only place that decides. `ScreenPictureSwitches` keeps on or off under the provider in `windwake.capture.screenPicturesByProvider.v1`. Whoever uses this Mac account owns the screen, so new sign-ins, other accounts of the same provider, new API keys, updates and restarts change nothing.

- **On:** the controller makes the `.provider` grant for the account and model in use right before it is checked. Nothing is asked and nothing waits.
- **Off, or never set:** no picture is taken, no upload stream starts, no note reaches the model or the user, and the task goes on with what apps say in words. The user's own local replay still runs. An off switch wins over any grant in the store.
- A mode that needs pictures while the switch is off says so in one line beside the switch.
- **Revoke** and **Stop & Revoke** switch it off, drop every grant, and stop a picture that is on its way. Signing out or a new key drops the grants and keeps the switch.
- `publishGuardState` updates the locked `imageSendGuard` snapshot synchronously on every change, and the guard is asked right before each send, retries included. Without permission, or when a model rejects image input (HTTP 400/415/422), the request goes out as text only.
- **“Preview still capture”** opens a preview on this Mac only. It opens on that button alone.

Earlier versions kept “yes” and “no” under a hash of the signed-in person. One person got a new hash with each kind of sign-in, so the app asked again. `ScreenPictureSwitches.load` carries those answers over once and removes the old keys: a provider with any “no” is off, otherwise any “yes” switches it on. OpenCode's two hashes can be made again; all others were ChatGPT.

### What is always blocked or unchanged

- Accessibility mode: grants rejected (`.accessibilityMode`); gate returns `.accessibilityMode`; existing consent expires immediately.
- Unverified custom/text-only models: `.visionCapabilityUnverified` / `.visionModelUnavailable`.
- Sensitive context (`frame.isSensitiveContext`, secure input, secure field): blocked before any consumption; session consent is not used to bypass.
- Exclusions: `CaptureExclusions` always blocks Windwake/Openfall, terminals, password managers, Keychain Access, System Settings, Script Editor, Automator, and user-excluded bundles/apps/windows. Excluded apps cannot be granted into a session (reported in `rejectedExcludedApps`); adding exclusions prunes session approvals and expires the grant if none remain.
- Target validation: `VisualUploadGate.authorize` rejects frames whose `targetScopeKey` does not match the selected capture target (`frontTaskWindow` requires non-display window frames; `.window`, `.application`, and `.display` require exact `policy.target.scopeKey`; display IDs must match).
- Media: video/audio MIME is always `.videoUploadForbidden`; only JPEG/PNG/WebP stills pass; size/dimension/freshness/task checks remain.
- `AuthorizedVisualFrame` remains an internal-init capability token (`init(frame:selection:authorizedAt:)` is internal; no public init). Only `VisualUploadGate.authorize` can mint it; `VisualRequestBuilder` re-verifies account/provider/model/trusted endpoint before sending.
- One-shot and task semantics are preserved:
  - `.once` binds exact frame ID, task ID (including nil taskless), account, provider, model, target scope, and SHA-256 of bytes; accepted once atomically via `consumeOnceIfMatched`, then `.onceConsumed`. Failed checks do not consume it.
  - `.task` authorizes repeated frames for that task/account/provider/model/target scope; revoked at task boundary (`revokeTask`, `revokeTaskScopedConsent`) without clearing session/provider grants.
  - `.provider` explicit opt-in authorizes across tasks within its account/provider/model, still subject to sensitive/exclusion/target/gate checks.
- `Live` never implies upload permission:
  - Entering/switching to Live mode, enabling local replay, starting a stream, or having a changed frame never grants consent.
  - Session consent is bound to `authorizedMode`; a Screenshot grant cannot authorize `.liveSample` frames and a Live grant cannot authorize `.still` frames (Adaptive accepts both). The gate rejects mismatched source/mode; mode changes expire session/task/once consent.
  - Descriptor/UI copy shows `Upload off` and “Live mode alone sends nothing.”
- Local replay vs sampled frames copy (shown in settings and the replay sheet):
  - **Local replay video (MP4)**: off by default, no audio, written strictly on this Mac under private paths, **never uploaded to any AI provider**.
  - **Sampled still frames**: individual in-memory JPEG/PNG/WebP images selected on change or still preview; only these can be sent to the selected vision model, and only while its switch is on.

### Expiration and revocation matrix

| Event | Implementation | Result |
| --- | --- | --- |
| User revoke all / Stop & Revoke | `revokeAllConsent()` / `instantRevokeAllSharing()` / `VisualConsentStore.revokeAll(reason:)` | Clears active record (`.once`, `.task`, `.session`, `.provider`), bumps controller consent/state generations, clears pending preview, stops capture; reason `.revokedByUser`. |
| Session ends | `revokeSession(id)` / `endVisualSession(id:)` / extension `expireVisualSession(id, reason: .sessionEnded)` | Clears matching `.session`; reason `.sessionEnded`; provider opt-in preserved. |
| Task ends | `revokeTask(taskID)`, `revokeTaskScopedConsent()` | Clears task/once only; preserves `.session` and `.provider`. |
| User removes approved app | `revokeAppFromSession(appName:bundleID:sessionID:)` | Removes one entry; if no apps and no display scope remain, clears session with `.lastApprovedAppRemoved`. Fixed targets contain only the pinned app so removal expires. |
| Account disconnected | `revokeAccount(account)` (existing `revokeConsent(for:)`) | Clears all consent bound to that account; reason `.accountDisconnected`. |
| Provider/account/model selection changes | `expireIfSelectionChanged(to:selection, includeProvider:)` default `includeProvider: true`; extension `handleProviderSelectionChange(to:)` | Clears active consent permanently so switching back cannot resurrect it; reasons `.providerChanged` / `.accountChanged` / `.modelChanged` / `.selectionCleared`. |
| Mode changes (incl. escalation to Live) | `expireForModeChange()` / extension `handleObservationModeChange()` / `handleCapturePolicyChange(from:to:)`; `expireIfPolicyChanged` for session mode mismatch | Clears `.once`, `.task`, `.session` with `.modeChanged`; explicit `.provider` opt-in persists across mode (still fully gated; expires on account/provider/model changes or revoke/accessibility). |
| Target selection changes | `expireForTargetChange()` / extension `handleCaptureTargetChange()` / `handleCapturePolicyChange(from:to:)`; `expireIfPolicyChanged` for session target mismatch | Clears `.once`, `.task`, `.session` with `.targetChanged`; `.provider` opt-in persists but remains target-validated by the gate. |
| Exclusions change | `expireIfPolicyChanged(to:)` (extension `handleCapturePolicyChange(to:)`) | Prunes excluded apps from session binding; expires if none remain (`.lastApprovedAppRemoved`). |
| Accessibility mode | `expireIfPolicyChanged(to:)` / `revokeAll(reason: .accessibilityMode)` | Clears all scopes including provider; `.accessibilityMode`. |
| One-shot consumed | `consumeOnceIfMatched` during `VisualUploadGate.authorize` | Clears `.once`; reason `.onceConsumed`; second use fails. |

Expiration reasons are exposed via `VisualConsentStore.lastExpirationReason()` and delivered to `addObserver` callbacks; `VisualSharingDescriptor` displays the truthful message while off.

---

## 2. Public/core API added for v0.0.5 consent

### Scope and record (`OpenfallCore`)

```swift
public enum VisualConsentScope: Equatable, Codable, Sendable {
  case none
  case once(frameID: UUID, taskID: UUID?, account: ProviderAccountRef, provider: Provider,
            modelID: String, targetScopeKey: String, imageSHA256: String)
  case task(taskID: UUID, account: ProviderAccountRef, provider: Provider,
            modelID: String, targetScopeKey: String)
  case session(sessionID: UUID, account: ProviderAccountRef, provider: Provider,
               modelID: String, targetBinding: VisualSessionTargetBinding,
               authorizedMode: ObservationMode)
  case provider(account: ProviderAccountRef, provider: Provider, modelID: String)
}

public struct VisualApprovedApp: Equatable, Hashable, Codable, Sendable {
  public let appName: String
  public let normalizedAppName: String
  public let bundleID: String?
  public init(appName: String, bundleID: String? = nil)
  public func matches(appName: String, bundleID: String?) -> Bool
  public func isExcluded(by exclusions: CaptureExclusions) -> Bool
}

public struct VisualSessionTargetBinding: Equatable, Codable, Sendable {
  public let policyTargetScopeKey: String
  public let approvedApps: Set<VisualApprovedApp>
  public let approvedDisplayScopeKeys: Set<String>
  public init(policyTargetScopeKey: String, approvedApps: Set<VisualApprovedApp>,
              approvedDisplayScopeKeys: Set<String> = [])
  public var allowsFrontTaskWindowSwitching: Bool
  public var sortedAppNames: [String]      // case-insensitive unique sorted names
  public var isEmpty: Bool
  public func allowsDisplayScope(_ scopeKey: String) -> Bool
  public func matches(appName: String, bundleID: String?, targetScopeKey: String) -> Bool
}

public struct VisualConsentRecord: Equatable, Codable, Sendable {
  public static let currentDisclosureVersion = 2
  public var isActive: Bool
  public var scopeKind: VisualConsentScopeKind
  public var isSessionScoped: Bool
  public var sessionID: UUID?
  public var authorizedMode: ObservationMode?
  public var sessionTargetBinding: VisualSessionTargetBinding?
  public var approvedDisplayScopeKeys: Set<String>
  public var approvedApps: [VisualApprovedApp]
  public var approvedAppNames: [String]
  public var account: ProviderAccountRef?
  public var provider: Provider?
  public var modelID: String?
  public var destinationLabel: String?
  public var summary: String
}

public enum VisualSessionGrantResult: Equatable, Sendable {
  case granted(record: VisualConsentRecord, acceptedApps: [VisualApprovedApp],
               rejectedExcludedApps: [VisualApprovedApp])
  case rejected(VisualUploadDenial)
}
```

### Store methods (`VisualConsentStore`)

Existing methods remain (`grantOnce`, `grantForTask`, `grantForProvider`, `revokeTask`, `revokeNonProviderConsent`, `revokeAccount`, `revokeAll`, `matchesOnce`, `matchesTaskOrProvider`, `matchesForPlanning`, `matchesForSessionPlanning`, observer registration, `revision()`, `lastExpirationReason()`), with these v0.0.5 additions/updates:

- `grantForSession(sessionID:selection:policy:approvedApps:approvedDisplayScopeKeys:now:) -> VisualSessionGrantResult`
  - Validates screen-capable mode, verified vision model, requested apps nonexcluded, display approval explicit, fixed target pinned app present; stores normalized session binding/mode.
- `approveAppsInSession(sessionID:selection:policy:additionalApps:now:) -> VisualSessionGrantResult`
  - Only expands an existing matching **front-window** session; never creates consent, never widens account/provider/model/mode/target, never weakens pins.
- `revokeAppFromSession(appName:bundleID:sessionID:) -> Bool`
- `revokeSession(_ sessionID: UUID? = nil, reason: VisualConsentExpirationReason = .sessionEnded) -> Bool` (nil revokes current session or once/task; provider preserved; non-nil only matching session/once/task rules)
- `expireIfSelectionChanged(to selection: ModelSelection?, includeProvider: Bool = true) -> Bool`
- `expireIfPolicyChanged(to policy: CapturePolicy) -> Bool`
- `expireForModeChange() -> Bool` (once/task/session; preserves provider)
- `expireForTargetChange() -> Bool` (once/task/session; preserves provider)
- `matchesSession(sessionID:selection:policy:appName:bundleID:targetScopeKey:source:) -> Bool`
  - Checks session ID, account/provider/model, authorized mode == policy mode, policy target scope key, source compatibility for the authorized mode, exclusions, and approved app/display binding. Legacy `matchesForPlanning` intentionally returns false for `.session` (fail closed).
- `VisualUploadGate.authorize(frame:policy:selection:consentStore:activeTaskID:allowedTargetApps:activeSessionID:now:)`
  - New `activeSessionID` parameter defaults `nil` for legacy callers. Session consent fails closed (and expires with `.sessionEnded`) if `activeSessionID` is nil/mismatched. Mismatches in provider/account/model/mode/target expire the session record. `.once`/`.task`/`.provider` checks and atomic once consumption preserved.

### Descriptor/copy (`OpenfallCore`)

- `VisualSharingDescriptor.make(consent:status:policy:lastExpiration:)` exposes `isSharingEnabled`, `showsIndicator`, `scopeKind`, `symbol`, `shortLabel`, `label`, `destinationLabel`, `approvedAppsLabel`, `detail`, `expirationSummary`, `canRevokeImmediately`, `canStopCapture`, and combined `accessibilityLabel`. Indicators never rely on color alone (distinct SF Symbol + text + VoiceOver label); session labels name approved apps and destination; recording labels clearly distinguish local MP4 from remote sharing; paused sensitive state is explicit.
- `VisualPrivacyCopy`: `localReplayVsSampledFramesTitle/Body`, `localReplayDetail`, `liveModeNoImplicitUploadNote`, `expirationRulesSummary`, `persistentExpirationSummary`.

---

## 3. What the controller guarantees

- `beginVisualSession(id:)` and `endVisualSession(id:)` bind the real session. They never grant anything, and stale ids are ignored.
- Task start, stop and a new target drop only `.once` and `.task` grants (`revokeTaskScopedConsent()`).
- `prepareVisualContext` asks the switch before it resolves a window or starts a stream, and never asks the user.
- `confirmUploadStillAllowed` fails closed: it checks the switch, account, model, task, mode, target, freshness, exclusions, secure input and the stored grant once more before an upload.
- A provider, account or model change expires the grant for good (`handleProviderSelectionChange(to:)`). The next one is made from the switch of the provider then in use.
