import SwiftUI
import UIKit

/// What karaoke's screen on the iPhone has for the TV.
@available(iOS 16.0, *)
struct KaraokeTVSheet: View {
    @ObservedObject private var tv = KaraokeTV.shared
    @Environment(\.dismiss) private var dismiss

    private static let step = 50, range = -1000...1000

    var body: some View {
        NavigationView {
            List {
                Section(footer: Text((KaraokeTV.isSupported ? "karaoke_tv_footer" : "karaoke_tv_needs_ios").localized)) {
                    SettingsToggle(title: "karaoke_tv_show".localized, icon: "tv", color: .blue, isOn: $tv.options.enabled)
                    if KaraokeTV.isSupported, tv.options.enabled {
                        HStack {
                            Text((tv.isShowing ? "karaoke_tv_showing" : "karaoke_tv_none").localized).foregroundColor(.secondary)
                            Spacer()
                            if tv.isShowing { Image(systemName: "checkmark.circle.fill").foregroundColor(EeveeTheme.accent).accessibilityHidden(true) }
                        }
                    }
                }
                .disabled(!KaraokeTV.isSupported)
                if KaraokeTV.isSupported, tv.options.enabled {
                    Section(footer: Text("karaoke_tv_canvas_footer".localized)) {
                        SettingsToggle(title: "karaoke_tv_canvas".localized, icon: "play.rectangle", color: .purple, isOn: $tv.options.canvas)
                    }
                    Section(footer: Text("karaoke_tv_delay_footer".localized)) {
                        Stepper(value: $tv.options.delay, in: Self.range, step: Self.step) {
                            HStack {
                                Text("karaoke_tv_delay".localized)
                                Spacer()
                                Text(delay).monospacedDigit().foregroundColor(.secondary)
                            }
                        }
                    }
                    Section(footer: Text("karaoke_tv_dark_footer".localized)) {
                        Button("karaoke_tv_dark".localized) {
                            dismiss()
                            KaraokeDarkScreen.show()
                        }
                        .disabled(!tv.isShowing)
                    }
                }
            }
            .eeveeSettingsStyle()
            .navigationTitle("karaoke_tv".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done".uiKitLocalized) { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .accentColor(EeveeTheme.accent)
        .preferredColorScheme(.dark)
    }

    private var delay: String {
        let value = tv.options.delay
        return "karaoke_tv_ms".localizeWithFormat(value > 0 ? "+\(value)" : value < 0 ? "−\(-value)" : "0")
    }
}

/// The iPhone's screen as good as off, without locking it, which may stop the TV: black at the lowest brightness, and
/// off when it lies on its face. Main thread.
@available(iOS 16.0, *)
final class KaraokeDarkScreen: UIViewController {
    private(set) static var isShown = false

    private let hint = UILabel()
    private var brightness: CGFloat = 0.5

    static func show() {
        // after the sheet it was asked from is gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard !isShown, let top = KaraokeOverlayPresenter.topVC() else { return }
            let screen = KaraokeDarkScreen()
            // under a full-screen one Spotify's pages would be taken down.
            screen.modalPresentationStyle = .overFullScreen
            screen.modalPresentationCapturesStatusBarAppearance = true
            screen.modalTransitionStyle = .crossDissolve
            top.present(screen, animated: true)
        }
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        hint.text = "karaoke_tv_dark_hint".localized
        hint.textColor = UIColor(white: 0.6, alpha: 1)
        hint.font = .preferredFont(forTextStyle: .headline)
        hint.numberOfLines = 0
        hint.textAlignment = .center
        hint.frame = view.bounds.insetBy(dx: 40, dy: 0)
        hint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(hint)
        let twice = UITapGestureRecognizer(target: self, action: #selector(close))
        twice.numberOfTapsRequired = 2
        view.addGestureRecognizer(twice)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tellHow)))
        view.isAccessibilityElement = true
        view.accessibilityTraits = .button
        view.accessibilityLabel = hint.text
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(light), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(darken), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Self.isShown = true
        KaraokeTV.shared.log("the iPhone's screen is dark")
        darken()
        tellHow()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        Self.isShown = false
        light()
        KaraokeTV.shared.log("the iPhone's screen is back")
    }

    // brightness is iOS's setting, which outlives this screen.
    @objc private func darken() {
        guard Self.isShown, !UIDevice.current.isProximityMonitoringEnabled else { return }
        UIDevice.current.isProximityMonitoringEnabled = true
        brightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0
    }

    @objc private func light() {
        guard UIDevice.current.isProximityMonitoringEnabled else { return }
        UIDevice.current.isProximityMonitoringEnabled = false
        UIScreen.main.brightness = brightness
    }

    @objc private func tellHow() {
        hint.layer.removeAllAnimations()
        hint.alpha = 1
        UIView.animate(withDuration: 0.6, delay: 2.5, options: .allowUserInteraction) { self.hint.alpha = 0.02 } completion: { if $0 { self.hint.alpha = 0 } }
    }

    @objc private func close() { dismiss(animated: true) }

    override func accessibilityActivate() -> Bool {
        close()
        return true
    }
}
