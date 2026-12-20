import SwiftUI
#if os(iOS)
import AVFAudio
#endif

#if os(iOS)
// SPDX-License-Identifier: GPL-3.0-only
// Motion adapted from youshen2/MeloX at 09713edb847a0f0a3515a34f779cc630d4fe5985:
// NowPlayingMotionSpec.swift and the shared overlay in NowPlayingView.swift.
// See ThirdPartyNotices/MeloX.md for iOS 16 and renderer adaptations.
private enum PortraitPageMotion {
    static func artwork(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: 0.30)
    }

    static func lyricsSpatial(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .interpolatingSpring(mass: 1, stiffness: 350, damping: 40, initialVelocity: 0)
    }

    static func opacity(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: 0.18)
    }

    static func header(presented: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: presented ? 0.40 : 0.24).delay(presented ? 0.08 : 0)
    }

    static func smooth(duration: Double) -> Animation {
        if #available(iOS 17, *) { return .smooth(duration: duration) }
        // No-bounce spring fallback for the physical iPad on iPadOS 16.
        return .spring(response: duration, dampingFraction: 1)
    }
}
#endif

/// Immersive full-window now-playing page: artwork-driven flowing backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void
    let backgroundColorScheme: ColorScheme

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingThenAction) private var dismissNowPlayingThenAction
    #endif

    @Environment(\.accessibilityReduceMotion) private var reducePlayerMotion
    @ScaledMetric(relativeTo: .title3) private var iPadMetadataHeight: CGFloat = 56
    #if os(iOS)
    // Restore the last explicit lyric/artwork choice across presentations and launches.
    @AppStorage("player.singleColumnLyricsVisible") private var showsSingleColumnLyrics = true
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    @StateObject private var motionCover = MotionCoverModel()
    @ObservedObject private var volumePanel = PortraitVolumePanelModel.shared
    @State private var portraitLyricsEntrancePresented = true
    @State private var portraitLyricsEntranceStartedAt: ContinuousClock.Instant?
    @State private var portraitLyricsExitStartedAt: ContinuousClock.Instant?
    @State private var portraitPreparedLyricsTrackID: Int?
    @State private var portraitArtworkPageFrame: CGRect = .zero
    @State private var portraitControlsCollapsed = false
    @State private var portraitControlsHeight: CGFloat = 320
    @State private var portraitControlsActivityGeneration = 0
    @State private var portraitControlsInteractionActive = false
    /// The page kept behind the large artwork. Closing a panel to the artwork
    /// keeps that panel until its exit finishes; only then do the lyrics load
    /// behind the artwork, so no switch ever passes through them.
    @State private var portraitPageBehindArtwork: NowPlayingContentPage = .lyrics
    /// The artwork state before the current update; onChange refreshes it
    /// after the render, so a switch away from the artwork still reads true.
    @State private var portraitArtworkWasShown = false
    /// 二改 beta22：封面模式（卡片封面/全屏封面）持久保存，跨页面与重启恢复上次选择。
    @AppStorage("player.portraitArtworkFullscreen") private var portraitArtworkFullscreen = false
    @Environment(\.accessibilityVoiceOverEnabled) private var playerVoiceOverEnabled
    #endif
    @State private var showLyricsOnMobile = false
    private enum IPadPanel { case lyrics, queue, comments }
    private enum PortraitPlaybackMode { case cover, lyrics }
    @State private var iPadPanel: IPadPanel = .lyrics
    @State private var iPadComments: SongCommentsStore?
    @State private var playlistTrack: Track?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                #if os(iOS)
                NowPlayingTouchShield()
                    .ignoresSafeArea()
                #endif
                backdrop(size: geo.size, safeAreaTop: geo.safeAreaInsets.top)

                #if os(iOS)
                if usesPortraitLayout(size: geo.size) {
                    portraitLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                if usesPortraitLayout(size: geo.size), portraitShowsArtwork {
                    portraitArtworkCoverTapRegion(size: geo.size, safeAreaTop: geo.safeAreaInsets.top)
                }
                if volumePanel.isPresented {
                    PortraitVolumePanelOverlay()
                        .zIndex(1000)
                }
                #else
                if geo.size.width < WindowLayout.singleColumnPlayerWidth {
                    compactLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #endif
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            // 二改 beta18：同时固定高度并顶对齐，横屏下不再出现内容被整体
            // 居中下移、封面从中部开始并被底部裁掉的问题。
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .environment(\.playlistPanelSelected, playlistTrack != nil)
            .environment(\.colorScheme,
                isQQLyricPageActive(size: geo.size) && settings.lyricStyle == .qqLight ? .light : .dark)
            #if os(iOS)
            // 浅色轻盈歌词页使用浅色状态栏；其余页面保持深色。
            .preferredColorScheme(UIDevice.current.userInterfaceIdiom == .pad ? nil
                : (isQQLyricPageActive(size: geo.size) && settings.lyricStyle == .qqLight ? .light : .dark))
            #endif
            #if os(macOS)
            .overlay(alignment: .top) {
                DesktopPlayerHandle(close: close)
                    .padding(.top, NowPlayingSplitGeometry.verticalInset(height: geo.size.height))
            }
            #endif

        }
        #if os(macOS)
        .environment(\.colorScheme, .dark)
        #endif
        #if os(iOS)
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openTrackDestination(.downloaded) },
            enabled: player.showNowPlaying))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying))
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        .task(id: player.currentTrack?.id) {
            await player.loadCurrentLyricsIfNeeded()
        }
        .task(id: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: motionCoverEnabled,
                                     presented: player.showNowPlaying)) {
            // Browsing never triggers a lookup, and the cover stays in place
            // while the closing page animates away.
            guard player.showNowPlaying else { return }
            await motionCover.load(motionCoverEnabled ? player.currentTrack : nil)
        }
        .onChange(of: player.showNowPlaying) { shown in
            if !shown { volumePanel.dismiss() }
        }
        .onDisappear { volumePanel.dismiss() }
        #endif
        .onChange(of: player.currentTrack?.id) { _ in
            if playlistTrack != nil { playlistTrack = player.currentTrack }
            iPadComments = iPadPanel == .comments
                ? player.currentTrack.map { SongCommentsStore(track: $0) } : nil
        }
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func openTrackDestination(_ destination: Destination) {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad,
           player.showNowPlaying,
           let dismissThen = dismissNowPlayingThenAction {
            dismissThen.perform { onOpenDestination(destination) }
            return
        }
        #endif
        onOpenDestination(destination)
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL)
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        artworkImage == nil ? .fallback : loadedArtworkColors
        #endif
    }

    /// 二改：当前是否处于 QQ 音乐「深色轻盈 / 浅色轻盈」歌词页。
    private func isQQLyricPageActive(size: CGSize) -> Bool {
        guard settings.lyricStyle.isQQ, iPadPanel == .lyrics, playlistTrack == nil else { return false }
        #if os(iOS)
        if usesPortraitLayout(size: size) { return !portraitShowsArtwork }
        #endif
        return true
    }

    @ViewBuilder
    private func backdrop(size: CGSize, safeAreaTop: CGFloat = 0) -> some View {
        if isQQLyricPageActive(size: size) {
            QQLyricBackdrop(light: settings.lyricStyle == .qqLight, artworkImage: artworkImage, tint: colors.primary)
                .transition(.opacity)
        } else {
            #if os(iOS)
            let immersive = showsMotionCover(size: size)
            #else
            let immersive = false
            #endif
            // The flowing background rests while the motion cover hides it.
            NowPlayingFluidBackground(artwork: artworkImage, artworkKey: player.currentTrack?.album.picUrl,
                                      colors: colors, playing: player.isPlaying && !immersive)
                .environment(\.colorScheme, backgroundColorScheme)
                #if os(iOS)
                .overlay {
                    if let cover = motionCover.cover, usesPortraitLayout(size: size) {
                        // Mounted but paused behind the lyrics, so returning to the
                        // artwork shows a frame at once.
                        NowPlayingMotionCover(cover: cover,
                                              playing: player.isPlaying && player.showNowPlaying
                                                && portraitShowsArtwork && usesPortraitLayout(size: size),
                                              topInset: safeAreaTop,
                                              onReady: { motionCover.markReady(cover) })
                            .opacity(immersive ? 1 : 0)
                            .animation(.easeInOut(duration: 0.45), value: immersive)
                            .id(cover.url)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.45), value: motionCover.cover)
                .overlay {
                    // 二改 beta19：封面页默认是圆角封面卡片浮在虚化背景上；
                    // 点击卡片进入全屏后改为锁屏同款满屏铺满封面，歌曲信息与
                    // 底部播放控件仍保持在封面之上，不被遮挡。
                    if usesPortraitLayout(size: size), portraitShowsArtwork {
                        let card = portraitArtworkCardLayout(size: size, safeAreaTop: safeAreaTop)
                        ZStack {
                            if portraitArtworkFullscreen {
                                if !showsMotionCover(size: size) {
                                    NowPlayingFullBleedArtwork(image: artworkImage, topInset: safeAreaTop)
                                }
                            } else {
                                NowPlayingArtworkCardBackdrop(image: artworkImage,
                                                              cardRect: card.frame,
                                                              cornerRadius: card.cornerRadius)
                            }
                        }
                        .transition(.opacity)
                        .ignoresSafeArea()
                    }
                }
                .overlay {
                    if usesPortraitLayout(size: size), portraitShowsArtwork {
                        // 二改 beta25：全屏封面模式下不把空余区域压黑，保留锁屏同款整屏虚化背景；
                        // 仅保留很轻的上下过渡保证白色文字可读。
                        LinearGradient(
                            stops: portraitArtworkFullscreen
                                ? [
                                    .init(color: .black.opacity(0.12), location: 0),
                                    .init(color: .black.opacity(0), location: 0.18),
                                    .init(color: .black.opacity(0), location: 0.68),
                                    .init(color: .black.opacity(0.32), location: 1),
                                ]
                                : [
                                    .init(color: .black.opacity(0.28), location: 0),
                                    .init(color: .black.opacity(0.06), location: 0.22),
                                    .init(color: .black.opacity(0), location: 0.45),
                                    .init(color: .black.opacity(0.20), location: 0.66),
                                    .init(color: .black.opacity(0.72), location: 1),
                                ],
                            startPoint: .top, endPoint: .bottom
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .ignoresSafeArea()
                    }
                }
                .animation(.easeInOut(duration: 0.24), value: portraitShowsArtwork)
                .animation(.easeInOut(duration: 0.28), value: portraitArtworkFullscreen)
                #endif
        }
    }

    #if os(iOS)
    private struct MotionCoverRequest: Equatable {
        let trackID: Int?
        let enabled: Bool
        let presented: Bool
    }

    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && settings.motionCoverEnabled && !reducePlayerMotion
    }

    /// The artwork page is filled by the motion cover. Until its first frame
    /// is ready the still cover stays.
    private func showsMotionCover(size: CGSize) -> Bool {
        motionCover.isReady(for: player.currentTrack) && portraitShowsArtwork
            && usesPortraitLayout(size: size) && portraitArtworkFullscreen
    }

    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1536)
    }

    private func loadArtwork() async {
        loadedArtworkColors = .fallback
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtwork = CachedImageState()
            return
        }
        loadedArtwork = CachedImageState(url: url)
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image { applyArtwork(image, for: url, cacheKey: urlString) }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        loadedArtwork.finish(image, for: url)
        loadedArtworkColors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
    }
    #endif

    // MARK: - Layouts

    /// Slider dimensions shared across devices; the iPhone also uses this spacing rhythm.
    private struct ControlMetrics {
        let scale: CGFloat
        let progressBase: CGFloat
        init(width: CGFloat, decorated: Bool = false) {
            scale = min(1.15, max(0.95, width / 356))
            progressBase = decorated ? 72 : 50
        }
        init(scale: CGFloat, decorated: Bool = false) {
            self.scale = scale
            progressBase = decorated ? 72 : 50
        }
        var progressHeight: CGFloat { progressBase * scale }
        var progressGap: CGFloat { 16 * scale }
        var transportHeight: CGFloat { 72 * scale }
        var transportGap: CGFloat { 14 * scale }
        var volumeHeight: CGFloat { 28 * scale }
        var utilityGap: CGFloat { 4 * scale }
        var utilityHeight: CGFloat { 44 * scale }
        var trackHeight: CGFloat { 7 * scale }
        var totalHeight: CGFloat { (progressBase + 146) * scale }
    }

    private func playbackControls<Utility: View>(width: CGFloat, animated: Bool = false,
                                                 metrics: ControlMetrics? = nil,
                                                 @ViewBuilder utility: () -> Utility) -> some View {
        let metrics = metrics ?? ControlMetrics(width: width,
            decorated: settings.progressBarStyle != LyraProgressBarStyle.none)
        return VStack(spacing: 0) {
            controlLayer(animated: animated, offset: 180, showDelay: 0.025, hideDelay: 0.075) {
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                                   trackHeight: metrics.trackHeight)
            }
            Color.clear.frame(height: metrics.progressGap)
            controlLayer(animated: animated, offset: 165, showDelay: 0.05, hideDelay: 0.05) {
                PlayerTransportControls(width: width, height: metrics.transportHeight)
            }
            Color.clear.frame(height: metrics.transportGap)
            controlLayer(animated: animated, offset: 128, showDelay: 0.10, hideDelay: 0) {
                utility().frame(height: metrics.utilityHeight)
            }
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func controlLayer<Content: View>(animated: Bool, offset: CGFloat,
                                             showDelay: Double, hideDelay: Double,
                                             @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        if animated {
            portraitControlLayer(offset: offset, showDelay: showDelay, hideDelay: hideDelay, content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }

    @ViewBuilder
    private func regularLayout(size: CGSize) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneRegularLayout(size: size)
        } else {
            iPadRegularLayout(size: size)
        }
        #else
        desktopRegularLayout(size: size)
        #endif
    }

    private func usesPortraitLayout(size: CGSize) -> Bool {
        #if os(iOS)
        return size.width < 600 || size.height > size.width
        #else
        return false
        #endif
    }

    private func singleColumnTrackHeader(width: CGFloat) -> some View {
        HStack(spacing: 12) {
            #if os(iOS)
            portraitArtworkLink(size: 72, expanded: false)
            #else
            artworkView(size: 72, cornerRadius: 12)
            #endif
            NowPlayingTrackInfoRow(
                onOpenDestination: openTrackDestination,
                largeMetadata: true,
                usesPortraitHeaderSizing: true,
                movesMoreToDeviceRow: true,
                showsMoreBesideFavorite: true,
                metadataWidth: max(0, width - 72 - 12 - (player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small)),
                onAddToPlaylist: togglePlaylistPanel
            )
            .frame(maxWidth: .infinity)
        }
        .frame(width: width)
        .frame(minHeight: max(72, iPadMetadataHeight))
        .fixedSize(horizontal: false, vertical: true)
    }

    #if os(iOS)
    /// Shared vertical composition for iPad portrait and iPhone. The viewport
    /// reuses the landscape panels while the controls keep their own space.
    private func portraitLayout(size: CGSize) -> some View {
        portraitControlsAutoHide(portraitLayoutContent(size: size), showsArtwork: portraitShowsArtwork)
    }

    private var portraitShowsArtwork: Bool {
        !showsSingleColumnLyrics && iPadPanel == .lyrics && playlistTrack == nil
    }

    /// The playback controls float over the lyrics and fade out after 3s of
    /// inactivity while playing. Shared by iPhone portrait and landscape.
    private func portraitControlsAutoHide<Content: View>(_ content: Content, showsArtwork: Bool) -> some View {
        content
            .onPreferenceChange(PortraitControlsHeightKey.self) { height in
                if height > 0 { portraitControlsHeight = height }
            }
            // Rotation swaps the layout subtree; keep the remembered collapse
            // state and only restart the idle timer. Artwork mode always shows them.
            .onAppear {
                if showsArtwork { registerPortraitControlsActivity() } else { restartPortraitControlsIdleTimer() }
            }
            .onChange(of: player.showNowPlaying) { shown in
                if shown { registerPortraitControlsActivity() }
            }
            .onChange(of: iPadPanel) { _ in registerPortraitControlsActivity() }
            .onChange(of: playlistTrack?.id) { _ in registerPortraitControlsActivity() }
            .onChange(of: usesPortraitLyricsInterface) { usesLyrics in
                // A track change clears lyrics while the next ones load; keep
                // collapsed controls hidden then. Reveal only for a song without lyrics.
                if usesLyrics || player.lyrics == nil {
                    restartPortraitControlsIdleTimer()
                } else {
                    registerPortraitControlsActivity()
                }
            }
            .onChange(of: player.currentTrack?.id) { _ in restartPortraitControlsIdleTimer() }
            .onChange(of: player.isPlaying) { _ in registerPortraitControlsActivity() }
            .onChange(of: playerVoiceOverEnabled) { _ in registerPortraitControlsActivity() }
            .task(id: portraitControlsActivityGeneration) {
                guard !showsArtwork, player.isPlaying, usesPortraitLyricsInterface, !portraitControlsCollapsed,
                      !playerVoiceOverEnabled, !portraitControlsInteractionActive else { return }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard !Task.isCancelled, usesPortraitLyricsInterface else { return }
                setPortraitControlsVisible(false)
            }
    }

    private func portraitLayoutContent(size: CGSize) -> some View {
        let screenBounds = UIScreen.main.bounds
        let screenNarrowWidth = min(screenBounds.width, screenBounds.height)
        let viewportWidth = min(size.width, screenNarrowWidth > 0 ? screenNarrowWidth : size.width)
        let isNarrow = viewportWidth < 600
        let inset: CGFloat = isNarrow ? 24 : min(72, viewportWidth * 0.06)
        let width = max(0, min(viewportWidth - inset * 2, 960))
        // The header and panels share the progress bar's width, as on Mac.
        let contentWidth = portraitControlsWidth(availableWidth: width)
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        let showsArtwork = !showsSingleColumnLyrics && showsFullControls
        let lyricsVisible = !showsArtwork && portraitLyricsEntrancePresented
        let showsCollapsedProgressDecoration = showsFullControls && usesPortraitLyricsInterface
            && portraitControlsCollapsed && settings.progressBarStyle != LyraProgressBarStyle.none
        // Lyrics, comments, queue and playlist are independent pages: the
        // artwork switches straight to a panel and back, never via the lyrics.
        let contentPage = currentContentPage
        let displayedPage = showsArtwork ? portraitPageBehindArtwork : contentPage
        let trackID = player.currentTrack?.id
        let lyricsPrepared = !showsFullControls || player.lyrics?.isEmpty != false
            || portraitPreparedLyricsTrackID == trackID
        return ZStack(alignment: .bottom) {
            // Keep the lyric viewport alive across artwork toggles. Recreating
            // its native text hosts during the transition stalls the first frames.
            VStack(spacing: isNarrow ? Theme.Spacing.small : Theme.Spacing.component) {
                singleColumnTrackHeader(width: contentWidth)
                .offset(y: showsArtwork && !reducePlayerMotion ? 40 : 0)
                .opacity(showsArtwork ? 0 : 1)
                .animation(PortraitPageMotion.header(presented: !showsArtwork, reduced: reducePlayerMotion),
                           value: showsArtwork)

                // Pages crossfade only while the panel is on screen; a page
                // chosen from the artwork is in place before the panel appears.
                playbackContentPanel(page: displayedPage,
                                     animated: !showsArtwork && !portraitArtworkWasShown)
                    .environment(\.nowPlayingLyricsPresented, !showsArtwork)
                    .environment(\.nowPlayingLyricsInitialFocusPrepared, {
                        guard player.currentTrack?.id == trackID else { return }
                        portraitPreparedLyricsTrackID = trackID
                    })
                    .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                        isVisible: !portraitControlsCollapsed,
                        bottomOverlayHeight: portraitControlsHeight,
                        onVisibilityChange: { setPortraitControlsVisible($0) },
                        onInteraction: togglePortraitControlsFromTap
                    ) : nil)
                    .padding(.bottom, usesPortraitLyricsInterface ? 0 : portraitControlsHeight)
                    // As on Mac, lyrics, comments, queue and playlist panels
                    // start at the header's leading edge with no own gutter.
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .overlay(alignment: .bottomTrailing) {
                        if iPadPanel == .lyrics && playlistTrack == nil {
                            iPadLyricsAnnotationButtons
                                .offset(y: portraitControlsCollapsed ? 64 : -portraitControlsHeight)
                                .scaleEffect(portraitControlsCollapsed ? 0.82 : 1)
                                .opacity(portraitControlsCollapsed ? 0 : 1)
                                .allowsHitTesting(!portraitControlsCollapsed)
                                .accessibilityHidden(portraitControlsCollapsed)
                                .animation(portraitInterfaceAnimation(duration: 0.24,
                                    delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                        }
                    }
                    .layoutPriority(-1)
                    .scaleEffect(!lyricsVisible && !reducePlayerMotion ? 0.90 : 1)
                    .animation(PortraitPageMotion.lyricsSpatial(reduced: reducePlayerMotion), value: lyricsVisible)
                    .opacity(lyricsVisible ? 1 : 0)
                    .animation(PortraitPageMotion.opacity(reduced: reducePlayerMotion), value: lyricsVisible)
            }
            .frame(width: contentWidth)
            .allowsHitTesting(!showsArtwork)
            .accessibilityHidden(showsArtwork)

            portraitArtworkContent(width: width)
                .offset(y: showsArtwork || reducePlayerMotion ? 0 : -300)
                .opacity(showsArtwork ? 1 : 0)
                .allowsHitTesting(showsArtwork)
                .accessibilityHidden(!showsArtwork)
                .animation(reducePlayerMotion ? nil : PortraitPageMotion.smooth(
                    duration: showsArtwork ? 0.22 : 0.24).delay(showsArtwork ? 0.07 : 0), value: showsArtwork)

            // One controls tree remains in place for both content presentations.
            Group {
                if showsFullControls {
                    portraitPlaybackControls(width: width, allowsArtwork: true)
                } else {
                    portraitUtilityBar(allowsArtwork: true)
                        .frame(width: portraitControlsWidth(availableWidth: width),
                               height: ControlMetrics(width: portraitControlsWidth(availableWidth: width)).utilityHeight)
                }
            }
            .background {
                GeometryReader { controls in
                    Color.clear.preference(key: PortraitControlsHeightKey.self, value: controls.size.height)
                }
            }
            .allowsHitTesting(!showsFullControls || !portraitControlsCollapsed)
            .accessibilityHidden(showsFullControls && portraitControlsCollapsed)

            // 二改 beta18：歌词页自动隐藏控件后，底部仍保留进度条装扮。
            if showsCollapsedProgressDecoration {
                portraitCollapsedProgressDecoration(width: contentWidth)
                    .transition(.opacity)
            }
        }
        .frame(width: width)
        .background {
            portraitArtworkContent(width: width, measuresArtwork: true)
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay {
            portraitSharedArtwork(expanded: showsArtwork, headerLeading: (width - contentWidth) / 2)
        }
        .coordinateSpace(name: "NowPlayingPortraitArtwork")
        .onPreferenceChange(PortraitArtworkFrameKey.self) { frame in
            guard frame.width > 0, frame.height > 0,
                  frame.minX.isFinite, frame.minY.isFinite,
                  frame.width.isFinite, frame.height.isFinite else { return }
            if abs(frame.minX - portraitArtworkPageFrame.minX) > 0.5
                || abs(frame.minY - portraitArtworkPageFrame.minY) > 0.5
                || abs(frame.width - portraitArtworkPageFrame.width) > 0.5
                || abs(frame.height - portraitArtworkPageFrame.height) > 0.5 {
                portraitArtworkPageFrame = frame
            }
        }
        .padding(.top, UIDevice.current.userInterfaceIdiom == .pad ? 64 : 34)
        .padding(.bottom, 8)
        .frame(width: viewportWidth, height: size.height)
        .clipped()
        .onChange(of: contentPage) { page in
            if !showsArtwork { portraitPageBehindArtwork = page }
        }
        .onAppear { portraitArtworkWasShown = showsArtwork }
        .onChange(of: showsArtwork) { expanded in
            portraitArtworkWasShown = expanded
            registerPortraitControlsActivity()
            if !expanded {
                portraitPageBehindArtwork = contentPage
            }
            if expanded {
                portraitLyricsExitStartedAt = .now
                portraitLyricsEntrancePresented = false
                portraitLyricsEntranceStartedAt = nil
            } else {
                // Reversing an unfinished exit continues immediately.
                let reversesExit = portraitLyricsExitStartedAt.map {
                    $0.duration(to: .now) < .seconds(0.18)
                } ?? false
                portraitLyricsEntrancePresented = reversesExit || reducePlayerMotion
                portraitLyricsEntranceStartedAt = .now
            }
        }
        .task(id: showsArtwork) {
            guard showsArtwork, portraitPageBehindArtwork != .lyrics else { return }
            do { try await Task.sleep(for: .seconds(0.6)) } catch { return }
            guard showsArtwork else { return }
            portraitPageBehindArtwork = .lyrics
        }
        .task(id: PortraitLyricsEntranceID(expanded: showsArtwork, trackID: trackID, prepared: lyricsPrepared)) {
            guard !showsArtwork, !portraitLyricsEntrancePresented else { return }
            await Task.yield()
            let start = portraitLyricsEntranceStartedAt ?? .now
            let deadline = start.advanced(by: .seconds(reducePlayerMotion ? 0 : lyricsPrepared ? 0.07 : 0.35))
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining > .zero { try await Task.sleep(for: remaining) }
                try Task.checkCancellation()
            } catch { return }
            portraitLyricsEntrancePresented = true
        }
        .accessibilityIdentifier("portraitNowPlaying")
    }

    /// 二改 beta19：卡片封面与点击热区共用同一套几何，确保圆角卡片的实际
/// 位置/尺寸和可点区域完全一致。
    private func portraitArtworkCardLayout(size: CGSize, safeAreaTop: CGFloat) -> (frame: CGRect, cornerRadius: CGFloat) {
        let ratio = artworkImage.flatMap { image -> CGFloat? in
            guard image.size.width > 0 else { return nil }
            return max(0.55, min(2.0, image.size.height / image.size.width))
        } ?? 1
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let horizontalInset: CGFloat = isPad
            ? min(72, max(32, size.width * 0.06))
            : max(20, min(28, size.width * 0.06))
        let layoutWidth = min(max(0, size.width - horizontalInset * 2), 960)
        let metricsWidth = portraitControlsWidth(availableWidth: layoutWidth)
        let metrics = ControlMetrics(width: metricsWidth,
            decorated: settings.progressBarStyle != LyraProgressBarStyle.none)
        let controlsHeight = metrics.progressHeight + metrics.progressGap
            + metrics.transportHeight + metrics.transportGap + metrics.utilityHeight
        let metadataBlockHeight = iPadMetadataHeight + 32
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        let resolvedSafeTop = max(safeAreaTop, window?.safeAreaInsets.top ?? 0)
        let top = resolvedSafeTop + NowPlayingPresentationMetrics.indicatorTopSpacing
            + NowPlayingPresentationMetrics.indicatorHeight + 32
        let maxBottom = size.height - controlsHeight - metadataBlockHeight - 8
        let availableHeight = max(140, maxBottom - top)
        let widthLimit = max(0, size.width - horizontalInset * 2)
        let cardWidth = max(1, min(widthLimit, availableHeight / ratio))
        let cardHeight = cardWidth * ratio
        let frame = CGRect(x: (size.width - cardWidth) / 2, y: top,
                           width: cardWidth, height: cardHeight)
        return (frame, min(24, cardWidth * 0.07))
    }

    /// 二改 beta18/19：卡片模式与全屏模式都只响应「卡片封面」这块区域；
    /// 全屏时点卡片封面区域才恢复，点底部虚化区域不响应。
    private func portraitArtworkCoverTapRegion(size: CGSize, safeAreaTop: CGFloat) -> some View {
        GeometryReader { full in
            let layout = portraitArtworkCardLayout(size: full.size, safeAreaTop: safeAreaTop)
            Button {
                togglePortraitArtworkFullscreen()
            } label: {
                Color.clear
                    .frame(width: layout.frame.width, height: layout.frame.height)
                    .contentShape(RoundedRectangle(cornerRadius: layout.cornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .position(x: layout.frame.midX, y: layout.frame.midY)
            .accessibilityLabel(portraitArtworkFullscreen ? "恢复封面卡片模式" : "全屏显示封面")
            .accessibilityIdentifier("portraitArtworkFullscreenToggle")
        }
        .ignoresSafeArea()
    }

    /// 二改 beta16：封面页的封面改由 backdrop 层呈现，此处只负责把歌曲信息与底部控件空间压在封面之上。
    private func portraitArtworkContent(width: CGFloat, measuresArtwork: Bool = false) -> some View {
        GeometryReader { available in
            let controlsWidth = portraitControlsWidth(availableWidth: width)
            let metrics = ControlMetrics(width: controlsWidth,
                decorated: settings.progressBarStyle != LyraProgressBarStyle.none)
            let controlsHeight = metrics.progressHeight + metrics.progressGap
                + metrics.transportHeight + metrics.transportGap + metrics.utilityHeight
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                NowPlayingTrackInfoRow(
                    onOpenDestination: openTrackDestination,
                    largeMetadata: true,
                    usesPortraitHeaderSizing: true,
                    movesMoreToDeviceRow: true,
                    showsMoreBesideFavorite: true,
                    metadataWidth: max(0, controlsWidth - portraitMetadataActionsWidth),
                    onAddToPlaylist: togglePlaylistPanel
                )
                .frame(width: controlsWidth, alignment: .leading)
                .frame(minHeight: iPadMetadataHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 20)
                .padding(.bottom, 12)
                Color.clear.frame(height: controlsHeight)
                    .accessibilityHidden(true)
            }
            .frame(width: width, height: available.size.height)
            .background {
                if measuresArtwork {
                    GeometryReader { geometry in
                        Color.clear.preference(key: PortraitArtworkFrameKey.self,
                            value: geometry.frame(in: .named("NowPlayingPortraitArtwork")))
                    }
                }
            }
        }
    }

    /// One overlay travels between the stationary artwork-page measurement and
    /// the 72pt song header; page details animate independently underneath it.
    @ViewBuilder
    private func portraitSharedArtwork(expanded: Bool, headerLeading: CGFloat) -> some View {
        if !expanded, portraitArtworkPageFrame.width > 0 {
            let frame = CGRect(x: headerLeading, y: 0, width: 72, height: 72)
            NowPlayingPortraitArtwork(image: artworkImage, isArtworkPage: false, isPlaying: player.isPlaying)
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .animation(PortraitPageMotion.artwork(reduced: reducePlayerMotion), value: expanded)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func portraitArtworkLink(size: CGFloat, expanded: Bool) -> some View {
        if let album = player.currentTrack?.album, album.id != 0 {
            Button {
                openTrackDestination(.album(album.id))
            } label: {
                Color.clear
                    .frame(width: size, height: size)
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .noFocusRing()
            .accessibilityLabel("打开专辑：\(album.name)")
            .accessibilityIdentifier(expanded ? "portraitLargeArtwork" : "portraitSmallArtwork")
        } else {
            Color.clear.frame(width: size, height: size)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var portraitMetadataActionsWidth: CGFloat {
        player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
    }

    private var usesPortraitLyricsInterface: Bool {
        iPadPanel == .lyrics && playlistTrack == nil && player.lyrics?.isEmpty == false
    }

    private func portraitControlsWidth(availableWidth: CGFloat) -> CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad
            ? max(0, availableWidth) : max(0, min(availableWidth - 16, 420))
    }

    private func portraitPlaybackControls(width: CGFloat, allowsArtwork: Bool,
                                          metrics: ControlMetrics? = nil) -> some View {
        let controlsWidth = portraitControlsWidth(availableWidth: width)
        return playbackControls(width: controlsWidth, animated: true, metrics: metrics) {
            portraitUtilityBar(allowsArtwork: allowsArtwork)
        }
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}
        }
        .background {
            NowPlayingControlsTouchObserver(isEnabled: !portraitControlsCollapsed) { active in
                portraitControlsInteractionActive = active
            }
        }
        .onChange(of: portraitControlsInteractionActive) { _ in
            // Cancel the pending hide on touch-down; start a fresh idle interval
            // on release (including gesture cancellation), even after a long hold.
            registerPortraitControlsActivity()
        }
    }

    private func portraitControlLayer<Content: View>(
        offset: CGFloat, showDelay: Double, hideDelay: Double,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .offset(y: portraitControlsCollapsed && !reducePlayerMotion ? offset : 0)
            .opacity(portraitControlsCollapsed ? 0 : 1)
            .animation(portraitInterfaceAnimation(duration: 0.24,
                delay: portraitControlsCollapsed ? hideDelay : showDelay), value: portraitControlsCollapsed)
    }

    /// 二改 beta18：歌词页控件自动隐藏时，仅保留底部进度条与它的装扮。
    /// 二改 beta23：点击底部进度条装饰区域可直接唤出播放控件。
    private func portraitCollapsedProgressDecoration(width: CGFloat) -> some View {
        let metrics = ControlMetrics(width: width, decorated: true)
        return NowPlayingScrubber(showsRemainingTime: false,
                                  rowHeight: 56,
                                  trackHeight: metrics.trackHeight,
                                  showsQualityControl: false,
                                  showsProgressDecoration: true,
                                  showsTimeLabels: false)
            .frame(width: width)
            .padding(.bottom, 6)
            .overlay {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { registerPortraitControlsActivity() }
            }
            .accessibilityHidden(true)
            .opacity(portraitControlsCollapsed ? 1 : 0)
            .animation(portraitInterfaceAnimation(duration: 0.24,
                delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
    }

    private func togglePortraitArtworkFullscreen() {
        withAnimation(portraitInterfaceAnimation(duration: 0.30)) {
            portraitArtworkFullscreen.toggle()
        }
        registerPortraitControlsActivity()
    }

    private func portraitInterfaceAnimation(duration: Double, delay: Double = 0) -> Animation? {
        guard !reducePlayerMotion else { return nil }
        if #available(iOS 17, *) {
            return .smooth(duration: duration).delay(delay)
        }
        // SwiftUI's smooth spring is unavailable on the deployment target.
        return .timingCurve(0.4, 0, 0.2, 1, duration: duration).delay(delay)
    }

    private func registerPortraitControlsActivity() {
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = false
        }
    }

    /// Restarts the 3s idle interval without revealing collapsed controls.
    private func restartPortraitControlsIdleTimer() {
        portraitControlsActivityGeneration &+= 1
    }

    /// A tap on blank lyric space toggles the controls. Hiding by hand also
    /// works while paused; VoiceOver keeps them visible.
    private func togglePortraitControlsFromTap() {
        guard !portraitControlsCollapsed, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
              !portraitControlsInteractionActive else {
            registerPortraitControlsActivity()
            return
        }
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = true
        }
    }

    private func setPortraitControlsVisible(_ visible: Bool) {
        if visible {
            registerPortraitControlsActivity()
        } else {
            guard player.isPlaying, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
                  !portraitControlsCollapsed, !portraitControlsInteractionActive else { return }
            portraitControlsActivityGeneration &+= 1
            withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
                portraitControlsCollapsed = true
            }
        }
    }

    @ViewBuilder
    private func portraitUtilityBar(allowsArtwork: Bool) -> some View {
        if allowsArtwork {
            portraitModeUtilityBar
        } else {
            // iPhone 横屏左列已经常驻封面，右列只保留评论、设备、队列与歌词按钮。
            HStack(spacing: 0) {
                HStack(spacing: Theme.Spacing.small) {
                    iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil) {
                        if let track = player.currentTrack, iPadComments?.trackID != track.id {
                            iPadComments = SongCommentsStore(track: track)
                        }
                        iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                        playlistTrack = nil
                    }
                    .disabled(player.currentTrack == nil)
                    CurrentPlaybackDeviceButton()
                        .layoutPriority(-1)
                }
                Spacer(minLength: 12)
                HStack(spacing: Theme.Spacing.small) {
                    iPadPanelButton("list.bullet", label: "待播清单", selected: iPadPanel == .queue && playlistTrack == nil) {
                        iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                        playlistTrack = nil
                    }
                    PortraitVolumeButton()
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var portraitModeUtilityBar: some View {
        HStack(spacing: 0) {
            // 二改 beta18：评论图标放到播放设备图标左侧；设备图标显式清零
            // 水平补偿，保证圆形按钮内完全居中。
            HStack(spacing: 4) {
                portraitToolButton("text.bubble", label: "歌曲评论",
                                   selected: iPadPanel == .comments && playlistTrack == nil) {
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                    registerPortraitControlsActivity()
                }
                .disabled(player.currentTrack == nil)
                CurrentPlaybackDeviceButton(showsName: false, tint: Color.primary.opacity(0.82),
                                            iconSize: 15, controlWidth: 36, controlHeight: 36,
                                            iconHorizontalOffset: 0)
                    .padding(.horizontal, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            .layoutPriority(-1)
            Spacer(minLength: 6)
            portraitModeSwitcher
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                portraitToolButton("list.bullet", label: "待播清单",
                                   selected: iPadPanel == .queue && playlistTrack == nil) {
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                    registerPortraitControlsActivity()
                }
                PortraitVolumeButton(onInteraction: { registerPortraitControlsActivity() })
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var portraitModeSwitcher: some View {
        let panelActive = iPadPanel == .lyrics && playlistTrack == nil
        let coverSelected = panelActive && !showsSingleColumnLyrics
        let lyricsSelected = panelActive && showsSingleColumnLyrics
        return HStack(spacing: 0) {
            portraitModeSegment("封面", selected: coverSelected, icon: {
                Image(systemName: "photo")
                    .font(.system(size: 12, weight: .semibold))
            }) {
                selectPortraitMode(.cover)
            }
            .accessibilityIdentifier("portraitModeCover")
            portraitModeSegment("歌词", selected: lyricsSelected, icon: {
                Image("LyricsIcon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
            }) {
                selectPortraitMode(.lyrics)
            }
            .accessibilityIdentifier("portraitModeLyrics")
        }
        .padding(2)
        .frame(width: 132, height: 34)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.13), lineWidth: 0.75))
        .accessibilityElement(children: .contain)
    }

    private func portraitModeSegment<Icon: View>(
        _ title: String, selected: Bool,
        @ViewBuilder icon: () -> Icon, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                icon()
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.primary.opacity(selected ? 1 : 0.62))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                Capsule()
                    .fill(Color.primary.opacity(selected ? 0.18 : 0))
                    .padding(1)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("切换到\(title)模式")
    }

    private func portraitToolButton(_ icon: String, label: String, selected: Bool,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.primary.opacity(selected ? 1 : 0.72))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.primary.opacity(selected ? 0.16 : 0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func selectPortraitMode(_ mode: PortraitPlaybackMode) {
        // Keep native text hosts and the volume slider from inheriting layout animation.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            portraitControlsCollapsed = false
        }
        showsSingleColumnLyrics = mode == .lyrics
        playlistTrack = nil
        iPadPanel = .lyrics
        registerPortraitControlsActivity()
    }

    #endif

    private var currentContentPage: NowPlayingContentPage {
        if let playlistTrack { return .playlist(playlistTrack) }
        switch iPadPanel {
        case .lyrics: return .lyrics
        case .queue: return .queue
        case .comments: return .comments
        }
    }

    private var playbackContentPanel: some View {
        playbackContentPanel(page: currentContentPage, animated: true)
    }

    /// Shows exactly one page. Only the outgoing and incoming pages take part
    /// in a switch; nothing else is mounted underneath.
    private func playbackContentPanel(page: NowPlayingContentPage, animated: Bool) -> some View {
        ZStack {
            switch page {
            case .playlist(let track):
                NowPlayingAddToPlaylistColumn(track: track) { playlistTrack = nil }
                    .id(track.id)
                    .transition(.opacity)
            case .comments:
                if let track = player.currentTrack, let comments = iPadComments,
                   comments.trackID == track.id {
                    SongCommentsColumn(track: track, model: comments)
                        .id(track.id)
                        .transition(.opacity)
                }
            case .queue:
                IOSInlinePlaybackQueueView()
                    .transition(.opacity)
            case .lyrics:
                lyricsPanelContent
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(animated ? .easeInOut(duration: 0.24) : nil, value: page)
    }

    @ViewBuilder
    private var lyricsPanelContent: some View {
        if hasLyricsColumn || player.lyrics?.isInstrumental == true {
            lyricsColumn
        } else {
            VStack(spacing: Theme.Spacing.control) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 32, weight: .light))
                Text("暂无歌词")
                    .font(.subheadline)
            }
            .foregroundStyle(Color.primary.opacity(0.5))
        }
    }

    private func iPadRegularLayout(size: CGSize) -> some View {
        #if os(macOS)
        let allowsHidingVolume = true
        #else
        let allowsHidingVolume = false
        #endif
        // Cover, controls and gaps are solved together so tall viewports
        // scale and center the column instead of leaving a hole above the footer.
        let plan = NowPlayingSplitColumnPlan(size: size, metadataHeight: iPadMetadataHeight,
                                             allowsHidingVolume: allowsHidingVolume)
        let layout = plan.geometry
        let footerHeight = plan.footerHeight
        return HStack(spacing: 0) {
            playbackControlColumn(plan: plan, columnWidth: layout.halfWidth,
                                  onAddToPlaylist: togglePlaylistPanel)
                .frame(height: layout.contentHeight, alignment: .top)
            VStack(spacing: Theme.Spacing.small) {
                playbackContentPanel
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    Spacer(minLength: 0)
                    splitLyricsAnnotationButtons
                }
                .frame(height: footerHeight, alignment: .bottom)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("splitPlayerRightFooter")
            }
            .frame(width: layout.panelWidth, height: layout.contentHeight)
            .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: layout.contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    #if os(iOS)
    /// iPhone landscape: the left column only carries the artwork and song
    /// actions; the right column mirrors portrait, with the playback controls
    /// floating over the lyrics and fading out after 3s of inactivity.
    private func phoneRegularLayout(size: CGSize) -> some View {
        // Same split rules as iPad and Mac: the halves meet at the centered
        // handle, and the cover keeps equal margins on both sides.
        let metadataSpacing: CGFloat = 14
        func geometry(reserving reserved: CGFloat) -> NowPlayingSplitGeometry {
            NowPlayingSplitGeometry(size: size, reservedLeftHeight: reserved,
                                    handleWidth: NowPlayingPresentationMetrics.indicatorWidth,
                                    handleToContentSpacing: 16,
                                    preferredHorizontalInset: 20)
        }
        // Content height does not depend on the reserved height.
        let contentHeight = geometry(reserving: 0).contentHeight
        // Landscape height is scarce; size the controls by height so the
        // lyrics keep a usable band while the controls are showing.
        let metrics = ControlMetrics(scale: min(1, max(0.72, contentHeight * 0.62 / 218)),
                                     decorated: settings.progressBarStyle != LyraProgressBarStyle.none)
        // The song row shares its center line with the right column's bottom
        // utility bar (device, comments, queue, lyrics), so the playlist and
        // favorite buttons sit level with them. A taller row may reach into
        // the bottom inset rather than shrink the cover.
        let rowBottomInset = max(-geometry(reserving: 0).verticalInset,
                                 (metrics.utilityHeight - iPadMetadataHeight) / 2)
        let rowHeight = iPadMetadataHeight + metadataSpacing + rowBottomInset
        let layout = geometry(reserving: rowHeight)
        let leftWidth = layout.halfWidth
        let rightWidth = layout.panelWidth
        let coverSize = max(0, min(layout.playerWidth, contentHeight - rowHeight))
        let content = HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                artworkView(size: coverSize, swipesTracks: true)
                    .accessibilityIdentifier("landscapePlayerArtwork")
                Spacer(minLength: metadataSpacing)
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       onAddToPlaylist: togglePlaylistPanel)
                    .frame(width: coverSize, height: iPadMetadataHeight)
                    .offset(y: -rowBottomInset)
            }
            .frame(width: leftWidth, height: contentHeight, alignment: .top)

            landscapeLyricsColumn(width: rightWidth, metrics: metrics,
                                      metadataBottomInset: rowBottomInset)
                .frame(width: rightWidth, height: contentHeight, alignment: .top)
                .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: contentHeight, alignment: .topLeading)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
        .background {
            // All blank page space, including the margins and safe-area
            // edges, toggles the controls like blank lyric space. The
            // artwork, buttons and lyric lines keep their own taps.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePortraitControlsFromTap() }
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("landscapeNowPlaying")
        return portraitControlsAutoHide(content, showsArtwork: false)
    }

    private func landscapeLyricsColumn(width: CGFloat, metrics: ControlMetrics,
                                       metadataBottomInset: CGFloat) -> some View {
        // portraitControlsWidth subtracts 16pt on iPhone; add it back so the
        // controls span the whole column.
        let controlsWidth = width + 16
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        let showsCollapsedProgressDecoration = showsFullControls && usesPortraitLyricsInterface
            && portraitControlsCollapsed && settings.progressBarStyle != LyraProgressBarStyle.none
        return ZStack(alignment: .bottom) {
            playbackContentPanel
                .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                    isVisible: !portraitControlsCollapsed,
                    bottomOverlayHeight: portraitControlsHeight,
                    onVisibilityChange: { setPortraitControlsVisible($0) },
                    onInteraction: togglePortraitControlsFromTap
                ) : nil)
                .padding(.bottom, usesPortraitLyricsInterface ? 0 : portraitControlsHeight)
                .environment(\.nowPlayingFlushPanelEdges, true)
                .overlay(alignment: .bottomTrailing) {
                    if iPadPanel == .lyrics && playlistTrack == nil {
                        iPadLyricsAnnotationButtons
                            .offset(y: portraitControlsCollapsed ? 64 : -portraitControlsHeight)
                            .scaleEffect(portraitControlsCollapsed ? 0.82 : 1)
                            .opacity(portraitControlsCollapsed ? 0 : 1)
                            .allowsHitTesting(!portraitControlsCollapsed)
                            .accessibilityHidden(portraitControlsCollapsed)
                            .animation(portraitInterfaceAnimation(duration: 0.24,
                                delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                    }
                }

            // Playlist, comments and queue panels keep only the bottom bar, as in portrait.
            Group {
                if showsFullControls {
                    portraitPlaybackControls(width: controlsWidth, allowsArtwork: false, metrics: metrics)
                } else {
                    portraitUtilityBar(allowsArtwork: false)
                        .frame(width: portraitControlsWidth(availableWidth: controlsWidth),
                               height: metrics.utilityHeight)
                }
            }
            .background {
                GeometryReader { controls in
                    Color.clear.preference(key: PortraitControlsHeightKey.self, value: controls.size.height)
                }
            }
            .allowsHitTesting(!showsFullControls || !portraitControlsCollapsed)
            .accessibilityHidden(showsFullControls && portraitControlsCollapsed)

            // 二改 beta20：横屏歌词页隐藏控件后，底部进度条装扮与左侧歌曲信息底部对齐。
            if showsCollapsedProgressDecoration {
                portraitCollapsedProgressDecoration(width: width)
                    .offset(y: 6 - metadataBottomInset)
                    .transition(.opacity)
            }
        }
    }
    #endif

    private func lyricsPanelSelected(singleColumn: Bool) -> Bool {
        #if os(macOS)
        return iPadPanel == .lyrics && playlistTrack == nil
            && (!singleColumn || showLyricsOnMobile)
        #else
        return iPadPanel == .lyrics && playlistTrack == nil
        #endif
    }

    private func playbackPanelButtons(singleColumn: Bool = false) -> some View {
        HStack(spacing: Theme.Spacing.small) {
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil) {
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                iPadPanelButton("list.bullet", label: "播放队列", selected: iPadPanel == .queue && playlistTrack == nil) {
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                iPadPanelButton("", label: "歌词", selected: lyricsPanelSelected(singleColumn: singleColumn),
                                customIcon: Image("LyricsIcon").renderingMode(.template)) {
                    #if os(macOS)
                    // A second tap returns the single-column player to its large artwork.
                    showLyricsOnMobile = singleColumn ? !lyricsPanelSelected(singleColumn: true) : true
                    #else
                    showLyricsOnMobile = true
                    #endif
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
        }
    }

    private var splitLyricsAnnotationButtons: some View {
        HStack(spacing: Theme.Spacing.small) {
            if iPadPanel == .lyrics && playlistTrack == nil {
                lyricsAnnotationButtonContents
            }
        }
        .frame(height: 44)
        .accessibilityIdentifier("splitLyricsAnnotationControls")
    }

    private func togglePlaylistPanel() {
        playlistTrack = playlistTrack == nil ? player.currentTrack : nil
    }

    private var iPadLyricsAnnotationButtons: some View {
        VStack(spacing: Theme.Spacing.small) {
            lyricsAnnotationButtonContents
        }
    }

    @ViewBuilder
    private var lyricsAnnotationButtonContents: some View {
        if hasLyricsRomaji || hasLyricsFurigana {
            iPadPanelButton("", label: "罗马音",
                            selected: settings.lyricsAnnotation != .off,
                            customIcon: Image("LyricsRomaji").renderingMode(.template)) {
                // 二改：一档按钮轮换 关闭 → 罗马音 → 汉字读音，没有数据的档位跳过。
                switch settings.lyricsAnnotation {
                case .off:
                    settings.lyricsAnnotation = hasLyricsRomaji ? .romaji : .furigana
                case .romaji:
                    settings.lyricsAnnotation = hasLyricsFurigana ? .furigana : .off
                case .furigana:
                    settings.lyricsAnnotation = .off
                }
            }
            .accessibilityValue(settings.lyricsAnnotation == .off ? "已隐藏" : "已显示")
            .accessibilityHint("在罗马音、汉字读音与关闭之间切换")
            .accessibilityIdentifier("iPadLyricsRomajiButton")
        }
        if hasLyricsTranslation {
            iPadPanelButton("translate", label: "歌词翻译",
                            selected: settings.showLyricsTranslation,
                            customIcon: Image("LyricsLanguages").renderingMode(.template)) {
                settings.showLyricsTranslation.toggle()
            }
            .accessibilityValue(settings.showLyricsTranslation ? "已显示" : "已隐藏")
            .accessibilityHint("切换歌词翻译的显示")
            .accessibilityIdentifier("iPadLyricsTranslationButton")
        }
    }

    private var hasLyricsRomaji: Bool {
        player.lyrics?.lines.contains { line in
            guard let romaji = line.romaji else { return false }
            return !romaji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    /// 二改：这一行是否有假名注音数据（汉字上方读音）。
    private var hasLyricsFurigana: Bool {
        player.lyrics?.lines.contains { line in
            guard let furigana = line.furigana else { return false }
            return furigana.contains { $0.ruby?.isEmpty == false }
        } == true
    }

    private var hasLyricsTranslation: Bool {
        player.lyrics?.lines.contains { line in
            guard let translation = line.translation else { return false }
            return !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private func iPadPanelButton(_ icon: String, label: String, selected: Bool,
                                 customIcon: Image? = nil,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let customIcon {
                    customIcon.resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 20)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .medium))
                }
            }
                .foregroundStyle(Color.primary.opacity(selected ? 1 : 0.65))
                .frame(width: 44, height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(selected ? 0.16 : 0))
                        .padding(3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func playbackControlColumn(plan: NowPlayingSplitColumnPlan, columnWidth: CGFloat,
                                       onAddToPlaylist: (() -> Void)? = nil) -> some View {
        let controlsWidth = plan.controlsWidth
        let trackHeight = 7 * min(1.1, plan.scale)
        return VStack(spacing: 0) {
            Color.clear.frame(height: plan.topPadding)
            artworkView(size: plan.coverSize, swipesTracks: true)
                .accessibilityIdentifier("splitPlayerArtwork")
                .padding(.bottom, plan.artworkGap)
            VStack(spacing: 0) {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       metadataScale: plan.scale * iPadMetadataHeight
                                           / NowPlayingSplitColumnPlan.baseMetadataHeight,
                                       onAddToPlaylist: onAddToPlaylist)
                    .frame(height: plan.metadataHeight)
                    .padding(.bottom, plan.metadataGap)
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: plan.progressHeight,
                                   trackHeight: trackHeight, showsProgressDecoration: false)
                    .padding(.bottom, plan.progressGap)
                PlayerTransportControls(width: controlsWidth, height: plan.transportHeight,
                                        maxGlyphScale: plan.scale)
                if plan.showsVolume {
                    volumeControl(rowHeight: plan.volumeHeight, trackHeight: trackHeight)
                        .padding(.top, plan.transportGap)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: controlsWidth)
            Spacer(minLength: NowPlayingSplitColumnPlan.minimumFooterGap)
            HStack {
                CurrentPlaybackDeviceButton()
                    .layoutPriority(-1)
                Spacer(minLength: 0)
                playbackPanelButtons()
            }
            .frame(width: controlsWidth, height: 44)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("splitPlayerLeftFooter")
        }
        .frame(width: columnWidth)
    }

    private func volumeControl(rowHeight: CGFloat,
                               trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Image(systemName: "speaker.fill").font(.system(size: 13))
            #if os(iOS) && !targetEnvironment(simulator)
            IOSSystemVolumeSlider(trackHeight: trackHeight, showsLevelIcon: true).frame(height: rowHeight)
            #else
            // The simulator has no system volume route (MPVolumeView shows
            // "No Volume Available"), so drive the in-app gain there instead.
            PlayerSlider(fraction: Double(player.volume), trackHeight: trackHeight,
                         onChanged: { player.volume = Float($0) },
                         onEnded: { player.volume = Float($0) })
                .frame(height: rowHeight)
            PlayerVolumeIcon(volume: Double(player.volume))
            #endif
        }
        .foregroundStyle(Color.primary.opacity(0.6))
        .frame(height: rowHeight)
    }

    private func desktopRegularLayout(size: CGSize) -> some View {
        iPadRegularLayout(size: size)
    }

    private func compactLayout(size: CGSize) -> some View {
        let width = max(0, min(size.width - 64, 420))
        let artworkDim = max(0, min(width, size.height - 420))
        let metrics = ControlMetrics(width: width,
            decorated: settings.progressBarStyle != LyraProgressBarStyle.none)
        let showsContentPanel = showLyricsOnMobile || playlistTrack != nil || iPadPanel != .lyrics
        return VStack(spacing: Theme.Spacing.small) {
            if showsContentPanel {
                singleColumnTrackHeader(width: width)
                playbackContentPanel
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .frame(maxHeight: .infinity)
            } else {
                artworkView(size: artworkDim)
                    .frame(maxHeight: .infinity)
            }
            if !showsContentPanel {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, usesPortraitHeaderSizing: true,
                                       movesMoreToDeviceRow: true, showsMoreBesideFavorite: true,
                                       onAddToPlaylist: togglePlaylistPanel)
            }
            NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                               trackHeight: metrics.trackHeight)
                .frame(width: width)
            PlayerTransportControls(width: width)
            volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
            HStack {
                CurrentPlaybackDeviceButton(showsName: false)
                Spacer()
                playbackPanelButtons(singleColumn: true)
            }
        }
        .frame(width: width)
        .padding(.top, 34)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Views

    private func artworkView(size: CGFloat, cornerRadius: CGFloat? = nil,
                             swipesTracks: Bool = false) -> some View {
        Group {
            #if os(iOS)
            if swipesTracks, player.currentTrack != nil {
                swipeableArtwork(size: size, cornerRadius: cornerRadius)
            } else {
                tappableArtwork(size: size, cornerRadius: cornerRadius)
            }
            #else
            tappableArtwork(size: size, cornerRadius: cornerRadius)
            #endif
        }
    }

    #if os(iOS)
    /// Landscape artwork: swipe left/right to skip, tap to open the album.
    private func swipeableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        let album = player.currentTrack?.album
        let opensAlbum = album.map { $0.id != 0 && !$0.name.isEmpty } ?? false
        let canGoPrevious = PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count, currentIndex: player.currentIndex,
            isFM: player.isFMMode, repeatMode: player.repeatMode) != nil
        return NowPlayingArtworkSwipe(
            cardWidth: size,
            canGoPrevious: canGoPrevious,
            onOpen: opensAlbum ? { if let id = album?.id { openTrackDestination(.album(id)) } } : nil,
            onPrevious: { player.previous() },
            onNext: { player.next() }
        ) {
            artworkSurface(size: size, cornerRadius: cornerRadius)
        }
        .accessibilityLabel(opensAlbum ? "打开专辑：\(album?.name ?? "")" : "专辑封面")
        .accessibilityHint("左右滑动切换上一首或下一首")
    }
    #endif

    @ViewBuilder
    private func tappableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        Group {
            if let album = player.currentTrack?.album, album.id != 0, !album.name.isEmpty {
                Button {
                    openTrackDestination(.album(album.id))
                } label: {
                    artworkSurface(size: size, cornerRadius: cornerRadius)
                }
                .buttonStyle(.plain)
                .noFocusRing()
                .accessibilityLabel("打开专辑：\(album.name)")
            } else {
                artworkSurface(size: size, cornerRadius: cornerRadius)
            }
        }
    }

    private func artworkSurface(size: CGFloat, cornerRadius: CGFloat? = nil) -> some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.06))
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                )
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            }
        }
        .modifier(PlayerArtworkFrame(size: size, style: .detail, cornerRadius: cornerRadius))
        .shadow(color: .black.opacity(0.45), radius: 36, y: 18)
        .animation(.easeIn(duration: 0.25), value: artworkImage != nil)
        .scaleEffect(player.isPlaying ? 1 : 0.95)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            AppleMusicLyricsColumn(lyrics: lyrics, artworkTint: colors.primary)
                .id(player.currentTrack?.id)
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(Color.primary.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.primary.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics != nil {
            Text("暂无歌词")
                .foregroundStyle(Color.primary.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: Theme.Spacing.control) {
                #if os(iOS)
                if player.lyricsLoadFailed {
                    Text("歌词加载失败")
                        .foregroundStyle(Color.primary.opacity(0.6))
                    Button("重新加载") {
                        Task { await player.loadCurrentLyricsIfNeeded() }
                    }
                    .buttonStyle(.bordered)
                    .tint(Color.primary)
                } else {
                    ProgressView().controlSize(.small).tint(Color.primary)
                }
                #else
                ProgressView().controlSize(.small).tint(Color.primary)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }


}


/// 二改：QQ 音乐「深色轻盈 / 浅色轻盈」歌词页背景。
/// 轻盈样式使用专辑封面的重度模糊作为底色：深色压暗、浅色提亮磨砂。
private struct QQLyricBackdrop: View {
    let light: Bool
    let artworkImage: PlatformImage?
    let tint: Color

    var body: some View {
        ZStack {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(1.35)
                    .blur(radius: 38)
                    .saturation(light ? 0.72 : 1.35)
            } else {
                LinearGradient(
                    colors: light
                        ? [Color(red: 0.93, green: 0.95, blue: 0.98), Color(red: 0.86, green: 0.90, blue: 0.95)]
                        : [Color(red: 0.16, green: 0.13, blue: 0.11), Color(red: 0.10, green: 0.08, blue: 0.07)],
                    startPoint: .top, endPoint: .bottom)
            }
            if light {
                Color.white.opacity(0.72)
                LinearGradient(
                    colors: [Color.white.opacity(0.50), Color.white.opacity(0.08), Color.white.opacity(0.40)],
                    startPoint: .top, endPoint: .bottom)
            } else {
                Color.black.opacity(0.20)
                LinearGradient(
                    colors: [Color.black.opacity(0.34), Color.black.opacity(0.0), Color.black.opacity(0.16)],
                    startPoint: .top, endPoint: .bottom)
            }
        }
        .clipped()
        .ignoresSafeArea()
    }
}

