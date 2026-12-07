import AVFoundation
import Foundation
import WebRTC

final class H264PreferredEncoderFactory: NSObject, RTCVideoEncoderFactory {
    private let baseFactory = RTCDefaultVideoEncoderFactory()

    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
        return baseFactory.createEncoder(info)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        let codecs = baseFactory.supportedCodecs()
        let isBaselineH264: (RTCVideoCodecInfo) -> Bool = { c in
            guard c.name.uppercased() == "H264" else { return false }
            let plid = (c.parameters["profile-level-id"] ?? "").lowercased()
            return plid.hasPrefix("42e0") || plid.hasPrefix("4200")
        }
        let baselineH264 = codecs.filter(isBaselineH264)
        let otherH264 = codecs.filter { $0.name.uppercased() == "H264" && !isBaselineH264($0) }
        let rest = codecs.filter { $0.name.uppercased() != "H264" }
        return baselineH264 + otherH264 + rest
    }
}

protocol WebRTCManagerDelegate: AnyObject {
    func webrtcManager(_ manager: WebRTCManager, didUpdateViewerCount count: Int)
    func webrtcManager(_ manager: WebRTCManager, didUpdateStatus text: String)
    func webrtcManager(_ manager: WebRTCManager, didSyncSettings settings: CallSettings)
    func webrtcManager(_ manager: WebRTCManager, didReceiveScreenOffCommand enabled: Bool)
}

final class WebRTCManager: NSObject {
    weak var delegate: WebRTCManagerDelegate?

    private static let remoteAudioVolume: Double = 1.4

    private let factory: RTCPeerConnectionFactory
    private let videoSource: RTCVideoSource
    private let localVideoTrack: RTCVideoTrack
    private let localAudioTrack: RTCAudioTrack
    let cameraController: CameraController
    private let telemetryMonitor: TelemetryMonitor
    private let signaling: SignalingClient

    private var iceServers: [RTCIceServer] = []
    private var activeViewerIds: Set<String> = []
    private var peers: [String: PeerSession] = [:]
    private weak var previewRenderer: RTCVideoRenderer?
    private var telemetryTimer: DispatchSourceTimer?
    private var audioDeactivateWorkItem: DispatchWorkItem?
    private(set) var settings: CallSettings
    private(set) var isServiceRunning = false
    private(set) var isScreenOff = false
    private(set) var isInBackground = false

    private final class PeerSession {
        let viewerId: String
        let pc: RTCPeerConnection
        var dataChannel: RTCDataChannel?
        var pendingCandidates: [RTCIceCandidate] = []
        var hasRemoteDescription = false
        var iceRecoveryTimer: DispatchSourceTimer?

        init(viewerId: String, pc: RTCPeerConnection) {
            self.viewerId = viewerId
            self.pc = pc
        }
    }

    init(settings: CallSettings, telemetryMonitor: TelemetryMonitor, signaling: SignalingClient) {
        let rtcConfig = RTCAudioSessionConfiguration.webRTC()
        rtcConfig.category = AVAudioSession.Category.playAndRecord.rawValue
        rtcConfig.categoryOptions = [.allowBluetooth, .defaultToSpeaker]
        rtcConfig.mode = AVAudioSession.Mode.voiceChat.rawValue
        rtcConfig.ioBufferDuration = 0.02
        RTCAudioSessionConfiguration.setWebRTC(rtcConfig)

        let encoderFactory = H264PreferredEncoderFactory()
        let decoderFactory = RTCDefaultVideoDecoderFactory()
        self.factory = RTCPeerConnectionFactory(encoderFactory: encoderFactory, decoderFactory: decoderFactory)

        self.videoSource = factory.videoSource()
        self.localVideoTrack = factory.videoTrack(with: videoSource, trackId: "video0")

        let audioConstraints = RTCMediaConstraints(
            mandatoryConstraints: [
                "googEchoCancellation": "true",
                "googAutoGainControl": "false",
                "googAutoGainControl2": "false",
                "googNoiseSuppression": "true",
                "googHighpassFilter": "true",
                "googTypingNoiseDetection": "false"
            ],
            optionalConstraints: nil
        )
        let audioSource = factory.audioSource(with: audioConstraints)
        self.localAudioTrack = factory.audioTrack(with: audioSource, trackId: "audio0")

        self.settings = settings
        self.cameraController = CameraController(
            videoSource: videoSource,
            preset: settings.preset
        )
        self.telemetryMonitor = telemetryMonitor
        self.signaling = signaling

        super.init()

        self.localVideoTrack.isEnabled = false
        self.localAudioTrack.isEnabled = false

        self.telemetryMonitor.onThermalStateChange = { [weak self] _ in
            guard let self = self, self.isServiceRunning else { return }
            self.cameraController.applyThermalFpsCap(self.telemetryMonitor.recommendedFpsCap)
            self.updateAllSenderParameters()
            self.broadcastTelemetry()
        }

        self.telemetryMonitor.onAudioRouteChange = { [weak self] in
            guard let self = self, self.isServiceRunning else { return }
            self.broadcastTelemetry()
        }
    }

