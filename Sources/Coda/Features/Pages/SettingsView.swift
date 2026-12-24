import SwiftUI

/// A second-level settings page. Pushed as `Destination.settings(_:)` on every
/// platform: the main column's stack on Mac and iPad, the sheet's own on iPhone.
enum SettingsPage: Hashable {
    /// Theme and device behavior on iOS; theme and desktop lyrics on Mac.
    case general
    #if os(macOS)
    case shortcuts
    #endif
    case autoMix
    case progressStyle
    case customSources
    case plugins
    case localMusic
    case storage
    case sync
    case runLog
    #if os(iOS) && canImport(Hotd0g)
    /// blobswap 沙盒扩展助手（hotd0g）。
    case hotd0g
    #endif
    case about
    case licenses
}

/// The settings root: account management in place, everything else one level down.
struct SettingsView: View {
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    #if os(iOS)
    /// Edit mode for the Form, read by the account cards.
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        // The login sheet hangs off this plain container, not the Form: a sheet on
        // the Form is rebuilt when iOS snapshots the app on the way to the
        // background, which reset a QR login the user was scanning elsewhere.
        VStack(spacing: 0) {
            settingsForm
                .accessibilityIdentifier("settingsForm")
        }
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
    }

    private var settingsForm: some View {
        SettingsPageForm {
            MusicAccountsSection(presentation: accountsPresentation)

            Section {
                #if os(macOS)
                SettingsPageLink(page: .general, title: "外观", systemImage: "paintbrush")
                SettingsPageLink(page: .shortcuts, title: "快捷键", systemImage: "keyboard")
                #else
                SettingsPageLink(page: .general, title: "通用", systemImage: "gearshape")
                #endif
                AutoMixSettingsLink()
                ProgressStyleSettingsLink()
            }

            Section {
                SettingsPageLink(page: .customSources, title: "自定义源管理", systemImage: "waveform.badge.plus")
                PluginsSettingsLink()
                SettingsPageLink(page: .localMusic, title: "本地歌曲", systemImage: "folder")
            }

            Section {
                SettingsPageLink(page: .storage, title: "存储空间", systemImage: "internaldrive")
                SyncSettingsLink()
            }

            Section {
                SettingsPageLink(page: .runLog, title: "运行日志", systemImage: "list.bullet.rectangle")
                #if os(iOS) && canImport(Hotd0g)
                SettingsPageLink(page: .hotd0g, title: "hotd0g", systemImage: "bolt.horizontal.circle")
                #endif
                SettingsPageLink(page: .about, title: "关于", systemImage: "info.circle")
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        // Leaving settings ends any reordering.
        .onDisappear { SettingsReordering.shared.target = nil }
    }
}

/// The page behind `Destination.settings(_:)`.
struct SettingsPageView: View {
    let page: SettingsPage

    var body: some View {
        switch page {
        case .general: GeneralSettingsPage()
        #if os(macOS)
        case .shortcuts: ShortcutSettingsView()
        #endif
        case .autoMix: AutoMixSettingsPage()
        case .progressStyle: ProgressStyleSettingsPage()
        case .customSources: CustomSourcesSettingsPage()
        case .plugins: PluginsView()
        case .localMusic: LocalMusicView()
        case .storage: StorageSettingsPage()
        case .sync: SyncSettingsPage()
        case .runLog: RunLogView()
        #if os(iOS) && canImport(Hotd0g)
        case .hotd0g: Hotd0gView()
        #endif
        case .about: AboutSettingsPage()
        case .licenses: OpenSourceLicensesView()
        }
    }
}

// MARK: - Root rows

/// A root row that opens a settings page, with an optional state on the trailing side.
struct SettingsPageLink<Status: View>: View {
    let page: SettingsPage
    let title: LocalizedStringKey
    let systemImage: String
    @ViewBuilder var status: Status

    var body: some View {
        NavigationLink(value: Destination.settings(page)) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                status.foregroundStyle(.secondary)
            }
        }
        .pageFormNavigationRow()
    }
}

extension SettingsPageLink where Status == EmptyView {
    init(page: SettingsPage, title: LocalizedStringKey, systemImage: String) {
        self.init(page: page, title: title, systemImage: systemImage) { EmptyView() }
    }
}

private struct AutoMixSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .autoMix, title: "AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            Text(settings.automixEnabled ? "已开启" : "已关闭")
        }
    }
}

