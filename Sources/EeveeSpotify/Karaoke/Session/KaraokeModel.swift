import Foundation

struct KaraokeModelFile {
    let path: String
    let size: Int64
    let sha256: String
    /// Where it begins in the model's archive, if it comes in one.
    var offset: UInt64 = 0
}

/// What can take the vocals out of a song (EeveeSpotifyC/Karaoke/README.md compares them).
enum KaraokeModel: String, Codable, CaseIterable, Identifiable {
    case roformer, light, scnet, htdemucs, appleHigh, appleStandard

    var id: String { rawValue }
    var title: String { "karaoke_model_\(rawValue)".localized }
    var subtitle: String { "karaoke_model_\(rawValue)_description".localized }
    var isDownloaded: Bool { !files.isEmpty }
    var size: Int64 { downloads.reduce(0) { $0 + $1.size } }
    var sizeText: String { Self.text(bytes: size) }

    static func text(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var oldestIOS: Int {
        switch self {
        case .roformer, .light, .scnet, .appleHigh: return 18
        case .htdemucs: return 17
        case .appleStandard: return 16
        }
    }

    /// Why this iPhone cannot run it, nil when it can.
    var unavailableReason: String? {
        let oldest = OperatingSystemVersion(majorVersion: oldestIOS, minorVersion: 0, patchVersion: 0)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(oldest) ? nil : "karaoke_needs_ios".localizeWithFormat(String(oldestIOS))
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
    // Engine. Vitrine's, measured on an iPhone 15 Pro; HTDemucs's page says it takes up to 657 MB on a 17 Pro.
    var firstRoom: UInt64 {
        switch self {
        case .roformer: return 1_000_000_000
        case .htdemucs: return 900_000_000
        default: return 400_000_000
        }
    }
    var neuralRoom: UInt64 { self == .roformer ? 500_000_000 : 250_000_000 }

    /// HTDemucs answers wrongly anywhere but on the processor.
    var hasNeuralCopy: Bool { self != .htdemucs }

    // where its downloads are, at a fixed version of the page, as the checksums below are of one.
    var source: URL {
        switch self {
        case .htdemucs:
            return URL(string: "https://huggingface.co/t4t2k1m/metronitor-htdemucs-coreml/resolve/f0e0558f4eba2f625b42eff04841c9c03cb1c5d3/")!
        default:
            return URL(string: "https://huggingface.co/My-Name-Is-Jeff/vitrine-sing/resolve/a352268bf1f405212d94cdc72ffd6b5a71e51fd7/")!
                .appendingPathComponent(folder, isDirectory: true)
        }
    }

    /// The one file the model comes in, its own files uncompressed inside. Most come file by file.
    var archive: KaraokeModelFile? {
        guard self == .htdemucs else { return nil }
        return KaraokeModelFile(path: "htdemucs-coreml.zip", size: 108088096, sha256: "cb1d49ffe8c38e43001e61ccd2b425d4a6e6353ea73289e90d3f7bc3e1840282")
    }

    var downloads: [KaraokeModelFile] { archive.map { [$0] } ?? files }

    // the folder of the compiled Core ML model, here and on Vitrine's page.
    var folder: String {
        switch self {
        case .roformer: return "separator-ane.mlmodelc"
        case .light: return "separator-light.mlmodelc"
        case .scnet: return "separator-stems.mlmodelc"
        case .htdemucs: return "htdemucs.mlmodelc"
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
        case .htdemucs:
            return [
                KaraokeModelFile(path: "metadata.json", size: 2957, sha256: "4698e5d94a0fa62e63f2ab2b62a8d2e65bcb2bf655eca3364addbfad862a1ee8", offset: 107351935),
                KaraokeModelFile(path: "coremldata.bin", size: 491, sha256: "dca671136de3e0d5e5da4d86cccabbec0ef85d8ca4d693615dea64f0c0c4ec02", offset: 108086870),
                KaraokeModelFile(path: "analytics/coremldata.bin", size: 243, sha256: "c0dc152f7295c89af0377c9e115e5af9b55c58cba292adcd28e11c07ee542bae", offset: 108087433),
                KaraokeModelFile(path: "model.mil", size: 731859, sha256: "c439c3213207895d5b10bee0636328d3dca3a2f6af258b5c2c89c3276540cae8", offset: 107354949),
                KaraokeModelFile(path: "weights/weight.bin", size: 107351808, sha256: "c5ec5388b85a270f2911c2a75e4421777520873af7dbe8000995495c752299a1", offset: 66),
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
