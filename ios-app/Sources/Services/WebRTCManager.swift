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
    private static let sfuPeerId = "sfu"
    private static let maxWebMicSlots = 4

    private let factory: RTCPeerConnectionFactory
    private let videoSource: RTCVideoSource
    private let localVideoTrack: RTCVideoTrack
    private let localAudioTrack: RTCAudioTrack
    let cameraController: CameraController
    private let telemetryMonitor: TelemetryMonitor
    private let signaling: SignalingClient

    private var iceServers: [RTCIceServer] = []
    private var activeViewerIds: Set<String> = []
    private var sfuSession: PeerSession?
    private weak var previewRenderer: RTCVideoRenderer?
    private var telemetryTimer: DispatchSourceTimer?
    private var isAudioSessionActive = false
    private var isWebRTCAudioEnabled = false
    private var sfuHasAudio = false
    private var audioHealthCheckWorkItem: DispatchWorkItem?
    private var audioRecoveryResetWorkItem: DispatchWorkItem?
    private var audioRecoveryAttempted = false
    private(set) var settings: CallSettings
    private(set) var isServiceRunning = false
    private(set) var isScreenOff = false
    private(set) var isInBackground = false

    private final class PeerSession {
        let viewerId: String
        let pc: RTCPeerConnection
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

        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.useManualAudio = true
        rtcSession.isAudioEnabled = false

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

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleAudioInterruption(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleMediaServicesReset(_:)), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleAudioRouteChange(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stopService()
    }

    var isStandby: Bool {
        let needsMedia = (settings.cameraEnabled || settings.audioEnabled) && !activeViewerIds.isEmpty
        return !needsMedia
    }

    func startService(iceServers: [RTCIceServer], previewRenderer: RTCVideoRenderer?, settings: CallSettings) {
        self.iceServers = iceServers
        self.settings = settings
        self.activeViewerIds.removeAll()
        self.isServiceRunning = true
        ensureAudioSessionActivated()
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
        audioHealthCheckWorkItem?.cancel()
        audioHealthCheckWorkItem = nil
        audioRecoveryResetWorkItem?.cancel()
        audioRecoveryResetWorkItem = nil
        setPreviewRenderer(nil)
        activeViewerIds.removeAll()
        closeSfuSession(notifyServer: true)
        cameraController.stop()
        deactivateAudioSessionCompletely()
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
        // Only creates the single SFU PeerConnection if one is not already active.
        reconcileMediaPipeline()
        broadcastTelemetry()
    }

    func handleViewerLeft(_ viewerId: String) {
        activeViewerIds.remove(viewerId)
        delegate?.webrtcManager(self, didUpdateViewerCount: activeViewerIds.count)
        if isServiceRunning {
            reconcileMediaPipeline()
            broadcastTelemetry()
        }
    }

    func handleRemoteControl(_ json: [String: Any], from viewerId: String) {
        let action = (json["action"] as? String) ?? (json["type"] as? String) ?? ""
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isServiceRunning else { return }

            switch action {
            case "set-media":
                var next = self.settings
                if let cam = json["cameraEnabled"] as? Bool { next.cameraEnabled = cam }
                if let talk = json["audioEnabled"] as? Bool {
                    next.audioEnabled = talk
                } else if let mic = json["micEnabled"] as? Bool {
                    next.audioEnabled = mic
                } else if let audio = json["audioPlaybackEnabled"] as? Bool {
                    next.audioEnabled = audio
                }
                self.settings = next
                self.settings.save()
                self.delegate?.webrtcManager(self, didSyncSettings: self.settings)
                self.reconcileMediaPipeline()
                self.broadcastTelemetry()
            case "set-preset", "preset":
                if let raw = json["value"] as? String, let nextPreset = QualityPreset(rawValue: raw) {
                    self.settings.preset = nextPreset
                    self.settings.save()
                    self.delegate?.webrtcManager(self, didSyncSettings: self.settings)
                    self.cameraController.applyPreset(nextPreset, fpsCap: self.telemetryMonitor.recommendedFpsCap) { [weak self] _ in
                        self?.updateAllSenderParameters()
                        self?.broadcastTelemetry()
                    }
                }
            case "screen-off", "screenOff":
                let enabled = (json["enabled"] as? Bool) ?? false
                self.delegate?.webrtcManager(self, didReceiveScreenOffCommand: enabled)
            default:
                break
            }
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
        if let session = sfuSession {
            let st = session.pc.iceConnectionState
            if st == .disconnected || st == .failed || st == .closed {
                createAndOfferSfuPeer()
            }
        } else {
            createAndOfferSfuPeer()
        }
    }

    func handleAnswer(sdp: String, from viewerId: String) {
        guard let session = sfuSession else {
            NSLog("[IPForCallRTC] handleAnswer ignored: no sfuSession")
            return
        }
        let remoteDesc = RTCSessionDescription(type: .answer, sdp: sdp)
        session.pc.setRemoteDescription(remoteDesc) { [weak self] err in
            if let err = err {
                NSLog("[IPForCallRTC] setRemoteDescription error: %@", err.localizedDescription)
                return
            }
            NSLog("[IPForCallRTC] setRemoteDescription OK receivers=%lu senders=%lu", UInt(session.pc.receivers.count), UInt(session.pc.senders.count))
            session.hasRemoteDescription = true
            let pending = session.pendingCandidates
            session.pendingCandidates.removeAll()
            for cand in pending {
                session.pc.add(cand) { _ in }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.sfuSession === session else { return }
                self.applySenderParameters(for: session.pc)
                self.updateRemoteAudioPlayback()
            }
        }
    }

    func handleSignalingDisconnect() {
        guard isServiceRunning else { return }
        closeSfuSession(notifyServer: false)
    }

    func handleAppBecameActive() {
        guard isServiceRunning else { return }
        ensureAudioSessionActivated()
        if !isStandby && settings.audioEnabled {
            setWebRTCAudioEnabled(true)
            localAudioTrack.isEnabled = true
            updateRemoteAudioPlayback()
            scheduleAudioHealthCheck()
        }
    }

    func handleRemoteIceCandidate(_ candidate: RTCIceCandidate, from viewerId: String) {
        guard let session = sfuSession else { return }
        if !session.hasRemoteDescription {
            session.pendingCandidates.append(candidate)
            return
        }
        session.pc.add(candidate) { _ in }
    }

    private func reconcileMediaPipeline() {
        guard isServiceRunning else { return }
        let anyMedia = settings.cameraEnabled || settings.audioEnabled
        let needsMediaSession = anyMedia && !activeViewerIds.isEmpty

        signaling.setStandbyMode(!needsMediaSession)

        if !needsMediaSession {
            audioHealthCheckWorkItem?.cancel()
            audioHealthCheckWorkItem = nil
            audioRecoveryResetWorkItem?.cancel()
            audioRecoveryResetWorkItem = nil
            localVideoTrack.isEnabled = false
            localAudioTrack.isEnabled = false
            setWebRTCAudioEnabled(false)
            closeSfuSession(notifyServer: true)
            cameraController.stop()
            scheduleTelemetryTimer()
            if activeViewerIds.isEmpty {
                delegate?.webrtcManager(self, didUpdateStatus: anyMedia ? "Chờ Web kết nối · Tiết kiệm pin" : "Ngủ đông · Chờ lệnh Web")
            } else {
                delegate?.webrtcManager(self, didUpdateStatus: "Ngủ đông · Đang chờ lệnh từ Web")
            }
            return
        }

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

        if !settings.audioEnabled {
            localAudioTrack.isEnabled = false
            updateRemoteAudioPlayback()
            setWebRTCAudioEnabled(false)
            sfuHasAudio = false
            if sfuSession == nil {
                createAndOfferSfuPeer()
            }
        } else if sfuSession == nil || !sfuHasAudio {
            // Stop old AudioUnit and close old PC BEFORE enabling audio & creating the new PC
            // so WebRTC never spins up two AURemoteIO instances concurrently.
            setWebRTCAudioEnabled(false)
            closeSfuSession(notifyServer: false)
            ensureAudioSessionActivated()
            setWebRTCAudioEnabled(true)
            localAudioTrack.isEnabled = true
            createAndOfferSfuPeer()
        } else {
            ensureAudioSessionActivated()
            setWebRTCAudioEnabled(true)
            localAudioTrack.isEnabled = true
            updateRemoteAudioPlayback()
        }

        updateAllSenderParameters()
        if settings.audioEnabled {
            scheduleAudioHealthCheck()
        } else {
            audioHealthCheckWorkItem?.cancel()
            audioHealthCheckWorkItem = nil
            audioRecoveryResetWorkItem?.cancel()
            audioRecoveryResetWorkItem = nil
        }
        scheduleTelemetryTimer()

        var parts: [String] = []
        if settings.cameraEnabled { parts.append("Cam") }
        if settings.audioEnabled { parts.append("Đàm thoại") }
        delegate?.webrtcManager(self, didUpdateStatus: "SFU HD · \(parts.joined(separator: " + "))")
    }

    private func ensureAudioSessionActivated(force: Bool = false) {
        if isAudioSessionActive && !force {
            return
        }
        let rtcSession = RTCAudioSession.sharedInstance()
        let avSession = AVAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        do {
            try avSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
            try avSession.setPreferredIOBufferDuration(0.02)
            try avSession.setActive(true)
            rtcSession.audioSessionDidActivate(avSession)
            isAudioSessionActive = true
            let routeName = avSession.currentRoute.outputs.first?.portName ?? "none"
            NSLog("[IPForCallRTC] AudioSession activated OK route=%@", routeName)
        } catch {
            isAudioSessionActive = false
            NSLog("[IPForCallRTC] AudioSession activate error: %@", error.localizedDescription)
        }
    }

    private func setWebRTCAudioEnabled(_ enabled: Bool) {
        if enabled == isWebRTCAudioEnabled {
            return
        }
        if enabled {
            ensureAudioSessionActivated()
        }
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        rtcSession.isAudioEnabled = enabled
        rtcSession.unlockForConfiguration()
        isWebRTCAudioEnabled = enabled
        NSLog("[IPForCallRTC] isAudioEnabled=%d", enabled ? 1 : 0)
    }

    private func deactivateAudioSessionCompletely() {
        let rtcSession = RTCAudioSession.sharedInstance()
        let avSession = AVAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        rtcSession.isAudioEnabled = false
        isWebRTCAudioEnabled = false
        try? avSession.setActive(false, options: .notifyOthersOnDeactivation)
        rtcSession.audioSessionDidDeactivate(avSession)
        isAudioSessionActive = false
        sfuHasAudio = false
        rtcSession.unlockForConfiguration()
        NSLog("[IPForCallRTC] AudioSession deactivated completely")
    }

    @objc private func handleAudioInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch type {
            case .began:
                self.isAudioSessionActive = false
                self.setWebRTCAudioEnabled(false)
            case .ended:
                guard self.isServiceRunning else { return }
                self.ensureAudioSessionActivated(force: true)
                if !self.isStandby && self.settings.audioEnabled {
                    self.setWebRTCAudioEnabled(true)
                    self.localAudioTrack.isEnabled = true
                    self.updateRemoteAudioPlayback()
                    self.scheduleAudioHealthCheck()
                }
            @unknown default:
                break
            }
        }
    }

    @objc private func handleMediaServicesReset(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isAudioSessionActive = false
            self.isWebRTCAudioEnabled = false
            guard self.isServiceRunning else { return }
            self.ensureAudioSessionActivated(force: true)
            self.reconcileMediaPipeline()
        }
    }

    @objc private func handleAudioRouteChange(_ note: Notification) {
        let reasonVal = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  self.isServiceRunning,
                  !self.isStandby,
                  self.settings.audioEnabled else { return }
            let routeName = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "none"
            NSLog("[IPForCallRTC] audio route changed reason=%lu output=%@", UInt(reasonVal), routeName)
            self.scheduleAudioHealthCheck()
        }
    }

    private func fetchOutboundAudioPacketsSent(for session: PeerSession, completion: @escaping (Int64?) -> Void) {
        session.pc.statistics { report in
            var sent: Int64?
            for (_, stat) in report.statistics where stat.type == "outbound-rtp" {
                let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String) ?? ""
                if kind == "audio", let count = stat.values["packetsSent"] as? NSNumber {
                    sent = count.int64Value
                    break
                }
            }
            DispatchQueue.main.async {
                completion(sent)
            }
        }
    }

    private func scheduleAudioHealthCheck() {
        audioHealthCheckWorkItem?.cancel()
        audioHealthCheckWorkItem = nil
        guard isServiceRunning, !isStandby, settings.audioEnabled, !audioRecoveryAttempted else { return }

        let item = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.isServiceRunning,
                  !self.isStandby,
                  self.settings.audioEnabled,
                  !self.audioRecoveryAttempted,
                  let session = self.sfuSession else { return }
            let st = session.pc.iceConnectionState
            guard st == .connected || st == .completed else { return }

            self.fetchOutboundAudioPacketsSent(for: session) { [weak self] firstCount in
                guard let self = self,
                      self.isServiceRunning,
                      !self.isStandby,
                      self.settings.audioEnabled,
                      !self.audioRecoveryAttempted,
                      let p1 = firstCount,
                      let current = self.sfuSession,
                      current === session else { return }

                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self,
                          self.isServiceRunning,
                          !self.isStandby,
                          self.settings.audioEnabled,
                          !self.audioRecoveryAttempted,
                          let cur2 = self.sfuSession,
                          cur2 === session else { return }
                    let st2 = cur2.pc.iceConnectionState
                    guard st2 == .connected || st2 == .completed else { return }

                    self.fetchOutboundAudioPacketsSent(for: cur2) { [weak self] secondCount in
                        guard let self = self,
                              self.isServiceRunning,
                              !self.isStandby,
                              self.settings.audioEnabled,
                              !self.audioRecoveryAttempted,
                              let p2 = secondCount,
                              let cur3 = self.sfuSession,
                              cur3 === session else { return }

                        if p2 > p1 {
                            self.audioRecoveryResetWorkItem?.cancel()
                            let resetItem = DispatchWorkItem { [weak self] in
                                guard let self = self,
                                      self.isServiceRunning,
                                      !self.isStandby,
                                      self.settings.audioEnabled,
                                      self.sfuSession === cur3 else { return }
                                self.audioRecoveryAttempted = false
                            }
                            self.audioRecoveryResetWorkItem = resetItem
                            DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: resetItem)
                            return
                        }

                        NSLog("[IPForCallRTC] Audio stall detected (packetsSent=%lld->%lld) — self-healing AudioSession + SFU", p1, p2)
                        self.audioRecoveryAttempted = true
                        self.setWebRTCAudioEnabled(false)
                        self.closeSfuSession(notifyServer: false)
                        self.ensureAudioSessionActivated(force: true)
                        self.setWebRTCAudioEnabled(true)
                        self.localAudioTrack.isEnabled = true
                        self.createAndOfferSfuPeer(isRecovery: true)
                    }
                }
            }
        }
        audioHealthCheckWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    private func closeSfuSession(notifyServer: Bool) {
        sfuHasAudio = false
        if let existing = sfuSession {
            sfuSession = nil
            existing.iceRecoveryTimer?.cancel()
            existing.pc.close()
            if notifyServer {
                signaling.sendHostCloseMedia()
            }
        }
    }

    private func createAndOfferSfuPeer(isRecovery: Bool = false) {
        closeSfuSession(notifyServer: false)
        if !isRecovery {
            audioRecoveryAttempted = false
        }

        let audioOn = settings.audioEnabled
        sfuHasAudio = audioOn
        if audioOn {
            ensureAudioSessionActivated()
            setWebRTCAudioEnabled(true)
        } else {
            setWebRTCAudioEnabled(false)
        }

        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }

        let session = PeerSession(viewerId: Self.sfuPeerId, pc: pc)
        sfuSession = session

        // Transceiver 0: Video sendOnly (single stream to SFU)
        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .sendOnly
        videoInit.streamIds = ["stream0"]
        pc.addTransceiver(with: localVideoTrack, init: videoInit)

        // Transceiver 1: Audio slot 0 — sendRecv when Đàm thoại is ON; recvOnly when OFF.
        if audioOn {
            let audioInit0 = RTCRtpTransceiverInit()
            audioInit0.direction = .sendRecv
            audioInit0.streamIds = ["stream0"]
            pc.addTransceiver(with: localAudioTrack, init: audioInit0)
        } else {
            let rxInit0 = RTCRtpTransceiverInit()
            rxInit0.direction = .recvOnly
            pc.addTransceiver(of: .audio, init: rxInit0)
        }

        // Transceivers 2..4: Receive Web mic slots 1..3 concurrently (no renegotiation needed)
        for _ in 1..<Self.maxWebMicSlots {
            let rxInit = RTCRtpTransceiverInit()
            rxInit.direction = .recvOnly
            pc.addTransceiver(of: .audio, init: rxInit)
        }

        applySenderParameters(for: pc)

        let offerConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        pc.offer(for: offerConstraints) { [weak self] sdp, error in
            if let error = error {
                NSLog("[IPForCallRTC] pc.offer error: %@", error.localizedDescription)
                return
            }
            guard let self = self, let sdp = sdp else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.sfuSession === session else { return }
                let tunedSdp = self.tuneAudioOpusInSDP(self.preferH264InSDP(sdp.sdp))
                let preferredSdp = RTCSessionDescription(type: .offer, sdp: tunedSdp)
                pc.setLocalDescription(preferredSdp) { err in
                    if let err = err {
                        NSLog("[IPForCallRTC] setLocalDescription error: %@", err.localizedDescription)
                        return
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.sfuSession === session else { return }
                        NSLog("[IPForCallRTC] sending SFU offer audio=%d cam=%d", audioOn ? 1 : 0, self.settings.cameraEnabled ? 1 : 0)
                        self.signaling.sendOffer(sdp: preferredSdp.sdp, to: Self.sfuPeerId)
                    }
                }
            }
        }
    }

    private func updateRemoteAudioPlayback() {
        guard let session = sfuSession else { return }
        let enabled = settings.audioEnabled
        let vol = enabled ? Self.remoteAudioVolume : 0.0
        for receiver in session.pc.receivers {
            if let audioTrack = receiver.track as? RTCAudioTrack {
                audioTrack.isEnabled = enabled
                audioTrack.source.volume = vol
            }
        }
    }

    private func updateAllSenderParameters() {
        if let session = sfuSession {
            applySenderParameters(for: session.pc)
        }
    }

    private func applySenderParameters(for pc: RTCPeerConnection) {
        if let audioSender = pc.senders.first(where: { $0.track?.kind == kRTCMediaStreamTrackKindAudio }) {
            let aParams = audioSender.parameters
            for enc in aParams.encodings {
                enc.isActive = settings.audioEnabled
                enc.maxBitrateBps = NSNumber(value: 48_000)
                enc.bitratePriority = 4.0
                enc.networkPriority = .high
            }
            audioSender.parameters = aParams
        }

        guard let videoSender = pc.senders.first(where: { $0.track?.kind == kRTCMediaStreamTrackKindVideo }) else { return }
        let params = videoSender.parameters
        // Lock resolution so WebRTC will never downscale 720p/1080p to 360p on 4G fluctuations.
        params.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        let effectiveFps = min(settings.preset.fps, telemetryMonitor.recommendedFpsCap ?? settings.preset.fps)
        for enc in params.encodings {
            enc.isActive = true
            enc.scaleResolutionDownBy = NSNumber(value: 1.0)
            enc.minBitrateBps = NSNumber(value: settings.preset.minBitrateBps)
            enc.maxBitrateBps = NSNumber(value: settings.preset.maxBitrateBps)
            enc.maxFramerate = NSNumber(value: effectiveFps)
            enc.bitratePriority = 2.0
            enc.networkPriority = .high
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

        for idx in 0..<lines.count where lines[idx].hasPrefix("a=fmtp:") {
            let parts = lines[idx].dropFirst("a=fmtp:".count).split(separator: " ")
            if let pt = parts.first, h264Pts.contains(String(pt)) {
                var l = lines[idx]
                if !l.contains("x-google-start-bitrate=") { l += ";x-google-start-bitrate=1600" }
                if !l.contains("x-google-min-bitrate=") { l += ";x-google-min-bitrate=900" }
                if !l.contains("x-google-max-bitrate=") { l += ";x-google-max-bitrate=3200" }
                lines[idx] = l
            }
        }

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
            "audioEnabled": settings.audioEnabled,
            "micEnabled": settings.audioEnabled,
            "audioPlaybackEnabled": settings.audioEnabled,
            "micMuted": !settings.audioEnabled,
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
    }
}

