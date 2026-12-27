import UIKit

struct KaraokeButtonPlace: Codable, Equatable {
    var onRight = true
    /// Of the button's middle, as a part of the screen's height. The middle is above the keyboard too.
    var height = 0.5
}

extension UserDefaults {
    @UserDefault(key: "karaokeButtonPlace", defaultValue: KaraokeButtonPlace())
    static var karaokeButtonPlace
}

/// The way back to karaoke's screen from anywhere in Spotify: a round button at the screen's edge that can be dragged
/// along it or to the other one. It is a view of Spotify's own window, kept in front of its pages and sheets: in a
/// window of its own, taps were seen to go through to Spotify. It hides while the player shows its Karaoke button.
@available(iOS 16.0, *)
final class KaraokeReturnButton: UIView {
    static let shared = KaraokeReturnButton()

    // the circle, and how far around it touches still count.
    private static let circle: CGFloat = 60, reach: CGFloat = 8
    private static let side = circle + 2 * reach
    // a finger that moves less than this has tapped.
    private static let slack: CGFloat = 16
    // Spotify's tab bar and now playing bar, for when the latter is not found.
    private static let bars: CGFloat = 140

    private let icon = UIImageView(image: UIImage(systemName: "music.mic", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold)))
    private var timer: Timer?
    private var isHeld = false, isDragged = false
    private var start = CGPoint.zero, grip = CGPoint.zero

    private init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        overrideUserInterfaceStyle = .dark
        let back: UIView
        if KaraokeGlass.isEnabled {
            back = KaraokeGlass.capsule()
        } else {
            back = UIView()
            back.backgroundColor = UIColor(white: 0.16, alpha: 1)
            back.layer.cornerRadius = Self.circle / 2
            back.layer.borderWidth = 1
            back.layer.borderColor = UIColor.white.withAlphaComponent(0.15).cgColor
        }
        back.isUserInteractionEnabled = false
        back.frame = bounds.insetBy(dx: Self.reach, dy: Self.reach)
        icon.contentMode = .center
        icon.frame = bounds
        addSubview(back)
        addSubview(icon)
        // One recognizer for taps and drags: two would take touches from each other.
        let touch = UILongPressGestureRecognizer(target: self, action: #selector(touched(_:)))
        touch.minimumPressDuration = 0
        addGestureRecognizer(touch)

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "karaoke_return".localized
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "karaoke_end".localized) { [weak self] _ in
            KaraokeSession.shared.end()
            self?.hide()
            return true
        }]
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        guard superview == nil else { return }
        let window = WindowHelper.shared.window
        isHeld = false
        transform = .identity
        window.addSubview(self)
        layout()
        eeveeLog("[EeveeSpotify][Karaoke] button at %@, Spotify's bar %@", NSCoder.string(for: frame),
                 KaraokeGestureTrigger.shared.barFrame(in: window).map(NSCoder.string(for:)) ?? "not found")
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
        // Spotify opens pages over it, its bar comes and goes, and so does the player.
        timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in self?.layout() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        removeFromSuperview()
    }

    private func layout() {
        guard let window = superview, UIApplication.shared.applicationState != .background else { return }
        // the player has its own way in.
        let covered = KaraokeFooterButton.isOnScreen
        if isHidden != covered { isHidden = covered }
        if window.subviews.last !== self { window.bringSubviewToFront(self) }
        let mode = KaraokeSession.shared.mode
        icon.tintColor = mode == .original ? .white : Theme.color(Theme.accentOrGreen(UserDefaults.accentRGB))
        accessibilityValue = mode.title
        guard !isHeld else { return }
        let spot = spot(in: window)
        if center != spot { center = spot }
    }

    private func spot(in window: UIView) -> CGPoint {
        let place = UserDefaults.karaokeButtonPlace, half = Self.side / 2
        let area = window.bounds.inset(by: window.safeAreaInsets)
        var bottom = KaraokeGestureTrigger.shared.barFrame(in: window)?.minY ?? area.maxY - Self.bars
        let keyboard = window.keyboardLayoutGuide.layoutFrame.minY
        if keyboard > area.midY { bottom = min(bottom, keyboard) }
        return CGPoint(x: place.onRight ? area.maxX - half : area.minX + half,
                       y: max(area.minY + half, min(window.bounds.height * place.height, bottom - half)))
    }

    @objc private func touched(_ touch: UIGestureRecognizer) {
        guard let window = superview else { return }
        let at = touch.location(in: window)
        switch touch.state {
        case .began:
            isHeld = true
            isDragged = false
            start = at
            press(true)
        case .changed:
            if !isDragged, hypot(at.x - start.x, at.y - start.y) > Self.slack {
                isDragged = true
                grip = CGPoint(x: at.x - center.x, y: at.y - center.y)
            }
            if isDragged { center = CGPoint(x: at.x - grip.x, y: at.y - grip.y) }
        case .ended where !isDragged:
            isHeld = false
            press(false)
            eeveeLog("[EeveeSpotify][Karaoke] button tapped at %@", NSCoder.string(for: at))
            open()
        default:
            isHeld = false
            press(false)
            if isDragged {
                UserDefaults.karaokeButtonPlace = KaraokeButtonPlace(onRight: center.x > window.bounds.midX, height: center.y / window.bounds.height)
            }
            eeveeLog("[EeveeSpotify][Karaoke] button %@ at %@", isDragged ? "dropped" : "lost its touch", NSCoder.string(for: at))
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.center = self.spot(in: window)
            }
        }
    }

    private func press(_ down: Bool) {
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = down && !UIAccessibility.isReduceMotionEnabled ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
            self.alpha = down ? 0.8 : 1
        }
    }

    private func open() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        KaraokeOverlayPresenter.present()
    }

    override func accessibilityActivate() -> Bool {
        open()
        return true
    }
}
