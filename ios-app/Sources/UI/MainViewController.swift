import AVFoundation
import AVKit
import UIKit
import WebRTC

final class MainViewController: UIViewController {
    private var settings = CallSettings.load()
    private let telemetry = TelemetryMonitor()
    private let signaling = SignalingClient()
    private lazy var rtcManager = WebRTCManager(settings: settings, telemetryMonitor: telemetry, signaling: signaling)

    private let scrollView = UIScrollView()
    private let stack = UIStackView()

    private let statusTitleLabel = UILabel()
    private let statusDetailLabel = UILabel()
    private let powerButton = UIButton(type: .system)

    private let previewContainer = UIView()
    private let previewView = RTCMTLVideoView()
    private let previewOffLabel = UILabel()

    private let camSwitch = UISwitch()
    private let micSwitch = UISwitch()
    private let audioSwitch = UISwitch()

    private let presetSegment = UISegmentedControl(items: ["1080p 30", "1080p 20", "720p 20"])
    private let routePicker = AVRoutePickerView()
    private let stealthButton = UIButton(type: .system)
    private let lockOverlay = ScreenLockOverlayView()

    private var isServiceOn = false
    private var hasJoinedSignaling = false
    private var hasFetchedIceServers = false
    private var isStealthActive = false
    private var viewerCount = 0
    private var callActiveTimer: DispatchSourceTimer?
    private var iceRetryWorkItem: DispatchWorkItem?
    private var iceRefreshTimer: DispatchSourceTimer?
    private var callStateToken: Int32 = NOTIFY_TOKEN_INVALID
    private var serviceDesiredToken: Int32 = NOTIFY_TOKEN_INVALID
    private var appPidToken: Int32 = NOTIFY_TOKEN_INVALID
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return isStealthActive ? .all : []
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return isStealthActive
    }

    override var prefersStatusBarHidden: Bool {
        return isStealthActive
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 11/255, green: 14/255, blue: 20/255, alpha: 1)

        setupUI()
        bindManagers()
        syncControlsFromSettings()
        refreshStatusUI(statusText: settings.serviceEnabled ? "Đang khôi phục dịch vụ..." : "Đã tắt hoàn toàn")
        registerBackgroundObservers()

        if settings.serviceEnabled {
            DispatchQueue.main.async { [weak self] in
                self?.startServiceFlow(autoResume: true)
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stopServiceCompletely()
    }

    private func setupUI() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scrollView.widthAnchor, constant: -32)
        ])

        // 1. Header & Status Card
        let statusCard = makeCard()
        let brandLabel = UILabel()
        brandLabel.text = "IPForCall · Trạm phát cá nhân"
        brandLabel.textColor = UIColor(red: 96/255, green: 165/255, blue: 250/255, alpha: 1)
        brandLabel.font = .systemFont(ofSize: 12, weight: .bold)

        statusTitleLabel.textColor = .white
        statusTitleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        statusTitleLabel.numberOfLines = 0

        statusDetailLabel.textColor = UIColor(white: 0.72, alpha: 1)
        statusDetailLabel.font = .systemFont(ofSize: 12)
        statusDetailLabel.numberOfLines = 0

        let statusStack = UIStackView(arrangedSubviews: [brandLabel, statusTitleLabel, statusDetailLabel])
        statusStack.axis = .vertical
        statusStack.spacing = 4
        embed(statusStack, in: statusCard, padding: 14)
        stack.addArrangedSubview(statusCard)

        // 2. Main Service Power Button
        powerButton.setTitleColor(.white, for: .normal)
        powerButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .bold)
        powerButton.layer.cornerRadius = 14
        powerButton.heightAnchor.constraint(equalToConstant: 54).isActive = true
        powerButton.addTarget(self, action: #selector(toggleServiceTapped), for: .touchUpInside)
        stack.addArrangedSubview(powerButton)

        // 3. Compact Preview Card (only renders when camera is active)
        previewContainer.backgroundColor = UIColor(red: 15/255, green: 20/255, blue: 30/255, alpha: 1)
        previewContainer.layer.cornerRadius = 14
        previewContainer.layer.borderWidth = 1
        previewContainer.layer.borderColor = UIColor(white: 1, alpha: 0.1).cgColor
        previewContainer.clipsToBounds = true
        previewContainer.heightAnchor.constraint(equalToConstant: 150).isActive = true

        previewView.videoContentMode = .scaleAspectFill
        previewView.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(previewView)

        previewOffLabel.text = "Camera đang tắt để tiết kiệm pin"
        previewOffLabel.textColor = UIColor(white: 0.55, alpha: 1)
        previewOffLabel.font = .systemFont(ofSize: 13, weight: .medium)
        previewOffLabel.textAlignment = .center
        previewOffLabel.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(previewOffLabel)

        NSLayoutConstraint.activate([
            previewView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            previewView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            previewView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),
            previewOffLabel.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            previewOffLabel.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            previewOffLabel.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 12),
            previewOffLabel.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -12)
        ])
        stack.addArrangedSubview(previewContainer)

        // 4. Independent Hardware Switches Card
        let switchesCard = makeCard()
        camSwitch.onTintColor = UIColor(red: 37/255, green: 99/255, blue: 235/255, alpha: 1)
        micSwitch.onTintColor = UIColor(red: 22/255, green: 163/255, blue: 74/255, alpha: 1)
        audioSwitch.onTintColor = UIColor(red: 22/255, green: 163/255, blue: 74/255, alpha: 1)

        camSwitch.addTarget(self, action: #selector(mediaSwitchChanged), for: .valueChanged)
        micSwitch.addTarget(self, action: #selector(mediaSwitchChanged), for: .valueChanged)
        audioSwitch.addTarget(self, action: #selector(mediaSwitchChanged), for: .valueChanged)

        let swStack = UIStackView(arrangedSubviews: [
            makeSwitchRow(title: "Camera", subtitle: "Truyền video HD lên Web (tốn pin nhất)", sw: camSwitch),
            makeDivider(),
            makeSwitchRow(title: "Micro (iPhone → Web)", subtitle: "Thu âm thanh từ iPhone gửi lên Web", sw: micSwitch),
            makeDivider(),
            makeSwitchRow(title: "Truyền âm thanh (Web → iPhone)", subtitle: "Nghe tiếng từ Web qua loa / tai nghe", sw: audioSwitch)
        ])
        swStack.axis = .vertical
        swStack.spacing = 10
        embed(swStack, in: switchesCard, padding: 14)
        stack.addArrangedSubview(switchesCard)

        // 5. Quick Defaults Card
        let configCard = makeCard()
        presetSegment.selectedSegmentTintColor = UIColor(red: 37/255, green: 99/255, blue: 235/255, alpha: 1)
        presetSegment.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
        presetSegment.addTarget(self, action: #selector(configSegmentChanged), for: .valueChanged)

        routePicker.tintColor = .white
        routePicker.activeTintColor = UIColor(red: 96/255, green: 165/255, blue: 250/255, alpha: 1)
        routePicker.backgroundColor = UIColor(white: 0.2, alpha: 0.9)
        routePicker.layer.cornerRadius = 10
        routePicker.widthAnchor.constraint(equalToConstant: 48).isActive = true
        routePicker.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let routeRow = UIStackView()
        routeRow.axis = .horizontal
        routeRow.alignment = .center
        routeRow.spacing = 10
        let routeLabel = UILabel()
        routeLabel.text = "Ngõ âm thanh / Bluetooth"
        routeLabel.textColor = UIColor(white: 0.85, alpha: 1)
        routeLabel.font = .systemFont(ofSize: 14, weight: .medium)
        routeRow.addArrangedSubview(routeLabel)
        routeRow.addArrangedSubview(routePicker)

        let cfgStack = UIStackView(arrangedSubviews: [
            labeledRow("Độ phân giải video (Cam Trước)", presetSegment),
            routeRow
        ])
        cfgStack.axis = .vertical
        cfgStack.spacing = 12
        embed(cfgStack, in: configCard, padding: 14)
        stack.addArrangedSubview(configCard)

        // 6. Optional LCD Screen Off Button
        stealthButton.setTitle("Tắt đèn nền LCD ngay (giữ chạy ngầm)", for: .normal)
        stealthButton.setTitleColor(.white, for: .normal)
        stealthButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        stealthButton.backgroundColor = UIColor(white: 0.2, alpha: 0.95)
        stealthButton.layer.cornerRadius = 12
        stealthButton.heightAnchor.constraint(equalToConstant: 46).isActive = true
        stealthButton.addTarget(self, action: #selector(enterStealthMode), for: .touchUpInside)
        stack.addArrangedSubview(stealthButton)

        // Lock Overlay on top
        lockOverlay.isHidden = true
        lockOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(lockOverlay)
        NSLayoutConstraint.activate([
            lockOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            lockOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            lockOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            lockOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func makeCard() -> UIView {
        let v = UIView()
        v.backgroundColor = UIColor(red: 18/255, green: 23/255, blue: 33/255, alpha: 1)
        v.layer.cornerRadius = 14
        v.layer.borderWidth = 1
        v.layer.borderColor = UIColor(white: 1, alpha: 0.1).cgColor
        return v
    }

    private func embed(_ child: UIView, in parent: UIView, padding: CGFloat) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: padding),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: padding),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -padding),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -padding)
        ])
    }

    private func makeSwitchRow(title: String, subtitle: String, sw: UISwitch) -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10

        let txt = UIStackView()
        txt.axis = .vertical
        txt.spacing = 2
        let t = UILabel()
        t.text = title
        t.textColor = .white
        t.font = .systemFont(ofSize: 15, weight: .semibold)
        let s = UILabel()
        s.text = subtitle
        s.textColor = UIColor(white: 0.62, alpha: 1)
        s.font = .systemFont(ofSize: 11)
        s.numberOfLines = 0
        txt.addArrangedSubview(t)
        txt.addArrangedSubview(s)

        row.addArrangedSubview(txt)
        row.addArrangedSubview(sw)
        return row
    }

    private func makeDivider() -> UIView {
        let d = UIView()
        d.backgroundColor = UIColor(white: 1, alpha: 0.08)
        d.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return d
    }

    private func labeledRow(_ title: String, _ control: UIView) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 6
        let lbl = UILabel()
        lbl.text = title
        lbl.textColor = UIColor(white: 0.78, alpha: 1)
        lbl.font = .systemFont(ofSize: 12, weight: .medium)
        box.addArrangedSubview(lbl)
        box.addArrangedSubview(control)
        return box
    }

    private func bindManagers() {
        signaling.delegate = self
        rtcManager.delegate = self

        lockOverlay.onUnlockRequested = {
            PowerSaveDisplayManager.shared.disable()
        }

        PowerSaveDisplayManager.shared.onStateChanged = { [weak self] enabled in
            guard let self = self else { return }
            self.isStealthActive = enabled
            self.lockOverlay.isHidden = !enabled
            self.updatePreviewState()
            self.rtcManager.setScreenOffState(enabled)
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
            self.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        }
    }

    private func syncControlsFromSettings() {
        camSwitch.isOn = settings.cameraEnabled
        micSwitch.isOn = settings.micEnabled
        audioSwitch.isOn = settings.audioPlaybackEnabled
        switch settings.preset {
        case .p1080_30: presetSegment.selectedSegmentIndex = 0
        case .p1080_20: presetSegment.selectedSegmentIndex = 1
        case .p720_20:  presetSegment.selectedSegmentIndex = 2
        }
        updatePreviewState()
    }

    private func updatePreviewState() {
        let showPreview = isServiceOn && settings.cameraEnabled && !isStealthActive && UIApplication.shared.applicationState != .background
        previewView.isHidden = !showPreview
        previewOffLabel.isHidden = showPreview
        if !isServiceOn {
            previewOffLabel.text = "Dịch vụ đang tắt hoàn toàn"
        } else if !settings.cameraEnabled {
            previewOffLabel.text = "Camera đang tắt để tiết kiệm pin"
        } else if isStealthActive {
            previewOffLabel.text = "Đang tắt đèn nền LCD"
        }
        rtcManager.setPreviewRenderer(showPreview ? previewView : nil)
    }

    private func refreshStatusUI(statusText: String? = nil) {
        if let text = statusText {
            statusTitleLabel.text = text
        }
        statusDetailLabel.text = "\(settings.preset.shortTitle) · Cam Trước · \(telemetry.tweakStatusText) · Web xem: \(viewerCount)"

        if isServiceOn {
            powerButton.setTitle("TẮT DỊCH VỤ (Đóng hoàn toàn)", for: .normal)
            powerButton.backgroundColor = UIColor(red: 220/255, green: 38/255, blue: 38/255, alpha: 1)
            stealthButton.isEnabled = true
            stealthButton.alpha = 1.0
        } else {
            powerButton.setTitle("BẬT DỊCH VỤ", for: .normal)
            powerButton.backgroundColor = UIColor(red: 22/255, green: 163/255, blue: 74/255, alpha: 1)
            stealthButton.isEnabled = false
            stealthButton.alpha = 0.45
        }
    }

    @objc private func toggleServiceTapped() {
        if isServiceOn {
            settings.serviceEnabled = false
            settings.save()
            stopServiceCompletely()
        } else {
            startServiceFlow(autoResume: false)
        }
    }

    private func startServiceFlow(autoResume: Bool = false) {
        guard !isServiceOn else { return }
        powerButton.isEnabled = false
        statusTitleLabel.text = autoResume ? "Đang tự khôi phục kết nối..." : "Đang kiểm tra quyền & kết nối..."

        requestMediaPermissions { [weak self] granted in
            guard let self = self else { return }
            self.powerButton.isEnabled = true
            if !granted {
                self.settings.serviceEnabled = false
                self.settings.save()
                self.refreshStatusUI(statusText: "Chưa có quyền Camera/Mic")
                if !autoResume {
                    self.showAlert("Vui lòng cấp quyền Camera và Microphone trong Cài đặt iPhone để có thể bật từ xa khi khóa máy.")
                }
                return
            }

            self.settings.serviceEnabled = true
            self.settings.save()
            self.isServiceOn = true
            self.hasJoinedSignaling = false
            self.hasFetchedIceServers = false
            self.startCallActiveHeartbeat()
            self.refreshStatusUI(statusText: "Đang kết nối máy chủ...")
            self.updatePreviewState()

            let fallbackIce = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]
            self.rtcManager.startService(iceServers: fallbackIce, previewRenderer: nil, settings: self.settings)
            self.updatePreviewState()
            self.signaling.connect()
            self.fetchIceServersWithRetry(attempt: 0)
        }
    }

    private func fetchIceServersWithRetry(attempt: Int) {
        iceRetryWorkItem?.cancel()
        iceRetryWorkItem = nil
        guard isServiceOn else { return }

        signaling.fetchIceServers { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, self.isServiceOn else { return }
                switch result {
                case .success(let servers):
                    self.hasFetchedIceServers = true
                    self.rtcManager.updateIceServers(servers)
                    self.scheduleIceRefreshTimer()
                case .failure:
                    let delays: [TimeInterval] = [3.0, 6.0, 10.0]
                    let delay = delays[min(attempt, delays.count - 1)]
                    let item = DispatchWorkItem { [weak self] in
                        self?.fetchIceServersWithRetry(attempt: attempt + 1)
                    }
                    self.iceRetryWorkItem = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                }
            }
        }
    }

    private func scheduleIceRefreshTimer() {
        iceRefreshTimer?.cancel()
        iceRefreshTimer = nil
        guard isServiceOn else { return }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 21600.0, repeating: 21600.0, leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.isServiceOn else { return }
                self.fetchIceServersWithRetry(attempt: 0)
            }
        }
        timer.resume()
        iceRefreshTimer = timer
    }

    private func stopServiceCompletely() {
        isServiceOn = false
        hasJoinedSignaling = false
        hasFetchedIceServers = false
        viewerCount = 0
        iceRetryWorkItem?.cancel()
        iceRetryWorkItem = nil
        iceRefreshTimer?.cancel()
        iceRefreshTimer = nil
        callActiveTimer?.cancel()
        callActiveTimer = nil
        publishServiceDesired(false)
        publishCallStateTimestamp(false)
        if callStateToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(callStateToken)
            callStateToken = NOTIFY_TOKEN_INVALID
        }
        if serviceDesiredToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(serviceDesiredToken)
            serviceDesiredToken = NOTIFY_TOKEN_INVALID
        }
        if appPidToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(appPidToken)
            appPidToken = NOTIFY_TOKEN_INVALID
        }
        postCallDarwin("com.ipforcall.call.ended")
        endBackgroundTaskIfNeeded()
        PowerSaveDisplayManager.shared.disable()
        signaling.disconnect()
        rtcManager.stopService()
        UIApplication.shared.isIdleTimerDisabled = false
        updatePreviewState()
        refreshStatusUI(statusText: "Đã tắt hoàn toàn")
    }

    @objc private func mediaSwitchChanged() {
        settings.cameraEnabled = camSwitch.isOn
        settings.micEnabled = micSwitch.isOn
        settings.audioPlaybackEnabled = audioSwitch.isOn
        settings.save()
        rtcManager.updateSettings(settings)
        updatePreviewState()
        refreshStatusUI()
    }

    @objc private func configSegmentChanged() {
        switch presetSegment.selectedSegmentIndex {
        case 1: settings.preset = .p1080_20
        case 2: settings.preset = .p720_20
        default: settings.preset = .p1080_30
        }
        settings.save()
        rtcManager.updateSettings(settings)
        refreshStatusUI()
    }

    @objc private func enterStealthMode() {
        guard isServiceOn else { return }
        PowerSaveDisplayManager.shared.enable(in: view.window)
    }

    private func registerBackgroundObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func handleEnterBackground() {
        guard isServiceOn else { return }
        rtcManager.setPreviewRenderer(nil)
        rtcManager.setAppBackgroundState(true)
        renewBackgroundTask()
    }

    @objc private func handleBecomeActive() {
        guard isServiceOn else { return }
        endBackgroundTaskIfNeeded()
        publishServiceDesired(true)
        publishAppPid()
        publishCallStateTimestamp(true)
        postCallDarwin("com.ipforcall.call.active")
        signaling.verifyHealthOrReconnect()
        rtcManager.handleAppBecameActive()
        rtcManager.setAppBackgroundState(false)
        updatePreviewState()
    }

    private func renewBackgroundTask() {
        endBackgroundTaskIfNeeded()
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "IPForCallKeepAlive") { [weak self] in
            self?.endBackgroundTaskIfNeeded()
        }
    }

    private func endBackgroundTaskIfNeeded() {
        if backgroundTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskId)
            backgroundTaskId = .invalid
        }
    }

    private func postCallDarwin(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }

    private func publishCallStateTimestamp(_ active: Bool) {
        if callStateToken == NOTIFY_TOKEN_INVALID {
            notify_register_check("com.ipforcall.call.state", &callStateToken)
        }
        if callStateToken != NOTIFY_TOKEN_INVALID {
            let value: UInt64 = active ? UInt64(max(1, Int64(Date().timeIntervalSince1970))) : 0
            notify_set_state(callStateToken, value)
        }
    }

    private func publishServiceDesired(_ desired: Bool) {
        if serviceDesiredToken == NOTIFY_TOKEN_INVALID {
            notify_register_check("com.ipforcall.service.desired", &serviceDesiredToken)
        }
        if serviceDesiredToken != NOTIFY_TOKEN_INVALID {
            notify_set_state(serviceDesiredToken, desired ? 1 : 0)
        }
    }

    private func publishAppPid() {
        if appPidToken == NOTIFY_TOKEN_INVALID {
            notify_register_check("com.ipforcall.app.pid", &appPidToken)
        }
        if appPidToken != NOTIFY_TOKEN_INVALID {
            notify_set_state(appPidToken, UInt64(max(0, Int64(getpid()))))
        }
    }

    private func startCallActiveHeartbeat() {
        publishServiceDesired(true)
        publishAppPid()
        publishCallStateTimestamp(true)
        postCallDarwin("com.ipforcall.call.active")

        callActiveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 20.0, repeating: 20.0, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.isServiceOn else { return }
            self.publishServiceDesired(true)
            self.publishAppPid()
            self.publishCallStateTimestamp(true)
            self.postCallDarwin("com.ipforcall.call.active")
        }
        timer.resume()
        callActiveTimer = timer
    }

    private func requestMediaPermissions(completion: @escaping (Bool) -> Void) {
        if AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
           AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            completion(true)
            return
        }
        AVCaptureDevice.requestAccess(for: .video) { camOk in
            guard camOk else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { micOk in
                DispatchQueue.main.async { completion(micOk) }
            }
        }
    }

    private func showAlert(_ message: String) {
        let ac = UIAlertController(title: "Thông báo", message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "Đóng", style: .default))
        present(ac, animated: true)
    }
}