private struct ProgressStyleSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .progressStyle, title: "进度条装扮", systemImage: "waveform.path") {
            Text(settings.progressBarStyle.displayName)
        }
    }
}

private struct ProgressStyleSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageForm {
            Section {
                ForEach(LyraProgressBarStyle.allCases) { style in
                    Button {
                        settings.progressBarStyle = style
                    } label: {
                        HStack(spacing: 10) {
                            LyraProgressStylePreview(style: style)
                                .frame(width: 126, height: 54)
                                .padding(.horizontal, 8)
                                .background {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(LinearGradient(
                                            colors: [Color(red: 0.37, green: 0.08, blue: 0.11),
                                                     Color(red: 0.20, green: 0.05, blue: 0.09)],
                                            startPoint: .topLeading, endPoint: .bottomTrailing))
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(style.displayName)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(style.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: settings.progressBarStyle == style
                                  ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(settings.progressBarStyle == style
                                                 ? Color.accentColor : Color.secondary.opacity(0.35))
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(style.displayName)
                    .accessibilityValue(style.detail)
                    .accessibilityAddTraits(settings.progressBarStyle == style ? [.isSelected] : [])
                }
            } header: {
                Text("进度条装扮")
            } footer: {
                Text("仅作用于播放页的播放进度条，实时跟随音乐频谱；选择「无」恢复简洁样式。")
            }
        }
        .settingsPageTitle("进度条装扮")
    }
}

/// Flags a sync problem, or plugins waiting for approval, that only the page itself can resolve.
private struct SyncSettingsLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .sync, title: "iCloud 同步", systemImage: "icloud") {
            if sync.errorMessage != nil || (sync.connected && !plugins.pluginsAwaitingApproval.isEmpty) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("需要处理")
            }
            Text(sync.enabled ? "已开启" : "已关闭")
        }
    }
}

// MARK: - Pages

/// The grouped form shared by the settings root and its pages.
private struct SettingsPageForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            Group { content }
                .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
    }
}

/// Names a page above its first section on Mac, where the window hides the
/// navigation title; iOS already shows it in the navigation bar.
struct SettingsPageHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        #if os(macOS)
        Text(title)
        #endif
    }
}

