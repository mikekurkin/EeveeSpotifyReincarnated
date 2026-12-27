import AVFoundation
import SwiftUI
import UIKit

/// The picture on the TV: the cover or Canvas as large as it goes, and beside it large lyrics over the song's name and
/// how far it is. Sizes are for 1920 × 1080 and follow the screen's.
@available(iOS 16.0, *)
struct KaraokeTVView: View {
    @StateObject private var lyrics = KaraokeLyricsViewModel(trackId: nil, lyrics: nil, asksEverywhere: true, onNoLyrics: nil)
    @ObservedObject private var tv = KaraokeTV.shared
    @ObservedObject private var session = KaraokeSession.shared
    @ObservedObject private var art = KaraokeTVArt.shared

    var body: some View {
        GeometryReader { geo in
            let unit = min(geo.size.width / 1920, geo.size.height / 1080)
            ZStack {
                KaraokeBackdropView(backdrop: art.backdrop)
                content(unit, geo.size)
            }
            .animation(.easeInOut(duration: 0.6), value: lyrics.trackId)
            .animation(.easeInOut(duration: 0.6), value: lyrics.hasNone)
            .animation(.easeInOut(duration: 0.6), value: canvas)
        }
        .ignoresSafeArea()
        .foregroundColor(.white)
        .preferredColorScheme(.dark)
    }

    private var canvas: URL? { tv.options.canvas ? art.canvas : nil }

    // TVs may cut the edges off, so nothing is close to them.
    private func content(_ unit: CGFloat, _ size: CGSize) -> some View {
        // Canvas is as upright as a phone.
        let picture = canvas == nil ? CGSize(width: 820, height: 820) : CGSize(width: 540, height: 960)
        let width = size.width - (2 * 80 + picture.width + 80) * unit
        let none = lyrics.lyrics == nil && lyrics.hasNone
        return HStack(spacing: 80 * unit) {
            self.picture(unit)
                .frame(width: picture.width * unit, height: picture.height * unit)
                .clipShape(RoundedRectangle(cornerRadius: 24 * unit, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 50 * unit, y: 16 * unit)
            VStack(alignment: .leading, spacing: 36 * unit) {
                if !none {
                    ZStack {
                        KaraokeTVLyrics(model: lyrics, unit: unit, width: width, fontSize: canvas == nil ? 64 : 72)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                title(unit, large: none)
                KaraokeTVProgress(unit: unit)
                if none {
                    Text("karaoke_no_lyrics".localized)
                        .font(.system(size: 30 * unit, weight: .medium))
                        .foregroundColor(.white.opacity(0.7))
                }
            }
            .frame(width: width)
            // down to where the picture ends, or in the middle without lyrics.
            .padding(.bottom, none ? 0 : (size.height - picture.height * unit) / 2)
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Its parts

    @ViewBuilder private func picture(_ unit: CGFloat) -> some View {
        if let canvas {
            KaraokeCanvasView(file: canvas).id(canvas)
        } else {
            ZStack {
                Color.white.opacity(0.08)
                if let cover = art.cover {
                    Image(uiImage: cover).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note").font(.system(size: 220 * unit)).foregroundColor(.white.opacity(0.4))
                }
            }
        }
    }

    private func title(_ unit: CGFloat, large: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8 * unit) {
            Text(session.track?.title ?? "")
                .font(.system(size: (large ? 72 : 44) * unit, weight: .bold))
                .lineLimit(large ? 3 : 1)
            HStack(spacing: 14 * unit) {
                Text(session.track?.artist ?? "")
                    .font(.system(size: (large ? 44 : 32) * unit, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
                Spacer(minLength: 20 * unit)
                ForEach(notes, id: \.self) { note in
                    Text(note)
                        .font(.system(size: 24 * unit, weight: .semibold))
                        .fixedSize()
                        .padding(.horizontal, 20 * unit)
                        .padding(.vertical, 6 * unit)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
            }
            // as high with notes as without.
            .frame(height: (large ? 56 : 44) * unit)
        }
    }

    /// What was done to the song.
    private var notes: [String] {
        var notes: [String] = []
        if session.isPaused { notes.append("karaoke_paused".localized) }
        if session.mode != .original { notes.append(session.mode.title) }
        if session.semitones != 0 { notes.append("karaoke_semitones".localizeWithFormat(session.semitones > 0 ? "+\(session.semitones)" : "−\(-session.semitones)")) }
        return notes
    }
}

/// How far the song is.
@available(iOS 16.0, *)
private struct KaraokeTVProgress: View {
    let unit: CGFloat

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let duration = KaraokePlaybackTracker.shared.heardInfo()?.duration ?? 0
            let position = min(Double(KaraokePlaybackTracker.shared.heardPositionMs()) / 1000, duration)
            HStack(spacing: 24 * unit) {
                Text(Self.time(position))
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.25))
                        Capsule().fill(Color.white).frame(width: max(geo.size.height, geo.size.width * position / max(duration, 1)))
                    }
                }
                .frame(height: 10 * unit)
                // both change at once.
                Text("−" + Self.time(floor(duration) - floor(position)))
            }
            .font(.system(size: 28 * unit, weight: .semibold).monospacedDigit())
            .foregroundColor(.white.opacity(0.85))
            .opacity(duration > 0 ? 1 : 0)
        }
    }

    private static func time(_ seconds: Double) -> String {
        let seconds = Int(max(0, seconds))
        return seconds < 3600 ? String(format: "%d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

// MARK: - Lyrics

/// Lines that scroll by themselves. Only the one that is sung now is drawn again and again.
@available(iOS 16.0, *)
private struct KaraokeTVLyrics: View {
    @ObservedObject var model: KaraokeLyricsViewModel
    let unit: CGFloat
    let width: CGFloat
    let fontSize: CGFloat

    static var position: Int { KaraokePlaybackTracker.shared.heardPositionMs() - KaraokeTV.shared.options.delay }

    var body: some View {
        if let lyrics = model.lyrics {
            // taken here, as the timeline goes on with them while they fade out, when the model has the next song's.
            let rows = KaraokeTVRow.rows(of: lyrics), layouts = model.layouts, key = "\(model.trackId ?? "") \(lyrics.isWordSynced)"
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let position = Self.position
                KaraokeTVRows(rows: rows, layouts: layouts, key: key, isRTL: lyrics.isRTL,
                              active: rows.lastIndex { position >= $0.startMs }, unit: unit, width: width)
                    .equatable()
            }
            .environment(\.karaokeLineStyle, KaraokeLineStyle(fontSize: fontSize * unit, otherLines: 1, otherScale: 1, blurs: false))
            .id(model.trackId)
            .transition(.opacity)
        }
    }
}

@available(iOS 16.0, *)
private struct KaraokeTVRows: View, Equatable {
    let rows: [KaraokeTVRow]
    let layouts: [KaraokeLineLayout]
    let key: String
    let isRTL: Bool
    let active: Int?
    let unit: CGFloat
    let width: CGFloat

    /// Where the row that is sung is.
    private static let anchor = UnitPoint(x: 0.5, y: 0.45)

    static func == (a: Self, b: Self) -> Bool {
        a.key == b.key && a.active == b.active && a.unit == b.unit && a.width == b.width
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 44 * unit) {
                    Spacer().frame(height: 520 * unit)
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        view(row, index).id(index)
                    }
                    Spacer().frame(height: 620 * unit)
                }
            }
            .onAppear { proxy.scrollTo(active ?? 0, anchor: Self.anchor) }
            .onChange(of: active) { active in
                withAnimation(.timingCurve(0.3, 0, 0.2, 1, duration: 0.6)) { proxy.scrollTo(active ?? 0, anchor: Self.anchor) }
            }
        }
        .frame(width: width)
        // the glow of a word at the edge is not cut off.
        .padding(.horizontal, 40 * unit)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.15),
                                     .init(color: .black, location: 0.82), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
        .padding(.horizontal, -40 * unit)
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder private func view(_ row: KaraokeTVRow, _ index: Int) -> some View {
        switch row.kind {
        case .line(let line): text(layouts[line], index)
        case .countdown(let until): KaraokeTVCountdown(startMs: row.startMs, untilMs: until, runs: index == active, unit: unit)
        }
    }

    // what comes next is read before it is sung.
    @ViewBuilder private func text(_ layout: KaraokeLineLayout, _ index: Int) -> some View {
        let next = (active ?? -1) + 1
        if index == active {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                let _ = KaraokeTV.shared.draws += 1
                KaraokeLineView(layout: layout, currentMs: KaraokeTVLyrics.position, isActiveLine: true, availableWidth: width, alignment: .leading)
            }
        } else {
            KaraokeLineView(layout: layout, currentMs: .max, isActiveLine: false, availableWidth: width, alignment: .leading)
                .opacity(index == next ? 0.6 : index < next ? 0.2 : 0.35)
        }
    }
}

