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
            PlayerVolumeIcon(volume: displayedVolume, size: 15)
                .foregroundStyle(Color.primary.opacity(0.72))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.primary.opacity(0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("音量")
        .accessibilityValue("\(Int((displayedVolume * 100).rounded()))%")
        .accessibilityIdentifier("portraitVolumeButton")
        .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
            volumePopover
        }
    }

    private var displayedVolume: Double {
        #if targetEnvironment(simulator)
        Double(player.volume)
        #else
        volume.fraction
        #endif
    }

    private var volumePopover: some View {
        VStack(spacing: 8) {
            Text("音量")
                .font(.system(size: 13, weight: .semibold))
            Text("\(Int((displayedVolume * 100).rounded()))%")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            verticalVolumeSlider
                .padding(.top, 2)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(width: 112)
        .modifier(PortraitVolumePopoverAdaptation())
    }

    /// 二改 beta17：音量条改为竖向圆角胶囊，向上拖动增大音量。
    @ViewBuilder
    private var verticalVolumeSlider: some View {
        #if targetEnvironment(simulator)
        PlayerSlider(fraction: Double(player.volume), axis: .vertical, fillColor: .primary,
                     trackColor: .primary.opacity(NowPlayingSliderStyle.trackOpacity),
                     trackHeight: 10,
                     onChanged: { player.volume = Float($0) },
                     onEnded: { player.volume = Float($0) })
            .frame(width: 44, height: 170)
        #else
        IOSSystemVolumeSlider(trackHeight: 10, showsLevelIcon: false)
            .frame(width: 170, height: 44)
            .rotationEffect(.degrees(-90))
            .frame(width: 44, height: 170)
        #endif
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