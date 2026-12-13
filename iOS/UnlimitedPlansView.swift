import SwiftUI

private extension SessionAccess.Status {
    var summary: String {
        switch plan {
        case .checking: return "Checking purchases…"
        case .unlimited: return "Unlimited"
        case .free: return seconds == 0 ? "Free time used" : (resetDate == nil ? "\(timeLeft) free" : "\(timeLeft) left")
        }
    }

    var remaining: CGFloat { min(1, max(0, CGFloat(seconds) / CGFloat(DailyUsage.allowance))) }

    var tint: Color {
        plan == .free && seconds == 0 ? StudioPalette.amber : StudioPalette.link
    }

    var resetTime: String? { resetDate?.formatted(date: .omitted, time: .shortened) }

    /// "today at 7:00 PM", "tomorrow at 1:00 AM", or the date for a clock set ahead.
    var resetPhrase: String? {
        guard let resetDate, let resetTime else { return nil }
        if Calendar.current.isDateInToday(resetDate) { return "today at \(resetTime)" }
        if Calendar.current.isDateInTomorrow(resetDate) { return "tomorrow at \(resetTime)" }
        return resetDate.formatted(date: .abbreviated, time: .shortened)
    }

    var settingsDetail: String {
        switch plan {
        case .checking: return summary
        case .unlimited: return "Active · No daily limit"
        case .free:
            if let resetTime { return "\(summary) · Resets \(resetTime)" }
            return "\(summary) · 24-hour timer starts on connect"
        }
    }
}

private extension UnlimitedPlan {
    var title: String { self == .monthly ? "Monthly" : "Lifetime" }
    var detail: String { self == .monthly ? "Cancel anytime" : "No subscription" }
    var cadence: String { self == .monthly ? "per month" : "once" }
    var symbol: String { self == .monthly ? "arrow.triangle.2.circlepath" : "infinity" }
    var spoken: String { self == .monthly ? "Subscribe monthly" : "Buy lifetime access" }
    var colors: [Color] {
        self == .monthly ? [StudioPalette.cobaltTop, StudioPalette.cobaltBottom]
            : [StudioPalette.edgeViolet, Color(red: 0.36, green: 0.22, blue: 0.86)]
    }
}

/// Today's remaining share as a ring, or the plan's symbol once it is paid or still loading.
private struct PlanGlyph: View {
    let status: SessionAccess.Status
    let size: CGFloat

