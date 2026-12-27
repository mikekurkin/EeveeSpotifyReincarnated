import EeveeSpotifyC
import SwiftUI
import UIKit

enum KaraokeMode: String, CaseIterable, Identifiable {
    case original, karaoke, acapella

    var id: String { rawValue }
    var title: String { "karaoke_mode_\(rawValue)".localized }

    /// How loud the vocals are: 0 gone, 1 as the song has them, 2 alone.
    fileprivate var level: Float {
        switch self {
        case .original: return 1
        case .karaoke: return 0
        case .acapella: return 2
        }
    }
}

/// Karaoke from the moment its screen opens until it is ended: the mode, which carries over from song to song, the
/// pitch, which does not, and what takes the vocals out. Neither is stored, so a launch plays songs as they are.
/// Main thread.
@available(iOS 16.0, *)
final class KaraokeSession: ObservableObject {
    static let shared = KaraokeSession()
    static let pitchRange = -12...12

    enum Status: Equatable {
        case none
        case noSound, elsewhere, notSong, format, unsupported
        case tooHot, preparing, behind
        /// Another model stands in for the chosen one.
        case hot(KaraokeModel), gettingReady(KaraokeModel), switching(to: KaraokeModel, from: KaraokeModel), noMemory(KaraokeModel), failed(KaraokeModel), tooSlow(KaraokeModel)

        var text: String? {
            switch self {
            case .none: return nil
            case .noSound: return "karaoke_status_no_sound".localized
            case .elsewhere: return "karaoke_status_elsewhere".localized
            case .notSong: return "karaoke_status_not_song".localized
            case .format: return "karaoke_status_format".localized
            case .unsupported: return "karaoke_status_unsupported".localized
            case .tooHot: return "karaoke_status_too_hot".localized
            case .preparing: return "karaoke_status_preparing".localized
            case .behind: return "karaoke_status_behind".localized
            case .hot(.appleHigh), .hot(.appleStandard): return "karaoke_status_hot_apple".localized
            case .hot(let model): return "karaoke_status_hot".localizeWithFormat(model.title)
            case .gettingReady(let model): return "karaoke_status_getting_ready".localizeWithFormat(model.title)
            case .switching(let model, let old): return "karaoke_status_switching".localizeWithFormat(model.title, old.title)
            case .noMemory(let model): return "karaoke_status_no_memory".localizeWithFormat(model.title)
            case .failed(let model): return "karaoke_status_failed".localizeWithFormat(model.title)
            case .tooSlow(let model): return "karaoke_status_too_slow".localizeWithFormat(model.title)
            }
        }

        /// Something is on its way, with nothing for the user to do.
        var isWaiting: Bool {
            switch self {
            case .preparing, .gettingReady, .switching: return true
            default: return false
            }
        }
    }

    struct Track: Equatable {
        var uri: String
        var title: String
        var artist: String
    }

    @Published private(set) var isActive = false
    @Published private(set) var mode = KaraokeMode.original
    @Published private(set) var semitones = 0
    @Published private(set) var status = Status.none
    @Published private(set) var track: Track?
    @Published private(set) var isPaused = false
    /// Something Spotify's player reported can be played on.
    var hasPlayer: Bool { KaraokePlayer.player != nil }

    private static let every = 0.25

    private let loader = KaraokeModelLoader()
    private let heat = KaraokeHeat()
    private var timer: Timer?
    private var appleUnits: [KaraokeModel: EeveeKaraokeAppleUnit] = [:]
    // what runs now, and what fell behind since karaoke began or another model was chosen.
    private var running: KaraokeModel?
    private var separates = false
    private var slow: Set<KaraokeModel> = []
    // those of them that did while iOS slowed the iPhone down, which get another try once it cools.
    private var slowFromHeat: Set<KaraokeModel> = []
    // the chosen one's time was taken then, and is too long.
    private var loadedHot = false
    // iOS asked for less work, and the iPhone has not cooled since.
    private var easesOff = false
    private var chosen: KaraokeModel?
    // the pitch followed the speed before karaoke needed it not to.
    private var followedSpeed = false

