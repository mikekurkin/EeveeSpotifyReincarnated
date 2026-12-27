import CoreML
import EeveeSpotifyC
import Foundation

/// Has the chosen voice model in memory while karaoke wants it: a copy on the processor, which is there in seconds, then
/// one on the Neural Engine, which is faster and cooler but takes up to a minute to prepare after each install.
/// Main thread.
@available(iOS 16.0, *)
final class KaraokeModelLoader {
    enum State: Equatable {
        case idle, loading, ready, noMemory
        case failed(String)
    }

    private(set) var model: KaraokeModel?
    private(set) var state = State.idle
    private(set) var separator: EeveeKaraokeSeparator?
    private var voiceModel: EeveeKaraokeVoiceModel? { separator as? EeveeKaraokeVoiceModel }
    /// The Neural Engine's copy: idle until it is asked for, and for a model that cannot have one.
    private(set) var fast = State.idle
    var changed: () -> Void = {}

    // a window is due every 1.75 s; one that takes longer than this on the processor leaves gaps.
    private static let longestWindow = 1.3
    private static let cpuDeadline = 120.0, neuralDeadline = 600.0, keepSeconds = 60.0

    private var windowSeconds = Double.infinity
    private var generation = 0
    private var keepToken = 0
    // Core ML cannot stop a load, so the next waits for it; one past its deadline is left behind on its queue.
    private var queues = [false: makeQueue(), true: makeQueue()]

    private static func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "com.eevee.karaoke.load", qos: .userInitiated)
    }

    /// Fast enough to be heard without gaps.
    var keepsUp: Bool {
        separator != nil && (windowSeconds < Self.longestWindow || usesNeuralEngine)
    }
    var usesNeuralEngine: Bool { fast == .ready && voiceModel?.fastFailed == false }
    var isPreparing: Bool { state == .loading || fast == .loading }

    func want(_ model: KaraokeModel) {
        keepToken += 1
        if self.model == model, state != .idle { return }
        drop()
        guard let url = KaraokeModelStore.shared.url(of: model) else { return }
        self.model = model
        guard Self.hasRoom(model.firstRoom) else {
            state = .noMemory
            eeveeLog("[EeveeSpotify][Karaoke] %@ is not loaded: %.2f GB left to Spotify", model.rawValue, Double(EeveeKaraokeMemoryLeft()) / 1e9)
            changed()
            return
        }
        state = .loading
        load(model, url, neural: false, deadline: Self.cpuDeadline) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let (loaded, seconds)):
                self.separator = model == .htdemucs ? EeveeKaraokeHTDemucs(model: loaded) : EeveeKaraokeVoiceModel(model: loaded)
                self.windowSeconds = seconds
                self.state = self.separator == nil ? .failed("karaoke_model_unknown".localized) : .ready
                if self.separator != nil, model.hasNeuralCopy { self.loadFast(url, model) }
            case .failure(let error):
                self.state = .failed(error.localizedDescription)
            }
            self.changed()
        }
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
        generation += 1
        model = nil
        separator = nil
        state = .idle
        fast = .idle
        windowSeconds = .infinity
    }

    private static func hasRoom(_ room: UInt64) -> Bool {
        let left = EeveeKaraokeMemoryLeft()
        return left == 0 || left >= room
    }

    private func loadFast(_ url: URL, _ model: KaraokeModel) {
        guard Self.hasRoom(model.neuralRoom) else {
            fast = .noMemory
            return
        }
        fast = .loading
        load(model, url, neural: true, deadline: Self.neuralDeadline) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let (loaded, _)):
                self.voiceModel?.setFastModel(loaded)
                self.fast = .ready
            case .failure(let error):
                self.fast = .failed(error.localizedDescription)
            }
            self.changed()
        }
    }

    private struct TooSlow: LocalizedError {
        var errorDescription: String? { "karaoke_model_too_slow".localized }
    }

    // loads and warms a copy; `done` gets it with the seconds one window takes, unless it was let go meanwhile.
    private func load(_ model: KaraokeModel, _ url: URL, neural: Bool, deadline: Double, done: @escaping (Result<(MLModel, Double), Error>) -> Void) {
        let asked = generation
        let name = neural ? "Neural Engine" : "processor"
        var over = false
        queues[neural]?.async { [weak self] in
            // let go before its turn came.
            guard DispatchQueue.main.sync(execute: { self?.generation == asked && !over }) else { return }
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
                guard let self, self.generation == asked, !over else { return }
                over = true
                done(result)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in
            guard let self, self.generation == asked, !over else { return }
            over = true
            self.queues[neural] = Self.makeQueue()
            eeveeLog("[EeveeSpotify][Karaoke] %@ on the %@: given up after %.0f s", url.lastPathComponent, name, deadline)
            done(.failure(TooSlow()))
        }
    }
}
