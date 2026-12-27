import SwiftUI
import UIKit

/// The way back to the karaoke screen from anywhere in Spotify: a small window of its own over Spotify's, so that no
/// page or sheet covers it. It can be dragged out of the way, and hides while the player shows its Karaoke button.
@available(iOS 16.0, *)
final class KaraokePill {
    static let shared = KaraokePill()

    private final class PillWindow: UIWindow {
        // Spotify's window stays the one that gets the keyboard and that sheets are presented on.
        override var canBecomeKey: Bool { false }
    }

    private static let height: CGFloat = 48, margin: CGFloat = 12
    // above Spotify's tab bar and now playing bar.
    private static let bars: CGFloat = 132

    private var window: PillWindow?
    private var timer: Timer?
    private var dragged = false

    func show() {
        guard window == nil, let scene = WindowHelper.shared.window.windowScene else { return }
        let host = UIHostingController(rootView: KaraokePillView(open: { KaraokeOverlayPresenter.present() }, end: { [weak self] in
            KaraokeSession.shared.end()
            self?.hide()
        }))
        host.view.backgroundColor = .clear
        host.overrideUserInterfaceStyle = .dark
        let window = PillWindow(windowScene: scene)
        window.backgroundColor = .clear
        window.windowLevel = .normal + 1
        window.rootViewController = host
        window.frame = CGRect(origin: .zero, size: CGSize(width: 200, height: Self.height))
        window.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        self.window = window
        dragged = false
        window.isHidden = false
        layout()
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
        // its title changes with the mode, and the player opens and closes.
        timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in self?.layout() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        window?.isHidden = true
        window = nil
    }

    private func layout() {
        guard let window, let host = window.rootViewController as? UIHostingController<KaraokePillView> else { return }
        // the player has its own way in.
        let covered = KaraokeFooterButton.isOnScreen
        if window.isHidden != covered { window.isHidden = covered }
        let area = safeArea
        let fitting = host.sizeThatFits(in: CGSize(width: area.width - 2 * Self.margin, height: Self.height))
        let size = CGSize(width: ceil(fitting.width), height: Self.height)
        guard !dragged else {
            // kept where it was put, with its nearer edge in place.
            if abs(window.frame.width - size.width) > 0.5 {
                let right = window.frame.midX > area.midX
                window.frame = CGRect(x: right ? window.frame.maxX - size.width : window.frame.minX, y: window.frame.minY, width: size.width, height: size.height)
            }
            return
        }
        let frame = CGRect(x: area.maxX - Self.margin - size.width, y: area.maxY - Self.bars - size.height, width: size.width, height: size.height)
        if window.frame != frame { window.frame = frame }
    }

    private var safeArea: CGRect {
        let spotify = WindowHelper.shared.window
        return spotify.bounds.inset(by: spotify.safeAreaInsets)
    }

    @objc private func drag(_ pan: UIPanGestureRecognizer) {
        guard let window else { return }
        dragged = true
        let moved = pan.translation(in: window)
        pan.setTranslation(.zero, in: window)
        window.center = CGPoint(x: window.center.x + moved.x, y: window.center.y + moved.y)
        guard pan.state == .ended || pan.state == .cancelled else { return }
        let area = safeArea.insetBy(dx: Self.margin, dy: Self.margin)
        var frame = window.frame
        frame.origin.x = frame.midX > area.midX ? area.maxX - frame.width : area.minX
        frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            window.frame = frame
        }
    }
}

@available(iOS 16.0, *)
struct KaraokePillView: View {
    let open: () -> Void
    let end: () -> Void
    @ObservedObject private var session = KaraokeSession.shared

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 8) {
                    Image(systemName: "music.mic")
                    Text(session.mode == .original ? KaraokeMode.karaoke.title : session.mode.title)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                }
                .font(.subheadline)
                .foregroundColor(.white)
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("karaoke_return".localized)
            .accessibilityValue(session.mode.title)
            Button(action: end) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("karaoke_end".localized)
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .background(background)
        .fixedSize()
    }

    @ViewBuilder private var background: some View {
        if KaraokeGlass.isEnabled {
            KaraokeGlassCapsule()
        } else {
            Capsule().fill(Color(white: 0.16)).overlay(Capsule().strokeBorder(Color.white.opacity(0.15)))
        }
    }
}
