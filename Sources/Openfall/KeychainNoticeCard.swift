import SwiftUI

/// A saved login that macOS will not hand over. Shown once, with what can be done about it.
struct KeychainNoticeCard: View {
  let notice: ProviderController.KeychainRecoveryNotice
  let providers: ProviderController

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: notice.isLocked ? "lock" : "exclamationmark.triangle")
          .foregroundStyle(Look.amber)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          if let label = notice.accountLabel, !label.isEmpty {
            Text(label).font(Look.ours(12.5, .semibold))
          }
          Text(notice.message)
            .font(Look.ours(12))
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Look.ink)
      }
      HStack(spacing: 8) {
        Button(notice.isLocked ? "Unlock saved login" : "Try again") {
          providers.retryKeychainAccess(notice)
        }
        .help(notice.isLocked ? "macOS asks for your login password, once." : "")
        if notice.isLocked, case .chatGPT(let profileID?) = notice.target {
          Button("Sign in again") { providers.reconnectChatGPT(profileID: profileID) }
        }
      }
      .controlSize(.small)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Look.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
  }
}
