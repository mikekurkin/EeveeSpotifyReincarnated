import Foundation

func check(_ value: @autoclosure () -> Bool, _ message: String) { if !value() { fatalError(message) } }

let uri = "spotify:track:4uLU6hMCjMI75M1A2tKUQC", other = "spotify:track:0000000000000000000000"
let video = "https://canvaz.scdn.co/upload/a/video/b.cnvs.mp4"

// The request: entities = 1 { entity_uri = 1 }.
check(KaraokeCanvas.request(for: uri) == Data([0x0a, 38, 0x0a, 36]) + Data(uri.utf8), "request")
check(KaraokeCanvas.request(for: String(repeating: "a", count: 200)).prefix(6) == Data([0x0a, 0xcb, 0x01, 0x0a, 0xc8, 0x01]), "a length of two bytes")

// The answer, with fields of every kind around those that are read.
func text(_ number: UInt8, _ value: String) -> Data { Data([number << 3 | 2, UInt8(value.utf8.count)]) + Data(value.utf8) }
func canvas(_ url: String, of uri: String) -> Data {
    let inner = text(1, "id") + text(2, url) + text(3, "file") + Data([4 << 3, 2]) + text(5, uri) + Data([6 << 3 | 2, 0]) + Data([7 << 3, 0])
        + Data([13 << 3 | 1, 1, 2, 3, 4, 5, 6, 7, 8]) + Data([14 << 3 | 5, 1, 2, 3, 4])
    var length = Data(), left = inner.count
    while left > 127 { length.append(UInt8(left & 127) | 128); left >>= 7 }
    return Data([0x0a]) + length + Data([UInt8(left)]) + inner
}
let answer = canvas("https://canvaz.scdn.co/other.mp4", of: other) + canvas(video, of: uri) + Data([2 << 3, 0x80, 0x01])
check(KaraokeCanvas.url(in: answer, for: uri)?.absoluteString == video, "the song's own")
check(KaraokeCanvas.url(in: canvas("https://canvaz.scdn.co/a.jpg", of: uri), for: uri) == nil, "a picture is no video")
check(KaraokeCanvas.url(in: canvas("http://canvaz.scdn.co/a.mp4", of: uri), for: uri) == nil, "not encrypted")
check(KaraokeCanvas.url(in: canvas(video, of: other), for: uri) == nil, "another song's")
check(KaraokeCanvas.url(in: Data(), for: uri) == nil, "empty")
// Cut off or changed anywhere, it is read as far as it goes.
for end in 0..<answer.count { _ = KaraokeCanvas.url(in: answer.prefix(end), for: uri) }
for at in 0..<answer.count { var broken = answer; broken[at] = 0xff; _ = KaraokeCanvas.url(in: broken, for: uri) }
check(KaraokeCanvas.url(in: Data(repeating: 0xff, count: 64), for: uri) == nil, "nonsense")
check(KaraokeCanvas.url(in: Data("<html>404</html>".utf8), for: uri) == nil, "a web page")

check(KaraokeCanvas.url(in: ["canvas.url": video])?.absoluteString == video, "the player's")
check(KaraokeCanvas.url(in: [:]) == nil && KaraokeCanvas.url(in: ["canvas.url": ""]) == nil, "none")

// What the player knows of a song.
func info(_ uri: String, _ metadata: [String: String]) -> KaraokeTrackInfo { KaraokeTrackInfo(uri: uri, title: "", artist: "", duration: 0, metadata: metadata) }
check(info(uri, ["image_url": "spotify:image:small", "image_xlarge_url": "spotify:image:large"]).coverURL?.absoluteString == "https://i.scdn.co/image/large", "largest cover")
check(info(uri, ["image_xlarge_url": "", "image_url": "https://a.b/c"]).coverURL?.absoluteString == "https://a.b/c", "cover by address")
check(info(uri, ["image_url": "spotify:localfileimage:x"]).coverURL == nil, "a local file's cover")
print("KaraokeCanvas passed")
