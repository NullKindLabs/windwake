# v0.0.5 Keychain prompt diagnosis and hardening

Scope: `Sources/Openfall/ProviderStorage.swift`, `scripts/build-app.sh`, and the dedicated offline Keychain tests under `Tests/KeychainTests/`. This work does not change `SIWCCredentialStore`, `SIWCTokenManager` (owned by the token-caching workstream), or any provider/UI source. No secrets or live Keychain credentials are read by the tests or build checks.

## Diagnosis: why "Always Allow" repeats

Windwake stores credentials in generic-password items in the user's legacy **login Keychain**:

| Item | Service | Account |
| --- | --- | --- |
| OpenCode key | `app.openfall.desktop` | `OpenCode key` |
| ChatGPT token bundle | `app.openfall.desktop.chatgpt` | `ProviderAccountRef(provider: .chatGPT, accountID: profileID).profileKey` |

These service and account identifiers are preserved exactly. The legacy login Keychain protects each item with an ACL whose trusted-application list contains a code requirement for the app. macOS shows the "Windwake wants to use your confidential information…" prompt when the running process's designated requirement is not trusted, and "Always Allow" records the current requirement. Repeated prompts happen for two independent reasons:

1. **Unstable signing identity (including within a build).**
   - `scripts/build-app.sh` previously fell back to ad hoc signing (`codesign --sign -`). An ad hoc signature has no stable certificate identity; its designated requirement reduces to the cdhash of that exact binary. Every rebuild produces a different cdhash, so "Always Allow" never survives a rebuild. On newer macOS versions an ad hoc/unpartitioned app can also be re-challenged by the Keychain partition check even for the same binary or while running, which is why "Always Allow" can appear not to stick inside one build as well.
   - A stable signing identity (the local `Openfall Local Signing` certificate from `scripts/setup-signing.sh`, or another configured codesigning certificate) gives the app a stable leaf-certificate requirement, so one "Always Allow" survives later rebuilds signed by the same identity.
   - Existing items created while the app was ad hoc still carry the old cdhash requirement. The first access after switching to a stable identity may require one more user approval.
   - "Always Allow" does not help here: `SecItemUpdate` keeps the old item with its old owner, so a login saved again by the new build stayed unreadable to it, and every start asked again. This was the endless prompt. An item is now replaced once it is locked to an older build (below).

2. **Uncoordinated, repeated Keychain calls and lost failure detail.**
   - `OpenCodeKeyStore.load()` is called during startup; `ChatGPTKeychainStore.loadTokens` is called by the token manager on account startup, catalog refresh, sign-in hint, disconnect, and each plan-token check. `SIWCTokenManager` caching (separate workstream) reduces normal reads, but the store itself still had no protection against concurrent or repeated reads.
   - Every failure was collapsed to `nil`/`false`: `errSecItemNotFound`, `errSecUserCanceled`, `errSecAuthFailed`, locked/blocked interaction, malformed data, and unexpected `OSStatus` values were indistinguishable. After the user clicked **Deny** or **Cancel**, the next automatic load/save/remove called Security again and prompted again, creating a loop.
   - Concurrent loads (for example a catalog refresh and a request refresh at startup) could each enter Security before the first prompt resolved, stacking duplicate prompts.

## What changed

### 1. Preserved storage contract and ACLs

