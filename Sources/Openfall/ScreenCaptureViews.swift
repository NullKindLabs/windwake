import AppKit
import AVKit
import OpenfallCore
import SwiftUI

/// Lightweight observer bridging `VisualConsentStore` mutations into SwiftUI views immediately.
@MainActor @Observable private final class VisualConsentObserver {
  private(set) var record: VisualConsentRecord?
  private(set) var lastExpiration: VisualConsentExpirationReason?
  @ObservationIgnored private var store: VisualConsentStore?
  @ObservationIgnored private var token: UUID?

  func bind(to store: VisualConsentStore) {
    if self.store === store, token != nil {
      record = store.current()
      lastExpiration = store.lastExpirationReason()
      return
    }
    unbind()
    self.store = store
    self.record = store.current()
    self.lastExpiration = store.lastExpirationReason()
    self.token = store.addObserver { [weak self] newRecord, reason in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.record = newRecord
        self.lastExpiration = reason
      }
    }
  }

  func unbind() {
    if let store, let token {
      store.removeObserver(token)
    }
    token = nil
    store = nil
  }

  isolated deinit {
    unbind()
  }
}

/// Drop-in settings section for observation modes, Screen Recording access, targets, exclusions,
/// the single per-person screen-sharing choice, local-only preview, and optional local-only video replay.
struct CaptureSettingsSection: View {
  @Bindable var capture: ScreenCaptureController
  @Bindable var providers: ProviderController

  @State private var selectedTargetKind: CaptureTargetKind = .frontTaskWindow
  @State private var consentObserver = VisualConsentObserver()

  private var selectedModelSupportsVision: Bool {
    guard let model = providers.selectedModel else { return false }
    return model.isVerified && model.capabilities.supportsImageInput
  }

  private var sharingDescriptor: VisualSharingDescriptor {
    VisualSharingDescriptor.make(
      consent: consentObserver.record,
      status: capture.status,
      policy: capture.policy,
      hasPendingPrompt: false,
      lastExpiration: consentObserver.lastExpiration
    )
  }

  var body: some View {
    Section("Screen observation") {
      Picker(selection: $capture.policy.mode) {
        ForEach(ObservationMode.allCases) { mode in
          Text(mode.title).tag(mode)
        }
      } label: {
        Text("Observation mode")
        Text(capture.policy.mode.summary)
      }

      if capture.policy.mode == .live {
        Text(VisualPrivacyCopy.liveModeNoImplicitUploadNote)
          .font(Look.ours(11.5))
          .foregroundStyle(.secondary)
      }

      if capture.policy.mode.usesScreenCapture {
        LabeledContent {
          HStack(spacing: 8) {
            if capture.permissionGranted {
              Label("Allowed", systemImage: "checkmark")
                .foregroundStyle(Look.moss)
            } else {
              Button("Allow…") { capture.requestScreenRecordingPermission() }
            }
            Button("Refresh") { capture.checkPermission() }
              .controlSize(.small)
          }
        } label: {
          Text("Screen Recording")
          Text("Used only in Screenshot, Live, or Adaptive mode. Audio is never captured.")
        }

        Toggle(
          isOn: Binding(
            get: { capture.alwaysShares() }, set: { capture.setAlwaysShares($0) })
        ) {
          Text("Let \(providers.provider.shortName) see my screen")
          Text("Every app and model of this account. Never password fields, password managers, terminals or what you exclude below.")
        }
        .disabled(providers.activeSelection == nil)
        if providers.activeSelection != nil {
          switch capture.visualPermission() {
          case .undecided:
            Text("Not decided yet — Windwake asks once without stopping your task.")
              .font(Look.ours(11))
              .foregroundStyle(.secondary)
          case .no:
            Text("Off — Windwake uses what apps say in words and will not ask again.")
              .font(Look.ours(11))
              .foregroundStyle(.secondary)
          case .yes:
            EmptyView()
          }
        }

        targetControls
        exclusionControls
        remoteConsentControls
        replayControls
        localVsSampledDisclosure
      } else {
        Text("Accessibility-only is active. No Screen Recording prompt is requested and no screenshots or video are captured.")
          .font(Look.ours(11.5))
          .foregroundStyle(.secondary)
      }

      if let error = capture.lastError, !error.isEmpty {
        Text(error)
          .font(Look.ours(11.5))
          .foregroundStyle(Look.amber)
      }
    }
    .onAppear {
      selectedTargetKind = capture.policy.target.kind
      capture.checkPermission()
      consentObserver.bind(to: capture.consentStore)
    }
    .onDisappear {
      consentObserver.unbind()
    }
  }