/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var inactiveOpacity: Double = 0.45
    /// 二改：网易云「流光渐变」歌词。
    var aurora: Bool = false
    /// 二改：QQ 音乐歌词效果（深色/浅色轻盈渐变 + 放大当前行）。
    var qq: Bool = false
    var qqLight: Bool = false
    var qqTint: Color? = nil
    var qqEndTime: TimeInterval? = nil

    var body: some View {
        let words = line.words ?? []
        let wordTimed = verbatim && !words.isEmpty
        let auroraActive = isActive && aurora
        let qqActive = isActive && qq
        let karaoke = isActive && (wordTimed || auroraActive || qqActive)
        // The same static Core Text typesetting owns row geometry in both
        // modes: SwiftUI's Text may wrap elsewhere, so the line would rewrap
        // when it activates. The resting ink also keeps one color; brightening
        // it while it fades out would flash the unsung words.
        let ink: Color = qq
            ? QQNewStylePalette.textColor(tint: qqTint, light: qqLight)
            : (qqLight ? Color(red: 0.07, green: 0.11, blue: 0.17) : .white)
        // QQ 风格的行透明度由外层按距离统一控制；这里再压到 0.25 会
        // 与外层相乘（0.25×0.4=0.1），浅色模式下非当前行几乎看不见。
        let inkOpacity: Double = ((isActive && !wordTimed) || qq)
            ? 1
            : (verbatim ? min(inactiveOpacity, 0.25) : inactiveOpacity)
        LyricText(
            line: line, size: size, weight: weight,
            color: ink.opacity(inkOpacity),
            coreTextLayout: wordTimed
        )
        .opacity(karaoke ? 0 : 1)
        .overlay(alignment: .topLeading) {
            if karaoke {
                ActiveKaraokeLyricText(line: line, words: words, size: size, weight: weight, aurora: auroraActive,
                                       qq: qqActive, qqLight: qqLight, qqTint: qqTint, qqEndTime: qqEndTime)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityRepresentation { Text(line.text.isEmpty ? "♪" : line.text) }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim.
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let syllables = words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        }
        let timing = TimedLyricTextBuilder.attributes(from: syllables)
        let alphas = timing.map {
            let progress = LyricHighlightRevealProgress.progress(
                playbackTime: time, timing: $0, detectionMode: .character,
                durationThreshold: 0.95)
            return 0.28 + 0.72 * progress
        }
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return alphas }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(alphas.dropFirst(leading).prefix(line.text.count))
    }
}

