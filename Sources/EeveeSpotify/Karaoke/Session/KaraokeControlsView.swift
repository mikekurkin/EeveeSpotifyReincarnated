import SwiftUI
import UIKit

/// What the karaoke screen shows under the lyrics: the song, the mode, the pitch, playback, and the ways to Spotify.
@available(iOS 16.0, *)
struct KaraokeControlsView: View {
    /// Leaves the screen with karaoke going on, then does something else.
    let minimize: (_ then: (() -> Void)?) -> Void
    let end: () -> Void

    @ObservedObject private var session = KaraokeSession.shared
    @ObservedObject private var tv = KaraokeTV.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sheet: Sheet?
    private let feedback = UISelectionFeedbackGenerator()

    private enum Sheet: String, Identifiable {
        case intro, settings, tv
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 14) {
            header
            statusRow
            modes
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    pitch
                    Spacer(minLength: 0)
                    playback
                }
                VStack(spacing: 10) {
                    playback
                    pitch
                }
            }
            links
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: session.status)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .intro: KaraokeIntroView()
            case .settings: KaraokeSettingsSheet()
            case .tv: KaraokeTVSheet()
            }
        }
    }

    // MARK: - The song

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.track?.title ?? "")
                    .font(.headline)
                    .foregroundColor(.white)
                Text(session.track?.artist ?? "")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.7))
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                headerButton(tv.isShowing ? "tv.fill" : "tv", color: tv.isShowing ? EeveeTheme.accent : .white.opacity(0.7)) { sheet = .tv }
                    .accessibilityLabel("karaoke_tv".localized)
                    .accessibilityValue(tv.isShowing ? "karaoke_tv_showing".localized : "")
                headerButton("gearshape.fill", color: .white.opacity(0.7)) { sheet = .settings }
                    .accessibilityLabel("karaoke_settings".localized)
            }
        }
    }

    private func headerButton(_ symbol: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundColor(color)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder private var statusRow: some View {
        if let text = session.status.text {
            HStack(spacing: 8) {
                if session.status.isWaiting {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: "info.circle")
                }
                Text(text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .foregroundColor(.white.opacity(0.85))
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - The mode

    private var modes: some View {
        HStack(spacing: 4) {
            ForEach(KaraokeMode.allCases) { mode in
                let selected = session.mode == mode
                Button { choose(mode) } label: {
                    Text(mode.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundColor(selected ? .black : .white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Capsule().fill(selected ? Color.white : Color.clear))
                        .contentShape(Capsule())
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Capsule().fill(Color.white.opacity(0.14)))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: session.mode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("karaoke_mode".localized)
    }

    private func choose(_ mode: KaraokeMode) {
        guard mode != session.mode else { return }
        feedback.selectionChanged()
        session.setMode(mode)
        // karaoke starts with what comes with iOS, and this offers better, once.
        if mode != .original, !UserDefaults.karaokeSoundOptions.introSeen, let model = KaraokeModel.recommended {
            let hasOne = KaraokeModel.allCases.contains { $0.isDownloaded && KaraokeModelStore.shared.isReady($0) }
            UserDefaults.karaokeSoundOptions.introSeen = true
            if !hasOne, KaraokeModelStore.shared.state(of: model) != .ready { sheet = .intro }
        }
    }

    // MARK: - The pitch

    private var pitch: some View {
        HStack(spacing: 0) {
            pitchButton("minus", by: -1)
            Button {
                feedback.selectionChanged()
                session.setSemitones(0)
            } label: {
                VStack(spacing: 0) {
                    Text("karaoke_pitch".localized)
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.7))
                    Text(pitchText)
                        .font(.headline.monospacedDigit())
                        .foregroundColor(.white)
                }
                .lineLimit(1)
                .frame(minWidth: 48, minHeight: 48)
                .contentShape(Rectangle())
            }
            pitchButton("plus", by: 1)
        }
        .background(Capsule().fill(Color.white.opacity(0.14)))
        .opacity(SpeedPitch.pitchAvailable ? 1 : 0.4)
        .disabled(!SpeedPitch.pitchAvailable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("karaoke_pitch".localized)
        .accessibilityValue("karaoke_semitones".localizeWithFormat(pitchText))
        .accessibilityHint("karaoke_pitch_hint".localized)
        .accessibilityAdjustableAction { direction in
            session.setSemitones(session.semitones + (direction == .increment ? 1 : -1))
        }
        .accessibilityAction { session.setSemitones(0) }
    }

    private var pitchText: String {
        session.semitones > 0 ? "+\(session.semitones)" : session.semitones < 0 ? "−\(-session.semitones)" : "0"
    }

    private func pitchButton(_ symbol: String, by step: Int) -> some View {
        Button {
            feedback.selectionChanged()
            session.setSemitones(session.semitones + step)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .disabled(!KaraokeSession.pitchRange.contains(session.semitones + step))
    }

    // MARK: - Playback

    @ViewBuilder private var playback: some View {
        if session.hasPlayer {
            HStack(spacing: 4) {
                playbackButton("backward.fill", label: "karaoke_previous".localized, size: 20) { KaraokePlayer.previous() }
                playbackButton(session.isPaused ? "play.fill" : "pause.fill",
                               label: (session.isPaused ? "karaoke_play" : "karaoke_pause").localized, size: 28) { session.togglePause() }
                playbackButton("forward.fill", label: "karaoke_next".localized, size: 20) { KaraokePlayer.next() }
            }
        }
    }

    private func playbackButton(_ symbol: String, label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundColor(.white)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    // MARK: - Ways out

    private var links: some View {
        HStack(spacing: 8) {
            // without the dispatcher nothing could open them.
            if CustomTabs.dispatcher != nil {
                link("karaoke_add_songs".localized, "plus.magnifyingglass") {
                    minimize { KaraokeOverlayPresenter.openSpotify("spotify:search", title: "karaoke_add_songs".localized, closingPlayer: true) }
                }
                link("tab_queue".localized, "list.bullet") {
                    minimize { KaraokeOverlayPresenter.openSpotify("spotify:now-playing:queue", title: "tab_queue".localized, closingPlayer: false) }
                }
            }
            link("karaoke_end_short".localized, "xmark", label: "karaoke_end".localized, action: end)
        }
    }

    private func link(_ title: String, _ symbol: String, label: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                Text(title).lineLimit(1).minimumScaleFactor(0.7)
            }
            .font(.footnote.weight(.semibold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Capsule().strokeBorder(Color.white.opacity(0.25)))
            .contentShape(Capsule())
        }
        .accessibilityLabel(label ?? title)
    }
}

/// Shown once, over karaoke that already runs on what comes with iOS.
@available(iOS 16.0, *)
private struct KaraokeIntroView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.mic")
                .font(.system(size: 40, weight: .semibold))
                .foregroundColor(EeveeTheme.accent)
                .padding(.top, 28)
                .accessibilityHidden(true)
            Text("karaoke_intro_title".localized)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            if let model = KaraokeModel.recommended {
                Text("karaoke_intro_text".localizeWithFormat(model.title, model.sizeText))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    UserDefaults.karaokeSoundOptions.model = model
                    KaraokeModelStore.shared.download(model)
                    dismiss()
                } label: {
                    Text("karaoke_download_size".localizeWithFormat(model.sizeText))
                        .fontWeight(.semibold)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Capsule().fill(EeveeTheme.accent))
                }
            }
            Button { dismiss() } label: {
                Text("karaoke_start_now".localized).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44)
            }
            .foregroundColor(.primary)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

@available(iOS 16.0, *)
private struct KaraokeSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            KaraokeSettingsView()
                .navigationTitle("karaoke".localized)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done".uiKitLocalized) { dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
        .accentColor(EeveeTheme.accent)
        .preferredColorScheme(.dark)
    }
}