  @ViewBuilder private var targetControls: some View {
    Picker(selection: $selectedTargetKind) {
      ForEach(CaptureTargetKind.allCases) { kind in
        Text(kind.title).tag(kind)
      }
    } label: {
      Text("Capture target")
      Text(capture.policy.target.displayLabel)
    }
    .onChange(of: selectedTargetKind) { _, kind in
      if kind == .frontTaskWindow {
        capture.policy.target = .frontTaskWindow
      } else if capture.permissionGranted {
        Task { await capture.refreshTargets() }
      }
    }

    if selectedTargetKind != .frontTaskWindow {
      HStack(spacing: 8) {
        Button("Refresh targets") {
          Task { await capture.refreshTargets() }
        }
        Button("System Picker…") { capture.presentSystemPicker() }
          .disabled(!capture.permissionGranted)
      }
      .controlSize(.small)
    }

    if selectedTargetKind == .window, !capture.availableWindows.isEmpty {
      Picker("Window", selection: Binding(
        get: {
          if case .window(let id, _, _, _) = capture.policy.target { return id }
          return capture.availableWindows.first?.windowID ?? 0
        },
        set: { id in
          guard let win = capture.availableWindows.first(where: { $0.windowID == id }) else { return }
          capture.policy.target = .window(
            windowID: win.windowID,
            appName: win.appName,
            bundleID: win.bundleID,
            title: win.title
          )
        }
      )) {
        ForEach(capture.availableWindows) { win in
          Text(win.label).tag(win.windowID)
        }
      }
    } else if selectedTargetKind == .application, !capture.availableApps.isEmpty {
      Picker("Application", selection: Binding(
        get: {
          if case .application(let bundleID, _) = capture.policy.target { return bundleID }
          return capture.availableApps.first?.bundleID ?? ""
        },
        set: { bundleID in
          guard let app = capture.availableApps.first(where: { $0.bundleID == bundleID }) else { return }
          capture.policy.target = .application(bundleID: app.bundleID, appName: app.appName)
        }
      )) {
        ForEach(capture.availableApps) { app in
          Text(app.appName).tag(app.bundleID)
        }
      }
    } else if selectedTargetKind == .display, !capture.availableDisplays.isEmpty {
      Picker("Display", selection: Binding(
        get: {
          if case .display(let id, _, _, _) = capture.policy.target { return id }
          return capture.availableDisplays.first?.id ?? 0
        },
        set: { id in
          guard let d = capture.availableDisplays.first(where: { $0.id == id }) else { return }
          capture.policy.target = .display(displayID: d.id, label: d.label, width: d.width, height: d.height)
        }
      )) {
        ForEach(capture.availableDisplays) { d in
          Text("\(d.label) (\(d.width)×\(d.height))").tag(d.id)
        }
      }
    }
  }

  @ViewBuilder private var exclusionControls: some View {
    DisclosureGroup("Exclusions (always excludes Windwake & sensitive apps)") {
      VStack(alignment: .leading, spacing: 6) {
        Text("Always excluded: Windwake, terminals, password managers, Keychain Access, System Settings, Script Editor, and Automator.")
          .font(Look.ours(11.5))
          .foregroundStyle(.secondary)
        if !capture.availableApps.isEmpty {
          ForEach(capture.availableApps) { app in
            Toggle(
              app.appName,
              isOn: Binding(
                get: { capture.policy.exclusions.userExcludedBundleIDs.contains(app.bundleID.lowercased()) },
                set: { _ in capture.policy.exclusions.toggleExcludedBundleID(app.bundleID) }
              )
            )
            .font(Look.ours(12))
          }
        } else {
          Text("Refresh targets after granting Screen Recording to exclude additional apps or windows.")
            .font(Look.ours(11))
            .foregroundStyle(.secondary)
        }
      }
      .padding(.vertical, 4)
    }
  }