private struct ActiveKaraokeLyricText: View {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var aurora: Bool = false
    var qq: Bool = false
    var qqLight: Bool = false
    var qqTint: Color? = nil
    var qqEndTime: TimeInterval? = nil
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.nowPlayingLyricsPresented) private var lyricsPresented

    private var allowsAnimation: Bool {
        #if os(iOS)
        // KaraokeLineView suspends on didEnterBackground and resumes on
        // didBecomeActive itself. On iPadOS 16 the scenePhase environment
        // inside the equatable lyric row stays `.background` after returning,
        // which froze the active line's wipe.
        return true
        #else
        // A visible Mac window keeps singing when another app takes focus.
        return scenePhase != .background
        #endif
    }

    var body: some View {
        // Native display-link drawing on iOS too: SwiftUI never receives a
        // playback tick or re-lays out LazyVStack during a karaoke wipe.
        KaraokeLyricLine(
            line: line, words: words, size: size, weight: weight,
            color: qq
                ? QQNewStylePalette.textColor(tint: qqTint, light: qqLight)
                : (qqLight ? Color(red: 0.07, green: 0.11, blue: 0.17) : .white),
            aurora: aurora, qq: qq, qqLight: qqLight, qqTint: qqTint, qqEndTime: qqEndTime,
            revision: cursor.seekRevision,
            playing: lyricsPresented && player.isPlaying && windowVisibility.isVisible && allowsAnimation
        )
        .padding(-8) // Native drawing reserves room for glow and lifted ascenders.
    }
}

