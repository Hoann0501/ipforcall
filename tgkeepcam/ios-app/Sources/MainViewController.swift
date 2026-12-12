import UIKit

final class MainViewController: UIViewController {
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()

    // Status Banner
    private let bannerCard = UIView()
    private let bannerBadge = UILabel()
    private let bannerTitle = UILabel()
    private let bannerDetail = UILabel()

    // Main Switch
    private let switchCard = UIView()
    private let mainSwitch = UISwitch()

    // Diagnostics Rows
    private let diagCard = UIView()
    private let sbRow = DiagnosticRowView(title: "SpringBoard (Khóa máy & nền)")
    private let msRow = DiagnosticRowView(title: "mediaserverd (Camera nền)")
    private let tgRow = DiagnosticRowView(title: "Telegram (Chặn tự tắt cam)")
    private let callRow = DiagnosticRowView(title: "Phiên gọi Video Telegram")
    private let updatedAtLabel = UILabel()

    // Buttons
    private let openTgButton = UIButton(type: .system)
    private let recheckButton = UIButton(type: .system)

    private var refreshTimer: Timer?
    private var isProbing = false

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.043, green: 0.063, blue: 0.106, alpha: 1) // #0B101B
        setupUI()

        TweakBridge.shared.syncEnabledStateToTweak()
        refreshNow(userInitiated: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppBecameActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startAutoRefresh()
        refreshNow(userInitiated: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        refreshTimer?.invalidate()
    }

    private func setupUI() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = 14
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 14),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -16),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -24),
            contentStack.widthAnchor.constraint(equalTo: scrollView.widthAnchor, constant: -32)
        ])

        // 1. Header
        let headerRow = UIStackView()
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.distribution = .equalSpacing

        let titleLabel = UILabel()
        titleLabel.text = "TGKeepCam"
        titleLabel.font = .systemFont(ofSize: 26, weight: .bold)
        titleLabel.textColor = .white

        let pillLabel = PaddedLabel()
        pillLabel.text = "ĐỘC LẬP · TELEGRAM"
        pillLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        pillLabel.textColor = UIColor(red: 0.45, green: 0.78, blue: 1.0, alpha: 1)
        pillLabel.backgroundColor = UIColor(red: 0.12, green: 0.25, blue: 0.38, alpha: 0.65)
        pillLabel.layer.cornerRadius = 10
        pillLabel.layer.masksToBounds = true

        headerRow.addArrangedSubview(titleLabel)
        headerRow.addArrangedSubview(pillLabel)
        contentStack.addArrangedSubview(headerRow)

        // 2. Hero Status Banner
        styleCard(bannerCard)
        bannerCard.layer.borderWidth = 1.2
        let bannerStack = UIStackView()
        bannerStack.axis = .vertical
        bannerStack.spacing = 6
        bannerStack.translatesAutoresizingMaskIntoConstraints = false

        bannerBadge.font = .systemFont(ofSize: 12, weight: .bold)
        bannerTitle.font = .systemFont(ofSize: 18, weight: .bold)
        bannerTitle.numberOfLines = 0
        bannerDetail.font = .systemFont(ofSize: 13.5, weight: .regular)
        bannerDetail.textColor = UIColor(white: 0.85, alpha: 1)
        bannerDetail.numberOfLines = 0

        bannerStack.addArrangedSubview(bannerBadge)
        bannerStack.addArrangedSubview(bannerTitle)
        bannerStack.addArrangedSubview(bannerDetail)
        bannerCard.addSubview(bannerStack)
        pinEdge(bannerStack, to: bannerCard, inset: 16)
        contentStack.addArrangedSubview(bannerCard)

        // 3. Switch Card
        styleCard(switchCard)
        let switchRow = UIStackView()
        switchRow.axis = .horizontal
        switchRow.alignment = .center
        switchRow.spacing = 12
        switchRow.translatesAutoresizingMaskIntoConstraints = false

        let switchTextStack = UIStackView()
        switchTextStack.axis = .vertical
        switchTextStack.spacing = 3

        let switchTitle = UILabel()
        switchTitle.text = "Giữ Video nền Telegram"
        switchTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        switchTitle.textColor = .white

        let switchSub = UILabel()
        switchSub.text = "Khóa màn hình / thoát ra Home vẫn truyền Video"
        switchSub.font = .systemFont(ofSize: 12.5, weight: .regular)
        switchSub.textColor = UIColor(white: 0.68, alpha: 1)
        switchSub.numberOfLines = 0

        switchTextStack.addArrangedSubview(switchTitle)
        switchTextStack.addArrangedSubview(switchSub)

        mainSwitch.isOn = TweakBridge.shared.isEnabled
        mainSwitch.onTintColor = UIColor(red: 0.063, green: 0.725, blue: 0.506, alpha: 1)
        mainSwitch.addTarget(self, action: #selector(handleSwitchChanged), for: .valueChanged)
        mainSwitch.setContentHuggingPriority(.required, for: .horizontal)

        switchRow.addArrangedSubview(switchTextStack)
        switchRow.addArrangedSubview(mainSwitch)
        switchCard.addSubview(switchRow)
        pinEdge(switchRow, to: switchCard, inset: 16)
        contentStack.addArrangedSubview(switchCard)

        // 4. Diagnostics Card
        styleCard(diagCard)
        let diagStack = UIStackView()
        diagStack.axis = .vertical
        diagStack.spacing = 11
        diagStack.translatesAutoresizingMaskIntoConstraints = false

        let diagHeader = UILabel()
        diagHeader.text = "KIỂM TRA QUYỀN & TIẾN TRÌNH TRỰC TIẾP"
        diagHeader.font = .systemFont(ofSize: 11.5, weight: .bold)
        diagHeader.textColor = UIColor(white: 0.58, alpha: 1)

        updatedAtLabel.text = "Đang kiểm tra..."
        updatedAtLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        updatedAtLabel.textColor = UIColor(white: 0.52, alpha: 1)
        updatedAtLabel.textAlignment = .right

        diagStack.addArrangedSubview(diagHeader)
        diagStack.addArrangedSubview(sbRow)
        diagStack.addArrangedSubview(makeSeparator())
        diagStack.addArrangedSubview(msRow)
        diagStack.addArrangedSubview(makeSeparator())
        diagStack.addArrangedSubview(tgRow)
        diagStack.addArrangedSubview(makeSeparator())
        diagStack.addArrangedSubview(callRow)
        diagStack.addArrangedSubview(updatedAtLabel)

        diagCard.addSubview(diagStack)
        pinEdge(diagStack, to: diagCard, inset: 16)
        contentStack.addArrangedSubview(diagCard)

        // 5. Action Buttons
        let btnRow = UIStackView()
        btnRow.axis = .horizontal
        btnRow.spacing = 10
        btnRow.distribution = .fillEqually

        openTgButton.setTitle("Mở Telegram", for: .normal)
        openTgButton.titleLabel?.font = .systemFont(ofSize: 15.5, weight: .semibold)
        openTgButton.setTitleColor(.white, for: .normal)
        openTgButton.backgroundColor = UIColor(red: 0.165, green: 0.671, blue: 0.933, alpha: 1) // #2AABEE
        openTgButton.layer.cornerRadius = 12
        openTgButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        openTgButton.addTarget(self, action: #selector(handleOpenTelegram), for: .touchUpInside)

        recheckButton.setTitle("Kiểm tra lại", for: .normal)
        recheckButton.titleLabel?.font = .systemFont(ofSize: 15.5, weight: .semibold)
        recheckButton.setTitleColor(.white, for: .normal)
        recheckButton.backgroundColor = UIColor(red: 0.118, green: 0.161, blue: 0.231, alpha: 1)
        recheckButton.layer.cornerRadius = 12
        recheckButton.layer.borderWidth = 1
        recheckButton.layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
        recheckButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        recheckButton.addTarget(self, action: #selector(handleRecheckTapped), for: .touchUpInside)

        btnRow.addArrangedSubview(openTgButton)
        btnRow.addArrangedSubview(recheckButton)
        contentStack.addArrangedSubview(btnRow)

        // 6. Reboot recovery tip
        let tipCard = UIView()
        tipCard.backgroundColor = UIColor(white: 1, alpha: 0.04)
        tipCard.layer.cornerRadius = 12
        let tipLabel = UILabel()
        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        tipLabel.numberOfLines = 0
        tipLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        tipLabel.textColor = UIColor(white: 0.66, alpha: 1)
        tipLabel.text = "Sau khi khởi động lại máy: Chạy app Jailbreak để kích hoạt lại môi trường rootless, rồi mở TGKeepCam kiểm tra 2 dòng SpringBoard & mediaserverd chuyển xanh là sẵn sàng (không cần cài lại)."
        tipCard.addSubview(tipLabel)
        pinEdge(tipLabel, to: tipCard, inset: 12)
        contentStack.addArrangedSubview(tipCard)
    }

    private func styleCard(_ view: UIView) {
        view.backgroundColor = UIColor(red: 0.082, green: 0.110, blue: 0.173, alpha: 1) // #151C2C
        view.layer.cornerRadius = 16
        view.layer.borderWidth = 1
        view.layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
    }

    private func makeSeparator() -> UIView {
        let sep = UIView()
        sep.backgroundColor = UIColor(white: 1, alpha: 0.07)
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return sep
    }

    private func pinEdge(_ child: UIView, to parent: UIView, inset: CGFloat) {
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
        ])
    }

    private func startAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.refreshNow(userInitiated: false)
        }
    }

    @objc private func handleAppBecameActive() {
        TweakBridge.shared.syncEnabledStateToTweak()
        mainSwitch.isOn = TweakBridge.shared.isEnabled
        refreshNow(userInitiated: false)
    }

    @objc private func handleSwitchChanged() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        TweakBridge.shared.isEnabled = mainSwitch.isOn
        refreshNow(userInitiated: true)
    }

    @objc private func handleRecheckTapped() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        TweakBridge.shared.syncEnabledStateToTweak()
        refreshNow(userInitiated: true)
    }

    @objc private func handleOpenTelegram() {
        guard let url = URL(string: "tg://") else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok {
                let alert = UIAlertController(
                    title: "Không mở được Telegram",
                    message: "Kiểm tra lại xem app Telegram đã được cài trên máy chưa.",
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "Đóng", style: .default))
                self?.present(alert, animated: true)
            }
        }
    }

    private func refreshNow(userInitiated: Bool) {
        if isProbing && !userInitiated { return }
        isProbing = true
        if userInitiated {
            recheckButton.setTitle("Đang kiểm tra...", for: .normal)
            recheckButton.isEnabled = false
        }

        TweakBridge.shared.probeStatus { [weak self] snap in
            guard let self = self else { return }
            self.isProbing = false
            self.recheckButton.setTitle("Kiểm tra lại", for: .normal)
            self.recheckButton.isEnabled = true
            self.renderSnapshot(snap)
        }
    }

    private func renderSnapshot(_ s: TweakHealthSnapshot) {
        let green = UIColor(red: 0.063, green: 0.725, blue: 0.506, alpha: 1)
        let amber = UIColor(red: 0.961, green: 0.620, blue: 0.043, alpha: 1)
        let red = UIColor(red: 0.937, green: 0.267, blue: 0.267, alpha: 1)
        let neutral = UIColor(white: 0.55, alpha: 1)

        if s.isFullyArmed {
            bannerBadge.text = "● TRẠNG THÁI: SẴN SÀNG"
            bannerBadge.textColor = green
            bannerTitle.text = "Đã đủ quyền · Telegram giữ Video nền"
            bannerTitle.textColor = .white
            bannerDetail.text = "SpringBoard & mediaserverd đều đang hoạt động. Bạn có thể gọi Video Telegram rồi bấm khóa màn hình hoặc thoát ra Home bình thường."
            bannerCard.backgroundColor = UIColor(red: 0.045, green: 0.165, blue: 0.125, alpha: 1)
            bannerCard.layer.borderColor = green.withAlphaComponent(0.55).cgColor
        } else if s.isTweakLoaded && !s.isEnabled {
            bannerBadge.text = "● TRẠNG THÁI: ĐANG TẠM TẮT"
            bannerBadge.textColor = amber
            bannerTitle.text = "Tweak đã nạp nhưng công tắc đang TẮT"
            bannerTitle.textColor = .white
            bannerDetail.text = "Gạt công tắc phía dưới sang BẬT để giữ Video khi khóa màn hình Telegram."
            bannerCard.backgroundColor = UIColor(red: 0.180, green: 0.130, blue: 0.045, alpha: 1)
            bannerCard.layer.borderColor = amber.withAlphaComponent(0.55).cgColor
        } else {
            bannerBadge.text = "● TRẠNG THÁI: CHƯA SẴN SÀNG"
            bannerBadge.textColor = red
            bannerTitle.text = "Chưa nhận phản hồi Tweak nền"
            bannerTitle.textColor = .white
            bannerDetail.text = "Máy có thể vừa khởi động lại bị mất Jailbreak hoặc chưa Respring sau khi cài. Hãy bật lại Jailbreak rồi bấm Kiểm tra lại."
            bannerCard.backgroundColor = UIColor(red: 0.195, green: 0.065, blue: 0.075, alpha: 1)
            bannerCard.layer.borderColor = red.withAlphaComponent(0.55).cgColor
        }

        sbRow.configure(
            dotColor: s.sbAlive ? green : red,
            statusText: s.sbAlive ? "Đã nạp (PID \(s.sbPid))" : "Chưa nạp — kiểm tra Jailbreak"
        )

        if s.msAlive {
            let hitSuffix = s.msHits > 0 ? " · \(s.msHits) lượt giữ" : ""
            msRow.configure(dotColor: green, statusText: "Đã nạp (PID \(s.msPid)\(hitSuffix))")
        } else {
            msRow.configure(dotColor: red, statusText: "Chưa nạp — cần Jailbreak / Respring")
        }

        if !s.tgInstalled {
            tgRow.configure(dotColor: red, statusText: "Chưa phát hiện app Telegram")
        } else if s.tgAlive {
            tgRow.configure(dotColor: green, statusText: "Đã nạp vào Telegram (PID \(s.tgPid))")
        } else if s.isTweakLoaded {
            tgRow.configure(dotColor: amber, statusText: "Chờ mở Telegram (bấm Mở Telegram để nạp)")
        } else {
            tgRow.configure(dotColor: red, statusText: "Chưa sẵn sàng (thiếu Tweak nền)")
        }

        if s.tgVideoActive {
            let blk = s.blockedEvents > 0 ? " · chặn \(s.blockedEvents) gián đoạn" : ""
            callRow.configure(dotColor: green, statusText: "Đang giữ Video nền\(blk)")
        } else if s.tgAlive {
            callRow.configure(dotColor: neutral, statusText: "Đang chờ cuộc gọi Video")
        } else {
            callRow.configure(dotColor: neutral, statusText: "Chưa có cuộc gọi Video")
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        updatedAtLabel.text = "Cập nhật: \(fmt.string(from: s.checkedAt))"
    }
}

private final class DiagnosticRowView: UIView {
    private let dotView = UIView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()

    init(title: String) {
        super.init(frame: .zero)
        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.layer.cornerRadius = 5
        dotView.backgroundColor = UIColor(white: 0.5, alpha: 1)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .white

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        statusLabel.textColor = UIColor(white: 0.72, alpha: 1)
        statusLabel.numberOfLines = 0

        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(statusLabel)

        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 10),
            dotView.heightAnchor.constraint(equalToConstant: 10),
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor),
            dotView.topAnchor.constraint(equalTo: titleLabel.topAnchor, constant: 4),

            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor),

            statusLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            statusLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusLabel.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func configure(dotColor: UIColor, statusText: String) {
        dotView.backgroundColor = dotColor
        statusLabel.text = statusText
    }
}

private final class PaddedLabel: UILabel {
    private let insets = UIEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + insets.left + insets.right, height: s.height + insets.top + insets.bottom)
    }
}
