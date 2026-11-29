import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Orientations the app currently allows. Changed by `Orientation.request(_:)`.
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientationMask
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UIApplication.shared.isIdleTimerDisabled = false
        CrashReporter.shared.start()
        return true
    }
}

enum Orientation {
    case portrait, landscape

    /// Requests a geometry change (iOS 16+ API). If the user has Portrait Orientation Lock on,
    /// iOS may refuse landscape; the viewer then still works (aspect-fit) and the error is logged.
    @MainActor
    static func request(_ o: Orientation) {
        AppDelegate.orientationMask = (o == .portrait) ? .portrait : .landscape
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: AppDelegate.orientationMask)
        scene.requestGeometryUpdate(prefs) { error in
            Log.warn("orientation request denied: \(error.localizedDescription)")
        }
    }
}
