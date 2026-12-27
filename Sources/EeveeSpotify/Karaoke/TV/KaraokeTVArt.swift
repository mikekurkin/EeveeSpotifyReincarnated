import UIKit

/// The pictures of the song that is heard, for the TV: its cover, its Canvas, and what goes behind them.
/// Main thread.
@available(iOS 16.0, *)
final class KaraokeTVArt: ObservableObject {
    static let shared = KaraokeTVArt()

    @Published private(set) var cover: UIImage?
    /// A file on this iPhone.
    @Published private(set) var canvas: URL?
    /// Of Canvas, else of the cover.
    @Published private(set) var backdrop: KaraokeBackdrop?
    private var backdropIsCanvas = false

    private var uri: String?
    // where they were looked for.
    private var coverURL: URL?, canvasURL: URL?
    private var toldKeys = false

    func look() {
        guard KaraokeTV.shared.isShowing, let info = KaraokePlaybackTracker.shared.heardInfo() else { return }
        let uri = info.uri, wantsCanvas = KaraokeTV.shared.options.canvas && uri.hasPrefix("spotify:track:")
        guard uri != self.uri else {
            // Spotify can know more of a song a moment after it began.
            if let url = info.coverURL, url != coverURL { findCover(uri, info) }
            if wantsCanvas, canvas == nil, let url = KaraokeCanvas.url(in: info.metadata), url != canvasURL { load(url, of: uri, from: "the player") }
            return
        }
        self.uri = uri
        canvas = nil
        canvasURL = nil
        backdropIsCanvas = false
        if !toldKeys, !info.metadata.isEmpty {
            toldKeys = true
            KaraokeTV.shared.log("Spotify knows of a song: \(info.metadata.keys.sorted().joined(separator: ", "))")
        }
        findCover(uri, info)
        if wantsCanvas { findCanvas(uri, info) }
    }

    /// Canvas was switched on or off.
    func again() { uri = nil }

    private func findCover(_ uri: String, _ info: KaraokeTrackInfo) {
        coverURL = info.coverURL
        guard let url = coverURL else {
            // iOS's now playing info is the song's before for a moment.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                if self?.coverURL == nil { self?.show(AlbumArtLocator.currentAlbumArt(), of: uri) }
            }
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            let image = data.flatMap(UIImage.init)
            DispatchQueue.main.async { self?.show(image ?? AlbumArtLocator.currentAlbumArt(), of: uri) }
        }.resume()
    }

    private func show(_ image: UIImage?, of uri: String) {
        guard self.uri == uri else { return }
        cover = image
        guard let image else {
            if !backdropIsCanvas { backdrop = nil }
            return KaraokeTV.shared.log("no cover")
        }
        KaraokeBackdrop.make(from: image) { [weak self] made in
            guard let self, self.uri == uri, !self.backdropIsCanvas else { return }
            self.backdrop = made
        }
    }

    private func show(canvas file: URL, of uri: String) {
        guard self.uri == uri else { return }
        canvas = file
        KaraokeBackdrop.make(fromCanvas: file, began: CACurrentMediaTime()) { [weak self] made in
            guard let self, self.uri == uri else { return }
            guard let made else { return KaraokeTV.shared.log("no backdrop of the Canvas") }
            self.backdropIsCanvas = true
            self.backdrop = made
        }
    }

    // MARK: - Canvas

    private func findCanvas(_ uri: String, _ info: KaraokeTrackInfo) {
        if let url = KaraokeCanvas.url(in: info.metadata) { return load(url, of: uri, from: "the player") }
        guard let token = spotifyAccessToken else { return KaraokeTV.shared.log("no Canvas: Spotify's service was not used yet") }
        var request = URLRequest(url: KaraokeCanvas.service, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = KaraokeCanvas.request(for: uri)
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let url = data.flatMap { KaraokeCanvas.url(in: $0, for: uri) }
            DispatchQueue.main.async {
                if let url { return self?.load(url, of: uri, from: "the service") ?? () }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                KaraokeTV.shared.log("no Canvas: \(error?.localizedDescription ?? "the service answered \(status) with \(data?.count ?? 0) bytes")")
            }
        }.resume()
    }

    private func load(_ url: URL, of uri: String, from source: String) {
        guard self.uri == uri else { return }
        canvasURL = url
        URLSession.shared.downloadTask(with: url) { [weak self] file, response, error in
            // one is enough: the next takes its place.
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EeveeKaraokeCanvas", isDirectory: true)
            let kept = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
            var failure = error?.localizedDescription
            if let file, (response as? HTTPURLResponse)?.statusCode == 200 {
                do {
                    try? FileManager.default.removeItem(at: folder)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: file, to: kept)
                } catch { failure = error.localizedDescription }
            } else if failure == nil {
                failure = "the server answered \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            }
            DispatchQueue.main.async {
                KaraokeTV.shared.log(failure.map { "Canvas from \(source) did not load: \($0)" } ?? "Canvas from \(source)")
                if failure == nil { self?.show(canvas: kept, of: uri) }
            }
        }.resume()
    }
}
