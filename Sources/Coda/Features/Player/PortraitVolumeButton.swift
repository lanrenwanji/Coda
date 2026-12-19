#if os(iOS)
import AVFAudio
import Combine
import Foundation
import SwiftUI

/// 二改 beta19：音量面板改为无箭头的自绘浮层，宽度随内容收缩。
final class PortraitVolumePanelModel: ObservableObject {
    static let shared = PortraitVolumePanelModel()
    @Published var isPresented = false
    @Published var anchor: CGRect = .zero

    func present(anchor: CGRect) {
        self.anchor = anchor
        withAnimation(.easeOut(duration: 0.18)) { isPresented = true }
    }

    func dismiss() {
        guard isPresented else { return }
        withAnimation(.easeOut(duration: 0.16)) { isPresented = false }
    }
}

/// 二改：播放页底部的音量按钮（位于待播清单右侧）。
/// 点按弹出竖向音量面板：真机使用系统音量滑轨，模拟器退回应用内音量。
struct PortraitVolumeButton: View {
    @EnvironmentObject private var player: PlayerService
    @StateObject private var volume = VolumeLevel()
    @ObservedObject private var panel = PortraitVolumePanelModel.shared
    @State private var anchorFrame: CGRect = .zero
    var onInteraction: (() -> Void)?

    var body: some View {
        Button {
            onInteraction?()
            if panel.isPresented {
                panel.dismiss()
            } else {
                panel.present(anchor: anchorFrame)
            }
        } label: {
            PlayerVolumeIcon(volume: displayedVolume, size: 15)
                .foregroundStyle(Color.primary.opacity(0.72))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.primary.opacity(0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: VolumeButtonFrameKey.self,
                                       value: proxy.frame(in: .global))
            }
        }
        .onPreferenceChange(VolumeButtonFrameKey.self) { anchorFrame = $0 }
        .accessibilityLabel("音量")
        .accessibilityValue("\(Int((displayedVolume * 100).rounded()))%")
        .accessibilityIdentifier("portraitVolumeButton")
    }

    private var displayedVolume: Double {
        #if targetEnvironment(simulator)
        Double(player.volume)
        #else
        volume.fraction
        #endif
    }
}

private struct VolumeButtonFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

/// 二改 beta19：无三角箭头的紧凑竖向音量面板，宽度由内容决定。
struct PortraitVolumePanelOverlay: View {
    @ObservedObject private var model = PortraitVolumePanelModel.shared

    var body: some View {
        GeometryReader { geo in
            let anchor = model.anchor.width > 0
                ? model.anchor
                : CGRect(x: geo.size.width - 60, y: geo.size.height - 120, width: 34, height: 34)
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { model.dismiss() }
                PortraitVolumePanelContent()
                    .offset(x: anchor.midX - geo.size.width / 2,
                            y: -(geo.size.height - anchor.minY + 10))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .transition(.opacity)
    }
}

private struct PortraitVolumePanelContent: View {
    @EnvironmentObject private var player: PlayerService
    @StateObject private var volume = VolumeLevel()

    private var displayedVolume: Double {
        #if targetEnvironment(simulator)
        Double(player.volume)
        #else
        volume.fraction
        #endif
    }

    var body: some View {
        VStack(spacing: 6) {
            Text("音量")
                .font(.system(size: 13, weight: .semibold))
            Text("\(Int((displayedVolume * 100).rounded()))%")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            verticalVolumeSlider
                .padding(.top, 2)
            PlayerVolumeIcon(volume: displayedVolume, size: 13)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 16)
                // SF Symbol 的声波让图形视觉重心偏左，补 2pt 与竖向音量条中心对齐。
                .offset(x: 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .fixedSize(horizontal: true, vertical: true)
        .background {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                }
                .contentShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                .onTapGesture {}
        }
        .shadow(color: .black.opacity(0.32), radius: 20, x: 0, y: 10)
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
#endif