    deinit {
        stopService()
    }

    var isStandby: Bool {
        let needsMedia = (settings.cameraEnabled || settings.micEnabled || settings.audioPlaybackEnabled) && !activeViewerIds.isEmpty
        return !needsMedia
    }

    func startService(iceServers: [RTCIceServer], previewRenderer: RTCVideoRenderer?, settings: CallSettings) {
        self.iceServers = iceServers
        self.settings = settings
        self.activeViewerIds.removeAll()
        self.isServiceRunning = true
        setPreviewRenderer(previewRenderer)
        reconcileMediaPipeline()
        broadcastTelemetry()
    }

    func updateIceServers(_ servers: [RTCIceServer]) {
        guard !servers.isEmpty else { return }
        self.iceServers = servers
    }

    func stopService() {
        isServiceRunning = false
        telemetryTimer?.cancel()
        telemetryTimer = nil
        setPreviewRenderer(nil)
        activeViewerIds.removeAll()
        closeAllPeers()
        cameraController.stop()
        scheduleStandbyAudioDeactivation()
        signaling.setStandbyMode(true)
        delegate?.webrtcManager(self, didUpdateViewerCount: 0)
        delegate?.webrtcManager(self, didUpdateStatus: "Đã tắt hoàn toàn")
    }

    func updateSettings(_ next: CallSettings) {
        let presetChanged = next.preset != settings.preset
        settings = next
        settings.save()

        if presetChanged {
            cameraController.applyPreset(next.preset, fpsCap: telemetryMonitor.recommendedFpsCap) { [weak self] _ in
                self?.updateAllSenderParameters()
            }
        }
        if isServiceRunning {
            reconcileMediaPipeline()
            broadcastTelemetry()
        }
    }

    func handleJoined(waitingViewers: [String]) {
        guard isServiceRunning else { return }
        activeViewerIds = Set(waitingViewers)
        delegate?.webrtcManager(self, didUpdateViewerCount: activeViewerIds.count)
        reconcileMediaPipeline()
        broadcastTelemetry()
    }

    func handleViewerJoined(_ viewerId: String) {
        guard isServiceRunning else { return }
        activeViewerIds.insert(viewerId)
        delegate?.webrtcManager(self, didUpdateViewerCount: activeViewerIds.count)
        reconcileMediaPipeline()
        broadcastTelemetry()
    }

    func handleViewerLeft(_ viewerId: String) {
        activeViewerIds.remove(viewerId)
        if let session = peers.removeValue(forKey: viewerId) {
            session.iceRecoveryTimer?.cancel()
            session.dataChannel?.close()
            session.pc.close()
        }
        delegate?.webrtcManager(self, didUpdateViewerCount: activeViewerIds.count)
        if isServiceRunning {
            reconcileMediaPipeline()
            broadcastTelemetry()
        }
    }