    private init() {
        loader.changed = { [weak self] in self?.update() }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.loader.state != .idle else { return }
            self.loader.dropSpare()
            // in use, the fallback would take memory too; the song as it is does not.
            if !self.isActive || self.mode == .original {
                eeveeLog("[EeveeSpotify][Karaoke] memory warning: the model is let go")
                self.runNothing()
                self.loader.drop()
            }
        }
    }

    // MARK: - Asked for by the user

    /// The karaoke screen opened. Nothing is done to the sound until the mode or the pitch is changed.
    func begin() {
        guard !isActive else { return }
        isActive = true
        track = nil
        heat.begin()
        easesOff = heat.isTooHot
        timer = Timer(timeInterval: Self.every, repeats: true) { [weak self] _ in self?.update() }
        timer?.tolerance = Self.every / 5
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        eeveeLog("[EeveeSpotify][Karaoke] session begins, model %@", chosenModel.rawValue)
        update()
        // ahead of the first tap, so that it is quicker.
        let model = eased(chosenModel)
        if model.isDownloaded { loader.want(model) }
        KaraokeTV.shared.begin()
    }

    func end() {
        guard isActive else { return }
        eeveeLog("[EeveeSpotify][Karaoke] session ends")
        timer?.invalidate()
        timer = nil
        mode = .original
        runNothing()
        setSemitones(0)
        if followedSpeed {
            followedSpeed = false
            SpeedPitch.applyPitchFollowsSpeed(UserDefaults.speedPitchOptions.pitchFollowsSpeed)
        }
        slow = []
        slowFromHeat = []
        loadedHot = false
        easesOff = false
        status = .none
        loader.release()
        heat.end()
        KaraokeTV.shared.end()
        isActive = false
    }

    func setMode(_ mode: KaraokeMode) {
        guard isActive, mode != self.mode else { return }
        self.mode = mode
        eeveeLog("[EeveeSpotify][Karaoke] mode %@", mode.rawValue)
        update()
    }

    func setSemitones(_ value: Int) {
        let value = min(max(value, Self.pitchRange.lowerBound), Self.pitchRange.upperBound)
        // at a speed other than normal the pitch may follow it, which leaves none to set.
        if value != 0, SpeedPitch.speed != 1, EeveeSpeedPitchPitchFollowsSpeed() {
            followedSpeed = true
            SpeedPitch.applyPitchFollowsSpeed(false)
        }
        SpeedPitch.semitones = Double(value)
        if semitones != value { semitones = value }
    }

    func togglePause() {
        KaraokePlayer.setPaused(!isPaused)
    }

    // MARK: - What takes the vocals out

    /// The user's choice while it can run, else what comes with iOS.
    var chosenModel: KaraokeModel {
        guard let model = UserDefaults.karaokeSoundOptions.model, model.isAvailable, KaraokeModelStore.shared.isReady(model) else { return .builtIn }
        return model
    }

    /// The chosen one, or a lighter one while iOS asks for less work. What comes with iOS stays: another would have to
    /// be loaded first.
    private func eased(_ chosen: KaraokeModel) -> KaraokeModel {
        guard easesOff, chosen.isDownloaded else { return chosen }
        return KaraokeModel.light.isAvailable && KaraokeModelStore.shared.isReady(.light) ? .light : .builtIn
    }

    private func appleUnit(_ model: KaraokeModel) -> EeveeKaraokeAppleUnit? {
        guard model.isAvailable else { return nil }
        if let unit = appleUnits[model] { return unit }
        let unit = EeveeKaraokeAppleUnit(highQuality: model == .appleHigh)
        appleUnits[model] = unit
        return unit
    }

    /// The chosen one, or what stands in for it until it is there; nil when nothing can run.
    private func pick(_ chosen: KaraokeModel) -> (KaraokeModel, EeveeKaraokeSeparator)? {
        if chosen.isDownloaded {
            loader.want(chosen)
            if !slow.contains(chosen), loader.keepsUp, let separator = loader.separator { return (chosen, separator) }
            // the one before it is better than Apple's, unless that is what heats the iPhone.
            if !easesOff, let standIn = loader.standIn, !slow.contains(standIn.model) { return standIn }
        } else if !slow.contains(chosen), let unit = appleUnit(chosen) {
            return (chosen, unit)
        }
        for model in [KaraokeModel.appleHigh, .appleStandard] where !slow.contains(model) {
            if let unit = appleUnit(model) { return (model, unit) }
        }
        return nil
    }

    private func runNothing() {
        guard KaraokeFeature.engineUsed else { return }
        EeveeKaraokeSetLevel(1)
        EeveeKaraokeSetOn(false)
        EeveeKaraokeSetSeparator(nil)
        running = nil
        separates = false
    }

    // MARK: - Every quarter of a second

    private func update() {
        guard isActive else { return }
        heat.update()
        if heat.isTooHot { easesOff = true }
        if !heat.isHot { cooledDown() }
        followTrack()
        let paused = KaraokePlaybackTracker.shared.isPaused()
        if isPaused != paused { isPaused = paused }
        // the ⋯ menu's slider sets the same pitch.
        let pitch = Int(SpeedPitch.semitones.rounded())
        if semitones != pitch { semitones = pitch }

        let chosen = chosenModel
        if self.chosen != chosen {
            self.chosen = chosen
            slow = []
            slowFromHeat = []
        }
        let next = runSound(eased(chosen))
        if status != next {
            status = next
            if let text = next.text { eeveeLog("[EeveeSpotify][Karaoke] status: %@", text) }
        }
        heat.note(work)
    }

    /// What the heat log files the time under.
    private var work: String {
        var work = KaraokeHeat.noModel
        if isPaused {
            work = "paused"
        } else if separates, let running {
            work = running.rawValue
            if running.isDownloaded { work += loader.usesNeuralEngine(running) ? " on the Neural Engine" : " on the processor" }
        }
        if let model = loader.preparing { work += ", preparing \(model.rawValue)" }
        return work
    }

    private func cooledDown() {
        guard easesOff || !slowFromHeat.isEmpty || loadedHot else { return }
        easesOff = false
        slow.subtract(slowFromHeat)
        slowFromHeat = []
        loadedHot = false
        // its time was taken while the iPhone was slowed down: loaded again, it is taken anew.
        loader.dropSlow()
    }

    private func followTrack() {
        let tracker = KaraokePlaybackTracker.shared
        guard let uri = KaraokeFeature.heard()?.uri ?? tracker.currentURI() else { return }
        let info = tracker.info(ofURI: uri)
        let now = Track(uri: uri, title: info?.title ?? "", artist: info?.artist ?? "")
        guard now != track else { return }
        let another = track != nil && track?.uri != uri
        track = now
        guard another else { return }
        // the pitch was for the song before, and is heard until its last note.
        setSemitones(0)
        KaraokeLyricsStore.shared.notify()
    }

    private func runSound(_ chosen: KaraokeModel) -> Status {
        separates = false
        guard mode != .original else {
            guard KaraokeFeature.engineUsed else { return .none }
            // what is read ahead is kept, so that switching back takes a second and not four.
            EeveeKaraokeSetLevel(1)
            EeveeKaraokeSetHeld(true)
            return .none
        }
        guard EeveeKaraokeAvailable() else { return .noSound }
        let isSong = track.map { $0.uri.hasPrefix("spotify:track:") || $0.uri.hasPrefix("spotify:local:") } ?? true
        if KaraokeFeature.engineUsed, let running, EeveeKaraokeReadFacts().gaveUp {
            eeveeLog("[EeveeSpotify][Karaoke] %@ fell behind", running.rawValue)
            slow.insert(running)
            if heat.isHot { slowFromHeat.insert(running) }
            self.running = nil
        }
        let picked = pick(chosen)
        KaraokeFeature.engineUsed = true
        if let (model, separator) = picked {
            if running != model {
                eeveeLog("[EeveeSpotify][Karaoke] %@ takes the vocals out", model.rawValue)
                running = model
                EeveeKaraokeSetSeparator(separator)
            }
        } else if running == nil {
            // the engine gives a separator a fresh start only when it is another than before.
            EeveeKaraokeSetSeparator(nil)
        }
        // on the processor a model may lag a little until its faster copy is in.
        EeveeKaraokeHoldBudget(running?.isDownloaded == true && loader.preparing != nil)
        separates = picked != nil && isSong
        EeveeKaraokeSetHeld(!separates)
        EeveeKaraokeSetLevel(mode.level)
        EeveeKaraokeSetOn(true)

        let facts = EeveeKaraokeReadFacts()
        if facts.silentHere { return .elsewhere }
        if !isSong { return .notSong }
        if facts.formatRefused { return .format }
        guard let model = picked?.0 else { return slow.isEmpty ? .unsupported : slowFromHeat.isEmpty ? .behind : .tooHot }
        if !facts.mixing, !isPaused { return .preparing }
        guard model != chosen else { return chosen == chosenModel ? .none : .hot(model) }
        if slow.contains(chosen) { return slowFromHeat.contains(chosen) ? .hot(model) : .tooSlow(chosen) }
        switch loader.state {
        case .noMemory: return .noMemory(chosen)
        case .failed: return .failed(chosen)
        case .ready where loader.fast != .loading:
            loadedHot = heat.isHot
            return heat.isHot ? .hot(model) : .tooSlow(chosen)
        default: return model.isDownloaded ? .switching(to: chosen, from: model) : .gettingReady(chosen)
        }
    }
}
