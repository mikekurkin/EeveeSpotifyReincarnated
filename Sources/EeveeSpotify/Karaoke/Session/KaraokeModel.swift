import Foundation

struct KaraokeModelFile {
    let path: String
    let size: Int64
    let sha256: String
}

/// What can take the vocals out of a song (EeveeSpotifyC/Karaoke/README.md compares them).
enum KaraokeModel: String, Codable, CaseIterable, Identifiable {
    case roformer, light, scnet, appleHigh, appleStandard

    var id: String { rawValue }
    var title: String { "karaoke_model_\(rawValue)".localized }
    var subtitle: String { "karaoke_model_\(rawValue)_description".localized }
    var isDownloaded: Bool { !files.isEmpty }
    var size: Int64 { files.reduce(0) { $0 + $1.size } }
    var sizeText: String { Self.text(bytes: size) }

    static func text(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Why this iPhone cannot run it, nil when it can.
    var unavailableReason: String? {
        if #available(iOS 18.0, *) { return nil }
        if #available(iOS 16.0, *), self == .appleStandard { return nil }
        return "karaoke_needs_ios".localizeWithFormat(self == .appleStandard ? "16" : "18")
    }

    var isAvailable: Bool { unavailableReason == nil }

    /// Works on every iPhone karaoke runs on, with nothing to download.
    static var builtIn: KaraokeModel { appleHigh.isAvailable ? .appleHigh : .appleStandard }

    /// The best one this iPhone has the memory for, nil when none can be downloaded.
    static var recommended: KaraokeModel? {
        let model: KaraokeModel = ProcessInfo.processInfo.physicalMemory > 5_000_000_000 ? .roformer : .light
        return model.isAvailable ? model : nil
    }

    // the memory iOS has to leave Spotify before a copy is loaded: on the processor, then beside it on the Neural
    // Engine. Vitrine's, measured on an iPhone 15 Pro.
    var firstRoom: UInt64 { self == .roformer ? 1_000_000_000 : 400_000_000 }
    var neuralRoom: UInt64 { self == .roformer ? 500_000_000 : 250_000_000 }

    // the folder of a compiled Core ML model on Vitrine's page, and here.
    var folder: String {
        switch self {
        case .roformer: return "separator-ane.mlmodelc"
        case .light: return "separator-light.mlmodelc"
        case .scnet: return "separator-stems.mlmodelc"
        case .appleHigh, .appleStandard: return ""
        }
    }

    // the weights last, so that a small file fails first.
    var files: [KaraokeModelFile] {
        switch self {
        case .roformer:
            return [
                KaraokeModelFile(path: "metadata.json", size: 2333, sha256: "101714d1a37ad29c70bf1705ec25ec99584c3cbce27f2245858ace06dacbfb44"),
                KaraokeModelFile(path: "coremldata.bin", size: 388, sha256: "bcfd38a8b121681dfb9fdfe6f9d88ffb29068e0dd6d24d4012f4c3a7bdcbc81b"),
                KaraokeModelFile(path: "analytics/coremldata.bin", size: 243, sha256: "55f78aab64f5b1250ce4d6016dff23aee43fb97feb77bbceab4e36b3d9ccffb3"),
                KaraokeModelFile(path: "model.mil", size: 1346642, sha256: "957024c1075fe331f7ca3410b8bf5e2f83a58c61763caf154729829ce0a92d08"),
                KaraokeModelFile(path: "weights/weight.bin", size: 209077208, sha256: "bb4a0effafb5121b9aaa5ea96371fa14d0d8dc30a5ae44a93e0c15a2f4077635"),
            ]
        case .light:
            return [
                KaraokeModelFile(path: "metadata.json", size: 2383, sha256: "757200c870bd4c5e5b70130c9edbd60029bd81c779b504c57ddcd624597f30e9"),
                KaraokeModelFile(path: "coremldata.bin", size: 484, sha256: "e533e0c22c3f185e5b8871d2b897111e64420736daa7dc7c239206ca2519d428"),
                KaraokeModelFile(path: "analytics/coremldata.bin", size: 243, sha256: "205b1d1d16603c69b4abdfa54b29df71164a16ca4f16a1cf436e7e33ce0b1407"),
                KaraokeModelFile(path: "model.mil", size: 715945, sha256: "d3b62a7972344d1a8eec5de8a21130a19272738bce1135871d8bab098585a841"),
                KaraokeModelFile(path: "weights/weight.bin", size: 30040968, sha256: "ad460549f68898eab7fe946e9675efaa2551d37b93f73796958c73d4881897fc"),
            ]
        case .scnet:
            return [
                KaraokeModelFile(path: "metadata.json", size: 2482, sha256: "850fdd764601c0874c054b9411f7b7d22cf05e77e315f3149f4d19a06575f8a3"),
                KaraokeModelFile(path: "coremldata.bin", size: 493, sha256: "0a6d7d195483fe63f498cb6c4d882fc9f5ef591fe8f49512126e1a3101bd45d1"),
                KaraokeModelFile(path: "analytics/coremldata.bin", size: 243, sha256: "407a2872ae90b88ea28ea21fcfb3332223dd56ed31d65ae29f42db22f8497aa5"),
                KaraokeModelFile(path: "model.mil", size: 541661, sha256: "94b0158cd768985f025e1c71846162e8f648e657e68160082cabefcf792ebc62"),
                KaraokeModelFile(path: "weights/weight.bin", size: 21359424, sha256: "6bf4c786d6b21271b3da006954dde139a4702638a757693f96b1d2795a266430"),
            ]
        case .appleHigh, .appleStandard:
            return []
        }
    }
}

struct KaraokeSoundOptions: Codable, Equatable {
    var enabled = true
    /// The user's choice; nil until there is one, for what comes with iOS.
    var model: KaraokeModel?
    var mobileData = false
    /// The first-use sheet was answered.
    var introSeen = false

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, model, mobileData, introSeen
    }

    // a field, or a model, this version does not know must not lose the rest.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decode(Bool.self, forKey: .enabled)) ?? true
        model = try? container.decode(KaraokeModel.self, forKey: .model)
        mobileData = (try? container.decode(Bool.self, forKey: .mobileData)) ?? false
        introSeen = (try? container.decode(Bool.self, forKey: .introSeen)) ?? false
    }
}

extension UserDefaults {
    @UserDefault(key: "eeveeKaraokeSoundOptions", defaultValue: KaraokeSoundOptions())
    static var karaokeSoundOptions
}