- Service and account strings are unchanged, including the ChatGPT per-profile `profileKey` derivation.
- `SecItemUpdate` changes only `kSecValueData` while this build can read the item. It never adds `kSecAttrAccess` and preserves the item's ACL and metadata.
- An item that belongs to an older build is replaced (deleted and added again) in two cases, both started by the user: they sign in or save a key, or they press **Unlock saved login** and macOS lets this build read the item. The value is written back unchanged, and the new item belongs to the running build, so it does not ask again. Deleting uses the item reference when `SecItemDelete` is refused; neither shows a prompt.
- Newly created items keep the previous v0.0.2 attributes: generic password class, same service/account, and `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.
- No migration to the Data Protection Keychain, no `kSecUseDataProtectionKeychain`, no access groups, no `kSecAttrSynchronizable`, and no `SecAccess`/ACL edits.
- Malformed stored data is reported as an error and left untouched; the app does not erase the Keychain entry.
- Credential strings and token bundles are not written to UserDefaults, files, logs, or error messages. The test fake and coordinator never persist credentials. Concurrent identical reads in flight share one result only for the duration of those calls (no post-call cache); the token manager owns any longer-lived caching.

### 2. Serialized operations, no prompt loops, single-flight concurrent reads

`KeychainAccessCoordinator` in `ProviderStorage.swift` coordinates all providers across store instances (the shared coordinator is keyed by the stable service/account item):

- One Security operation runs at a time process-wide, preventing simultaneous Keychain prompt stacking across items or threads.
- Concurrent identical `load` calls for the same item join the in-flight read: one `SecItemCopyMatching` call is made, and all waiters receive its outcome. The in-flight entry is removed as soon as the leader completes; no token bundle is retained afterward. A later load always calls Security again.
- Reads made by the app itself never show a prompt. An item that would need one is reported as locked, with one card in the app and no macOS window.
- **Unlock saved login** is the only thing that lets macOS ask, once for each press. After a denial or a cancel, later reads return the same typed failure without calling Security.
- A failed read does not block saving or removing: signing in again always works, whatever the old item's state.
- `errSecItemNotFound` is a normal not-found state (not a prompt failure), and repeated load/save when no item exists may proceed. A failed update never falls through to add unless the update specifically returned `errSecItemNotFound`.
- Writes and deletes are serialized. Clean-up left over from an interrupted sign-out is finished quietly at the next start and shows no card.

### 3. Typed, safe error classification and explicit recovery

`KeychainAccessError` distinguishes:

- `.itemNotFound`
- `.userCanceled` (`errSecUserCanceled`)
- `.authorizationDenied` (`errSecAuthFailed`, `errSecNoAccessForItem`, ACL-not-simple)
- `.interactionNotAllowed` (`errSecInteractionNotAllowed`)
- `.missingEntitlement` (`errSecMissingEntitlement`)
- `.notAvailable` (`errSecNotAvailable`, no keychain)
- `.duplicateItem` (`errSecDuplicateItem`)
- `.invalidStoredData` (malformed UTF-8/JSON or decode status; item left unchanged)
- `.unexpectedStatus(OSStatus)`

Each error has `safeMessage`, `errorDescription`, `description`, and `debugDescription` containing only fixed, non-secret guidance (plus the numeric OSStatus for unexpected errors). `requiresExplicitRecovery` is true for prompt/auth/unavailable/unknown failures and false for not-found, duplicate, and invalid-data states. `isCancellationOrDenial` distinguishes the two user action cases.

Legacy APIs remain source-compatible:

- `OpenCodeKeyStore.load() -> String?`, `save(_:) -> Bool`, `remove()`
- `ChatGPTKeychainStore` still conforms to `SIWCCredentialStore` and is still constructible as `ChatGPTKeychainStore()`

Typed APIs are available for callers that need error and recovery handling:

- OpenCode: `loadResult()`, `saveResult(_:)`, `removeResult()`, `lastError`, `needsRecovery`, `recover()`
- ChatGPT: `loadTokensResult(profileID:)`, `saveTokensResult(_:profileID:)`, `removeTokensResult(profileID:)`, `lastKeychainError(profileID:)`, `requiresKeychainRecovery(profileID:)`, `recoverKeychainAccess(profileID:)`, `recoverAllKeychainAccess()`, plus static shared-coordinator counterparts.

Recovery is deliberately explicit: `recover()` / `recoverKeychainAccess(profileID:)` only clears the prompt gate and error state. It does not itself touch any Keychain item. The next read may ask once, and when macOS allows it the item is replaced by one that this build owns.

### 4. Stable signing in `scripts/build-app.sh`

- Preferred stable identity: `WINDWAKE_SIGN_IDENTITY` (legacy alias `OPENFALL_SIGN_IDENTITY`). It accepts a certificate common name, a 40-character SHA-1 fingerprint, or `-` to explicitly request an ad hoc build. A configured name that is not found fails the build with a clear error instead of silently falling back; a configured fingerprint is passed through.
- With no override, the script looks up `Openfall Local Signing` (the existing keychain identity from `scripts/setup-signing.sh`) and uses its fingerprint.
- With no identity available, it still produces an ad hoc build (so local/test builds work) and warns that macOS will ask for Accessibility and Keychain access again after rebuilds. `WINDWAKE_SIGN_IDENTITY=-` also builds ad hoc with that warning.
- The final app is signed with an explicit `--identifier app.openfall.desktop`, preserving the bundle identifier that fixes the code requirement identity across rebuilds with the same certificate. Nested speech helpers continue to be signed inside-out with the same identity and verified before the app signature.

### 5. Limits without certificates

- Ad hoc builds have no stable certificate identity. Each new ad hoc build therefore finds the saved login locked once, and needs one **Unlock saved login** or one sign-in; it then stays unlocked for that build. macOS also asks for Accessibility again after an ad hoc update. Only a stable certificate avoids both; do not disable Keychain or store tokens elsewhere.
- `Openfall Local Signing` is a local self-signed certificate, not a trusted/notarized distribution identity. It keeps the code requirement consistent on the build Mac as long as the certificate and its private key remain in the login Keychain. If the certificate is recreated/replaced, macOS treats the app as a new application and may prompt again.
- Release builds: `scripts/ci/import-signing.sh` loads the self-signed `Windwake Release Signing` certificate from the repository secrets `WINDWAKE_SIGN_P12` and `WINDWAKE_SIGN_PASSWORD`. Every release then has the same identity, so an update keeps Accessibility and reads the saved login. The first update from an ad hoc build, or from one signed with another certificate, still asks once. Keep an offline copy: GitHub cannot show a secret again, and a new certificate makes everyone allow the app again. Without the secrets the build is ad hoc and shows a warning.
- With a real Apple Developer ID identity configured, the requirement includes the stable team/identity; still expect at most one first-use "Always Allow" per existing item created under a different identity.
- Keychain Access can also be locked, or an item's ACL can be changed externally. The app surfaces those failures safely and waits for explicit recovery instead of retrying automatically.

## Required integration hooks

- `ProviderController` turns failures into one notice for each account. `KeychainNoticeCard` shows it with **Unlock saved login** (or **Try again** when the item is not locked) and **Sign in again**. The card is shown once: on the AI page it is at the top, not repeated in the sections below.
- `recover()` and `recoverKeychainAccess(profileID:)` are called only from those buttons.
- `SIWCTokenManager` keeps successful tokens in memory and does not retry a locked read.
- Signing: run `scripts/setup-signing.sh` once, or export `WINDWAKE_SIGN_IDENTITY` with a stable certificate name or fingerprint, before `scripts/build-app.sh`. Packaging checks keep allowing the ad hoc fallback for tests.

## Verification

Offline tests live in `Tests/KeychainTests/`:

```sh
Tests/KeychainTests/run.sh
```

They compile `ProviderStorage.swift` against a minimal stubbed `OpenfallCore` (no network, no Security framework calls, no live Keychain) and exercise an injected fake backend for:

- preserved service/account identifiers and absence of access-group/Data-Protection/synchronizable attributes;
- update-in-place while the item is readable, replacement of an item locked to an older build, no prompt from reads the user did not ask for, no token cache after completion;
- shared single-flight concurrent reads and serialized operations (one backend call for concurrent identical loads);
- denial/cancel/other error classification, safe messages, suppression of automatic retries, and explicit recovery;
- malformed stored data left untouched with `.invalidStoredData`;
- `scripts/build-app.sh` stable-identity selection, explicit fingerprint/name override, missing-override failure, and ad hoc fallback/warnings using stubbed `security`/`codesign`/`swift`.

Existing packaging regression checks (`scripts/check-packaging-offline.sh`) and privacy checks (`scripts/check-privacy.sh`) also remain expected to pass.

Limits of this environment: the shared development machine is Linux without macOS 26 Security/AppKit, so the real `Security` calls, a full macOS SwiftPM build, live Keychain prompts, and certificate-backed signing were not executed here. The Security backend compiles under `#if canImport(Security)` and retains the previous Security call patterns; the tests intentionally never touch real credentials.