extension MainViewController: SignalingClientDelegate {
    func signalingDidConnect(_ client: SignalingClient) {
        guard isServiceOn else { return }
        if !hasJoinedSignaling {
            refreshStatusUI(statusText: "Đã kết nối server · Đang xác thực...")
        }
    }

    func signalingDidDisconnect(_ client: SignalingClient, error: Error?) {
        guard isServiceOn else { return }
        hasJoinedSignaling = false
        rtcManager.handleSignalingDisconnect()
        refreshStatusUI(statusText: "Mất mạng, đang tự nối lại...")
    }

    func signaling(_ client: SignalingClient, didReceiveError code: String, message: String) {
        guard isServiceOn else { return }
        refreshStatusUI(statusText: "Lỗi (\(code)): \(message)")
    }

    func signalingDidJoin(_ client: SignalingClient, waitingViewers: [String]) {
        guard isServiceOn else { return }
        hasJoinedSignaling = true
        rtcManager.handleJoined(waitingViewers: waitingViewers)
    }

    func signaling(_ client: SignalingClient, viewerDidJoin viewerId: String) {
        guard isServiceOn else { return }
        rtcManager.handleViewerJoined(viewerId)
    }

    func signaling(_ client: SignalingClient, viewerDidLeave viewerId: String) {
        rtcManager.handleViewerLeft(viewerId)
    }