    func handleRemoteControl(_ json: [String: Any], from viewerId: String) {
        guard isServiceRunning else { return }
        let action = (json["action"] as? String) ?? (json["type"] as? String) ?? ""

        switch action {
        case "set-media":
            var next = settings
            if let cam = json["cameraEnabled"] as? Bool { next.cameraEnabled = cam }
            if let mic = json["micEnabled"] as? Bool { next.micEnabled = mic }
            if let audio = json["audioPlaybackEnabled"] as? Bool { next.audioPlaybackEnabled = audio }
            settings = next
            settings.save()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.webrtcManager(self, didSyncSettings: self.settings)
                self.reconcileMediaPipeline()
                self.broadcastTelemetry()
            }
        case "set-preset", "preset":
            if let raw = json["value"] as? String, let nextPreset = QualityPreset(rawValue: raw) {
                settings.preset = nextPreset
                settings.save()
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.webrtcManager(self, didSyncSettings: self.settings)
                    self.cameraController.applyPreset(nextPreset, fpsCap: self.telemetryMonitor.recommendedFpsCap) { [weak self] _ in
                        self?.updateAllSenderParameters()
                        self?.broadcastTelemetry()
                    }
                }
            }
        case "screen-off", "screenOff":
            let enabled = (json["enabled"] as? Bool) ?? false
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.webrtcManager(self, didReceiveScreenOffCommand: enabled)
            }
        default:
            break
        }
    }

    func setPreviewRenderer(_ renderer: RTCVideoRenderer?) {
        if let old = previewRenderer {
            localVideoTrack.remove(old)
        }
        previewRenderer = renderer
        if let next = renderer {
            localVideoTrack.add(next)
        }
    }

    func setScreenOffState(_ enabled: Bool) {
        isScreenOff = enabled
        if isServiceRunning {
            broadcastTelemetry()
        }
    }

    func setAppBackgroundState(_ inBackground: Bool) {
        isInBackground = inBackground
        if isServiceRunning {
            broadcastTelemetry()
        }
    }

    func handleNetworkTransition() {
        guard isServiceRunning else { return }
        broadcastTelemetry()
        if isStandby { return }
        for vId in activeViewerIds {
            if let st = peers[vId]?.pc.iceConnectionState,
               st == .disconnected || st == .failed || st == .closed {
                createAndOfferPeer(for: vId)
            }
        }
    }

    func handleAnswer(sdp: String, from viewerId: String) {
        guard let session = peers[viewerId] else { return }
        let remoteDesc = RTCSessionDescription(type: .answer, sdp: sdp)
        session.pc.setRemoteDescription(remoteDesc) { [weak self] err in
            guard err == nil else { return }
            session.hasRemoteDescription = true
            let pending = session.pendingCandidates
            session.pendingCandidates.removeAll()
            for cand in pending {
                session.pc.add(cand) { _ in }
            }
            self?.applySenderParameters(for: session.pc)
            self?.updateRemoteAudioPlayback()
        }
    }

    func handleRemoteIceCandidate(_ candidate: RTCIceCandidate, from viewerId: String) {
        guard let session = peers[viewerId] else { return }
        if !session.hasRemoteDescription {
            session.pendingCandidates.append(candidate)
            return
        }
        session.pc.add(candidate) { _ in }
    }

    private func reconcileMediaPipeline() {
        guard isServiceRunning else { return }
        let anyMedia = settings.cameraEnabled || settings.micEnabled || settings.audioPlaybackEnabled
        let needsMediaSession = anyMedia && !activeViewerIds.isEmpty

        signaling.setStandbyMode(!needsMediaSession)

        if !needsMediaSession {
            localVideoTrack.isEnabled = false
            localAudioTrack.isEnabled = false
            closeAllPeers()
            cameraController.stop()
            scheduleStandbyAudioDeactivation()
            scheduleTelemetryTimer()
            if activeViewerIds.isEmpty {
                delegate?.webrtcManager(self, didUpdateStatus: anyMedia ? "Chờ Web kết nối · Tiết kiệm pin" : "Ngủ đông · Chờ lệnh Web")
            } else {
                delegate?.webrtcManager(self, didUpdateStatus: "Ngủ đông · Đang chờ lệnh từ Web")
            }
            return
        }

        // Camera hardware management
        localVideoTrack.isEnabled = settings.cameraEnabled
        if settings.cameraEnabled {
            cameraController.start { [weak self] err in
                guard let self = self else { return }
                if let err = err {
                    self.delegate?.webrtcManager(self, didUpdateStatus: "Lỗi Camera: \(err.localizedDescription)")
                }
            }
        } else {
            cameraController.stop()
        }

        // Audio hardware management:
        // Activate RTCAudioSession cleanly before creating PeerConnections when Mic or Loa is needed;
        // toggle tracks seamlessly while PeerConnections exist, and deactivate AVAudioSession in full Standby.
        let needsAudio = settings.micEnabled || settings.audioPlaybackEnabled
        if needsAudio {
            activateAudioSessionForCall()
        }
        localAudioTrack.isEnabled = settings.micEnabled
        updateRemoteAudioPlayback()

        for vId in activeViewerIds {
            if peers[vId] == nil {
                createAndOfferPeer(for: vId)
            }
        }
        updateAllSenderParameters()
        scheduleTelemetryTimer()

        var parts: [String] = []
        if settings.cameraEnabled { parts.append("Cam") }
        if settings.micEnabled { parts.append("Mic") }
        if settings.audioPlaybackEnabled { parts.append("Loa") }
        delegate?.webrtcManager(self, didUpdateStatus: "Đang phát: \(parts.joined(separator: " + "))")
    }

    private func activateAudioSessionForCall() {
        audioDeactivateWorkItem?.cancel()
        audioDeactivateWorkItem = nil

        let rtcConfig = RTCAudioSessionConfiguration.webRTC()
        rtcConfig.category = AVAudioSession.Category.playAndRecord.rawValue
        rtcConfig.categoryOptions = [.allowBluetooth, .defaultToSpeaker]
        rtcConfig.mode = AVAudioSession.Mode.voiceChat.rawValue
        rtcConfig.ioBufferDuration = 0.02
        RTCAudioSessionConfiguration.setWebRTC(rtcConfig)

        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        do {
            try rtcSession.setConfiguration(rtcConfig, active: true)
        } catch {}
        rtcSession.unlockForConfiguration()
    }

    private func scheduleStandbyAudioDeactivation() {
        audioDeactivateWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard !self.isServiceRunning || (self.isStandby && self.peers.isEmpty) else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        audioDeactivateWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func closeAllPeers() {
        for session in peers.values {
            session.iceRecoveryTimer?.cancel()
            session.dataChannel?.close()
            session.pc.close()
        }
        peers.removeAll()
    }

    private func createAndOfferPeer(for viewerId: String) {
        if let existing = peers.removeValue(forKey: viewerId) {
            existing.iceRecoveryTimer?.cancel()
            existing.dataChannel?.close()
            existing.pc.close()
        }

        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }

        let session = PeerSession(viewerId: viewerId, pc: pc)
        peers[viewerId] = session

        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .sendOnly
        videoInit.streamIds = ["stream0"]
        pc.addTransceiver(with: localVideoTrack, init: videoInit)

        let audioInit = RTCRtpTransceiverInit()
        audioInit.direction = .sendRecv
        audioInit.streamIds = ["stream0"]
        pc.addTransceiver(with: localAudioTrack, init: audioInit)
        applySenderParameters(for: pc)

        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        if let dc = pc.dataChannel(forLabel: "control", configuration: dcConfig) {
            dc.delegate = self
            session.dataChannel = dc
        }

        let offerConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        pc.offer(for: offerConstraints) { [weak self] sdp, error in
            guard let self = self, let sdp = sdp, error == nil else { return }
            let tunedSdp = self.tuneAudioOpusInSDP(self.preferH264InSDP(sdp.sdp))
            let preferredSdp = RTCSessionDescription(type: .offer, sdp: tunedSdp)
            pc.setLocalDescription(preferredSdp) { err in
                guard err == nil else { return }
                self.signaling.sendOffer(sdp: preferredSdp.sdp, to: viewerId)
            }
        }
    }

    private func updateRemoteAudioPlayback() {
        let vol = settings.audioPlaybackEnabled ? Self.remoteAudioVolume : 0.0
        for session in peers.values {
            for receiver in session.pc.receivers {
                if let audioTrack = receiver.track as? RTCAudioTrack {
                    audioTrack.isEnabled = settings.audioPlaybackEnabled
                    audioTrack.source.volume = vol
                }
            }
        }
    }

    private func updateAllSenderParameters() {
        for session in peers.values {
            applySenderParameters(for: session.pc)
        }
    }

    private func applySenderParameters(for pc: RTCPeerConnection) {
        if let audioSender = pc.senders.first(where: { $0.track?.kind == kRTCMediaStreamTrackKindAudio }) {
            let aParams = audioSender.parameters
            for enc in aParams.encodings {
                enc.isActive = true
                enc.maxBitrateBps = NSNumber(value: 48_000)
                enc.bitratePriority = 4.0
                enc.networkPriority = .high
            }
            audioSender.parameters = aParams
        }

        guard let videoSender = pc.senders.first(where: { $0.track?.kind == kRTCMediaStreamTrackKindVideo }) else { return }
        let params = videoSender.parameters
        params.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
        let effectiveFps = min(settings.preset.fps, telemetryMonitor.recommendedFpsCap ?? settings.preset.fps)
        for enc in params.encodings {
            enc.isActive = true
            enc.minBitrateBps = NSNumber(value: 450_000)
            enc.maxBitrateBps = NSNumber(value: settings.preset.maxBitrateBps)
            enc.maxFramerate = NSNumber(value: effectiveFps)
            enc.bitratePriority = 1.0
            enc.networkPriority = .medium
        }
        videoSender.parameters = params
    }

    private func tuneAudioOpusInSDP(_ sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        var opusPt: String?
        for line in lines where line.hasPrefix("a=rtpmap:") && line.lowercased().contains(" opus/") {
            opusPt = line.dropFirst("a=rtpmap:".count).split(separator: " ").first.map(String.init)
            break
        }
        guard let pt = opusPt else { return sdp }

        let fmtpPrefix = "a=fmtp:\(pt) "
        if let idx = lines.firstIndex(where: { $0.hasPrefix(fmtpPrefix) }) {
            var line = lines[idx]
            if !line.contains("useinbandfec=") { line += ";useinbandfec=1" }
            if !line.contains("maxaveragebitrate=") { line += ";maxaveragebitrate=48000" }
            if !line.contains("ptime=") { line += ";ptime=20" }
            lines[idx] = line
        } else if let rtpIdx = lines.firstIndex(where: { $0.hasPrefix("a=rtpmap:\(pt) ") }) {
            lines.insert("a=fmtp:\(pt) minptime=10;useinbandfec=1;maxaveragebitrate=48000;ptime=20", at: rtpIdx + 1)
        }
        return lines.joined(separator: "\r\n")
    }

    private func preferH264InSDP(_ sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        guard let mIndex = lines.firstIndex(where: { $0.hasPrefix("m=video ") }) else { return sdp }

        var h264Pts: [String] = []
        var baselinePts: [String] = []
        var rtxMap: [String: String] = [:]
        var fmtpLines: [String: String] = [:]
        for line in lines {
            if line.hasPrefix("a=rtpmap:"), line.uppercased().contains(" H264/") {
                let pt = line.dropFirst("a=rtpmap:".count).split(separator: " ").first.map(String.init)
                if let pt = pt { h264Pts.append(pt) }
            } else if line.hasPrefix("a=fmtp:") {
                let parts = line.dropFirst("a=fmtp:".count).split(separator: " ")
                if let pt = parts.first {
                    let ptStr = String(pt)
                    fmtpLines[ptStr] = line.lowercased()
                    if line.contains("apt="), let aptRange = line.range(of: "apt=") {
                        let apt = String(line[aptRange.upperBound...].split(separator: ";").first ?? "")
                        if !apt.isEmpty { rtxMap[apt] = ptStr }
                    }
                }
            }
        }
        guard !h264Pts.isEmpty else { return sdp }

        for pt in h264Pts {
            let f = fmtpLines[pt] ?? ""
            if f.contains("profile-level-id=42e0") || f.contains("profile-level-id=4200") {
                baselinePts.append(pt)
            }
        }
        let orderedH264 = baselinePts + h264Pts.filter { !baselinePts.contains($0) }

        var preferred: [String] = []
        for pt in orderedH264 {
            preferred.append(pt)
            if let rtx = rtxMap[pt] { preferred.append(rtx) }
        }

        let mParts = lines[mIndex].split(separator: " ").map(String.init)
        guard mParts.count > 3 else { return sdp }
        let header = Array(mParts.prefix(3))
        let existing = Array(mParts.dropFirst(3))
        let ordered = preferred.filter { existing.contains($0) } + existing.filter { !preferred.contains($0) }
        lines[mIndex] = (header + ordered).joined(separator: " ")
        return lines.joined(separator: "\r\n")
    }

    private func scheduleTelemetryTimer() {
        telemetryTimer?.cancel()
        telemetryTimer = nil
        guard isServiceRunning, !activeViewerIds.isEmpty else { return }

        let interval: TimeInterval = isStandby ? 15.0 : 4.0
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.broadcastTelemetry()
        }
        timer.resume()
        telemetryTimer = timer
    }

    private func broadcastTelemetry() {
        guard isServiceRunning else { return }
        let route = telemetryMonitor.audioRouteInfo
        let btBat = telemetryMonitor.bluetoothBatteryInfo
        let appState = isScreenOff ? "screen_off" : (isInBackground ? "background" : "foreground")
        let payload: [String: Any] = [
            "type": "telemetry",
            "standby": isStandby,
            "cameraEnabled": settings.cameraEnabled,
            "micEnabled": settings.micEnabled,
            "audioPlaybackEnabled": settings.audioPlaybackEnabled,
            "micMuted": !settings.micEnabled,
            "preset": settings.preset.rawValue,
            "camera": "front",
            "battery": telemetryMonitor.batteryLevel,
            "charging": telemetryMonitor.isCharging,
            "thermal": telemetryMonitor.thermalLabel,
            "screenOff": isScreenOff,
            "inBackground": isInBackground,
            "appState": appState,
            "networkType": signaling.currentNetworkType,
            "audioRouteType": route.type,
            "audioRouteName": route.name,
            "btBatteryPercent": btBat?.percent ?? -1,
            "btBatteryCharging": btBat?.charging ?? false
        ]
        signaling.sendHostState(payload)
        sendControlJSON(payload)
    }

    private func sendControlJSON(_ dict: [String: Any], to viewerId: String? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let buffer = RTCDataBuffer(data: data, isBinary: false)
        if let vId = viewerId {
            _ = peers[vId]?.dataChannel?.sendData(buffer)
            return
        }
        for session in peers.values {
            if session.dataChannel?.readyState == .open {
                _ = session.dataChannel?.sendData(buffer)
            }
        }
    }

    private func viewerId(for pc: RTCPeerConnection) -> String? {
        return peers.first(where: { $0.value.pc === pc })?.key
    }

    private func viewerId(for dc: RTCDataChannel) -> String? {
        return peers.first(where: { $0.value.dataChannel === dc })?.key
    }
}

