import Foundation

/// What Spotify's player says about an item it plays.
struct KaraokeTrackInfo {
    var uri: String
    var title: String
    var artist: String
    /// In seconds, 0 for unknown.
    var duration: Double
    var metadata: [String: String]

    /// The largest cover there is.
    var coverURL: URL? {
        let keys = ["image_xlarge_url", "image_large_url", "image_url"]
        return keys.lazy.compactMap { self.metadata[$0] }.compactMap(Self.imageURL).first
    }

    private static func imageURL(_ text: String) -> URL? {
        let prefix = "spotify:image:"
        if text.hasPrefix(prefix) { return URL(string: "https://i.scdn.co/image/" + text.dropFirst(prefix.count)) }
        return text.hasPrefix("https://") ? URL(string: text) : nil
    }
}