    var body: some View {
        Group {
            switch status.plan {
            case .free:
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.18), lineWidth: 2)
                    Circle().trim(from: 0, to: status.remaining)
                        .stroke(status.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .padding(1)
            case .unlimited: Image(systemName: "infinity").resizable().scaledToFit()
            case .checking: Image(systemName: "timer").resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Keep the countdown out of the video and Home views' update cycles.
struct HomePlanLabel: ViewModifier {
    @ObservedObject private var access = SessionAccess.shared
    @ScaledMetric(relativeTo: .caption) private var glyph: CGFloat = 11

    func body(content: Content) -> some View {
        Button { access.showPlans.send() } label: {
            VStack(alignment: .leading, spacing: 3) {
                content
                HStack(spacing: 6) {
                    PlanGlyph(status: access.status, size: glyph)
                    Text(access.status.summary).monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption2.bold())
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(access.status.tint)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("SideExtend plans, \(access.status.summary)")
        .accessibilityIdentifier("home-plans")
    }
}

struct PlanSettingsButton: View {
    @ObservedObject private var access = SessionAccess.shared
    @State private var presented = false
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 30

    var body: some View {
        let roomy = width == .regular && !textSize.isAccessibilitySize
        Button { presented = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "infinity")
                    .font(.system(size: tile * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: tile, height: tile)
                    .background(LinearGradient(colors: [StudioPalette.cobaltTop, StudioPalette.edgeViolet],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: tile * 0.27, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SideExtend Unlimited").foregroundStyle(.primary)
                    Text(!roomy && access.status.plan == .free ? access.status.summary : access.status.settingsDetail)
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if roomy && access.status.plan == .free {
                    PlanGlyph(status: access.status, size: 20)
                }
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-plans")
        .sheet(isPresented: $presented) { UnlimitedPlansView() }
    }
}

struct FreeTimeWarning: View {
    @ObservedObject private var access = SessionAccess.shared

    var body: some View {
        let status = access.status
        if status.plan == .free && (1...60).contains(status.seconds) {
            VStack {
                Label("\(status.timeLeft) free time left", systemImage: "timer")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.black.opacity(0.85), in: Capsule())
                    .accessibilityIdentifier("free-time-warning")
                    .onAppear {
                        UIAccessibility.post(notification: .announcement, argument: "Your free session ends in less than a minute.")
                    }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            .allowsHitTesting(false)
        }
    }
}

struct UnlimitedPlansView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @ObservedObject private var access = SessionAccess.shared
    @ObservedObject private var store = SessionAccess.shared.store
    @State private var loading = false
    @ScaledMetric(relativeTo: .largeTitle) private var clock: CGFloat = 48
    private let highlight = Color(red: 0.54, green: 0.76, blue: 1)
    private let card = RoundedRectangle(cornerRadius: 22, style: .continuous)
    private var monthly: Bool { store.owned?.contains(.monthly) == true }
    private var lifetime: Bool { store.owned?.contains(.lifetime) == true }

    var body: some View {
        AdaptiveNavigation {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    switch access.status.plan {
                    case .checking:
                        ProgressView("Checking purchases…").frame(maxWidth: .infinity, minHeight: 120)
                    case .free:
                        allowance
                        offers
                    case .unlimited:
                        active
                    }
                    if let message = store.message {
                        Text(message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("purchase-message")
                    }
                    if store.busy { ProgressView().frame(maxWidth: .infinity) }
                    accountLinks
                }
                .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 24)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background { PhoneDashboardBackdrop().ignoresSafeArea().accessibilityHidden(true) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("plans-done")
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(highlight)
        .task(id: access.status.plan) {
            if access.status.plan == .free { await loadPrices() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image("AppLogo").resizable().scaledToFit().frame(width: 32, height: 24)
                    .blendMode(.lighten).accessibilityHidden(true)
                Text("SideExtend Unlimited").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Use your Mac desktop, second display or Trackpad with no daily limit.")
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var allowance: some View {
        let status = access.status
        let minutes = Int(DailyUsage.allowance / 60)
        return VStack(alignment: .leading, spacing: 10) {
            remaining(status)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("plans-remaining")
            meter(status)
            VStack(alignment: .leading, spacing: 3) {
                if let resetPhrase = status.resetPhrase {
                    Label("Resets \(resetPhrase)", systemImage: "clock.arrow.circlepath")
                        .font(.footnote.weight(.semibold))
                } else {
                    Label("24-hour timer starts when you connect", systemImage: "clock.arrow.circlepath")
                        .font(.footnote.weight(.semibold))
                }
                Text("\(minutes) free minutes every 24 hours. Setup and pairing don’t count.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(card.fill(Color.white.opacity(0.07)))
    }

    private func remaining(_ status: SessionAccess.Status) -> Text {
        guard status.seconds > 0 else { return Text("You’ve used your free time").font(.title2.bold()) }
        let suffix = status.resetDate == nil ? " free" : " left"
        return Text(status.timeLeft).font(.system(size: min(clock, 76), weight: .bold, design: .rounded).monospacedDigit())
            + Text(suffix).font(.headline).foregroundColor(.secondary)
    }

    private func meter(_ status: SessionAccess.Status) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                if status.remaining > 0 {
                    Capsule().fill(status.seconds <= 60 ? StudioPalette.amber : highlight)
                        .frame(width: max(6, proxy.size.width * status.remaining))
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var offers: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let price = price(.monthly) { offer(.monthly, price: price) }
            if let price = price(.lifetime) { offer(.lifetime, price: price) }
            if loading {
                ProgressView("Loading prices…").frame(maxWidth: .infinity, minHeight: 44)
            } else if price(.monthly) == nil || price(.lifetime) == nil {
                Text("Some plans are unavailable in the App Store right now. You can still restore a purchase.")
                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Retry loading plans") { Task { await loadPrices() } }.frame(minHeight: 44)
            }
            if price(.monthly) != nil {
                Text("Apple charges your account at confirmation. Monthly access renews automatically unless you cancel at least 24 hours before renewal.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func offer(_ plan: UnlimitedPlan, price: String) -> some View {
        Button {
            Task { await store.purchase(plan) }
        } label: {
            OfferRow(plan: plan, price: price, stacked: textSize >= .xxxLarge)
        }
        .buttonStyle(OfferPressStyle())
        .disabled(store.busy || !access.usesStoreKit)
        .opacity(store.busy ? 0.55 : 1)
        .accessibilityLabel("\(plan.spoken), \(price) \(plan.cadence)")
        .accessibilityHint(plan.detail + ".")
        .accessibilityIdentifier(plan == .monthly ? "plans-monthly" : "plans-lifetime")
    }

    private var active: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(lifetime ? "Lifetime access is active" : "Monthly subscription is active",
                  systemImage: "checkmark.seal.fill")
                .font(.headline).foregroundStyle(StudioPalette.green)
            Text("No daily limit on this \(deviceKind).").font(.subheadline).foregroundStyle(.secondary)
            if monthly {
                Text(lifetime
                    ? "You also have a monthly subscription. Cancel it with Apple to avoid further charges."
                    : "To switch to a one-time purchase, cancel your subscription with Apple. You can buy lifetime access when your current period ends.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(card.fill(Color.white.opacity(0.07)))
    }

    private var accountLinks: some View {
        VStack(spacing: 0) {
            if textSize > .large || UIDevice.current.userInterfaceIdiom != .pad {
                VStack(spacing: 0) { accountActions }
            } else {
                HStack(spacing: 28) { accountActions }
            }
            Divider()
            HStack(spacing: 22) {
                NavigationLink("Privacy Policy") { PrivacyPolicyView() }
                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
            }
            .font(.footnote).frame(minHeight: 44)
        }
        .font(.subheadline.weight(.semibold))
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var accountActions: some View {
        Button("Restore Purchases") { Task { await store.restore() } }
            .frame(minHeight: 44).disabled(store.busy || !access.usesStoreKit)
        Link("Manage Subscriptions", destination: URL(string: "https://apps.apple.com/account/subscriptions")!)
            .frame(minHeight: 44)
    }

    private func loadPrices() async {
        guard !loading, access.usesStoreKit else { return }
        loading = true
        await store.loadPrices()
        loading = false
    }

    private func price(_ plan: UnlimitedPlan) -> String? {
        #if DEBUG
        if !access.usesStoreKit {
            return ProcessInfo.processInfo.environment[plan == .monthly ? "TEST_MONTHLY_PRICE" : "TEST_LIFETIME_PRICE"]
        }
        #endif
        return store.prices[plan]
    }
}

/// One plan as its own purchase button: symbol, name and terms, then the App Store price.
private struct OfferRow: View {
    let plan: UnlimitedPlan
    let price: String
    let stacked: Bool
    @ScaledMetric(relativeTo: .headline) private var badgeSize: CGFloat = 42
    private let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) { badge; Text(plan.title).font(.headline) }
                    terms
                    amount(alignment: .leading)
                }
            } else {
                HStack(spacing: 14) {
                    badge
                    VStack(alignment: .leading, spacing: 3) {
                        Text(plan.title).font(.headline)
                        terms
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    amount(alignment: .trailing).fixedSize()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(.white)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
        .background(shape.fill(Color.white.opacity(0.08)))
        .overlay(shape.strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
        .contentShape(shape)
    }

    private var badge: some View {
        let size = min(badgeSize, 56)
        return Image(systemName: plan.symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: plan.colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }

    private var terms: some View {
        Text(plan.detail).font(.subheadline).foregroundStyle(.secondary)
    }

    private func amount(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 1) {
            Text(price).font(.title3.weight(.bold).monospacedDigit())
            Text(plan.cadence).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
    }
}

private struct OfferPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? 0.06 : 0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