// MARK: - Track info row

private struct NowPlayingTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.playlistPanelSelected) private var playlistPanelSelected
    @State private var showAddToPlaylist = false
    let onOpenDestination: (Destination) -> Void
    var metadataOnly = false
    var actionsOnly = false
    var largeMetadata = false
    var usesPortraitHeaderSizing = false
    var movesMoreToDeviceRow = false
    var showsMoreBesideFavorite = false
    var metadataWidth: CGFloat? = nil
    /// Split player: metadata text follows the cover scale (Dynamic Type included).
    var metadataScale: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil

    private var titleFont: Font {
        if let metadataScale { return .system(size: 17 * metadataScale, weight: .semibold) }
        return usesPortraitHeaderSizing ? .title3.weight(.semibold) : (largeMetadata ? Theme.Typography.cardTitle : Theme.Typography.trackTitle)
    }

    private var subtitleFont: Font {
        if let metadataScale { return .system(size: 15 * metadataScale) }
        return usesPortraitHeaderSizing ? .title3 : Theme.Typography.secondary
    }

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        NowPlayingTrackMoreMenu(track: track, onOpenDestination: onOpenDestination)
                    }
                }
            } else {
                HStack(spacing: Theme.Spacing.small) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(width: metadataWidth, alignment: .leading)
                        .clipped()
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        favoriteButton(for: track)
                        if !movesMoreToDeviceRow || showsMoreBesideFavorite {
                            NowPlayingTrackMoreMenu(track: track, onOpenDestination: onOpenDestination)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: usesPortraitHeaderSizing ? 2 : Theme.Spacing.tight) {
            HStack(spacing: 6) {
                Text(player.currentTrack?.name ?? "")
                    .font(titleFont)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: subtitleFont,
                    color: Color.primary.opacity(0.62),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    /// 「收藏」 replaces the separate heart and add-to-playlist buttons; it
    /// opens every playlist of the user's, 「我喜欢」 included.
    private func favoriteButton(for track: Track) -> some View {
        PlayerFavoriteButton(
            track: track, size: 22, side: 44, tint: Color.primary,
            isSelected: playlistPanelSelected || showAddToPlaylist,
            onOpen: { if let onAddToPlaylist { onAddToPlaylist() } else { showAddToPlaylist = true } }
        )
        .accessibilityIdentifier("iPadAddToPlaylistButton")
    }
}

struct NowPlayingTrackMoreMenu: View {
    @EnvironmentObject private var player: PlayerService
    let track: Track
    var tint: Color = .primary
    var accessibilityID = "immersiveMoreMenu"
    var showsLyricsAdjustment = true
    var showsPlaybackControls = false
    var showsPlaybackPanels = false
    var usesPortraitStyle = true
    var compactButtonSize: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    var onOpenDestination: ((Destination) -> Void)? = nil
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared

    #if os(macOS)
    @EnvironmentObject private var settings: SettingsManager
    @State private var showsMorePopover = false
    #endif

    var body: some View {
        menu
    }

    @ViewBuilder
    private var menu: some View {
        #if os(macOS)
        Button { showsMorePopover.toggle() } label: {
            moreButtonLabel
        }
        .buttonStyle(.pressable)
        .popover(isPresented: $showsMorePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                if showsPlaybackPanels {
                    Button {
                        player.activePanel = player.activePanel == .lyrics ? nil : .lyrics
                        showsMorePopover = false
                    } label: { Label("歌词", systemImage: "quote.bubble") }
                    Button {
                        settings.showDesktopLyrics.toggle()
                        showsMorePopover = false
                    } label: { Label("桌面歌词", systemImage: "inset.filled.bottomthird.square") }
                    Button {
                        player.activePanel = player.activePanel == .queue ? nil : .queue
                        showsMorePopover = false
                    } label: { Label("播放列表", systemImage: "list.bullet") }
                    .disabled(player.isFMMode)
                    Divider()
                }
                menuContents
            }
            .padding(12)
            .frame(width: 286)
            .buttonStyle(LyricsMoreMenuRowStyle())
            // Submenus reuse the row button style so they match the other rows.
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #else
        Menu {
            menuContents
        } label: {
            moreButtonLabel
        }
        .menuOrder(.fixed)
        .tint(Color.primary)
        .buttonStyle(.pressable)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #endif
    }

    private var moreButtonLabel: some View {
        let side = compactButtonSize ?? (usesPortraitStyle ? 40 : 44)
        return Image(systemName: "ellipsis")
            .font(compactButtonSize != nil
                  ? .system(size: 16.5, weight: .semibold)
                  : (usesPortraitStyle ? .title3.weight(.semibold) : .system(size: 22, weight: .medium)))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .contentShape(Circle())
    }

    @ViewBuilder
    private var menuContents: some View {
        if usesPortraitStyle {
            portraitMenuContents
        } else {
            standardMenuContents
        }
    }

    @ViewBuilder
    private var portraitMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            lyricsTimingControls
        }
        #if os(iOS)
        Divider()
        SleepTimerMenu(player: player)
        #endif
        Divider()
        if track.album.id != 0 {
            let album = track.album
            Button { onOpenDestination?(.album(album.id)) } label: {
                Label("前往专辑：" + album.name, systemImage: "music.note.list")
            }
        }
        Menu {
            ForEach(track.artists.filter { $0.id != 0 }) { artist in
                Button(artist.name) { onOpenDestination?(.artist(artist.id)) }
            }
        } label: { Label("前往歌手", systemImage: "music.mic") }
        Divider()
        if let url = track.musicShareURL {
            ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
        }
        TrackDownloadActions(track: track, showsIcons: true)
    }

    @ViewBuilder
    private var standardMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        Button {
            Platform.copyToPasteboard(string: track.musicShareURL?.absoluteString ?? "")
            ToastCenter.shared.show(String(localized: "链接已复制"))
            #if os(macOS)
            showsMorePopover = false
            #endif
        } label: {
            Label("复制链接", systemImage: "link")
        }

        #if os(iOS)
        Divider()
        SleepTimerMenu(player: player)
        #endif

        Divider()
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            lyricsTimingControls
        }

        Divider()
        TrackDownloadActions(track: track, showsIcons: true)
    }

    @ViewBuilder
    private var playbackControls: some View {
        if player.isFMMode {
            Button { player.fmTrash() } label: {
                Label("不喜欢，换一首", systemImage: "trash")
            }
        } else {
            #if os(macOS)
            Button { player.cycleQueueOrder() } label: {
                Label(player.queueOrder.controlHelp, systemImage: player.queueOrder.symbolName)
            }
            #else
            Toggle(isOn: Binding(get: { player.shuffleEnabled }, set: { _ in player.toggleShuffle() })) {
                Label("随机播放", systemImage: "shuffle")
            }
            #endif
            Button { player.cycleRepeatMode() } label: {
                Label(player.repeatMode == .one ? "单曲循环" : (player.repeatMode == .off ? "循环关闭" : "列表循环"),
                      systemImage: player.repeatMode == .one ? "repeat.1" : "repeat")
            }
        }
        #if os(iOS)
        Button {
            player.activePanel = player.activePanel == .queue ? nil : .queue
        } label: {
            Label("播放列表", systemImage: "list.bullet")
        }
        .disabled(player.isFMMode)
        #endif
    }

    @ViewBuilder
    private var lyricsTimingControls: some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            lyricsTimingButtons.menuActionDismissBehavior(.disabled)
        } else {
            lyricsTimingButtons
        }
        #else
        VStack(alignment: .leading, spacing: 10) {
            Text("歌词时间调节")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                timingButton("-0.2s", symbol: "arrow.left") {
                    player.adjustLyricsTiming(by: -2)
                }
                timingButton("还原", symbol: "arrow.counterclockwise") {
                    player.setLyricsTiming(steps: 0)
                }
                timingButton("+0.2s", symbol: "arrow.right") {
                    player.adjustLyricsTiming(by: 2)
                }
            }
        }
        .padding(.vertical, 4)
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
        #endif
    }

    #if os(macOS)
    private func timingButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .medium))
                    .frame(height: 25)
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(title)
    }
    #endif

    #if os(iOS)
    private var lyricsTimingButtons: some View {
        ControlGroup {
            Button {
                player.adjustLyricsTiming(by: -2)
            } label: {
                lyricsTimingLabel("-0.2s", image: "LyricsTimingEarlier")
            }
            .accessibilityLabel("歌词快了，延后零点二秒")

            Button {
                player.setLyricsTiming(steps: 0)
            } label: {
                lyricsTimingLabel("还原", image: "LyricsTimingReset")
            }
            .accessibilityLabel("还原歌词时间")

            Button {
                player.adjustLyricsTiming(by: 2)
            } label: {
                lyricsTimingLabel("+0.2s", image: "LyricsTimingLater")
            }
            .accessibilityLabel("歌词慢了，提前零点二秒")
        }
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
    }

    private func lyricsTimingLabel(_ title: String, image: String) -> some View {
        Label {
            Text(title)
                .font(.system(size: 12))
        } icon: {
            Image(image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .foregroundStyle(.white)
        }
    }
    #endif

}


