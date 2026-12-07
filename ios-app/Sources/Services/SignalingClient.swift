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

    private let serverBaseURL: String
    private let deviceKey: String

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectAttempt = 0
    private var isStopped = true
    private var isStandbyMode = true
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
        stopPingTimer()
    }

    func setStandbyMode(_ standby: Bool) {
        if isStandbyMode == standby { return }
        isStandbyMode = standby
        if !isStopped && webSocketTask != nil {
            startPingTimer()
        }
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
        reconnectWorkItem?.cancel()
        openSocket()
    }

    func disconnect() {
        isStopped = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopPingTimer()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    func sendHostState(_ state: [String: Any]) {
        sendJSON(["type": "host-state", "state": state])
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
                    self.reconnectNow()
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func reconnectNow() {
        guard !isStopped else { return }
        stopPingTimer()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        openSocket()
    }

    private func openSocket() {
        guard !isStopped else { return }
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
        config.waitsForConnectivity = true
        config.networkServiceType = .responsiveData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        urlSession = session
        lastActivityDate = Date()
        let task = session.webSocketTask(with: wsURL)
        webSocketTask = task
        task.resume()
        receiveNext(for: task)
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard !isStopped,
              let task = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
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

        switch type {
        case "joined":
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
        default:
            break
        }
    }

    private func startPingTimer() {
        stopPingTimer()
        let interval: TimeInterval = isStandbyMode ? 15.0 : 10.0
        let staleLimit: TimeInterval = isStandbyMode ? 40.0 : 25.0

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, !self.isStopped, let task = self.webSocketTask else { return }
                if Date().timeIntervalSince(self.lastActivityDate) > staleLimit {
                    self.reconnectNow()
                    return
                }
                self.sendJSON(["type": "ping"])
                task.sendPing { [weak self] err in
                    DispatchQueue.main.async {
                        guard let self = self, self.webSocketTask === task else { return }
                        if err == nil {
                            self.lastActivityDate = Date()
                        }
                    }
                }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopPingTimer() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func handleDrop(for task: URLSessionWebSocketTask, error: Error?) {
        guard !isStopped, self.webSocketTask === task else { return }
        stopPingTimer()
        webSocketTask = nil
        delegate?.signalingDidDisconnect(self, error: error)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !isStopped else { return }
        reconnectWorkItem?.cancel()
        reconnectAttempt = min(reconnectAttempt + 1, 6)
        let delay = min(Double(reconnectAttempt) * 1.8, 10.0)
        let item = DispatchWorkItem { [weak self] in
            self?.openSocket()
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

extension SignalingClient: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !isStopped, self.webSocketTask === webSocketTask else { return }
        lastActivityDate = Date()
        reconnectAttempt = 0
        startPingTimer()
        delegate?.signalingDidConnect(self)
        sendJSON([
            "type": "join",
            "role": "host",
            "deviceKey": deviceKey
        ])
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
