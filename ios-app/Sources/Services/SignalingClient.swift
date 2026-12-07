import Foundation
import Network
import WebRTC

protocol SignalingClientDelegate: AnyObject {
    func signalingDidConnect(_ client: SignalingClient)
    func signalingDidDisconnect(_ client: SignalingClient, error: Error?)
    func signaling(_ client: SignalingClient, didReceiveError code: String, message: String)
    func signalingDidJoin(_ client: SignalingClient, waitingViewers: [String])
    func signaling(_ client: SignalingClient, viewerDidJoin viewerId: String)
    func signaling(_ client: SignalingClient, viewerDidLeave viewerId: String)
    func signaling(_ client: SignalingClient, didReceiveAnswer sdp: String, from viewerId: String)
    func signaling(_ client: SignalingClient, didReceiveIceCandidate candidate: RTCIceCandidate, from viewerId: String)
    func signaling(_ client: SignalingClient, didReceiveRemoteControl command: [String: Any], from viewerId: String)
    func signalingNetworkDidChange(_ client: SignalingClient, networkType: String)
}

final class SignalingClient: NSObject {
    weak var delegate: SignalingClientDelegate?

    private enum SocketState {
        case stopped
        case connecting(Date)
        case connected(Date)
        case waitingReconnect
    }

    private let serverBaseURL: String
    private let deviceKey: String

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var healthTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectAttempt = 0
    private var isStopped = true
    private var isStandbyMode = true
    private var hasJoined = false
    private var socketState: SocketState = .stopped
    private var lastActivityDate = Date()

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.ipforcall.netpath")
    private(set) var currentNetworkType = "Đang kiểm tra"
    private var lastPathSummary = ""

    init(
        serverBaseURL: String = CallSettings.defaultServerURL,
        deviceKey: String = CallSettings.deviceKey
    ) {
        self.serverBaseURL = serverBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.deviceKey = deviceKey
        super.init()
        startNetworkMonitor()
    }

    deinit {
        pathMonitor.cancel()
        stopHealthTimer()
    }

    func setStandbyMode(_ standby: Bool) {
        isStandbyMode = standby
    }

    func fetchIceServers(completion: @escaping (Result<[RTCIceServer], Error>) -> Void) {
        guard let url = URL(string: "\(serverBaseURL)/api/host-ice-config") else {
            completion(.failure(NSError(domain: "IPForCall", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL server không hợp lệ"])))
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["deviceKey": deviceKey])

        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(.failure(NSError(domain: "IPForCall", code: -2, userInfo: [NSLocalizedDescriptionKey: "Phản hồi server không hợp lệ"])))
                return
            }
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                let errMsg = (json["error"] as? String) ?? "Lỗi xác thực thiết bị (\(http.statusCode))"
                completion(.failure(NSError(domain: "IPForCall", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errMsg])))
                return
            }

            var servers: [RTCIceServer] = []
            if let rawList = json["iceServers"] as? [[String: Any]] {
                for item in rawList {
                    var urls: [String] = []
                    if let single = item["urls"] as? String {
                        urls = [single]
                    } else if let arr = item["urls"] as? [String] {
                        urls = arr
                    }
                    guard !urls.isEmpty else { continue }
                    let username = item["username"] as? String
                    let credential = item["credential"] as? String
                    servers.append(RTCIceServer(urlStrings: urls, username: username, credential: credential))
                }
            }
            if servers.isEmpty {
                servers.append(RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"]))
            }
            completion(.success(servers))
        }.resume()
    }

    func connect() {
        isStopped = false
        reconnectAttempt = 0
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        startHealthTimer()
        openSocket()
    }

