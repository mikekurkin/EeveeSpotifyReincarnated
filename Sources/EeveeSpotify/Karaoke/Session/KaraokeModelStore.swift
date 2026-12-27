import CryptoKit
import Foundation

/// The downloaded voice models: fetched when asked to, checked against the sizes and checksums in KaraokeModel, kept in
/// Application Support. Main thread, but for the checking.
final class KaraokeModelStore: NSObject, ObservableObject {
    static let shared = KaraokeModelStore()

    enum State: Equatable {
        /// With the bytes an earlier download left.
        case missing(kept: Int64)
        case downloading(bytes: Int64, waiting: Bool)
        case checking
        case ready
        case failed(String, kept: Int64)
    }

    @Published private(set) var states: [KaraokeModel: State] = [:]

    private struct Download {
        let id = UUID()
        var task: URLSessionDownloadTask?
        var file: Int
        var resumed: Bool
        var retries: Int
    }

    private static let mostRetries = 3

    private let root: URL
    private var downloads: [KaraokeModel: Download] = [:]
    private let unpacking = DispatchQueue(label: "com.eevee.karaoke.unpack", qos: .userInitiated)
    private lazy var wifiSession = makeSession(mobileData: false)
    private lazy var anySession = makeSession(mobileData: true)

    private override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("EeveeSpotify/Karaoke", isDirectory: true)
        super.init()
        for model in KaraokeModel.allCases where model.isDownloaded {
            states[model] = isComplete(model) ? .ready : .missing(kept: keptBytes(model))
        }
    }

    func state(of model: KaraokeModel) -> State {
        states[model] ?? .ready
    }

    func isReady(_ model: KaraokeModel) -> Bool {
        state(of: model) == .ready
    }

    /// Where the model is, nil until it is downloaded.
    func url(of model: KaraokeModel) -> URL? {
        model.isDownloaded && isReady(model) ? folder(model) : nil
    }

    var usedBytes: Int64 {
        KaraokeModel.allCases.reduce(0) { total, model in
            guard model.isDownloaded else { return total }
            return total + (isReady(model) ? model.size : keptBytes(model))
        }
    }

    // MARK: - Asked for by the user

    func download(_ model: KaraokeModel) {
        guard model.isDownloaded, downloads[model] == nil, !isReady(model) else { return }
        let left = model.size - keptBytes(model)
        let values = try? root.deletingLastPathComponent().deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // an archive and what comes out of it are both here for a moment.
        let unpacked = model.archive == nil ? 0 : model.size
        if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0, free < left + unpacked + 200_000_000 {
            states[model] = .failed("karaoke_download_no_space".localized, kept: keptBytes(model))
            return
        }
        do {
            try FileManager.default.createDirectory(at: staging(model), withIntermediateDirectories: true)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var folder = root
            try folder.setResourceValues(excluded)
        } catch {
            fail(model, error.localizedDescription)
            return
        }
        eeveeLog("[EeveeSpotify][Karaoke] downloading %@, %lld bytes to go", model.rawValue, left)
        downloads[model] = Download(task: nil, file: 0, resumed: false, retries: 0)
        next(model)
    }

    /// Stops it and keeps what is in, for the next download() to go on from.
    func pause(_ model: KaraokeModel) {
        guard let download = downloads.removeValue(forKey: model) else { return }
        let resume = resumeFile(model, download.file)
        guard let task = download.task else {
            states[model] = .missing(kept: keptBytes(model))
            return
        }
        let received = task.countOfBytesReceived
        states[model] = .missing(kept: keptBytes(model) + received)
        task.cancel { data in
            if let data { try? data.write(to: resume) }
        }
    }

    func delete(_ model: KaraokeModel) {
        guard model.isDownloaded else { return }
        downloads.removeValue(forKey: model)?.task?.cancel()
        try? FileManager.default.removeItem(at: folder(model))
        try? FileManager.default.removeItem(at: staging(model))
        states[model] = .missing(kept: 0)
        eeveeLog("[EeveeSpotify][Karaoke] deleted %@", model.rawValue)
    }

    /// The mobile data setting changed: what is on its way goes on under the new one.
    func networkSettingChanged() {
        for model in Array(downloads.keys) {
            pause(model)
            // once the bytes so far are written.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.download(model) }
        }
    }

    // MARK: - Files

    private func folder(_ model: KaraokeModel) -> URL { root.appendingPathComponent(model.folder, isDirectory: true) }
    private func staging(_ model: KaraokeModel) -> URL { root.appendingPathComponent("download-\(model.rawValue)", isDirectory: true) }
    private func unpacked(_ model: KaraokeModel) -> URL { staging(model).appendingPathComponent("unpacked", isDirectory: true) }
    private func resumeFile(_ model: KaraokeModel, _ file: Int) -> URL { staging(model).appendingPathComponent("\(file).resume") }

    private func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }

    private func isComplete(_ model: KaraokeModel) -> Bool {
        model.files.allSatisfy { size(of: folder(model).appendingPathComponent($0.path)) == $0.size }
    }

    // only checked files are put in the staging folder.
    private func isStaged(_ model: KaraokeModel, _ file: KaraokeModelFile) -> Bool {
        size(of: staging(model).appendingPathComponent(file.path)) == file.size
    }

    private func keptBytes(_ model: KaraokeModel) -> Int64 {
        model.downloads.reduce(0) { $0 + (isStaged(model, $1) ? $1.size : 0) }
    }

    // MARK: - Downloading

    private func makeSession(mobileData: Bool) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.allowsCellularAccess = mobileData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }

    private func next(_ model: KaraokeModel) {
        guard var download = downloads[model] else { return }
        guard let index = model.downloads.firstIndex(where: { !isStaged(model, $0) }) else {
            if let archive = model.archive {
                unpack(model, archive, download.id)
            } else {
                install(model, from: staging(model))
            }
            return
        }
        let session = UserDefaults.karaokeSoundOptions.mobileData ? anySession : wifiSession
        let resume = resumeFile(model, index)
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resume) {
            task = session.downloadTask(withResumeData: data)
            download.resumed = true
        } else {
            task = session.downloadTask(with: model.source.appendingPathComponent(model.downloads[index].path))
            download.resumed = false
        }
        try? FileManager.default.removeItem(at: resume)
        task.taskDescription = model.rawValue
        download.task = task
        download.file = index
        downloads[model] = download
        states[model] = .downloading(bytes: keptBytes(model), waiting: false)
        task.resume()
    }

    private func unpack(_ model: KaraokeModel, _ archive: KaraokeModelFile, _ id: UUID) {
        states[model] = .checking
        let source = staging(model).appendingPathComponent(archive.path), target = unpacked(model)
        unpacking.async {
            let result = Result {
                try? FileManager.default.removeItem(at: target)
                for file in model.files { try Self.copy(file, of: source, to: target.appendingPathComponent(file.path)) }
            }
            DispatchQueue.main.sync {
                // paused or deleted meanwhile, or started again since: then the next one is waiting for this queue.
                guard self.downloads[model]?.id == id else { return }
                switch result {
                case .success: self.install(model, from: target)
                case .failure(let error):
                    // it would fail each time: the next download fetches it again.
                    if error is Damaged { try? FileManager.default.removeItem(at: source) }
                    self.fail(model, error.localizedDescription)
                }
            }
            try? FileManager.default.removeItem(at: target)
        }
    }

    private struct Damaged: LocalizedError {
        var errorDescription: String? { "karaoke_download_damaged".localized }
    }

    private static func copy(_ file: KaraokeModelFile, of archive: URL, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let from = try FileHandle(forReadingFrom: archive), to = try FileHandle(forWritingTo: target)
        defer { try? from.close(); try? to.close() }
        try from.seek(toOffset: file.offset)
        var hasher = SHA256()
        var left = Int(file.size)
        while left > 0 {
            left -= try autoreleasepool {
                guard let data = try from.read(upToCount: min(left, 1 << 20)), !data.isEmpty else { throw Damaged() }
                hasher.update(data: data)
                try to.write(contentsOf: data)
                return data.count
            }
        }
        guard text(hasher.finalize()) == file.sha256 else { throw Damaged() }
    }

    private static func text(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private func install(_ model: KaraokeModel, from ready: URL) {
        downloads[model] = nil
        do {
            for index in model.downloads.indices { try? FileManager.default.removeItem(at: resumeFile(model, index)) }
            try? FileManager.default.removeItem(at: folder(model))
            try FileManager.default.moveItem(at: ready, to: folder(model))
            // what an archive leaves.
            try? FileManager.default.removeItem(at: staging(model))
        } catch {
            fail(model, error.localizedDescription)
            return
        }
        states[model] = .ready
        eeveeLog("[EeveeSpotify][Karaoke] %@ is downloaded and checked", model.rawValue)
    }

    private func fail(_ model: KaraokeModel, _ message: String) {
        downloads[model] = nil
        states[model] = .failed(message, kept: keptBytes(model))
        eeveeLog("[EeveeSpotify][Karaoke] download of %@ failed: %@", model.rawValue, message)
    }

    /// The download `task` is of, nil once it was stopped.
    private func model(of task: URLSessionTask) -> KaraokeModel? {
        guard let model = task.taskDescription.flatMap(KaraokeModel.init(rawValue:)), downloads[model]?.task === task else { return nil }
        return model
    }

    private static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var more = true
        while more {
            let read: Bool? = autoreleasepool {
                guard let data = try? handle.read(upToCount: 1 << 20) else { return nil }
                hasher.update(data: data)
                return !data.isEmpty
            }
            // a read error must not pass for the end of the file; the checksum then differs.
            more = read ?? false
        }
        return text(hasher.finalize())
    }

    private func check(_ model: KaraokeModel, _ index: Int, at temporary: URL) {
        let file = model.downloads[index]
        let target = staging(model).appendingPathComponent(file.path)
        states[model] = .checking
        DispatchQueue.global(qos: .userInitiated).async {
            let good = self.size(of: temporary) == file.size && Self.sha256(of: temporary) == file.sha256
            DispatchQueue.main.async {
                defer { try? FileManager.default.removeItem(at: temporary) }
                // stopped or deleted meanwhile.
                guard self.downloads[model]?.file == index else { return }
                guard good else {
                    self.fail(model, "karaoke_download_damaged".localized)
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: temporary, to: target)
                } catch {
                    self.fail(model, error.localizedDescription)
                    return
                }
                self.next(model)
            }
        }
    }
}