    func signaling(_ client: SignalingClient, didReceiveAnswer sdp: String, from viewerId: String) {
        rtcManager.handleAnswer(sdp: sdp, from: viewerId)
    }

    func signaling(_ client: SignalingClient, didReceiveIceCandidate candidate: RTCIceCandidate, from viewerId: String) {
        rtcManager.handleRemoteIceCandidate(candidate, from: viewerId)
    }

    func signaling(_ client: SignalingClient, didReceiveRemoteControl command: [String: Any], from viewerId: String) {
        rtcManager.handleRemoteControl(command, from: viewerId)
    }

    func signalingNetworkDidChange(_ client: SignalingClient, networkType: String) {
        rtcManager.handleNetworkTransition()
        if isServiceOn && networkType != "Mất mạng" && !hasFetchedIceServers {
            fetchIceServersWithRetry(attempt: 0)
        }
    }
}

extension MainViewController: WebRTCManagerDelegate {
    func webrtcManager(_ manager: WebRTCManager, didUpdateViewerCount count: Int) {
        viewerCount = count
        refreshStatusUI()
    }

    func webrtcManager(_ manager: WebRTCManager, didUpdateStatus text: String) {
        if isServiceOn || text == "Đã tắt hoàn toàn" {
            refreshStatusUI(statusText: text)
        }
    }

    func webrtcManager(_ manager: WebRTCManager, didSyncSettings updated: CallSettings) {
        settings = updated
        syncControlsFromSettings()
        refreshStatusUI()
    }

    func webrtcManager(_ manager: WebRTCManager, didReceiveScreenOffCommand enabled: Bool) {
        guard isServiceOn else { return }
        if enabled {
            PowerSaveDisplayManager.shared.enable(in: view.window)
        } else {
            PowerSaveDisplayManager.shared.disable()
        }
    }
}
