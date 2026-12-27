import SwiftUI

@available(iOS 15.0, *)
struct KaraokeLyricsView: View {
    /// With karaoke's controls under the lyrics, the screen is of use without any.
    let showsControls: Bool
    let onDismiss: () -> Void
    let onMinimize: ((() -> Void)?) -> Void
    let onEnd: () -> Void
    @StateObject private var model: KaraokeLyricsViewModel
    private let options = UserDefaults.karaokeOptions

    init(trackId: String?, lyrics: KaraokeLyricsDto?, showsControls: Bool, onDismiss: @escaping () -> Void,
         onMinimize: @escaping ((() -> Void)?) -> Void, onEnd: @escaping () -> Void) {
        self.showsControls = showsControls
        self.onDismiss = onDismiss
        self.onMinimize = onMinimize
        self.onEnd = onEnd
        _model = StateObject(wrappedValue: KaraokeLyricsViewModel(trackId: trackId, lyrics: lyrics, onNoLyrics: showsControls ? nil : onDismiss))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                if KaraokeGlass.isEnabled {
                    KaraokeGlassBackground().ignoresSafeArea()
                } else {
                    KaraokeBackgroundView()
                }
                if #available(iOS 16.0, *), showsControls {
                    VStack(spacing: 0) {
                        lyricsOrNote(screenWidth: geo.size.width)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // Lines fade out into the controls.
                            .mask(LinearGradient(stops: [.init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                                                 startPoint: .top, endPoint: .bottom).ignoresSafeArea())
                        KaraokeControlsView(minimize: onMinimize, end: onEnd)
                    }
                } else if let lyrics = model.lyrics {
                    content(lyrics: lyrics, layouts: model.layouts, screenWidth: geo.size.width)
                        // A new song starts from its own scroll position and state.
                        .id(model.trackId)
                }
                closeButton
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private func lyricsOrNote(screenWidth: CGFloat) -> some View {
        if let lyrics = model.lyrics {
            content(lyrics: lyrics, layouts: model.layouts, screenWidth: screenWidth)
                .id(model.trackId)
        } else if model.hasNone {
            VStack(spacing: 12) {
                Image(systemName: "text.bubble").font(.system(size: 34)).accessibilityHidden(true)
                Text(noLyricsText).font(.headline).multilineTextAlignment(.center)
            }
            .foregroundColor(.white.opacity(0.7))
            .padding(.horizontal, 40)
        } else {
            ProgressView().tint(.white).accessibilityLabel("karaoke_lyrics_loading".localized)
        }
    }

    private var noLyricsText: String {
        options.enabled && UserDefaults.lyricsSource.supportsCustomLyricsView ? "karaoke_no_lyrics".localized : "karaoke_no_lyrics_source".localized
    }

    private func content(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout], screenWidth: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
            let currentMs = KaraokePlaybackTracker.shared.heardPositionMs()

            KaraokeScrollingLines(
                lyrics: lyrics,
                layouts: layouts,
                options: options,
                currentMs: currentMs,
                activeLineIndex: activeLineIndex(in: lyrics, at: currentMs),
                screenWidth: screenWidth
            )
        }
    }

    private func activeLineIndex(in lyrics: KaraokeLyricsDto, at currentMs: Int) -> Int? {
        guard !lyrics.lines.isEmpty else { return nil }
        for (index, line) in lyrics.lines.enumerated().reversed() {
            if currentMs >= line.startMs {
                return index
            }
        }
        return nil
    }

    @ViewBuilder private var closeButtonBackground: some View {
        if KaraokeGlass.isEnabled {
            KaraokeGlassCapsule()
        } else {
            Circle().fill(Color.white.opacity(0.12))
        }
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .padding(14)
                .background(closeButtonBackground)
        }
        .buttonStyle(.plain)
        .accessibilityLabel((showsControls ? "karaoke_minimize" : "karaoke_close").localized)
        .padding(.top, 50)
        .padding(.trailing, 20)
    }
}

@available(iOS 15.0, *)
private struct KaraokeScrollingLines: View {
    let lyrics: KaraokeLyricsDto
    let layouts: [KaraokeLineLayout]
    let options: KaraokeOptions
    let currentMs: Int
    let activeLineIndex: Int?
    let screenWidth: CGFloat

    private let horizontalPadding: CGFloat = 24
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let alignment = options.textAlignment.horizontalAlignment
        let flip: CGFloat = options.reversedDirection ? -1 : 1

        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: alignment, spacing: 28) {
                    Spacer().frame(height: 80)

                    ForEach(Array(layouts.enumerated()), id: \.offset) { index, layout in
                        KaraokeLineView(
                            layout: layout,
                            currentMs: currentMs,
                            isActiveLine: index == activeLineIndex,
                            availableWidth: max(0, screenWidth - horizontalPadding * 2),
                            alignment: alignment
                        )
                        .id(index)
                        .padding(.horizontal, horizontalPadding)
                        .scaleEffect(x: 1, y: flip)
                    }

                    KaraokeCreditsFooterView(lyrics: lyrics)
                        .scaleEffect(x: 1, y: flip)

                    Spacer().frame(height: 200)
                }
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                guard let activeLineIndex = activeLineIndex, activeLineIndex < lyrics.lines.count else { return }
                proxy.scrollTo(activeLineIndex, anchor: .center)
            }
            .onChange(of: activeLineIndex) { newIndex in
                guard let newIndex = newIndex, newIndex < lyrics.lines.count else { return }
                // Single-curve stand-in for SpicyLyrics' overshoot scroll.
                withAnimation(reduceMotion ? nil : .timingCurve(0.3, 1.4, 0.7, 1.0, duration: 0.8)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            // Flip the list and counter-flip rows; y-only so leading/trailing alignment isn't mirrored.
            .scaleEffect(x: 1, y: flip)
        }
        .environment(\.layoutDirection, lyrics.isRTL ? .rightToLeft : .leftToRight)
    }
}
