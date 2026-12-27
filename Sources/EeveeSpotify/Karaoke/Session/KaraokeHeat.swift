import EeveeSpotifyC
import UIKit

/// How hot iOS says the iPhone is, and the log of what each model adds to it. iOS tells apps neither a temperature nor
/// the Neural Engine's energy, so a model is known by the processor's energy, by the time it takes on either, and by
/// how iOS's levels move while it runs, all beside the same with no model at work. Main thread.
@available(iOS 16.0, *)
final class KaraokeHeat {
    static let noModel = "no model"

    private static let reportEvery = 15.0
    // shorter ones tell nothing, and are only counted into the totals.
    private static let shortestStretch = 10.0
    // Spotify's launch and karaoke's start are no measure of what no model takes, and neither is a short while.
    private static let settling = 20.0, shortestBase = 60.0

    private struct Reading {
        var at = CFAbsoluteTimeGetCurrent()
        var heat = EeveeKaraokeReadHeat()
        var modelSeconds = EeveeKaraokeReadFacts().modelSeconds
    }

    private struct Use {
        var seconds = 0.0, processorSeconds = 0.0, joules = 0.0, modelSeconds = 0.0
        var knowsJoules = true

        var watts: Double? { knowsJoules && seconds > 0 ? joules / seconds : nil }

        mutating func add(from: Reading, to: Reading) {
            seconds += to.at - from.at
            processorSeconds += to.heat.processorSeconds - from.heat.processorSeconds
            modelSeconds += to.modelSeconds - from.modelSeconds
            if from.heat.processorJoules < 0 || to.heat.processorJoules < 0 { knowsJoules = false }
            joules += to.heat.processorJoules - from.heat.processorJoules
        }

        func text(over base: Use? = nil) -> String {
            guard seconds > 0 else { return "nothing measured" }
            var text = String(format: "processor %.0f%% of a core, ", 100 * processorSeconds / seconds)
            text += watts.map { String(format: "%.2f W", $0) } ?? "power unknown"
            if let watts, let before = base?.watts { text += String(format: " (%+.2f W)", watts - before) }
            return text + String(format: ", model at work %.0f%% of the time", 100 * modelSeconds / seconds)
        }
    }

    /// Spotify's own work is far less when it is not on the screen, so a model is compared with none in the same place.
    private struct Work: Hashable {
        let model: String, place: String
        var text: String { model + place }
        var base: Work { Work(model: KaraokeHeat.noModel, place: place) }
    }

    private struct Stretch {
        let work: Work, since: Double, level: String, battery: String
        var use = Use()
    }

    private(set) var state = ProcessInfo.ThermalState.nominal
    private var plugged = UIDevice.BatteryState.unknown
    private var watchedBattery = false
    private var last = Reading()
    private var recent = Use()
    private var stretch: Stretch?
    private var toldLevel = ""
    // by what ran, since Spotify was launched, so that models tried one after another can be compared.
    private var totals: [Work: Use] = [:]
    private var beganAt = 0.0

    /// iOS slows the iPhone down.
    var isHot: Bool { state.rawValue >= ProcessInfo.ThermalState.serious.rawValue }
    /// iOS asks apps for as little work as they can do.
    var isTooHot: Bool { state == .critical }

    func begin() {
        watchedBattery = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        state = ProcessInfo.processInfo.thermalState
        plugged = UIDevice.current.batteryState
        last = Reading()
        beganAt = last.at
        recent = Use()
        log("karaoke begins at \(level), \(battery), \(conditions)")
    }

    func end() {
        measure()
        endStretch()
        log("karaoke ends at \(level), \(battery)")
        UIDevice.current.isBatteryMonitoringEnabled = watchedBattery
    }

    func update() {
        state = ProcessInfo.processInfo.thermalState
    }

    /// `model`: what runs from now on.
    func note(_ model: String) {
        let work = Work(model: model, place: place)
        let charge = UIDevice.current.batteryState
        let levelNow = level
        let moved = stretch != nil && levelNow != toldLevel
        let starts = stretch?.work != work
        guard starts || moved || charge != plugged || CFAbsoluteTimeGetCurrent() - last.at >= Self.reportEvery else { return }
        measure()
        if moved, let stretch { log("\(toldLevel) to \(levelNow) after \(Self.minutes(since: stretch.since)) of \(stretch.work.text)") }
        toldLevel = levelNow
        plugged = charge
        if let stretch, recent.seconds > 1 {
            log("\(stretch.work.text) for \(Self.minutes(since: stretch.since)), at \(levelNow); last \(Int(recent.seconds.rounded())) s: \(recent.text()); \(battery), \(conditions)")
        }
        recent = Use()
        if starts {
            endStretch()
            stretch = Stretch(work: work, since: last.at, level: levelNow, battery: battery)
        }
    }

    // MARK: - The log

    private func measure() {
        let now = Reading()
        recent.add(from: last, to: now)
        if let work = stretch?.work {
            stretch?.use.add(from: last, to: now)
            if work.model != Self.noModel || last.at - beganAt >= Self.settling { totals[work, default: Use()].add(from: last, to: now) }
        }
        last = now
    }

    private func endStretch() {
        guard let stretch else { return }
        self.stretch = nil
        guard stretch.use.seconds >= Self.shortestStretch else { return }
        log("\(stretch.work.text) ran \(Self.minutes(since: stretch.since)): \(stretch.use.text(over: base(of: stretch.work))); \(stretch.level) to \(level); \(stretch.battery) to \(battery)")
        let table = totals.filter { $0.value.seconds >= Self.shortestStretch }.sorted { $0.key.text < $1.key.text }
        guard table.count > 1 else { return }
        for (work, use) in table {
            log("since launch, \(work.text): \(String(format: "%.1f min", use.seconds / 60)), \(use.text(over: base(of: work)))")
        }
    }

    private func base(of work: Work) -> Use? {
        guard work.model != Self.noModel, let base = totals[work.base], base.seconds >= Self.shortestBase else { return nil }
        return base
    }

    // iOS locks the app's files away a few seconds after the iPhone is locked.
    private var place: String {
        let tv = KaraokeTV.shared.isShowing ? ", with a TV" : ""
        guard UIApplication.shared.applicationState == .background else { return tv }
        return (UIApplication.shared.isProtectedDataAvailable ? ", in the background" : ", locked") + tv
    }

    private func log(_ text: String) {
        eeveeLog("[EeveeSpotify][Karaoke][Heat] %@", text)
    }

    private static func minutes(since: Double) -> String {
        String(format: "%.1f min", (CFAbsoluteTimeGetCurrent() - since) / 60)
    }

    // iOS's four levels, and the finer one it keeps for itself.
    private var level: String {
        let finer = EeveeKaraokeReadHeat().pressure
        return state.name + (finer < 0 ? "" : " (\(finer))")
    }

    private var battery: String {
        let level = UIDevice.current.batteryLevel
        return "battery \(level < 0 ? "unknown" : String(format: "%.0f%%", level * 100)) \(UIDevice.current.batteryState.name)"
    }

    private var conditions: String {
        "low power mode \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off"), screen at \(Int(UIScreen.main.brightness * 100))%"
    }
}

private extension ProcessInfo.ThermalState {
    var name: String {
        switch self {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "level \(rawValue)"
        }
    }
}

private extension UIDevice.BatteryState {
    var name: String {
        switch self {
        case .charging: return "charging"
        case .full: return "full and plugged in"
        case .unplugged: return "not charging"
        default: return "charging unknown"
        }
    }
}
