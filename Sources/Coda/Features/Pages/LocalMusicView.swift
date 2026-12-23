import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// 二改 beta51：本地歌曲页。支持选择文件夹、手动/自动同步、移除文件夹。
struct LocalMusicView: View {
    @ObservedObject private var store = LocalMusicStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var filePicker = FilePicker()
    private let player = PlayerService.shared
    private var trackLayout = MusicLibraryTrackLayout()
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    @State private var confirmingRemove: LocalMusicStore.FolderSummary?
    @State private var showingFolderHelp = false
    /// 二改 beta71：进入本地歌曲页时是否自动同步文件夹（默认开启）。
    @AppStorage("localMusicAutoSyncOnOpen") private var autoSyncOnOpen = true

    var body: some View {
        let displayed = trackLayout.usesPanel ? sort.tracks(store.tracks, matching: filter) : store.tracks
        SongCollectionSplitPage {
            MusicLibraryHeader(
                title: String(localized: "本地歌曲"),
                icon: "folder.fill",
                tracks: store.tracks,
                subtitle: String(localized: "本地歌曲与文件夹"),
                filter: $filter,
                sort: $sort
            ) {
                player.play(tracks: displayed, source: .none)
            }
        } content: {
            VStack(spacing: 0) {
                syncStatusBar
                if store.tracks.isEmpty {
                    emptyState
                } else if displayed.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                                   subtitle: "试试其他歌名、歌手或专辑")
                        .frame(minHeight: 180)
                } else {
                    MusicTrackPanel(tracks: displayed, source: .none, showsLikeButton: false)
                }
            }
        }
        .musicLibraryArtworkBackground(store.tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(String(localized: "本地歌曲"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(trackLayout.usesPanel ? .inline : .large)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        chooseFiles()
                    } label: {
                        Label("导入歌曲文件", systemImage: "music.note")
                    }
                    Button {
                        showingFolderHelp = true
                    } label: {
                        Label("自动同步文件夹（文件 App）", systemImage: "folder.badge.gearshape")
                    }
                    Button {
                        Task { await store.syncAll() }
                    } label: {
                        Label("重新同步", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.folders.isEmpty || store.isSyncing)
                    Toggle(isOn: $autoSyncOnOpen) {
                        Label("进入本页自动同步", systemImage: "arrow.triangle.2.circlepath")
                    }
                    if !store.folders.isEmpty {
                        Divider()
                        ForEach(store.folders) { folder in
                            if folder.isRemovable {
                                Menu {
                                    Button("移除文件夹", role: .destructive) {
                                        confirmingRemove = folder
                                    }
                                } label: {
                                    Text(verbatim: "\(folder.name)（\(folder.trackCount) 首）")
                                }
                            } else {
                                Text(verbatim: "\(folder.name)（\(folder.trackCount) 首）")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("本地文件夹操作")
                .accessibilityIdentifier("localMusicFolderMenu")
            }
        }
        .filePickerHost(filePicker)
        .task {
            // 二改 beta71：进入本页（含从后台返回后重建页面）时按设置自动同步；
            // 关闭时退回 60 秒节流的 syncIfNeeded。
            if autoSyncOnOpen { await store.syncAll() } else { await store.syncIfNeeded() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active, autoSyncOnOpen { Task { await store.syncAll() } }
        }
        .alert("自动同步文件夹", isPresented: $showingFolderHelp) {
            #if os(iOS)
            Button("打开文件 App") {
                if let url = URL(string: "shareddocuments://") { UIApplication.shared.open(url) }
            }
            #endif
            Button("取消", role: .cancel) {}
        } message: {
            Text("在「文件」App 里把音乐文件夹复制到「我的 iPhone ▸ Lyra ▸ 本地歌曲」。回到 Lyra 会自动读取其中所有歌曲；以后往这个文件夹里加歌或删歌，切换回 Lyra 就会自动同步。")
        }
        .alert(item: $confirmingRemove) { folder in
            Alert(
                title: Text("移除文件夹“\(folder.name)”？"),
                message: Text("其中的本地歌曲会从 Lyra 中移除，原文件夹里的文件不受影响。"),
                primaryButton: .destructive(Text("移除")) { store.removeFolder(folder.id) },
                secondaryButton: .cancel()
            )
        }
    }

    @ViewBuilder
    private var syncStatusBar: some View {
        if store.isSyncing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(store.statusMessage ?? String(localized: "正在同步本地歌曲…"))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, 6)
        } else if let error = store.errorMessage {
            Text(error)
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 6)
        } else if let status = store.statusMessage, !store.tracks.isEmpty {
            Text(status)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 6)
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Spacing.component) {
            EmptyStateView(
                icon: "folder",
                title: "还没有本地歌曲",
                subtitle: "把音乐文件夹放进「文件 App ▸ 我的 iPhone ▸ Lyra ▸ 本地歌曲」会自动读取并持续同步；也可以直接导入歌曲文件"
            )
            VStack(spacing: Theme.Spacing.small) {
                Button {
                    chooseFiles()
                } label: {
                    Label("导入歌曲文件", systemImage: "music.note")
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isSyncing)
                .accessibilityIdentifier("localMusicChooseFiles")
                Button {
                    showingFolderHelp = true
                } label: {
                    Label("自动同步文件夹", systemImage: "folder.badge.gearshape")
                }
                .buttonStyle(.bordered)
                .disabled(store.isSyncing)
                .accessibilityIdentifier("localMusicChooseFolder")
            }
            Text("自动同步文件夹：文件 App ▸ 我的 iPhone ▸ Lyra ▸ 本地歌曲")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func chooseFiles() {
        // asCopy: 系统先把选中的歌曲文件复制到临时目录，再由 LocalMusicStore
        // 复制到 App 自己的存储，避免安全作用域授权在异步处理期间失效。
        filePicker.present([.audio], asCopy: true, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else {
                    ToastCenter.shared.show(String(localized: "没有获取到所选歌曲，请重试"))
                    return
                }
                Task { await store.importFiles(urls) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    ToastCenter.shared.show(String(localized: "无法选择歌曲：\(error.localizedDescription)"))
                }
            }
        }
    }
}