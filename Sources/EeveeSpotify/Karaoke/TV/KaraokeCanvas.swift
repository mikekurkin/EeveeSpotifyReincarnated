import Foundation

/// Finds a song's Canvas, the short silent video Spotify loops in its player: in what the player knows of the song, or
/// else from the service Spotify itself asks.
enum KaraokeCanvas {
    static let service = URL(string: "https://spclient.wg.spotify.com/canvaz-cache/v0/canvases")!

    static func url(in metadata: [String: String]) -> URL? {
        video(metadata["canvas.url"])
    }

    private static func video(_ text: String?) -> URL? {
        // some songs have a picture for a Canvas.
        guard let text, text.hasPrefix("https://"), let url = URL(string: text), url.pathExtension == "mp4" else { return nil }
        return url
    }

    // MARK: - The service's messages (spotify.canvaz.cache)

    /// EntityCanvazRequest { repeated Entity entities = 1; } with Entity { string entity_uri = 1; }
    static func request(for uri: String) -> Data {
        field(1, field(1, Data(uri.utf8)))
    }

    /// EntityCanvazResponse { repeated Canvaz canvases = 1; } with Canvaz { string url = 2; string entity_uri = 5; }
    static func url(in response: Data, for uri: String) -> URL? {
        for canvas in fields(response) where canvas.number == 1 {
            let parts = fields(canvas.bytes)
            func text(_ number: Int) -> String? { parts.first { $0.number == number }.flatMap { String(data: $0.bytes, encoding: .utf8) } }
            if text(5) == uri, let url = video(text(2)) { return url }
        }
        return nil
    }

    private static func field(_ number: Int, _ bytes: Data) -> Data {
        varint(number << 3 | 2) + varint(bytes.count) + bytes
    }

    private static func varint(_ value: Int) -> Data {
        var value = value, data = Data()
        while value > 127 {
            data.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        data.append(UInt8(value))
        return data
    }

    /// The fields that hold bytes; reading ends where the message makes no sense.
    private static func fields(_ data: Data) -> [(number: Int, bytes: Data)] {
        let bytes = [UInt8](data)
        var at = 0, found: [(Int, Data)] = []
        func number() -> Int? {
            var value: UInt64 = 0, shift: UInt64 = 0
            while at < bytes.count, shift < 63 {
                let byte = bytes[at]
                at += 1
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return Int(exactly: value) }
                shift += 7
            }
            return nil
        }
        while at < bytes.count {
            guard let key = number() else { return found }
            switch key & 7 {
            case 0: guard number() != nil else { return found }
            case 1: at += 8
            case 2:
                guard let count = number(), count <= bytes.count - at else { return found }
                found.append((key >> 3, Data(bytes[at..<at + count])))
                at += count
            case 5: at += 4
            default: return found
            }
        }
        return found
    }
}