extension WebRTCManager: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        let vol = settings.audioPlaybackEnabled ? Self.remoteAudioVolume : 0.0
        for track in stream.audioTracks {
            track.isEnabled = settings.audioPlaybackEnabled
            track.source.volume = vol
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let audioTrack = rtpReceiver.track as? RTCAudioTrack {
            audioTrack.isEnabled = settings.audioPlaybackEnabled
            audioTrack.source.volume = settings.audioPlaybackEnabled ? Self.remoteAudioVolume : 0.0
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  self.isServiceRunning,
                  !self.isStandby,
                  let vId = self.viewerId(for: peerConnection),
                  let session = self.peers[vId] else { return }
            switch newState {
            case .connected, .completed:
                session.iceRecoveryTimer?.cancel()
                session.iceRecoveryTimer = nil
                self.delegate?.webrtcManager(self, didUpdateStatus: "Đang truyền P2P")
            case .disconnected:
                self.delegate?.webrtcManager(self, didUpdateStatus: "Mạng dao động, đang giữ kết nối...")
                if session.iceRecoveryTimer == nil {
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
                    timer.schedule(deadline: .now() + 6.0)
                    timer.setEventHandler { [weak self] in
                        guard let self = self,
                              self.isServiceRunning,
                              !self.isStandby,
                              let s = self.peers[vId] else { return }
                        s.iceRecoveryTimer = nil
                        let st = s.pc.iceConnectionState
                        if st == .disconnected || st == .failed {
                            self.createAndOfferPeer(for: vId)
                        }
                    }
                    timer.resume()
                    session.iceRecoveryTimer = timer
                }
            case .failed:
                session.iceRecoveryTimer?.cancel()
                session.iceRecoveryTimer = nil
                self.delegate?.webrtcManager(self, didUpdateStatus: "Đang nối lại đường truyền...")
                self.createAndOfferPeer(for: vId)
            default:
                break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard let vId = viewerId(for: peerConnection) else { return }
        signaling.sendIceCandidate(candidate, to: vId)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

extension WebRTCManager: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .open {
            DispatchQueue.main.async { [weak self] in
                self?.broadcastTelemetry()
            }
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary,
              let vId = viewerId(for: dataChannel),
              let json = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else { return }
        handleRemoteControl(json, from: vId)
    }
}
