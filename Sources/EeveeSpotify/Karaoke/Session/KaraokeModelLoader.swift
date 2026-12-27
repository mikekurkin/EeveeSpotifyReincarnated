import CoreML
import EeveeSpotifyC
import Foundation

/// Has the chosen voice model in memory while karaoke wants it: a copy on the processor, which is there in seconds, then
/// one on the Neural Engine, which is faster and cooler but takes up to a minute to prepare after each install. The ones
/// chosen before it stay too while there is memory for them, so that going back to one takes no time.
/// Main thread.
@available(iOS 16.0, *)
final class KaraokeModelLoader {
    enum State: Equatable {
        case idle, loading, ready, noMemory
        case failed(String)
    }

    private final class Slot {
        let model: KaraokeModel
        let url: URL
        var state = State.loading
        var separator: EeveeKaraokeSeparator?
        /// The Neural Engine's copy: idle until it is asked for, and for a model that cannot have one.
        var fast = State.idle
        var windowSeconds = Double.infinity

        init(_ model: KaraokeModel, _ url: URL) {
            self.model = model
            self.url = url
        }

        var voiceModel: EeveeKaraokeVoiceModel? { separator as? EeveeKaraokeVoiceModel }
        var usesNeuralEngine: Bool { fast == .ready && voiceModel?.fastFailed == false }
        var keepsUp: Bool { separator != nil && (windowSeconds < KaraokeModelLoader.longestWindow || usesNeuralEngine) }
    }

    // the one used last comes last.
    private var slots: [Slot] = []
    private var current: Slot?
    var model: KaraokeModel? { current?.model }
    var state: State { current?.state ?? .idle }
    var separator: EeveeKaraokeSeparator? { current?.separator }
    var fast: State { current?.fast ?? .idle }
    var changed: () -> Void = {}

    // a window is due every 1.75 s; one that takes longer than this on the processor leaves gaps.
    private static let longestWindow = 1.3
    private static let cpuDeadline = 120.0, neuralDeadline = 600.0, keepSeconds = 60.0
    // what iOS has to leave Spotify for a model that is not in use to stay.
    private static let spareRoom: UInt64 = 600_000_000

    private var keepToken = 0
    // Core ML cannot stop a load, so the next waits for it; one past its deadline is left behind on its queue.
    private var queues = [false: makeQueue(), true: makeQueue()]

