import SwiftUI

@main
struct OrionApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var session = SessionModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .onChange(of: scenePhase) { _, phase in
            session.scenePhaseChanged(phase)
        }
    }
}

/// Chooses the top-level screen from the session state machine. Kept tiny so first frame is fast.
struct RootView: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            switch session.screen {
            case .welcome:
                WelcomeView()
            case .pairing:
                PairingView()
            case .connecting:
                ConnectingView()
            case .home:
                HomeView()
            case .offline:
                OfflineView()
            case .viewer:
                ViewerScreen()
            }
        }
        .animation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.2), value: session.screen)
        .task { await session.launch() }
        .onOpenURL { url in
            // QR scanned with the iPhone Camera app: orion://pair?... opens Orion straight into pairing.
            guard url.scheme == "orion", url.host == "pair" else { return }
            session.pendingPairURL = url.absoluteString
            session.screen = .pairing
        }
    }
}