extension KaraokeModelStore: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        guard let model = model(of: task) else { return }
        states[model] = .downloading(bytes: keptBytes(model), waiting: true)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let model = model(of: downloadTask) else { return }
        let bytes = keptBytes(model) + totalBytesWritten
        // a step of a percent is enough to show.
        if case .downloading(let shown, false) = state(of: model), abs(bytes - shown) < model.size / 100 { return }
        states[model] = .downloading(bytes: bytes, waiting: false)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let model = model(of: downloadTask), let index = downloads[model]?.file else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else {
            fail(model, "karaoke_download_server".localizeWithFormat(String(status)))
            return
        }
        // the system's file is gone once this returns.
        let temporary = staging(model).appendingPathComponent("\(index).part")
        do {
            try? FileManager.default.removeItem(at: temporary)
            try FileManager.default.moveItem(at: location, to: temporary)
        } catch {
            fail(model, error.localizedDescription)
            return
        }
        downloads[model]?.task = nil
        check(model, index, at: temporary)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let model = model(of: task), var download = downloads[model] else { return }
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? data.write(to: resumeFile(model, download.file))
        }
        download.retries += 1
        guard download.retries <= Self.mostRetries else {
            fail(model, error.localizedDescription)
            return
        }
        // what a stopped download left can be too old to go on from: next() has used it up, so this starts the file again.
        eeveeLog("[EeveeSpotify][Karaoke] download of %@ goes on after: %@", model.rawValue, error.localizedDescription)
        download.task = nil
        downloads[model] = download
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(download.retries)) {
            guard self.downloads[model]?.task == nil else { return }
            self.next(model)
        }
    }
}