/// The seconds until the next line, in a ring that runs out with them.
@available(iOS 16.0, *)
private struct KaraokeTVCountdown: View {
    let startMs: Int
    let untilMs: Int
    let runs: Bool
    let unit: CGFloat

    var body: some View {
        ZStack {
            if runs {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                    let _ = KaraokeTV.shared.draws += 1
                    let left = max(0, untilMs - KaraokeTVLyrics.position)
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.25), lineWidth: 10 * unit)
                        Circle().trim(from: 0, to: CGFloat(left) / CGFloat(max(1, untilMs - startMs)))
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 10 * unit, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Text("\((left + 999) / 1000)")
                            .font(.system(size: 56 * unit, weight: .bold).monospacedDigit())
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                            .padding(14 * unit)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(width: 120 * unit, height: 120 * unit)
        .padding(.leading, 5 * unit)
        .animation(.easeInOut(duration: 0.4), value: runs)
    }
}

// MARK: - Canvas

/// A silent video that starts over at its end.
@available(iOS 16.0, *)
private struct KaraokeCanvasView: UIViewRepresentable {
    let file: URL

    func makeUIView(context: Context) -> Canvas { Canvas(file) }
    func updateUIView(_ view: Canvas, context: Context) {}
    static func dismantleUIView(_ view: Canvas, coordinator: ()) { view.stop() }

    final class Canvas: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        private let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?

        init(_ file: URL) {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            player.isMuted = true
            // else AirPlay would show it alone, over the whole screen.
            player.allowsExternalPlayback = false
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: file))
            let layer = layer as? AVPlayerLayer
            layer?.player = player
            layer?.videoGravity = .resizeAspectFill
            player.play()
        }

        required init?(coder: NSCoder) { nil }

        func stop() {
            player.pause()
            looper?.disableLooping()
            (layer as? AVPlayerLayer)?.player = nil
        }
    }
}
