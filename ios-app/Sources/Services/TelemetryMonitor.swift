import AVFoundation
import Foundation
import UIKit

final class TelemetryMonitor {
    var onThermalStateChange: ((ProcessInfo.ThermalState) -> Void)?
    var onAudioRouteChange: (() -> Void)?

    private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private var btBatteryToken: Int32 = NOTIFY_TOKEN_INVALID
    private var sbTweakToken: Int32 = NOTIFY_TOKEN_INVALID
    private var msTweakToken: Int32 = NOTIFY_TOKEN_INVALID
    private var batteryCenterController: AnyObject?

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        notify_register_check("com.ipforcall.bt.battery", &btBatteryToken)
        notify_register_check("com.ipforcall.tweak.sb", &sbTweakToken)
        notify_register_check("com.ipforcall.tweak.ms", &msTweakToken)
        loadBatteryCenterIfAvailable()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(thermalDidChange),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(audioRouteDidChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if btBatteryToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(btBatteryToken)
            btBatteryToken = NOTIFY_TOKEN_INVALID
        }
        if sbTweakToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(sbTweakToken)
            sbTweakToken = NOTIFY_TOKEN_INVALID
        }
        if msTweakToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(msTweakToken)
            msTweakToken = NOTIFY_TOKEN_INVALID
        }
    }

    var batteryLevel: Float {
        return UIDevice.current.batteryLevel
    }

    var isCharging: Bool {
        let st = UIDevice.current.batteryState
        return st == .charging || st == .full
    }

    var thermalLabel: String {
        switch thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    var recommendedFpsCap: Int32? {
        switch thermalState {
        case .serious, .critical:
            return 15
        default:
            return nil
        }
    }

    var audioRouteInfo: (type: String, name: String) {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let port = outputs.first else {
            return ("speaker", "Loa ngoài")
        }
        switch port.portType {
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            return ("bluetooth", port.portName)
        case .headphones, .headsetMic:
            return ("wired", "Tai nghe dây")
        case .builtInSpeaker:
            return ("speaker", "Loa ngoài")
        case .builtInReceiver:
            return ("earpiece", "Loa trong")
        default:
            return ("other", port.portName)
        }
    }

    var bluetoothBatteryInfo: (percent: Int, charging: Bool)? {
        if let bc = batteryCenterController,
           let devices = bc.value(forKey: "connectedDevices") as? [NSObject] {
            for dev in devices {
                if let isInternal = dev.value(forKey: "internal") as? Bool, isInternal {
                    continue
                }
                if let pct = dev.value(forKey: "percentCharge") as? Int, pct >= 0, pct <= 100 {
                    let chg = (dev.value(forKey: "charging") as? Bool) ?? false
                    return (pct, chg)
                }
            }
        }

        if btBatteryToken != NOTIFY_TOKEN_INVALID {
            var packed: UInt64 = 0
            if notify_get_state(btBatteryToken, &packed) == NOTIFY_STATUS_OK {
                let isValid = ((packed >> 16) & 1) == 1
                if isValid {
                    let pct = Int(packed & 0xFF)
                    let chg = ((packed >> 8) & 1) == 1
                    if pct >= 0 && pct <= 100 {
                        return (pct, chg)
                    }
                }
            }
        }
        return nil
    }

    var tweakStatusText: String {
        var sbState: UInt64 = 0
        var msState: UInt64 = 0
        if sbTweakToken != NOTIFY_TOKEN_INVALID {
            _ = notify_get_state(sbTweakToken, &sbState)
        }
        if msTweakToken != NOTIFY_TOKEN_INVALID {
            _ = notify_get_state(msTweakToken, &msState)
        }
        let sbMark = sbState > 0 ? "✓" : "✗"
        let msMark = msState > 0 ? "✓" : "✗"
        return "Ngầm: SB\(sbMark) MS\(msMark)"
    }

    private func loadBatteryCenterIfAvailable() {
        let path = "/System/Library/PrivateFrameworks/BatteryCenter.framework/BatteryCenter"
        guard dlopen(path, RTLD_LAZY) != nil,
              let cls = NSClassFromString("BCBatteryDeviceController") as? NSObject.Type else {
            return
        }
        let sel = NSSelectorFromString("sharedInstance")
        if cls.responds(to: sel), let inst = cls.perform(sel)?.takeUnretainedValue() {
            batteryCenterController = inst
        }
    }

    @objc private func thermalDidChange() {
        thermalState = ProcessInfo.processInfo.thermalState
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onThermalStateChange?(self.thermalState)
        }
    }

    @objc private func audioRouteDidChange() {
        DispatchQueue.main.async { [weak self] in
            self?.onAudioRouteChange?()
        }
    }
}
