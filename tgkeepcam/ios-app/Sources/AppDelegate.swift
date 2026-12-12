import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        TweakBridge.shared.syncConfigToTweak()
        let win = UIWindow(frame: UIScreen.main.bounds)
        win.rootViewController = MainViewController()
        win.makeKeyAndVisible()
        window = win
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        TweakBridge.shared.syncConfigToTweak()
    }
}