    private static func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "com.eevee.karaoke.load", qos: .userInitiated)
    }

    /// Fast enough to be heard without gaps.
    var keepsUp: Bool { current?.keepsUp ?? false }
    var usesNeuralEngine: Bool { current?.usesNeuralEngine ?? false }
    var isPreparing: Bool { state == .loading || fast == .loading }
    /// Any that is being prepared, the wanted one or one before it whose load goes on.
    var preparing: KaraokeModel? { slots.last { $0.state == .loading || $0.fast == .loading }?.model }

    /// The last one used before the wanted one, for until that is ready.
    var standIn: (model: KaraokeModel, separator: EeveeKaraokeSeparator)? {
        guard isPreparing, let slot = slots.last(where: { $0 !== current && $0.keepsUp }), let separator = slot.separator else { return nil }
        return (slot.model, separator)
    }

    func usesNeuralEngine(_ model: KaraokeModel) -> Bool { slots.contains { $0.model == model && $0.usesNeuralEngine } }

    func want(_ model: KaraokeModel) {
        keepToken += 1
        if current?.model == model { return }
        if let index = slots.firstIndex(where: { $0.model == model }) {
            let slot = slots.remove(at: index)
            if slot.state == .loading || slot.state == .ready {
                slots.append(slot)
                current = slot
                if slot.state == .ready {
                    eeveeLog("[EeveeSpotify][Karaoke] %@ is still loaded", model.rawValue)
                    if slot.fast != .ready, slot.fast != .loading { loadFast(slot) }
                }
                changed()
                return
            }
        }
        current = nil
        guard let url = KaraokeModelStore.shared.url(of: model) else { return }
        let slot = Slot(model, url)
        slots.append(slot)
        current = slot
        loadFirst(slot)
        changed()
    }

    /// Karaoke is over: kept a while, in case it starts again.
    func release() {
        keepToken += 1
        let token = keepToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepSeconds) { [weak self] in
            if self?.keepToken == token { self?.drop() }
        }
    }

    func drop() {
        current = nil
        slots = []
    }

    /// Lets go of all but the wanted one; false when there was none.
    @discardableResult func dropSpare() -> Bool {
        let spare = slots.filter { $0 !== current }
        guard !spare.isEmpty else { return false }
        eeveeLog("[EeveeSpotify][Karaoke] let go for its memory: %@", spare.map(\.model.rawValue).joined(separator: ", "))
        slots.removeAll { $0 !== current }
        return true
    }

    /// Times taken while the iPhone was slowed down do not count: the models they rule out are loaded anew when wanted.
    func dropSlow() {
        slots.removeAll { $0.state == .ready && $0.fast != .loading && !$0.keepsUp }
        if let current, !isKept(current) { self.current = nil }
    }

    private func isKept(_ slot: Slot) -> Bool { slots.contains { $0 === slot } }

    private static func hasRoom(_ room: UInt64) -> Bool {
        let left = EeveeKaraokeMemoryLeft()
        return left == 0 || left >= room
    }

    // whether there is room for one of its copies. the others make way first, and what plays lets go of theirs only at
    // the session's next look, so then it is asked `again`.
    private func makesRoom(_ room: UInt64, for slot: Slot, again: @escaping () -> Void) -> Bool? {
        if Self.hasRoom(room) { return true }
        guard slot === current, dropSpare() else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if self?.isKept(slot) == true { again() }
        }
        return nil
    }

    private func loadFirst(_ slot: Slot) {
        guard let room = makesRoom(slot.model.firstRoom, for: slot, again: { [weak self] in self?.loadFirst(slot) }) else { return }
        guard room else {
            slot.state = .noMemory
            eeveeLog("[EeveeSpotify][Karaoke] %@ is not loaded: %.2f GB left to Spotify", slot.model.rawValue, Double(EeveeKaraokeMemoryLeft()) / 1e9)
            changed()
            return
        }
        load(slot, neural: false, deadline: Self.cpuDeadline) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let (loaded, seconds)):
                slot.separator = slot.model == .htdemucs ? EeveeKaraokeHTDemucs(model: loaded) : EeveeKaraokeVoiceModel(model: loaded)
                slot.windowSeconds = seconds
                slot.state = slot.separator == nil ? .failed("karaoke_model_unknown".localized) : .ready
                if slot.separator != nil { self.loadFast(slot) }
            case .failure(let error):
                slot.state = .failed(error.localizedDescription)
            }
            self.changed()
        }
    }

    private func loadFast(_ slot: Slot) {
        guard slot.model.hasNeuralCopy else { return }
        slot.fast = .loading
        guard let room = makesRoom(slot.model.neuralRoom, for: slot, again: { [weak self] in self?.loadFast(slot) }) else { return }
        guard room else {
            slot.fast = .noMemory
            return
        }
        load(slot, neural: true, deadline: Self.neuralDeadline) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let (loaded, _)):
                slot.voiceModel?.setFastModel(loaded)
                slot.fast = .ready
            case .failure(let error):
                slot.fast = .failed(error.localizedDescription)
            }
            if !Self.hasRoom(Self.spareRoom) { self.dropSpare() }
            self.changed()
        }
    }

    // false when it was let go of, or another was chosen, before its turn came: loads take long and do not stop.
    private func takesTurn(_ slot: Slot, neural: Bool) -> Bool {
        guard isKept(slot) else { return false }
        if slot === current { return true }
        if neural { slot.fast = .idle } else { slots.removeAll { $0 === slot } }
        return false
    }

    private struct TooSlow: LocalizedError {
        var errorDescription: String? { "karaoke_model_too_slow".localized }
    }

    // loads and warms a copy; `done` gets it with the seconds one window takes, unless it was let go meanwhile.
    private func load(_ slot: Slot, neural: Bool, deadline: Double, done: @escaping (Result<(MLModel, Double), Error>) -> Void) {
        let model = slot.model, url = slot.url
        let name = neural ? "Neural Engine" : "processor"
        var over = false
        queues[neural]?.async { [weak self] in
            let goesOn = DispatchQueue.main.sync { () -> Bool in
                guard !over else { return false }
                if self?.takesTurn(slot, neural: neural) == true { return true }
                over = true
                return false
            }
            guard goesOn else { return }
            let result = Result<(MLModel, Double), Error> {
                let configuration = MLModelConfiguration()
                configuration.computeUnits = neural ? .cpuAndNeuralEngine : .cpuOnly
                let began = CFAbsoluteTimeGetCurrent()
                let loaded = try MLModel(contentsOf: url, configuration: configuration)
                let warmUp = model == .htdemucs ? EeveeKaraokeHTDemucs.warmUp : EeveeKaraokeVoiceModel.warmUp
                // the first prediction also allocates; the second takes what every window will.
                try warmUp(loaded)
                let warm = CFAbsoluteTimeGetCurrent()
                try warmUp(loaded)
                let window = CFAbsoluteTimeGetCurrent() - warm
                eeveeLog("[EeveeSpotify][Karaoke] %@ on the %@: ready in %.1f s, %.0f ms a window", url.lastPathComponent, name, warm - began, window * 1000)
                return (loaded, window)
            }
            if case .failure(let error) = result {
                eeveeLog("[EeveeSpotify][Karaoke] %@ on the %@ failed: %@", url.lastPathComponent, name, error.localizedDescription)
            }
            DispatchQueue.main.async {
                guard let self, self.isKept(slot), !over else { return }
                over = true
                done(result)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in
            guard let self, self.isKept(slot), !over else { return }
            over = true
            self.queues[neural] = Self.makeQueue()
            eeveeLog("[EeveeSpotify][Karaoke] %@ on the %@: given up after %.0f s", url.lastPathComponent, name, deadline)
            done(.failure(TooSlow()))
        }
    }
}