extension WebRTCManager: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        let enabled = settings.audioEnabled
        let vol = enabled ? Self.remoteAudioVolume : 0.0
        for track in stream.audioTracks {
            track.isEnabled = enabled
            track.source.volume = vol
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let audioTrack = rtpReceiver.track as? RTCAudioTrack {
            let enabled = settings.audioEnabled
            audioTrack.isEnabled = enabled
            audioTrack.source.volume = enabled ? Self.remoteAudioVolume : 0.0
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  self.isServiceRunning,
                  !self.isStandby,
                  let session = self.sfuSession,
                  session.pc === peerConnection else { return }
            switch newState {
            case .connected, .completed:
                NSLog("[IPForCallRTC] SFU ICE connected (state=%ld)", Int(newState.rawValue))
                session.iceRecoveryTimer?.cancel()
                session.iceRecoveryTimer = nil
                self.delegate?.webrtcManager(self, didUpdateStatus: "Đang truyền SFU HD")
                if self.settings.audioEnabled {
                    self.scheduleAudioHealthCheck()
                }
            case .disconnected:
                NSLog("[IPForCallRTC] SFU ICE disconnected")
                self.delegate?.webrtcManager(self, didUpdateStatus: "Mạng dao động, đang giữ kết nối SFU...")
                if session.iceRecoveryTimer == nil {
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
                    timer.schedule(deadline: .now() + 6.0)
                    timer.setEventHandler { [weak self] in
                        guard let self = self,
                              self.isServiceRunning,
                              !self.isStandby,
                              let s = self.sfuSession,
                              s.pc === peerConnection else { return }
                        s.iceRecoveryTimer = nil
                        let st = s.pc.iceConnectionState
                        if st == .disconnected || st == .failed {
                            self.createAndOfferSfuPeer()
                        }
                    }
                    timer.resume()
                    session.iceRecoveryTimer = timer
                }
            case .failed:
                session.iceRecoveryTimer?.cancel()
                session.iceRecoveryTimer = nil
                self.delegate?.webrtcManager(self, didUpdateStatus: "Đang nối lại đường truyền SFU...")
                self.createAndOfferSfuPeer()
            default:
                break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard let session = sfuSession, session.pc === peerConnection else { return }
        signaling.sendIceCandidate(candidate, to: Self.sfuPeerId)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