    func disconnect() {
        isStopped = true
        socketState = .stopped
        hasJoined = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopHealthTimer()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    func verifyHealthOrReconnect() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isStopped else { return }
            switch self.socketState {
            case .connected:
                if !self.hasJoined || Date().timeIntervalSince(self.lastActivityDate) > 12.0 {
                    self.reconnectNow()
                } else {
                    self.probeCurrentConnection()
                }
            case .connecting(let since):
                if Date().timeIntervalSince(since) > 10.0 {
                    self.reconnectNow()
                }
            case .waitingReconnect, .stopped:
                self.reconnectNow()
            }
        }
    }

    func sendHostState(_ state: [String: Any]) {
        sendJSON(["type": "host-state", "state": state])
    }

    func sendHostCloseMedia() {
        sendJSON(["type": "host-close-media"])
    }

    func sendOffer(sdp: String, to viewerId: String) {
        sendJSON(["type": "offer", "targetId": viewerId, "sdp": sdp])
    }

    func sendIceCandidate(_ candidate: RTCIceCandidate, to viewerId: String) {
        sendJSON([
            "type": "ice",
            "targetId": viewerId,
            "candidate": [
                "candidate": candidate.sdp,
                "sdpMid": candidate.sdpMid ?? "",
                "sdpMLineIndex": candidate.sdpMLineIndex
            ]
        ])
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let nextType: String
            if path.status != .satisfied {
                nextType = "Mất mạng"
            } else if path.usesInterfaceType(.wifi) {
                nextType = "Wi-Fi"
            } else if path.usesInterfaceType(.cellular) {
                nextType = "4G/Di động"
            } else {
                nextType = "Mạng khác"
            }
            let summary = "\(path.status)-\(nextType)"
            let changed = !self.lastPathSummary.isEmpty && self.lastPathSummary != summary
            self.lastPathSummary = summary

            DispatchQueue.main.async {
                self.currentNetworkType = nextType
                self.delegate?.signalingNetworkDidChange(self, networkType: nextType)
                if changed && path.status == .satisfied && !self.isStopped {
                    self.reconnectAttempt = 0
                    self.verifyHealthOrReconnect()
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func reconnectNow() {
        guard !isStopped else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        hasJoined = false
        let prevTask = webSocketTask
        webSocketTask = nil
        prevTask?.cancel(with: .goingAway, reason: nil)
        openSocket()
    }

    private func openSocket() {
        guard !isStopped else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        var wsString = serverBaseURL
        if wsString.hasPrefix("https://") {
            wsString = "wss://" + wsString.dropFirst("https://".count)
        } else if wsString.hasPrefix("http://") {
            wsString = "ws://" + wsString.dropFirst("http://".count)
        }
        wsString += "/ws/call"

        guard let wsURL = URL(string: wsString) else { return }
        let prevTask = webSocketTask
        webSocketTask = nil
        prevTask?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 604800
        config.networkServiceType = .responsiveData

        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        urlSession = session
        lastActivityDate = Date()
        hasJoined = false
        socketState = .connecting(Date())

        let task = session.webSocketTask(with: wsURL)
        webSocketTask = task
        task.resume()
        receiveNext(for: task)
    }

    private func sendJSON(_ obj: [String: Any], verifyFailure: Bool = false) {
        guard !isStopped,
              let task = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            guard verifyFailure, let error = error else { return }
            DispatchQueue.main.async {
                self?.handleDrop(for: task, error: error)
            }
        }
    }

    private func receiveNext(for task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self, !self.isStopped, self.webSocketTask === task else { return }
            switch result {
            case .success(let message):
                self.lastActivityDate = Date()
                if case .string(let text) = message {
                    self.handleIncomingText(text)
                }
                self.receiveNext(for: task)
            case .failure(let error):
                self.handleDrop(for: task, error: error)
            }
        }
    }

    private func handleIncomingText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        lastActivityDate = Date()

        switch type {
        case "pong":
            break
        case "joined":
            hasJoined = true
            reconnectAttempt = 0
            let viewers = (json["viewers"] as? [String]) ?? []
            delegate?.signalingDidJoin(self, waitingViewers: viewers)
        case "viewer-joined":
            if let vId = json["viewerId"] as? String {
                delegate?.signaling(self, viewerDidJoin: vId)
            }
        case "viewer-left":
            if let vId = json["viewerId"] as? String {
                delegate?.signaling(self, viewerDidLeave: vId)
            }
        case "remote-control":
            let fromId = (json["fromId"] as? String) ?? ""
            delegate?.signaling(self, didReceiveRemoteControl: json, from: fromId)
        case "answer":
            if let sdp = json["sdp"] as? String, let fromId = json["fromId"] as? String {
                delegate?.signaling(self, didReceiveAnswer: sdp, from: fromId)
            }
        case "ice":
            if let fromId = json["fromId"] as? String,
               let candDict = json["candidate"] as? [String: Any],
               let sdp = candDict["candidate"] as? String {
                let sdpMid = candDict["sdpMid"] as? String
                let mLine = (candDict["sdpMLineIndex"] as? Int32) ?? 0
                let cand = RTCIceCandidate(sdp: sdp, sdpMLineIndex: mLine, sdpMid: sdpMid)
                delegate?.signaling(self, didReceiveIceCandidate: cand, from: fromId)
            }
        case "error":
            let code = (json["code"] as? String) ?? "ERROR"
            let msg = (json["error"] as? String) ?? "Lỗi Signaling"
            delegate?.signaling(self, didReceiveError: code, message: msg)
            if !isStopped {
                if code == "INVALID_DEVICE_KEY" {
                    scheduleReconnect(overrideDelay: 15.0)
                } else if code == "HOST_REPLACED" || code == "NOT_AUTHENTICATED" {
                    scheduleReconnect(overrideDelay: 3.0)
                }
            }
        default:
            break
        }
    }

    private func probeCurrentConnection() {
        guard !isStopped, let task = webSocketTask else { return }
        sendJSON(["type": "ping"], verifyFailure: true)
        task.sendPing { [weak self] err in
            DispatchQueue.main.async {
                guard let self = self, !self.isStopped, self.webSocketTask === task else { return }
                if let err = err {
                    self.handleDrop(for: task, error: err)
                } else {
                    self.lastActivityDate = Date()
                }
            }
        }
    }

    private func startHealthTimer() {
        stopHealthTimer()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 10.0, repeating: 10.0, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                self?.evaluateConnectionHealth()
            }
        }
        timer.resume()
        healthTimer = timer
    }

    private func evaluateConnectionHealth() {
        guard !isStopped else { return }
        let now = Date()
        switch socketState {
        case .stopped:
            openSocket()
        case .waitingReconnect:
            if reconnectWorkItem == nil {
                openSocket()
            }
        case .connecting(let since):
            if now.timeIntervalSince(since) > 12.0 {
                reconnectNow()
            }
        case .connected(let since):
            guard webSocketTask != nil else {
                reconnectNow()
                return
            }
            if !hasJoined && now.timeIntervalSince(since) > 10.0 {
                reconnectNow()
                return
            }
            let staleLimit: TimeInterval = isStandbyMode ? 35.0 : 25.0
            if now.timeIntervalSince(lastActivityDate) > staleLimit {
                reconnectNow()
                return
            }
            probeCurrentConnection()
        }
    }

    private func stopHealthTimer() {
        healthTimer?.cancel()
        healthTimer = nil
    }

    private func handleDrop(for task: URLSessionWebSocketTask, error: Error?) {
        guard !isStopped, self.webSocketTask === task else { return }
        webSocketTask = nil
        hasJoined = false
        socketState = .waitingReconnect
        delegate?.signalingDidDisconnect(self, error: error)
        scheduleReconnect()
    }

    private func scheduleReconnect(overrideDelay: TimeInterval? = nil) {
        guard !isStopped else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        socketState = .waitingReconnect
        reconnectAttempt = min(reconnectAttempt + 1, 8)
        let delays: [TimeInterval] = [1.5, 3.0, 5.0, 8.0, 10.0]
        let delay = overrideDelay ?? delays[min(max(reconnectAttempt - 1, 0), delays.count - 1)]
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isStopped else { return }
            self.reconnectWorkItem = nil
            self.openSocket()
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

extension SignalingClient: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !isStopped, self.webSocketTask === webSocketTask else { return }
        let now = Date()
        lastActivityDate = now
        socketState = .connected(now)
        reconnectAttempt = 0
        delegate?.signalingDidConnect(self)
        sendJSON([
            "type": "join",
            "role": "host",
            "deviceKey": deviceKey
        ], verifyFailure: true)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        handleDrop(for: webSocketTask, error: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error, let wsTask = task as? URLSessionWebSocketTask {
            handleDrop(for: wsTask, error: error)
        }
    }
}
