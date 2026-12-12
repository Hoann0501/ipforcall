import Foundation
import UIKit

struct TweakHealthSnapshot {
    let isEnabled: Bool
    let autoWakeEnabled: Bool
    let autoScreenOffEnabled: Bool
    let sbAlive: Bool
    let msAlive: Bool
    let tgAlive: Bool
    let tgInstalled: Bool
    let tgVideoActive: Bool
    let keeperActive: Bool
    let assertionActive: Bool
    let blackoutActive: Bool
    let sbPid: Int32
    let msPid: Int32
    let tgPid: Int32
    let msHits: UInt64
    let wakeCount: UInt64
    let blockedEvents: UInt64
    let checkedAt: Date

    var isFullyArmed: Bool {
        return isEnabled && sbAlive && msAlive
    }

    var isTweakLoaded: Bool {
        return sbAlive && msAlive
    }
}

final class TweakBridge {
    static let shared = TweakBridge()

    private static let enabledPrefKey = "tgkeepcam_enabled"
    private static let autoWakePrefKey = "tgkeepcam_autowake"
    private static let autoScreenOffPrefKey = "tgkeepcam_autoscreenoff"

    private init() {
        UserDefaults.standard.register(defaults: [
            Self.enabledPrefKey: true,
            Self.autoWakePrefKey: true,
            Self.autoScreenOffPrefKey: true
        ])
    }

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledPrefKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledPrefKey)
            syncConfigToTweak()
        }
    }

    var autoWakeEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.autoWakePrefKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoWakePrefKey)
            syncConfigToTweak()
        }
    }

    var autoScreenOffEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.autoScreenOffPrefKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoScreenOffPrefKey)
            syncConfigToTweak()
        }
    }

    func syncConfigToTweak() {
        writeDarwinState(name: "com.tgkeepcam.enabled", value: isEnabled ? 1 : 2)
        writeDarwinState(name: "com.tgkeepcam.autowake", value: autoWakeEnabled ? 1 : 2)
        writeDarwinState(name: "com.tgkeepcam.autoscreenoff", value: autoScreenOffEnabled ? 1 : 2)
        postDarwinNotification(name: "com.tgkeepcam.config.changed")
    }

    func triggerWakeNow() {
        syncConfigToTweak()
        postDarwinNotification(name: "com.tgkeepcam.wake_now")
    }

    func probeStatus(completion: @escaping (TweakHealthSnapshot) -> Void) {
        let sbPingBefore = readDarwinState(name: "com.tgkeepcam.sb.ping")
        let msPingBefore = readDarwinState(name: "com.tgkeepcam.ms.ping")
        let tgPingBefore = readDarwinState(name: "com.tgkeepcam.tg.ping")

        postDarwinNotification(name: "com.tgkeepcam.ping")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            guard let self = self else { return }
            let sbPingAfter = self.readDarwinState(name: "com.tgkeepcam.sb.ping")
            let msPingAfter = self.readDarwinState(name: "com.tgkeepcam.ms.ping")
            let tgPingAfter = self.readDarwinState(name: "com.tgkeepcam.tg.ping")

            let sbPid = Int32(truncatingIfNeeded: self.readDarwinState(name: "com.tgkeepcam.tweak.sb"))
            let msPid = Int32(truncatingIfNeeded: self.readDarwinState(name: "com.tgkeepcam.tweak.ms"))
            let tgPid = Int32(truncatingIfNeeded: self.readDarwinState(name: "com.tgkeepcam.tweak.tg"))

            let sbAlive = (sbPid > 0) && (sbPingAfter > sbPingBefore)
            let msAlive = (msPid > 0) && (msPingAfter > msPingBefore)
            let tgAlive = (tgPid > 0) && (tgPingAfter > tgPingBefore)

            let msHits = self.readDarwinState(name: "com.tgkeepcam.ms.hits")
            let blockedEvents = self.readDarwinState(name: "com.tgkeepcam.tg.blocked_events")
            let keeperActive = tgAlive && (self.readDarwinState(name: "com.tgkeepcam.tg.keeper_active") == 1)
            let assertionActive = sbAlive && (self.readDarwinState(name: "com.tgkeepcam.sb.assertion_active") == 1)
            let wakeCount = self.readDarwinState(name: "com.tgkeepcam.sb.wake_count")
            let blackoutActive = sbAlive && (self.readDarwinState(name: "com.tgkeepcam.sb.blackout_active") == 1)

            let rawVideo = self.readDarwinState(name: "com.tgkeepcam.tg.video_active")
            let hb = self.readDarwinState(name: "com.tgkeepcam.tg.heartbeat")
            let nowEpoch = UInt64(Date().timeIntervalSince1970)
            let hbFresh = (hb == 0) || (nowEpoch >= hb && (nowEpoch - hb) <= 60)
            let tgVideoActive = tgAlive && (rawVideo == 1) && hbFresh

            let tgInstalled: Bool
            if let url = URL(string: "tg://") {
                tgInstalled = UIApplication.shared.canOpenURL(url)
            } else {
                tgInstalled = false
            }

            let snapshot = TweakHealthSnapshot(
                isEnabled: self.isEnabled,
                autoWakeEnabled: self.autoWakeEnabled,
                autoScreenOffEnabled: self.autoScreenOffEnabled,
                sbAlive: sbAlive,
                msAlive: msAlive,
                tgAlive: tgAlive,
                tgInstalled: tgInstalled,
                tgVideoActive: tgVideoActive,
                keeperActive: keeperActive,
                assertionActive: assertionActive,
                blackoutActive: blackoutActive,
                sbPid: sbPid,
                msPid: msPid,
                tgPid: tgPid,
                msHits: msHits,
                wakeCount: wakeCount,
                blockedEvents: blockedEvents,
                checkedAt: Date()
            )
            completion(snapshot)
        }
    }

    private func readDarwinState(name: String) -> UInt64 {
        var token: Int32 = NOTIFY_TOKEN_INVALID
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK, token != NOTIFY_TOKEN_INVALID else {
            return 0
        }
        defer { notify_cancel(token) }
        var value: UInt64 = 0
        guard notify_get_state(token, &value) == NOTIFY_STATUS_OK else {
            return 0
        }
        return value
    }

    private func writeDarwinState(name: String, value: UInt64) {
        var token: Int32 = NOTIFY_TOKEN_INVALID
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK, token != NOTIFY_TOKEN_INVALID else {
            return
        }
        notify_set_state(token, value)
        notify_cancel(token)
    }

    private func postDarwinNotification(name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }
}
