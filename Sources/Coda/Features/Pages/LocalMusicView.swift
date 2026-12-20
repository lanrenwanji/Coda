import SwiftUI
import UniformTypeIdentifiers

/// 二改 beta51：本地歌曲页。支持选择文件夹、手动/自动同步、移除文件夹。
struct LocalMusicView: View {
    @ObservedObject private var store = LocalMusicStore.shared
    @StateObject private var filePicker = FilePicker()
    private let player = PlayerService.shared
    private var trackLayout = MusicLibraryTrackLayout()
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    @State private var confirmingRemove: LocalMusicStore.FolderSummary?
    @AppStorage("lyra.folderPickerTipSeen") private var folderPickerTipSeen = false
    @State private var showingFolderPickerTip = false

    var body: some View {
        let displayed = trackLayout.usesPanel ? sort.tracks(store.tracks, matching: filter) : store.tracks
        SongCollectionSplitPage {
            MusicLibraryHeader(
                title: String(localized: "本地歌曲"),
                icon: "folder.fill",
                tracks: store.tracks,
                subtitle: String(localized: "本地文件夹"),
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
                        chooseFolders()
                    } label: {
                        Label("添加文件夹", systemImage: "folder.badge.plus")
                    }
                    Button {
                        Task { await store.syncAll() }
                    } label: {
                        Label("重新同步", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.folders.isEmpty || store.isSyncing)
                    if !store.folders.isEmpty {
                        Divider()
                        ForEach(store.folders) { folder in
                            Menu {
                                Button("移除文件夹", role: .destructive) {
                                    confirmingRemove = folder
                                }
                            } label: {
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
        .task { await store.syncIfNeeded() }
        .confirmationDialog("选择文件夹", isPresented: $showingFolderPickerTip, titleVisibility: .visible) {
            Button("去选择") {
                folderPickerTipSeen = true
                presentFolderPicker()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("返回上一层，点文件夹图标上的圆圈勾选（不要点进文件夹），再点右上角「打开」。没看到圆圈时点右上角「···」→「选择」。")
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
                subtitle: "选择音乐文件夹，自动同步其中的歌曲、封面与同名歌词"
            )
            Button {
                chooseFolders()
            } label: {
                Label("选择文件夹", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isSyncing)
            .accessibilityIdentifier("localMusicChooseFolder")
            if !store.folders.isEmpty {
                Text("已添加 \(store.folders.count) 个文件夹")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func chooseFolders() {
        if folderPickerTipSeen { presentFolderPicker() } else { showingFolderPickerTip = true }
    }

    private func presentFolderPicker() {
        // 文件夹用多选模式才有可勾选的圆圈；在父列表勾选文件夹再点「打开」。
        // 单选模式只有「打开」，进入目录后点它会直接被系统当成取消。
        filePicker.present([.folder], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else {
                    ToastCenter.shared.show(String(localized: "没有获取到所选文件夹，请重试"))
                    return
                }
                Task { await store.addFolders(urls) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    ToastCenter.shared.show(String(localized: "无法选择文件夹：\(error.localizedDescription)"))
                }
            }
        }
    }
}