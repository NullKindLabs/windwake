import OpenfallCore
import SwiftUI

/// Connect, consent explanation, account switcher, reconnect, and disconnect UI for Sign in with ChatGPT.
struct ChatGPTConnectionView: View {
  @Bindable var providers: ProviderController
  /// Off where the page already shows them.
  var showsKeychainNotices = true
  @State private var acknowledgedConsent = false
  @AppStorage("chatGPTFast") private var isFast = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let profile = providers.activeChatGPTProfile {
        connectedCard(profile)
      } else {
        consentCard
      }

      if showsKeychainNotices {
        ForEach(providers.chatGPTKeychainNotices) { KeychainNoticeCard(notice: $0, providers: providers) }
      }

      if let status = providers.chatGPTStatus, !status.isEmpty {
        Text(status)
          .font(Look.ours(11.5))
          .foregroundStyle(Look.quiet)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let error = providers.chatGPTError, !error.isEmpty {
        Text(error)
          .font(Look.ours(11.5))
          .foregroundStyle(Look.amber)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var consentCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Optional ChatGPT plan usage (preview)")
        .font(Look.ours(12.5, .semibold))
        .foregroundStyle(Look.ink)
      Text(
        "Signing in opens your browser to authorize Windwake directly with OpenAI. Eligible Plus/Pro plan limits and shared app caps apply. For tasks you run with ChatGPT, your request, visible Accessibility text from allowed apps, and matching browser page names/addresses are sent to OpenAI’s Responses API (store: false). Windwake never imports Codex credentials, reads ChatGPT web sessions or chat history, or collects passwords. Tokens stay in your Mac’s Keychain."
      )
      .font(Look.ours(11.5))
      .foregroundStyle(Look.quiet)
      .fixedSize(horizontal: false, vertical: true)

      Toggle(
        "I understand what is sent and that plan limits apply.",
        isOn: $acknowledgedConsent
      )
      .font(Look.ours(11.5))
      .accessibilityLabel("Acknowledge ChatGPT data sharing and plan limits")

      if let pending = providers.pendingChatGPTRegistration {
        HStack(spacing: 8) {
          Text("Pending registration \(pending.clientID.suffix(6)) saved for retry.")
            .font(Look.ours(10.5))
            .foregroundStyle(Look.quiet)
          Button("Start over") { providers.discardPendingChatGPTRegistration() }
            .buttonStyle(.link)
            .font(Look.ours(10.5))
        }
      }

      HStack(spacing: 8) {
        if providers.isChatGPTSigningIn {
          Button("Cancel sign-in") { providers.cancelChatGPTSignIn() }
            .buttonStyle(.bordered)
          ProgressView().controlSize(.small)
        } else {
          Button("Continue with ChatGPT") { providers.connectChatGPT() }
            .buttonStyle(.borderedProminent)
            .disabled(!acknowledgedConsent)
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Look.fill, in: RoundedRectangle(cornerRadius: 8))
  }

  private func connectedCard(_ profile: SIWCProfile) -> some View {
    let hasKeychainIssue = providers.hasChatGPTKeychainIssue(for: profile.id)
    return VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 8) {
        Image(
          systemName: profile.canUsePlan
            ? "person.crop.circle.badge.checkmark"
            : "person.crop.circle.badge.exclamationmark"
        )
        .foregroundStyle(profile.canUsePlan ? Look.moss : Look.amber)
        .font(Look.ours(15))
        VStack(alignment: .leading, spacing: 2) {
          Text(profile.pickerLabel(among: providers.chatGPTProfiles))
            .font(Look.ours(12.5, .semibold))
            .foregroundStyle(Look.ink)
          Text(
            [
              profile.accountRef.planLabel,
              hasKeychainIssue
                ? (profile.isSignedIn ? "Saved login is locked" : "Signed out")
                : (profile.isSignedIn ? "Signed in" : "Registration saved"),
              profile.shortClientLabel,
            ].compactMap { $0 }.joined(separator: " · ")
          )
          .font(Look.ours(11))
          .foregroundStyle(Look.quiet)
        }
        Spacer(minLength: 8)
        Link("Manage usage", destination: SIWCConfiguration.usageSettingsURL)
          .font(Look.ours(11))
      }

      if providers.chatGPTProfiles.count > 1 {
        Picker(
          "Account",
          selection: Binding(
            get: { profile.id },
            set: { providers.switchChatGPTAccount($0) }
          )
        ) {
          ForEach(providers.chatGPTProfiles) { item in
            Text(item.pickerLabel(among: providers.chatGPTProfiles)).tag(item.id)
          }
        }
        .pickerStyle(.menu)
        .font(Look.ours(11.5))
      }

      HStack(spacing: 8) {
        if providers.isChatGPTSigningIn {
          Button("Cancel sign-in") { providers.cancelChatGPTSignIn() }
            .buttonStyle(.bordered)
          ProgressView().controlSize(.small)
        } else if !profile.isSignedIn {
          Button("Continue with ChatGPT") { providers.reconnectChatGPT(profileID: profile.id) }
            .buttonStyle(.borderedProminent)
          Button("Add account") { providers.connectChatGPT() }
            .buttonStyle(.bordered)
          Button("Remove", role: .destructive) {
            providers.removeChatGPTAccount(profileID: profile.id)
          }
          .buttonStyle(.bordered)
        } else {
          if !profile.planUsageEnabled {
            Button("Enable ChatGPT plan usage") {
              providers.enableChatGPTPlanUsage(profileID: profile.id)
            }
            .buttonStyle(.borderedProminent)
          } else {
            Button("Reconnect") { providers.reconnectChatGPT(profileID: profile.id) }
              .buttonStyle(.bordered)
          }
          Button("Add account") { providers.connectChatGPT() }
            .buttonStyle(.bordered)
          Button("Sign out", role: .destructive) {
            providers.disconnectChatGPT(profileID: profile.id)
          }
          .buttonStyle(.bordered)
        }
      }
      .controlSize(.small)

      if profile.isSignedIn && !profile.planUsageEnabled {
        Text(
          "Signed in, but ChatGPT plan usage permission was not granted. Enable plan usage or switch to an OpenCode API key."
        )
        .font(Look.ours(10.5))
        .foregroundStyle(Look.amber)
        .fixedSize(horizontal: false, vertical: true)
      }

      if profile.canUsePlan {
        Toggle(isOn: $isFast) {
          VStack(alignment: .leading, spacing: 1) {
            Text("Fast").font(Look.ours(12, .medium)).foregroundStyle(Look.ink)
            Text("Answers sooner. Uses your plan or credits faster.")
              .font(Look.ours(10.5))
              .foregroundStyle(Look.quiet)
          }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .help("Used for models that offer it; others answer at their normal speed.")
      }

      if let pending = providers.pendingChatGPTRegistration {
        HStack(spacing: 8) {
          Text("Pending registration \(pending.clientID.suffix(6)) saved for retry.")
            .font(Look.ours(10.5))
            .foregroundStyle(Look.quiet)
          Button("Start over") { providers.discardPendingChatGPTRegistration() }
            .buttonStyle(.link)
            .font(Look.ours(10.5))
        }
      }

      Text("Plan allowances and shared app caps apply. Remote requests send allowed Accessibility text and matching browser addresses with store: false.")
        .font(Look.ours(10.5))
        .foregroundStyle(Look.quiet)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Look.fill, in: RoundedRectangle(cornerRadius: 8))
  }
}
