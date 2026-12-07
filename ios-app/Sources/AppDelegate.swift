import UIKit
import WebRTC

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        RTCInitializeSSL()

        let win = UIWindow(frame: UIScreen.main.bounds)
        win.rootViewController = MainViewController()
        win.makeKeyAndVisible()
        window = win

        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        PowerSaveDisplayManager.shared.disable()
        if !CallSettings.load().serviceEnabled {
            var desiredToken: Int32 = NOTIFY_TOKEN_INVALID
            if notify_register_check("com.ipforcall.service.desired", &desiredToken) == NOTIFY_STATUS_OK, desiredToken != NOTIFY_TOKEN_INVALID {
                notify_set_state(desiredToken, 0)
                notify_cancel(desiredToken)
            }
            var token: Int32 = NOTIFY_TOKEN_INVALID
            if notify_register_check("com.ipforcall.call.state", &token) == NOTIFY_STATUS_OK, token != NOTIFY_TOKEN_INVALID {
                notify_set_state(token, 0)
                notify_cancel(token)
            }
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterPostNotification(center, CFNotificationName("com.ipforcall.call.ended" as CFString), nil, nil, true)
        }
        RTCCleanupSSL()
    }
}