private extension View {
    func settingsPageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

private struct GeneralSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        #if os(macOS)
        SettingsPageForm {
            Section("外观") {
                themePicker
            }
            lyricStyleSection
            Section {
                Toggle("搜索模糊搜索", isOn: $settings.fuzzySearchEnabled)
            } header: {
                Text("搜索")
            } footer: {
                Text("精确关键词没有结果时，自动尝试忽略标点空格、拼音或少量错别字等近似关键词再搜索；关闭后只按原词搜索。")
            }
            Section {
                Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                if settings.showDesktopLyrics {
                    Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                }
            } footer: {
                Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
            }
        }
        .settingsPageTitle("外观")
        #else
        SettingsPageForm {
            Section { themePicker }
            lyricStyleSection
            Section {
                Picker("底栏样式", selection: $settings.bottomBarStyle) {
                    ForEach(LyraBottomBarStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
            } header: {
                Text("底栏")
            } footer: {
                Text("原始版本：系统原样；Safari 风格：左右圆形按钮 + 中间播放胶囊（三块独立玻璃，左右按钮显示另外两个页面，上滑播放胶囊进探索、左右滑切歌）。")
            }
            Section {
                toggle("锁屏 / 灵动岛实时活动", detail: "在锁屏歌词卡片和灵动岛显示正在播放的歌曲、歌词与控制按钮", isOn: $settings.liveActivityEnabled)
                if settings.liveActivityEnabled {
                    toggle("锁屏显示", detail: "在锁屏显示实时活动卡片", isOn: $settings.liveActivityLockScreenEnabled)
                    toggle("灵动岛显示", detail: "在灵动岛显示当前播放与歌词", isOn: $settings.liveActivityDynamicIslandEnabled)
                    toggle("锁屏显示歌词", detail: "在锁屏实时活动卡片中显示当前歌词", isOn: $settings.lockScreenLyricsEnabled)
                }
            } header: {
                Text("实时活动")
            } footer: {
                Text("按 lanrenwanji/coda-plugins 实时活动宿主完整移植：播放时申请粗略定位权限用于后台保活，确保锁屏/息屏后歌词、封面与声纹继续刷新（位置不保存、不上传）。ActivityKit 不支持只保留锁屏或只保留灵动岛，关闭任意一个显示面会收起整个实时活动。锁屏全屏封面仍由系统 Now Playing 呈现。")
            }
            Section {
                toggle("播放页常亮", detail: "停留在播放页时屏幕不会自动锁定", isOn: $settings.keepNowPlayingAwake)
                toggle("允许与其他应用同时播放", detail: "锁屏、控制中心与车载将不显示播放的歌曲", isOn: $settings.mixWithOtherApps)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    toggle("摇一摇切换横竖屏", detail: "开启系统竖排方向锁定时也可切换", isOn: $settings.shakeToRotate)
                }
            }
            Section {
                toggle("搜索模糊搜索", detail: "精确关键词没有结果时，自动尝试忽略标点空格、拼音或少量错别字等近似关键词再搜索；关闭后只按原词搜索", isOn: $settings.fuzzySearchEnabled)
            } header: {
                Text("搜索")
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    toggle("动态封面", detail: "优先使用当前平台自己的动态封面，没有时自动匹配其他平台的动态封面，最后回退 Apple Music；在播放页大封面和锁屏全屏封面中显示", isOn: $settings.motionCoverEnabled)
                    if settings.motionCoverEnabled {
                        toggle("低数据模式下下载动态封面", detail: "开启后即使系统开启低数据模式，也会下载每张约 10 MB 的动态封面", isOn: $settings.motionCoverLowDataEnabled)
                    }
                } header: {
                    Text("实验性功能")
                } footer: {
                    Text("每张专辑的视频约 10 MB，仅下载一次；默认在低数据模式下不下载，可打开上方开关允许。匹配不到时显示静态封面。")
                }
            }
        }
        .settingsPageTitle("通用")
        #endif
    }

    private var themePicker: some View {
        Picker("主题", selection: $settings.appearance) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName).tag(appearance)
            }
        }
    }

    /// 二改：歌词样式（网易云「流光渐变」/ 经典）。
    private var lyricStyleSection: some View {
        Section {
            Picker("歌词样式", selection: $settings.lyricStyle) {
                ForEach(LyraLyricStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
        } header: {
            Text("歌词")
        } footer: {
            Text("轻盈：QQ 音乐歌词页样式，封面色调背景，当前行放大并逐字点亮；流光渐变：当前歌词带柔和流动的粉紫蓝渐变；经典：纯白逐字高亮。")
        }
    }

    #if os(iOS)
    private func toggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(title)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
    #endif
}

private struct AutoMixSettingsPage: View {
    var body: some View {
        SettingsPageForm { AutoMixSettingsSection() }
            .settingsPageTitle("AutoMix")
    }
}

private struct CustomSourcesSettingsPage: View {
    @StateObject private var presentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        // Alerts hang off the container, not the Form, so they survive List updates.
        VStack(spacing: 0) {
            SettingsPageForm { CustomSourcesSection(presentation: presentation) }
                .filePickerHost(fileImporter)
        }
        .modifier(CustomSourcesPresenter(presentation: presentation))
        .settingsPageTitle("自定义源管理")
    }
}

private struct StorageSettingsPage: View {
    @StateObject private var model = StorageSpaceModel()
    @State private var pendingDeletion: StorageItem?
    @State private var automaticLimitMB: Int?
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        SettingsPageForm {
            // On iPhone the sheet's openDestination closes settings first.
            StorageSpaceSections(model: model, pendingDeletion: $pendingDeletion,
                                 automaticLimitMB: automaticLimitMB) {
                openDestination(.downloaded)
            }
        }
        .storageSpaceHost(model: model, pendingDeletion: $pendingDeletion, automaticLimitMB: $automaticLimitMB)
        .settingsPageTitle("存储空间")
    }
}

private struct SyncSettingsPage: View {
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        SettingsPageForm { SyncSettingsSection() }
            .filePickerHost(fileImporter)
            .settingsPageTitle("iCloud 同步")
    }
}

private struct AboutSettingsPage: View {
    @State private var showsDisclaimer = false

    var body: some View {
        SettingsPageForm { AboutSections(showsDisclaimer: $showsDisclaimer) }
            .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
            .settingsPageTitle("关于")
    }
}