#if os(macOS)
struct LyricsMoreMenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(configuration.isPressed ? Color.primary.opacity(0.1) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
    }
}
#endif

// MARK: - Scrubber (white-on-dark variant)

/// What the scrubber's refresh task depends on; a change restarts it.
private struct ScrubberTick: Equatable {
    var interval: TimeInterval
    var running: Bool
}

struct NowPlayingScrubber: View {
    var showsRemainingTime = false
    var rowHeight: CGFloat = 44
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var tint: Color = .primary
    var showsQualityControl = true
    var alignsWithTrackSummary = false
    /// 二改：主播放页显示进度条装扮；底栏 / Dock 等紧凑进度条保持简洁。
    var showsProgressDecoration = true
    /// 二改 beta18：歌词页控件隐藏时的底部纯进度条装扮不显示时间标签。
    var showsTimeLabels = true
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var clock = PlayerService.shared.clock
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var dragDuration: TimeInterval = 0
    @State private var dragTrackID: Int?
    @State private var cancelledDuringGesture = false
    @State private var tick: UInt = 0
    /// The quality badge's drawn capsule in the row; `.null` when hidden.
    @State private var qualityBadgeFrame: CGRect = .null

    private var updatesContinuously: Bool {
        player.isPlaying && !player.isBuffering && !isDragging
            && windowVisibility.isVisible && scenePhase != .background
    }

