import SwiftUI
import UIKit

/// Full macOS Focus > Start macOS When iDream Opens: turns JIT on (JITCoordinator does that at launch) and starts the Mac
/// used last, once per launch. The person can stop it while it waits, and after a start that never reached macOS the next
/// launch leaves it to them (MacFocus.startUnfinished), so a Mac that doesn't start can't keep anyone out of iDream.
@MainActor
final class AutoStart: ObservableObject {
    static let shared = AutoStart()

    /// The Mac that is about to start by itself, while it waits for JIT.
    @Published private(set) var mac: VirtualMac?
    private var decided = false
    private var work: Task<Void, Never>?

    private init() {}

    /// Called each time iDream comes to the front; only the first one in a launch counts.
    func begin(sessionOpen: Bool, start: @escaping (VirtualMac) -> Void) {
        guard !decided else { return }
        decided = true
        // A Mac that has never been started has Setup Assistant ahead of it, and one that is being updated is started
        // by hand with the update's own steps in view.
        let last = Machines.shared.all
            .filter { $0.lastUsed != nil && $0.updating != true && $0.isAvailable }
            .max { ($0.lastUsed ?? $0.added) < ($1.lastUsed ?? $1.added) }
        switch AutoStartPolicy.verdict(wanted: MacFocus.autoStarts() && !Autopilot.enabled, sessionOpen: sessionOpen,
                                       macReady: last != nil, busy: Machines.shared.isBusy,
                                       lastUnfinished: MacFocus.startUnfinished()) {
        case .no:
            return
        case .held:
            HengeLog.log("focus", "not starting a Mac by itself: the last such start ended before macOS was up")
            Machines.shared.statusNotice = L10n.text("The last automatic start ended before macOS was up, so iDream waited this time. Start your Mac here, and automatic starts go on once it is up.")
        case .go:
            guard let last else { return }
            HengeLog.log("focus", "starting \"\(last.name)\" by itself once JIT is on")
            mac = last
            wait(for: last, start: start)
        }
    }

    /// Not Now: nothing starts by itself any more in this launch.
    func stop() {
        guard mac != nil else { return }
        HengeLog.log("focus", "automatic start stopped by hand")
        JITCoordinator.shared.stopWaitingForVPN()
        end()
    }

    private func end() {
        work?.cancel()
        work = nil
        mac = nil
    }

    private func wait(for last: VirtualMac, start: @escaping (VirtualMac) -> Void) {
        let began = Date()
        work = Task { [weak self] in
            var quietSince = began
            while !Task.isCancelled {
                guard let self else { return }
                let jit = JITCoordinator.shared, now = Date()
                let active = UIApplication.shared.applicationState == .active
                if !active || jit.launchPending { quietSince = now }
                switch AutoStartPolicy.step(elapsed: now.timeIntervalSince(began), quiet: now.timeIntervalSince(quietSince),
                                            jitReady: JITBootstrap.ready, active: active,
                                            asking: jit.showSetup || MoreRamCoordinator.shared.showSheet) {
                case .wait:
                    try? await Task.sleep(nanoseconds: 250_000_000)
                case .giveUp:
                    HengeLog.log("focus", "no automatic start: JIT is \(JITBootstrap.ready ? "on" : "not on")")
                    self.end()
                    return
                case .start:
                    // As it is now: its settings may have changed while JIT was being turned on.
                    guard !Machines.shared.isBusy, let current = Machines.shared.all.first(where: { $0.id == last.id }), current.isAvailable else {
                        HengeLog.log("focus", "no automatic start: the Mac is not available any more")
                        self.end()
                        return
                    }
                    MacFocus.noteStart()
                    HengeLog.log("focus", "starting \"\(current.name)\"")
                    start(current)
                    self.end()
                    return
                }
            }
        }
    }
}

/// What is on the screen from opening iDream until the Mac's own screen, in place of iDream's pages.
struct AutoStartView: View {
    @Environment(\.locale) private var interfaceLocale
    let mac: VirtualMac
    let stop: () -> Void
    @ObservedObject private var jit = JITCoordinator.shared

    var body: some View {
        let _ = interfaceLocale
        ZStack {
            Color.black
            VStack(spacing: 22) {
                Image(systemName: "display")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
                Text(mac.name).font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                ProgressView().tint(.white)
                Text(L10n.text(jit.status ?? "Starting macOS…"))
                    .font(.system(size: 15))
                    .foregroundStyle(Color.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                if jit.waitingForVPN {
                    Button(L10n.format("Open %@ Now", LoopbackVPN.name)) { jit.openVPNForLaunch() }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Desk.accentLight)
                }
            }
            .padding(.horizontal, 32)
            VStack {
                Spacer()
                Button(action: stop) {
                    Text(L10n.text("Not Now"))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28).padding(.vertical, 13)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .padding(.bottom, 44)
            }
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .environment(\.colorScheme, .dark)
    }
}

/// Full macOS Focus, the first few times a Mac starts: how to switch off the rest of iPadOS, which only the person can.
/// Gone as soon as Guided Access is on.
struct GuidedAccessHint: View {
    let width: CGFloat
    @AppStorage("idream.macFocus.guidedHintsShown") private var timesShown = 0
    @State private var due = false
    @State private var guided = UIAccessibility.isGuidedAccessEnabled

    var body: some View {
        ZStack {
            if due && !guided {
                Label(L10n.text("Triple-click the top button to start Guided Access. It keeps the Dock, Control Center and app switching out of the way."), systemImage: "lock.ipad")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: width)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .deskGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: due && !guided)
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.guidedAccessStatusDidChangeNotification)) { _ in
            guided = UIAccessibility.isGuidedAccessEnabled
            HengeLog.log("focus", "Guided Access \(guided ? "on" : "off")")
        }
        .task {
            guard !guided, timesShown < 5 else { return }
            timesShown += 1
            // After the toolbar's own hint, which is in the same place for three seconds.
            do {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                due = true
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {}
            due = false
        }
    }
}
