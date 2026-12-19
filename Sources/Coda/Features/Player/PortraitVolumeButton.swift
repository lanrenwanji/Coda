#if os(iOS)
import AVFAudio
import Combine
import Foundation
import SwiftUI

/// 二改：播放页底部的音量按钮（位于待播清单右侧）。
/// 点按弹出面板：真机使用系统音量滑轨，模拟器退回应用内音量。
struct PortraitVolumeButton: View {
    @EnvironmentObject private var player: PlayerService
    @StateObject private var volume = VolumeLevel()
    @State private var showsPopover = false
    var onInteraction: (() -> Void)?

    var body: some View {
        Button {
            onInteraction?()
            showsPopover.toggle()
        } label: {
            PlayerVolumeIcon(volume: volume.fraction, size: 15)
                .foregroundStyle(Color.primary.opacity(0.72))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.primary.opacity(0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("音量")
        .accessibilityValue("\(Int((volume.fraction * 100).rounded()))%")
        .accessibilityIdentifier("portraitVolumeButton")
        .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
            volumePopover
        }
    }

    private var volumePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("音量")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(Int((volume.fraction * 100).rounded()))%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            #if targetEnvironment(simulator)
            HStack(spacing: 10) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 13))
                PlayerSlider(fraction: Double(player.volume), fillColor: .primary,
                             trackColor: .primary.opacity(NowPlayingSliderStyle.trackOpacity),
                             trackHeight: 5,
                             onChanged: { player.volume = Float($0) },
                             onEnded: { player.volume = Float($0) })
                PlayerVolumeIcon(volume: Double(player.volume), size: 14)
            }
            #else
            IOSSystemVolumeSlider(trackHeight: 6, showsLevelIcon: true)
                .frame(height: 32)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 220)
        .modifier(PortraitVolumePopoverAdaptation())
    }
}

private final class VolumeLevel: ObservableObject {
    @Published var fraction: Double
    private var observation: NSKeyValueObservation?

    init() {
        fraction = Double(AVAudioSession.sharedInstance().outputVolume)
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) {
            [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fraction = Double(AVAudioSession.sharedInstance().outputVolume)
            }
        }
    }
}

private struct PortraitVolumePopoverAdaptation: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
        }
    }
}
#endif