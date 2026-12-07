import UIKit

final class ScreenLockOverlayView: UIView {
    var onUnlockRequested: (() -> Void)?

    private let cornerZone = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true

        // Absorb all single/accidental touches across the entire screen
        cornerZone.backgroundColor = .clear
        cornerZone.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cornerZone)

        NSLayoutConstraint.activate([
            cornerZone.trailingAnchor.constraint(equalTo: trailingAnchor),
            cornerZone.bottomAnchor.constraint(equalTo: bottomAnchor),
            cornerZone.widthAnchor.constraint(equalToConstant: 110),
            cornerZone.heightAnchor.constraint(equalToConstant: 110)
        ])

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleCornerLongPress(_:)))
        longPress.minimumPressDuration = 3.0
        longPress.allowableMovement = 30
        cornerZone.addGestureRecognizer(longPress)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleCornerLongPress(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began {
            let gen = UIImpactFeedbackGenerator(style: .heavy)
            gen.impactOccurred()
            onUnlockRequested?()
        }
    }
}