  @ViewBuilder private var remoteConsentControls: some View {
    let descriptor = sharingDescriptor
    LabeledContent {
      HStack(spacing: 8) {
        if descriptor.canStopCapture && descriptor.canRevokeImmediately {
          Button("Stop & Revoke", role: .destructive) {
            capture.instantRevokeAllSharing(reason: "Sharing stopped and revoked from Settings.")
          }
          .controlSize(.small)
        } else {
          if descriptor.canStopCapture {
            Button("Stop", role: .destructive) { capture.emergencyStop() }
              .controlSize(.small)
          }
          if descriptor.canRevokeImmediately {
            Button("Revoke now", role: .destructive) { capture.revokeAllConsent() }
              .controlSize(.small)
          }
        }
      }
    } label: {
      Label(descriptor.shortLabel, systemImage: descriptor.symbol)
        .foregroundStyle(descriptor.isSharingEnabled ? Look.falls : Look.ink)
      Text(remoteConsentDescription)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(descriptor.accessibilityLabel)

    if selectedModelSupportsVision {
      HStack(spacing: 8) {
        Button("Preview still capture") {
          Task { await capture.captureSinglePreview() }
        }
        .controlSize(.small)
        .disabled(!capture.permissionGranted)
      }
      Text("Preview stays on this Mac only and never sends anything or changes your screen-sharing choice.")
        .font(Look.ours(11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } else {
      Text("Current AI model does not advertise verified image input. Capture stays local or falls back to Accessibility.")
        .font(Look.ours(11.5))
        .foregroundStyle(Look.amber)
    }
  }

  private var remoteConsentDescription: String {
    let descriptor = sharingDescriptor
    return "\(descriptor.detail) \(descriptor.expirationSummary)"
  }

  @ViewBuilder private var replayControls: some View {
    Toggle(isOn: $capture.policy.localReplayRecordingEnabled) {
      Text("Record local video for replay")
      Text("\(VisualPrivacyCopy.localReplayDetail) Max \(capture.policy.maxRecordingDurationSeconds / 60) min.")
    }

    HStack(spacing: 8) {
      Button("View replays (\(capture.replays.count))") {
        capture.reloadReplays()
        capture.showsReplaySheet = true
      }
      .controlSize(.small)
      if !capture.replays.isEmpty {
        Button("Delete all", role: .destructive) {
          capture.deleteAllReplays()
        }
        .controlSize(.small)
      }
    }
  }

  @ViewBuilder private var localVsSampledDisclosure: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(VisualPrivacyCopy.localReplayVsSampledFramesTitle, systemImage: "info.circle")
        .font(Look.ours(11.5, .semibold))
        .foregroundStyle(Look.ink)
      Text(VisualPrivacyCopy.localReplayVsSampledFramesBody)
        .font(Look.ours(11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Look.fill.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

/// Small non-blocking offer shown when the signed-in person has not decided screen sharing yet.
struct VisualPermissionOfferBar: View {
  @Bindable var capture: ScreenCaptureController
  let offer: VisualPermissionOffer

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "viewfinder")
        .font(Look.ours(11.5, .semibold))
        .foregroundStyle(Look.falls)
      Text("Let \(offer.providerName) see your screen?")
        .font(Look.ours(11.5, .medium))
        .foregroundStyle(Look.ink)
        .lineLimit(1)
      Button("No") {
        _ = capture.answerVisualPermissionOffer(false)
      }
      .buttonStyle(.plain)
      .font(Look.ours(11, .semibold))
      .foregroundStyle(Look.quiet)
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(Look.fill, in: Capsule())
      .accessibilityLabel("Do not let \(offer.providerName) see your screen")
      Button("Yes") {
        _ = capture.answerVisualPermissionOffer(true)
      }
      .buttonStyle(.plain)
      .font(Look.ours(11, .semibold))
      .foregroundStyle(Look.falls)
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(Look.falls.opacity(0.14), in: Capsule())
      .accessibilityLabel("Let \(offer.providerName) see your screen")
      Button {
        capture.dismissVisualPermissionOffer()
      } label: {
        Image(systemName: "xmark")
          .font(Look.ours(9.5, .semibold))
          .foregroundStyle(Look.quiet)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Decide later")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 5)
    .background(Look.surfaceStrong, in: Capsule())
    .overlay { Capsule().strokeBorder(Look.falls.opacity(0.32), lineWidth: 0.9) }
    .help("Never sends password fields, password managers, terminals, System Settings, or excluded apps. Change anytime in Settings → Screen.")
  }
}

/// Visible capture and remote sharing indicator with instant Stop / Revoke actions.
/// Shows whenever capture runs, upload consent is active, or a consent review is pending.
/// Never relies on color alone; includes distinct symbols, text labels, and VoiceOver traits.
struct CaptureStatusPill: View {
  @Bindable var capture: ScreenCaptureController
  @State private var consentObserver = VisualConsentObserver()

  private var descriptor: VisualSharingDescriptor {
    VisualSharingDescriptor.make(
      consent: consentObserver.record,
      status: capture.status,
      policy: capture.policy,
      hasPendingPrompt: false,
      lastExpiration: consentObserver.lastExpiration
    )
  }

  var body: some View {
    let info = descriptor
    if info.showsIndicator {
      HStack(spacing: 8) {
        Image(systemName: info.symbol)
          .font(Look.ours(11.5, .semibold))
          .foregroundStyle(tint(for: info))
        Text(info.label)
          .font(Look.ours(11.5, .medium))
          .foregroundStyle(Look.ink)
          .lineLimit(1)
          .truncationMode(.middle)
        if info.canStopCapture && info.canRevokeImmediately {
          Button("Stop & Revoke") {
            capture.instantRevokeAllSharing(reason: "Stopped and revoked from sharing indicator.")
          }
          .buttonStyle(.plain)
          .font(Look.ours(11, .semibold))
          .foregroundStyle(Look.danger)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(Look.danger.opacity(0.12), in: Capsule())
          .accessibilityLabel("Stop screen capture and revoke upload consent immediately")
        } else if info.canRevokeImmediately {
          Button("Revoke") {
            capture.revokeAllConsent()
          }
          .buttonStyle(.plain)
          .font(Look.ours(11, .semibold))
          .foregroundStyle(Look.danger)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(Look.danger.opacity(0.12), in: Capsule())
          .accessibilityLabel("Revoke visual upload consent immediately")
        } else if info.canStopCapture {
          Button("Stop") {
            capture.emergencyStop(reason: "Stopped from capture indicator.")
          }
          .buttonStyle(.plain)
          .font(Look.ours(11, .semibold))
          .foregroundStyle(Look.danger)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(Look.danger.opacity(0.12), in: Capsule())
          .accessibilityLabel("Stop screen capture immediately")
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(Look.surfaceStrong, in: Capsule())
      .overlay { Capsule().strokeBorder(tint(for: info).opacity(0.35), lineWidth: 0.9) }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(info.accessibilityLabel)
      .help(info.detail)
      .onAppear { consentObserver.bind(to: capture.consentStore) }
      .onDisappear { consentObserver.unbind() }
    } else {
      Color.clear
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .onAppear { consentObserver.bind(to: capture.consentStore) }
        .onDisappear { consentObserver.unbind() }
    }
  }

  private func tint(for info: VisualSharingDescriptor) -> Color {
    if info.isRecordingLocalReplay { return Look.danger }
    switch capture.status {
    case .pausedSensitive, .permissionDenied: return Look.amber
    case .failed: return Look.danger
    default:
      if info.isSharingEnabled || info.isCapturing { return Look.falls }
      if info.isPendingReview { return Look.amber }
      return Look.quiet
    }
  }
}

/// Local-only preview of a captured still frame. Never sends anything or grants permission.
struct LocalPreviewSheet: View {
  @Bindable var capture: ScreenCaptureController
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Local preview")
            .font(Look.ours(16, .semibold))
          Text("Shown only on this Mac · Nothing is sent · Does not change your screen-sharing choice")
            .font(Look.ours(11.5))
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("Close") {
          capture.dismissPendingPreview()
          dismiss()
        }
      }
      if let frame = capture.pendingPreviewFrame,
        let image = NSImage(data: frame.imageData)
      {
        Image(nsImage: image)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: .infinity, maxHeight: 420)
          .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        Text("\(frame.targetAppName) · \(frame.width)×\(frame.height)")
          .font(Look.ours(11))
          .foregroundStyle(.secondary)
      } else {
        Text("No preview available.")
          .font(Look.ours(12))
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 160)
      }
    }
    .padding(20)
    .frame(width: 600)
    .onDisappear { capture.dismissPendingPreview() }
  }
}

/// Strictly local replay player for explicitly recorded MP4 sessions.
struct ScreenReplayView: View {
  @Bindable var capture: ScreenCaptureController
  @Environment(\.dismiss) private var dismiss

  @State private var selectedID: UUID?
  @State private var player: AVPlayer?

  private var selectedRecord: ScreenReplayRecord? {
    if let selectedID, let found = capture.replays.first(where: { $0.id == selectedID }) {
      return found
    }
    return capture.replays.first
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Local screen replays")
            .font(Look.ours(16, .semibold))
          Text("Stored privately on this Mac · No audio · Never uploaded (separate from consented sampled frames)")
            .font(Look.ours(11.5))
            .foregroundStyle(.secondary)
        }
        Spacer()
        if !capture.replays.isEmpty {
          Button("Delete all", role: .destructive) {
            player?.pause()
            player = nil
            capture.deleteAllReplays()
          }
          .controlSize(.small)
        }
        Button("Done") { dismiss() }
      }

      if capture.replays.isEmpty {
        ContentUnavailableView(
          "No local replays",
          systemImage: "film",
          description: Text("Enable “Record local video for replay” in Settings to save task replays on this Mac.")
        )
        .frame(maxWidth: .infinity, minHeight: 260)
      } else {
        HStack(alignment: .top, spacing: 14) {
          List(capture.replays, selection: $selectedID) { record in
            VStack(alignment: .leading, spacing: 2) {
              Text(record.targetLabel)
                .font(Look.ours(12.5, .medium))
                .lineLimit(1)
              Text("\(record.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(Int(record.durationSeconds))s · \(record.sizeLabel)")
                .font(Look.ours(11))
                .foregroundStyle(.secondary)
            }
            .tag(record.id)
          }
          .frame(width: 230, height: 320)

          VStack(alignment: .leading, spacing: 10) {
            if let player {
              VideoPlayer(player: player)
                .frame(height: 240)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Look.fill)
                .frame(height: 240)
                .overlay { Text("Select a recording").foregroundStyle(.secondary) }
            }

            if let record = selectedRecord {
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("\(record.mode.title) · \(record.sampledFrameCount) sampled · \(record.codec.uppercased())")
                    .font(Look.ours(11.5, .medium))
                  Text(record.stoppedReason)
                    .font(Look.ours(11))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reveal") {
                  if let url = capture.replayStore.videoURL(for: record) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                  }
                }
                .controlSize(.small)
                Button("Delete", role: .destructive) {
                  player?.pause()
                  player = nil
                  capture.deleteReplay(record)
                }
                .controlSize(.small)
              }
            }
          }
          .frame(maxWidth: .infinity)
        }
      }
    }
    .padding(20)
    .frame(width: 720, height: 420)
    .onAppear {
      capture.reloadReplays()
      selectedID = capture.replays.first?.id
      loadSelectedPlayer()
    }
    .onChange(of: selectedID) { loadSelectedPlayer() }
    .onDisappear {
      player?.pause()
      player = nil
    }
  }

  private func loadSelectedPlayer() {
    player?.pause()
    guard let record = selectedRecord, let url = capture.replayStore.videoURL(for: record) else {
      player = nil
      return
    }
    player = AVPlayer(url: url)
  }
}
