import Foundation

enum QualityPreset: String, CaseIterable {
    case p1080_30 = "1080p30"
    case p1080_20 = "1080p20"
    case p720_20  = "720p20"

    var width: Int32 {
        switch self {
        case .p1080_30, .p1080_20: return 1920
        case .p720_20: return 1280
        }
    }

    var height: Int32 {
        switch self {
        case .p1080_30, .p1080_20: return 1080
        case .p720_20: return 720
        }
    }

    var fps: Int32 {
        switch self {
        case .p1080_30: return 30
        case .p1080_20, .p720_20: return 20
        }
    }

    var minBitrateBps: Int {
        switch self {
        case .p1080_30: return 1_200_000
        case .p1080_20: return 1_000_000
        case .p720_20:  return 800_000
        }
    }

    var maxBitrateBps: Int {
        switch self {
        case .p1080_30: return 3_000_000
        case .p1080_20: return 2_200_000
        case .p720_20:  return 1_500_000
        }
    }

    var shortTitle: String {
        switch self {
        case .p1080_30: return "1080p 30fps"
        case .p1080_20: return "1080p 20fps"
        case .p720_20:  return "720p 20fps"
        }
    }
}

struct CallSettings {
    static var defaultServerURL: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "IPForCallServerURL") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "https://call.example.com" : raw
    }

    static var deviceKey: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "IPForCallDeviceKey") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "CHANGE_ME_DEVICE_KEY" : raw
    }

    var serviceEnabled: Bool
    var cameraEnabled: Bool
    var audioEnabled: Bool
    var preset: QualityPreset

    private enum Keys {
        static let serviceEnabled = "ipforcall.v2.serviceEnabled"
        static let cameraEnabled = "ipforcall.v2.cameraEnabled"
        static let audioEnabled = "ipforcall.v2.audioEnabled"
        static let micEnabled = "ipforcall.v2.micEnabled"
        static let audioPlaybackEnabled = "ipforcall.v2.audioPlaybackEnabled"
        static let preset = "ipforcall.v2.preset"
    }

    static func load() -> CallSettings {
        let ud = UserDefaults.standard
        let svc = ud.object(forKey: Keys.serviceEnabled) as? Bool ?? false
        let cam = ud.object(forKey: Keys.cameraEnabled) as? Bool ?? false
        let legacyMic = ud.object(forKey: Keys.micEnabled) as? Bool ?? false
        let legacyPlayback = ud.object(forKey: Keys.audioPlaybackEnabled) as? Bool ?? false
        let audio = ud.object(forKey: Keys.audioEnabled) as? Bool ?? (legacyMic || legacyPlayback)
        let presetRaw = ud.string(forKey: Keys.preset) ?? QualityPreset.p1080_30.rawValue
        let preset = QualityPreset(rawValue: presetRaw) ?? .p1080_30

        return CallSettings(
            serviceEnabled: svc,
            cameraEnabled: cam,
            audioEnabled: audio,
            preset: preset
        )
    }

    func save() {
        let ud = UserDefaults.standard
        ud.set(serviceEnabled, forKey: Keys.serviceEnabled)
        ud.set(cameraEnabled, forKey: Keys.cameraEnabled)
        ud.set(audioEnabled, forKey: Keys.audioEnabled)
        ud.set(audioEnabled, forKey: Keys.micEnabled)
        ud.set(audioEnabled, forKey: Keys.audioPlaybackEnabled)
        ud.set(preset.rawValue, forKey: Keys.preset)
    }
}
