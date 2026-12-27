import AVFoundation
import SwiftUI
import UIKit

struct KaraokeTVOptions: Codable, Equatable {
    var enabled = true
    /// In place of the cover.
    var canvas = true
    /// How much later the lyrics come, in milliseconds: a TV can be behind with its picture or with its sound.
    var delay = 0
}

extension UserDefaults {
    @UserDefault(key: "eeveeKaraokeTVOptions", defaultValue: KaraokeTVOptions())
    static var karaokeTVOptions
}

/// Karaoke's own picture on a TV or a Mac, over AirPlay's screen mirroring or a cable, while the iPhone shows anything
/// else. iOS 27 gives it a screen of its own when a view controller has registered for one, and only while that is
/// visible: Spotify's are covered by its player and by karaoke's screen, so it is one in a window nothing covers.
/// The calls go by name, as the SDK this is built with does not have them. Main thread.
@available(iOS 16.0, *)
final class KaraokeTV: ObservableObject {
    static let shared = KaraokeTV()

    /// There is a TV to show it on.
    @Published private(set) var isConnected = false
    @Published private(set) var isShowing = false
    @Published var options = UserDefaults.karaokeTVOptions {
        didSet {
            guard options != oldValue else { return }
            UserDefaults.karaokeTVOptions = options
            if options.enabled != oldValue.enabled { enable() }
            if options.canvas != oldValue.canvas { KaraokeTVArt.shared.again() }
            if options.delay != oldValue.delay { log("lyrics \(options.delay) ms later") }
        }
    }

    private static let make = NSSelectorFromString("externalNonInteractiveSceneAccessoryWithConfiguration:")
    private static let register = NSSelectorFromString("registerSceneAccessory:")
    private static let unregister = NSSelectorFromString("unregisterSceneAccessory:")
    private static var accessory: AnyObject? { NSClassFromString("UISceneAccessory") }

    static var isSupported: Bool {
        accessory?.responds(to: make) == true && UIViewController.instancesRespond(to: register)
    }

    private var anchor: UIWindow?
    private var registration: NSObject?
    private var timer: Timer?
    private var state = "", ticks = 0
    /// How often the picture was drawn, for the log.
    var draws = 0

    func log(_ text: String) { eeveeLog("[EeveeSpotify][Karaoke][TV] %@", text) }

    // MARK: - With karaoke

    func begin() {
        guard registration == nil else { return }
        guard Self.isSupported, let scene = WindowHelper.shared.window.windowScene else {
            log("needs iOS 27")
            return
        }
        let host = KaraokeTVAnchor()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        window.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        anchor = window

        let configuration = UISceneConfiguration(name: nil, sessionRole: .windowExternalDisplayNonInteractive)
        configuration.delegateClass = KaraokeTVSceneDelegate.self
        guard let accessory = Self.accessory?.perform(Self.make, with: configuration)?.takeUnretainedValue(),
              let registration = host.perform(Self.register, with: accessory)?.takeUnretainedValue() as? NSObject else {
            log("iOS did not take the registration")
            end()
            return
        }
        self.registration = registration
        enable()
        timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.look() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        log("ready for a TV, \(options.enabled ? "on" : "off")")
        look()
    }

    func end() {
        timer?.invalidate()
        timer = nil
        if let registration { anchor?.rootViewController?.perform(Self.unregister, with: registration) }
        registration = nil
        anchor?.isHidden = true
        anchor = nil
        isConnected = false
    }

    private func enable() {
        registration?.setValue(options.enabled, forKey: "enabled")
    }

    private func look() {
        let connected = registration?.value(forKey: "available") as? Bool ?? false
        if isConnected != connected {
            isConnected = connected
            log(connected ? "a TV is there" : "no TV")
        }
        // iOS would lock the iPhone, and may then stop the picture.
        if isShowing { KaraokeAwake.hold(for: .tv) }
        KaraokeTVArt.shared.look()
        note()
    }

    // MARK: - The picture

    func shows(_ scene: UIWindowScene) {
        isShowing = true
        let size = scene.screen.bounds.size
        log("shows on \(Int(size.width))×\(Int(size.height)) points at \(scene.screen.scale), up to \(scene.screen.maximumFramesPerSecond) Hz, sound \(Self.route)")
        look()
    }

    func isGone() {
        isShowing = false
        KaraokeAwake.release(.tv)
        log("gone")
    }

    private static var route: String {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
        return String(format: "to %@, %.0f ms late", outputs, session.outputLatency * 1000)
    }

    // whether the picture goes on while the iPhone is locked or shows something else is only known from trying.
    private func note() {
        guard isShowing else { return }
        let app = UIApplication.shared
        let screen = UIApplication.shared.connectedScenes.first { $0.session.role == .windowExternalDisplayNonInteractive }
        let now = "Spotify \(Self.name(app.applicationState)), the TV's scene \(screen.map { Self.name($0.activationState) } ?? "none"), "
            + "iPhone \(app.isProtectedDataAvailable ? "unlocked" : "locked")\(KaraokeDarkScreen.isShown ? " and dark" : "")"
        ticks += 1
        guard now != state || ticks >= 30 else { return }
        log("\(now); drawn \(draws) times in \(ticks) s, sound \(Self.route)")
        state = now
        ticks = 0
        draws = 0
    }

    private static func name(_ state: UIApplication.State) -> String {
        switch state {
        case .active: return "active"
        case .inactive: return "inactive"
        default: return "in the background"
        }
    }

    private static func name(_ state: UIScene.ActivationState) -> String {
        switch state {
        case .foregroundActive: return "active"
        case .foregroundInactive: return "inactive"
        case .background: return "in the background"
        default: return "unattached"
        }
    }
}

/// Has nothing to show, and nothing to say about how Spotify's screen is.
private final class KaraokeTVAnchor: UIViewController {
    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        WindowHelper.shared.rootViewController.supportedInterfaceOrientations
    }
}

@available(iOS 16.0, *)
@objc(EeveeKaraokeTVSceneDelegate)
final class KaraokeTVSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: KaraokeTVView())
        host.view.backgroundColor = .black
        window.rootViewController = host
        window.overrideUserInterfaceStyle = .dark
        // not the key window, which is the iPhone's for its keyboard.
        window.isHidden = false
        self.window = window
        KaraokeTV.shared.shows(scene)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window?.isHidden = true
        window = nil
        KaraokeTV.shared.isGone()
    }

    func sceneDidBecomeActive(_ scene: UIScene) { KaraokeTV.shared.log("scene is active") }
    func sceneWillResignActive(_ scene: UIScene) { KaraokeTV.shared.log("scene is no longer active") }
    func sceneWillEnterForeground(_ scene: UIScene) { KaraokeTV.shared.log("scene comes to the foreground") }
    func sceneDidEnterBackground(_ scene: UIScene) { KaraokeTV.shared.log("scene goes to the background") }
}
