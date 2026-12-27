import SwiftUI

/// Karaoke's page in settings, also opened from its screen: which model takes the vocals out, and the downloads.
struct KaraokeSettingsView: View {
    @State private var options = UserDefaults.karaokeSoundOptions
    @ObservedObject private var store = KaraokeModelStore.shared

    private var chosen: KaraokeModel {
        guard let model = options.model, model.isAvailable, store.isReady(model) else { return .builtIn }
        return model
    }

    var body: some View {
        List {
            Section(footer: Text((KaraokeFeature.isSupported ? "karaoke_footer" : "karaoke_needs_ios_16").localized)) {
                SettingsToggle(title: "karaoke".localized, icon: "music.mic", color: .pink, isOn: $options.enabled)
            }
            .disabled(!KaraokeFeature.isSupported)

            if KaraokeFeature.isSupported, options.enabled {
                Section(header: Text("karaoke_models_download".localized), footer: Text(usage)) {
                    ForEach(KaraokeModel.allCases.filter(\.isDownloaded)) { model in
                        KaraokeModelRow(model: model, state: store.state(of: model), chosen: chosen == model, choose: { choose(model) })
                    }
                }
                Section(header: Text("karaoke_models_built_in".localized), footer: Text("karaoke_models_built_in_footer".localized)) {
                    ForEach(KaraokeModel.allCases.filter { !$0.isDownloaded }) { model in
                        KaraokeModelRow(model: model, state: .ready, chosen: chosen == model, choose: { choose(model) })
                    }
                }
                Section(footer: Text("karaoke_credits".localized)) {
                    SettingsToggle(title: "karaoke_mobile_data".localized, icon: "antenna.radiowaves.left.and.right", color: .green, isOn: $options.mobileData)
                }
            }
            SpacerView()
        }
        .eeveeSettingsStyle()
        .onAppear { options = UserDefaults.karaokeSoundOptions }
        .onChange(of: options) { new in
            let old = UserDefaults.karaokeSoundOptions
            // the first-use sheet is not this page's to bring back.
            var new = new
            new.introSeen = old.introSeen || new.introSeen
            UserDefaults.karaokeSoundOptions = new
            if old.mobileData != new.mobileData { store.networkSettingChanged() }
            if old.enabled != new.enabled {
                if new.enabled { KaraokeFeature.activate() }
                if #available(iOS 16.0, *), !new.enabled {
                    KaraokeSession.shared.end()
                    KaraokeReturnButton.shared.hide()
                }
                KaraokeLyricsStore.shared.notify()
            }
        }
    }

    private var usage: String {
        let used = store.usedBytes
        return used > 0 ? "karaoke_models_used".localizeWithFormat(KaraokeModel.text(bytes: used)) : "karaoke_models_footer".localized
    }

    private func choose(_ model: KaraokeModel) {
        options.model = model
        if model.isDownloaded, !store.isReady(model) { store.download(model) }
    }
}

private struct KaraokeModelRow: View {
    let model: KaraokeModel
    let state: KaraokeModelStore.State
    let chosen: Bool
    /// Uses the model, after downloading it when it is not here.
    let choose: () -> Void

    private var store: KaraokeModelStore { .shared }
    private var canChoose: Bool { model.isAvailable && state == .ready }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(action: choose) {
                    HStack(spacing: 12) {
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(chosen ? EeveeTheme.accent : .secondary)
                            .opacity(canChoose ? 1 : 0.3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.title).foregroundColor(model.isAvailable ? .primary : .secondary)
                            Text(model.unavailableReason ?? model.subtitle).font(.footnote).foregroundColor(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .disabled(!canChoose)
                .accessibilityAddTraits(chosen ? .isSelected : [])
                if model.isDownloaded { button }
            }
            detail
        }
        .buttonStyle(BorderlessButtonStyle())
        .padding(.vertical, 4)
    }

    @ViewBuilder private var button: some View {
        switch state {
        case .missing(let kept):
            action(kept > 0 ? "karaoke_resume".localized : model.sizeText, "arrow.down.circle", label: "karaoke_download_name".localizeWithFormat(model.title), action: choose)
                .disabled(!model.isAvailable)
        case .failed:
            action("karaoke_retry".localized, "arrow.clockwise", label: "karaoke_download_name".localizeWithFormat(model.title), action: choose)
        case .downloading, .checking:
            action(nil, "pause.circle", label: "karaoke_stop_name".localizeWithFormat(model.title)) { store.pause(model) }
        case .ready:
            action(nil, "trash", label: "karaoke_delete_name".localizeWithFormat(model.title), color: .red) { askToDelete() }
        }
    }

    private func action(_ title: String?, _ symbol: String, label: String, color: Color = EeveeTheme.accent, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let title { Text(title) }
                Image(systemName: symbol)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundColor(color)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    @ViewBuilder private var detail: some View {
        switch state {
        case .downloading(let bytes, let waiting):
            progress(bytes)
            note(waiting ? (UserDefaults.karaokeSoundOptions.mobileData ? "karaoke_waiting_network" : "karaoke_waiting_wifi").localized : share(bytes))
        case .checking:
            note("karaoke_checking".localized)
        case .missing(let kept) where kept > 0:
            progress(kept)
            HStack {
                note("karaoke_paused_at".localizeWithFormat(share(kept)))
                Spacer()
                discard
            }
        case .failed(let message, let kept):
            HStack(alignment: .top) {
                note(message)
                Spacer()
                if kept > 0 { discard }
            }
        case .missing, .ready:
            EmptyView()
        }
    }

    private var discard: some View {
        Button("karaoke_discard".localized) { store.delete(model) }.font(.footnote).foregroundColor(.red)
    }

    private func progress(_ bytes: Int64) -> some View {
        ProgressView(value: min(1, Double(bytes) / Double(model.size))).accentColor(EeveeTheme.accent)
    }

    private func share(_ bytes: Int64) -> String {
        "karaoke_bytes_of".localizeWithFormat(KaraokeModel.text(bytes: bytes), model.sizeText)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundColor(.secondary)
    }

    private func askToDelete() {
        let alert = UIAlertController(title: "karaoke_delete_name".localizeWithFormat(model.title),
                                      message: "karaoke_delete_message".localizeWithFormat(model.sizeText), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel".uiKitLocalized, style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete".uiKitLocalized, style: .destructive) { _ in store.delete(model) })
        // over the karaoke screen too, whose sheet this page can be.
        KaraokeOverlayPresenter.topVC()?.present(alert, animated: true)
    }
}