    var body: some View {
        // Read the engine clock without publishing per-frame playback updates
        // to the rest of the player; see `refreshInterval(width:)` for the rate.
        // No TimelineView: on macOS a running one, whatever its schedule, kept
        // the hosting view re-laying out the whole window on every display
        // frame for as long as music played. A sleeping task bumps `tick`, and
        // reading it here re-runs this body, which samples the live clock.
        let _ = tick
        GeometryReader { geo in
            let interval = refreshInterval(width: geo.size.width)
            let duration = isDragging ? dragDuration : player.duration
            let position = isDragging ? dragProgress : player.livePlaybackTime
            let elapsed = position.isFinite ? max(position, 0) : clock.progress
            let fraction = duration.isFinite && duration > 0 ? min(elapsed / duration, 1) : 0
            scrubber(fraction: fraction, elapsed: elapsed, size: geo.size)
                #if os(iOS)
                // iOS 16: a finger's ~30pt contact radius on the quality badge
                // reaches the seek bar right above it, so the touch lands on
                // the slider (which ignores touches starting outside it) and
                // the badge's Button never fires; a Pencil tap still works.
                // This row is not on the badge's hit path, so when the badge
                // takes the tap itself (Pencil, iOS 17+) this does not run.
                // Only a tap whose point is on the drawn badge counts.
                .contentShape(Rectangle())
                .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named(NowPlayingQualityControl.rowSpace)).onEnded { value in
                    guard showsQualityControl, qualityBadgeFrame.contains(value.location) else { return }
                    NowPlayingQualityControl.open(player: player)
                })
                #endif
                .task(id: ScrubberTick(interval: interval, running: updatesContinuously)) {
                    guard updatesContinuously else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(interval))
                        guard !Task.isCancelled else { return }
                        self.tick &+= 1
                    }
                }
        }
        .frame(height: rowHeight)
        // Keep quality controls outside the seek gesture's subtree.
        .overlay(alignment: .bottom) {
            if showsQualityControl {
                NowPlayingQualityControl(visibleFrame: $qualityBadgeFrame)
                    .frame(width: NowPlayingQualityControl.slotSize.width,
                           height: NowPlayingQualityControl.slotSize.height)
            }
        }
        .coordinateSpace(name: NowPlayingQualityControl.rowSpace)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingProgress")
        .onChange(of: player.currentTrack?.id) { _ in
            if isDragging {
                cancelledDuringGesture = true
                cancelScrubbing()
            }
        }
        .onDisappear { cancelScrubbing() }
    }

    private func scrubber(fraction: Double, elapsed: TimeInterval, size: CGSize) -> some View {
        let decoration: LyraProgressBarStyle = showsProgressDecoration ? settings.progressBarStyle : .none
        let plain = decoration == LyraProgressBarStyle.none
        // Reserve a tall band above the rail so the decoration can be expressive
        // without ever touching the track. The rail stays in the bottom 24pt.
        let decorationHeight = plain ? 24 : max(48, rowHeight - 18)
        let baselineInset = 12 + trackHeight / 2 + 4
        return VStack(spacing: plain ? 5 : 0) {
            ZStack(alignment: .bottom) {
                if !plain {
                    LyraProgressDecorationView(
                        style: decoration, fraction: fraction,
                        isPlaying: player.isPlaying && !player.isBuffering && !isDragging,
                        tint: tint, baselineInset: baselineInset
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                seekSlider(fraction: fraction)
            }
            .frame(height: decorationHeight)
            // The dock title is centered 9.5pt above the summary's midpoint.
            .offset(y: alignsWithTrackSummary ? -(16 + 3) / 2 : 0)

            if !alignsWithTrackSummary, showsTimeLabels {
                timeLabels(elapsed: elapsed)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            if alignsWithTrackSummary, showsTimeLabels {
                // Match the dock's 18pt title + 3pt gap above its 16pt artist line.
                timeLabels(elapsed: elapsed).offset(y: (18 + 3) / 2)
            }
        }
    }

    private func seekSlider(fraction: Double) -> some View {
        PlayerSlider(fraction: fraction, fillColor: tint,
                     trackColor: tint.opacity(NowPlayingSliderStyle.trackOpacity),
                     trackHeight: trackHeight, onChanged: { value in
            guard !cancelledDuringGesture else { return }
            if !isDragging {
                guard player.duration.isFinite, player.duration > 0 else { return }
                dragDuration = player.duration
                dragTrackID = player.currentTrack?.id
                isDragging = true
                player.isScrubbing = true
            }
            guard dragTrackID == player.currentTrack?.id else {
                cancelledDuringGesture = true
                cancelScrubbing()
                return
            }
            dragProgress = value * dragDuration
        }, onEnded: { value in
            if isDragging, dragTrackID == player.currentTrack?.id {
                player.seek(to: value * dragDuration)
            }
            cancelScrubbing()
            cancelledDuringGesture = false
        }, onCancelled: {
            cancelScrubbing()
            cancelledDuringGesture = false
        })
        .frame(height: 24)
    }

    /// Steps the fill about half a point (a pixel on Retina) at a time: a
    /// four-minute song on a 400 pt bar moves under 2 pt a second, so a fixed
    /// 30 Hz spent most ticks re-rendering and re-laying out the window for no
    /// visible change. Never slower than the time labels need, never faster
    /// than 30 Hz.
    private func refreshInterval(width: CGFloat) -> TimeInterval {
        let duration = player.duration
        guard duration.isFinite, duration > 0, width > 0 else { return 1.0 / 30 }
        return min(max(duration / Double(width) * 0.5, 1.0 / 30), 0.25)
    }

    private func timeLabels(elapsed: TimeInterval) -> some View {
        HStack {
            Text(Formatters.duration(elapsed))
                .accessibilityIdentifier("nowPlayingElapsedTime")
            Spacer()
            if showsRemainingTime {
                Text("−" + Formatters.duration(max(0, player.duration - elapsed)))
                    .accessibilityIdentifier("nowPlayingRemainingTime")
            } else {
                Text(Formatters.duration(player.duration))
            }
        }
        .font(Theme.Typography.caption.monospacedDigit())
        .foregroundStyle(tint.opacity(0.55))
    }

    private func cancelScrubbing() {
        guard isDragging else { return }
        isDragging = false
        dragTrackID = nil
        dragDuration = 0
        player.isScrubbing = false
    }


}

// MARK: - Mini lyrics (compact now-playing)


/// Shared by the iPad/iPhone detail controls and the desktop detail menu.
private struct LyricsSourceMenu: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var plugins = PluginManager.shared

    private var selectedSourceTitle: String {
        let mode = LyricsSource.saved(for: player.currentTrack?.id ?? 0)
        if mode == .automatic && player.lyricsSourceLoading { return "自动优选中…" }
        guard let source = player.resolvedLyricsSource else { return "" }
        let wordTimed = player.lyrics?.lines.contains { ($0.words?.count ?? 0) > 1 } == true
        let format = player.lyrics?.isInstrumental == true ? "纯音乐" : (wordTimed ? "逐字歌词" : "逐行歌词")
        return "当前：\(source.title) · \(format)"
    }

    private var sources: [LyricsSource] {
        _ = plugins.lyricProviders
        return LyricsSource.menuSources(including: [player.lyricsSource, player.resolvedLyricsSource].compactMap { $0 })
    }

    var body: some View {
        Menu {
            ForEach(sources) { source in
                Button {
                    Task { await player.selectLyricsSource(source) }
                } label: {
                    if source == player.lyricsSource {
                        Label(source.title, systemImage: "checkmark")
                    } else {
                        Text(source.title)
                    }
                }
                .disabled(player.lyricsSourcesWithoutLyrics.contains(source))
            }
            if !selectedSourceTitle.isEmpty {
                Divider()
                Text(selectedSourceTitle)
            }
        } label: {
            Label(player.lyricsSourceLoading ? "歌词来源（加载中…）" : "歌词来源", systemImage: "quote.bubble")
        }
        .disabled(player.currentTrack == nil)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}

#if os(iOS)
private struct PortraitControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
#endif

enum NowPlayingContentPage: Equatable {
    case lyrics, queue, comments
    case playlist(Track)
}

private struct PlaylistPanelSelectedKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var playlistPanelSelected: Bool {
        get { self[PlaylistPanelSelectedKey.self] }
        set { self[PlaylistPanelSelectedKey.self] = newValue }
    }
}

#if os(macOS)
/// The player's top handle: click to close, or drag down to pull the player
/// away and release past the threshold to close it.
private struct DesktopPlayerHandle: View {
    let close: () -> Void
    @Environment(\.desktopNowPlayingDrag) private var drag
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        Capsule().fill(.white.opacity(isDragging || isHovering ? 0.6 : 0.38))
            .frame(width: 44, height: NowPlayingSplitGeometry.handleHeight)
            .frame(width: 120, height: 24, alignment: .top)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: isDragging || isHovering)
            .onHover { isHovering = $0 }
            .gesture(
                // Global space: the surface moves under the pointer while dragging.
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let moved = abs(value.translation.height) > 3 || abs(value.translation.width) > 3
                        guard isDragging || moved else { return }
                        isDragging = true
                        drag?.changed(value.translation.height)
                    }
                    .onEnded { value in
                        guard isDragging else {
                            close()
                            return
                        }
                        isDragging = false
                        let shouldClose = drag?.ended(value.translation.height,
                                                      value.predictedEndTranslation.height) ?? false
                        if shouldClose { close() }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("收起播放页")
            .accessibilityHint("向下拖动或点按以收起")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
    }
}
#endif
