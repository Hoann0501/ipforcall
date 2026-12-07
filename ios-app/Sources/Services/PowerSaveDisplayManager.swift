import AVFoundation
import Foundation
import MediaPlayer
import UIKit

private func darwinBacklightRestoredCallback(
    _ center: CFNotificationCenter?,
    _ observer: UnsafeMutableRawPointer?,
    _ name: CFNotificationName?,
    _ object: UnsafeRawPointer?,
    _ userInfo: CFDictionary?
) {
    DispatchQueue.main.async {
        PowerSaveDisplayManager.shared.handleExternalRestore()
    }
}

final class PowerSaveDisplayManager: NSObject {
    static let shared = PowerSaveDisplayManager()

    private(set) var isEnabled = false
    var onStateChanged: ((Bool) -> Void)?

    private var savedBrightness: CGFloat = 0.5
    private var keepaliveTimer: Timer?
    private var brightnessSystemClient: AnyObject?

    private var hiddenVolumeView: MPVolumeView?
    private var lastObservedVolume: Float = 0.5
    private var volumeUpTimestamps: [Date] = []
    private var isObservingVolume = false

    private let offNotifyName = CFNotificationName("com.ipforcall.backlight.off" as CFString)
    private let onNotifyName = CFNotificationName("com.ipforcall.backlight.on" as CFString)
    private let keepaliveNotifyName = CFNotificationName("com.ipforcall.backlight.keepalive" as CFString)
    private let restoredNotifyName = "com.ipforcall.backlight.restored" as CFString

    private override init() {
        super.init()
        loadCoreBrightnessIfAvailable()

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            Unmanaged.passUnretained(self).toOpaque(),
            darwinBacklightRestoredCallback,
            restoredNotifyName,
            nil,
            .deliverImmediately
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
    }

    deinit {
        disable()
        NotificationCenter.default.removeObserver(self)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveEveryObserver(center, Unmanaged.passUnretained(self).toOpaque())
    }

    func enable(in window: UIWindow?) {
        guard !isEnabled else { return }
        isEnabled = true

        let current = UIScreen.main.brightness
        savedBrightness = current > 0.25 ? current : 0.5
        UIApplication.shared.isIdleTimerDisabled = true
        UIScreen.main.brightness = 0.0

        setCoreBrightnessFactor(0.0)
        postDarwin(offNotifyName)

        keepaliveTimer?.invalidate()
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isEnabled else { return }
            self.postDarwin(self.keepaliveNotifyName)
        }

        startVolumeUnlockObserver(in: window)
        onStateChanged?(true)
    }

    func disable() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        stopVolumeUnlockObserver()

        let wasEnabled = isEnabled
        isEnabled = false

        postDarwin(onNotifyName)
        setCoreBrightnessFactor(1.0)
        UIScreen.main.brightness = max(savedBrightness, 0.4)

        if wasEnabled {
            onStateChanged?(false)
        }
    }

    func handleExternalRestore() {
        guard isEnabled else { return }
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        stopVolumeUnlockObserver()
        isEnabled = false
        UIScreen.main.brightness = max(savedBrightness, 0.4)
        onStateChanged?(false)
    }

    @objc private func appWillTerminate() {
        disable()
    }

    private func postDarwin(_ name: CFNotificationName) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, name, nil, nil, true)
    }

    private func loadCoreBrightnessIfAvailable() {
        let path = "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
        guard dlopen(path, RTLD_NOW) != nil,
              let cls = NSClassFromString("BrightnessSystemClient") as? NSObject.Type else {
            return
        }
        brightnessSystemClient = cls.init()
    }

    private func setCoreBrightnessFactor(_ factor: Float) {
        guard let client = brightnessSystemClient else { return }
        let sel = NSSelectorFromString("setProperty:forKey:")
        if client.responds(to: sel) {
            _ = client.perform(sel, with: NSNumber(value: factor), with: "DisplayBrightnessFactor" as NSString)
        }
    }

    private func startVolumeUnlockObserver(in window: UIWindow?) {
        guard !isObservingVolume else { return }
        isObservingVolume = true
        volumeUpTimestamps.removeAll()

        let audioSession = AVAudioSession.sharedInstance()
        lastObservedVolume = audioSession.outputVolume
        audioSession.addObserver(self, forKeyPath: "outputVolume", options: [.new], context: nil)

        let activeWindow = window ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
        if hiddenVolumeView == nil, let hostView = activeWindow {
            let vol = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
            vol.showsRouteButton = false
            vol.isUserInteractionEnabled = false
            hostView.addSubview(vol)
            hiddenVolumeView = vol
        }
    }

    private func stopVolumeUnlockObserver() {
        guard isObservingVolume else { return }
        isObservingVolume = false
        AVAudioSession.sharedInstance().removeObserver(self, forKeyPath: "outputVolume")
        hiddenVolumeView?.removeFromSuperview()
        hiddenVolumeView = nil
        volumeUpTimestamps.removeAll()
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == "outputVolume", isEnabled else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        let newVol = AVAudioSession.sharedInstance().outputVolume
        if abs(newVol - lastObservedVolume) > 0.005 {
            let now = Date()
            volumeUpTimestamps = volumeUpTimestamps.filter { now.timeIntervalSince($0) < 1.8 }
            volumeUpTimestamps.append(now)
            if volumeUpTimestamps.count >= 3 {
                DispatchQueue.main.async { [weak self] in
                    let gen = UIImpactFeedbackGenerator(style: .heavy)
                    gen.impactOccurred()
                    self?.disable()
                }
            }
        }
        lastObservedVolume = newVol
    }
}
