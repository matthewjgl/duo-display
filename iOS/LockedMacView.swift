import SwiftUI

/// Honest fallback screen shown when connecting to an already-paired Mac whose
/// session is locked, or if the Mac is locked during an active stream.
///
/// Apple provides no public API for a third-party app to unlock macOS remotely.
/// This view never asks for, stores, relays, logs, or injects a Mac password.
/// Face ID / Touch ID (when enrolled) approves reconnecting SideExtend on this
/// iPhone only; streaming and input wait for macOS to confirm the unlock.
struct LockedMacView: View {
    let state: LockedMacSessionState
    let capability: BiometricCapability
    let compact: Bool
    let approve: () async -> Void
    let cancel: () -> Void

    @State private var evaluating = false

    private var connectionTitle: String {
        if state.mode == .trackpad {
            return state.route.map { "Trackpad · \($0.title)" } ?? "Trackpad"
        }
        return state.route?.title ?? (state.mode == .secondDisplay ? "Second Display" : "Control Desktop")
    }

    private var headline: String {
        if state.macUnlocked && !state.connectionApproved {
            return "Mac unlocked"
        }
        return "Unlock on your Mac"
    }

    private var explanation: String {
        if state.macUnlocked && !state.connectionApproved {
            return "\(state.name) is unlocked. Approve on this iPhone to resume SideExtend."
        }
        if state.interruptedActiveSession {
            return "\(state.name) was locked, so SideExtend paused the stream and blocked remote input. Unlock on your Mac with your password or Touch ID to resume."
        }
        return "macOS requires you to unlock \(state.name) directly on your Mac with your password or Touch ID. SideExtend will resume once macOS reports it is unlocked."
    }

    var body: some View {
        ZStack {
            PhoneDashboardBackdrop().ignoresSafeArea().accessibilityHidden(true)
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: compact ? 14 : 20) {
                        header
                        statusCard
                        approvalSection
                        Button("Cancel", action: cancel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(maxWidth: 360, minHeight: 44)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("locked-mac-cancel")
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, compact ? 14 : 28)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
        .preferredColorScheme(.dark)
        .accessibilityIdentifier("locked-mac-view")
    }

    private var header: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(LinearGradient(
                        colors: state.macUnlocked
                            ? [StudioPalette.green.opacity(0.28), StudioPalette.green.opacity(0.10)]
                            : [StudioPalette.cobaltTop.opacity(0.28), StudioPalette.edgeViolet.opacity(0.18)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: compact ? 52 : 64, height: compact ? 52 : 64)
                Image(systemName: state.macUnlocked ? "lock.open.fill" : "lock.fill")
                    .font(.system(size: compact ? 22 : 26, weight: .semibold))
                    .foregroundStyle(state.macUnlocked ? StudioPalette.green : StudioPalette.link)
            }
            .accessibilityHidden(true)

            Text(headline)
                .font(.title2.bold())
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("locked-mac-title")

            HStack(spacing: 6) {
                Text(state.name)
                Text("·")
                Text(connectionTitle)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            Text(explanation)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.84))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 360)
                .accessibilityIdentifier("locked-mac-explanation")
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusRow(
                title: state.macUnlocked ? "Unlocked on your Mac" : "Waiting for unlock on your Mac",
                detail: state.macUnlocked
                    ? "macOS confirmed the session is unlocked."
                    : "Use your Mac’s normal password or Touch ID. No desktop content is shared while locked.",
                done: state.macUnlocked,
                busy: !state.macUnlocked
            )
            Divider().background(Color.white.opacity(0.10)).padding(.leading, 44)
            statusRow(
                title: state.connectionApproved ? "SideExtend connection approved" : "Approve SideExtend on this iPhone",
                detail: state.connectionApproved
                    ? (state.macUnlocked ? "Resuming your SideExtend session…" : "Ready to resume as soon as you unlock your Mac.")
                    : "Required on this iPhone before streaming or input resumes.",
                done: state.connectionApproved,
                busy: false
            )
        }
        .frame(maxWidth: 360, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
        )
    }

    private func statusRow(title: String, detail: String, done: Bool, busy: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(StudioPalette.green)
                } else if busy {
                    ProgressView()
                        .tint(StudioPalette.link)
                        .controlSize(.small)
                } else {
                    Image(systemName: "circle.dotted")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)
            .padding(.top, 2)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var approvalSection: some View {
        VStack(spacing: 10) {
            if let notice = state.approvalNotice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(StudioPalette.amber)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .leading)
                    .padding(12)
                    .background(StudioPalette.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIdentifier("locked-mac-notice")
            }

            if !state.connectionApproved {
                Button {
                    guard !evaluating else { return }
                    evaluating = true
                    Task {
                        await approve()
                        evaluating = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if evaluating {
                            ProgressView().tint(.white).controlSize(.small)
                        } else {
                            Image(systemName: capability.symbol)
                        }
                        Text(capability.buttonTitle)
                    }
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: 360, minHeight: 50)
                    .background(
                        LinearGradient(colors: [StudioPalette.cobaltTop, StudioPalette.cobaltBottom],
                                       startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(evaluating)
                .accessibilityIdentifier("locked-mac-approve")

                Text(capability.authorizationExplanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 350)
                    .accessibilityIdentifier("locked-mac-auth-note")
            }
        }
    }
}
