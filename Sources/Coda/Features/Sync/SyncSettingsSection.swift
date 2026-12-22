import SwiftUI
import UniformTypeIdentifiers

struct SyncSettingsSection: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared
    @EnvironmentObject private var fileImporter: FilePicker
    @State private var connectionError: String?
    @State private var confirmsPlugins = false
    @State private var showingFolderPickerTip = false

    private var errorMessage: String? { connectionError ?? sync.errorMessage }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Toggle("同步", isOn: Binding(
                    get: { sync.enabled },
                    set: { enabled in
                        Task {
                            connectionError = nil
                            if enabled {
                                do { if try await !sync.enable() { pickDirectory() } }
                                catch is CancellationError { return }
                                catch { connectionError = error.localizedDescription }
                            } else { await sync.disable() }
                        }
                    }
                ))
                Text("在设备间接续播放和同步设置。开启后请选择 iCloud Drive 中的文件夹，各设备选同一个")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            // Shown before sync is on too, so the choice comes before the first round.
            choice("同步账号", detail: "在一台设备上登录或退出，其他设备会跟着改变。关闭只影响本机：账号保持登录，本机上传的登录信息会从 iCloud 移除", isOn: sync.includesAccounts) { sync.setIncludesAccounts($0) }
            choice("同步插件", detail: "在一台设备上安装、卸载或停用，其他设备会跟着改变。关闭只影响本机：已安装的插件会保留", isOn: sync.includesPlugins) { sync.setIncludesPlugins($0) }
            if sync.connected {
                waitingPlugins
                manualButton("立即上传", systemImage: "icloud.and.arrow.up", activity: .upload, done: "已上传到 iCloud") {
                    await sync.uploadNow()
                }
                manualButton("立即同步", systemImage: "arrow.triangle.2.circlepath.icloud", activity: .sync, done: "同步完成") {
                    await sync.syncNow()
                }
                folderRow
            } else if sync.enabled || errorMessage != nil {
                Button("重新连接") { pickDirectory() }
                #if os(macOS)
                .controlSize(.small)
                #endif
            }
            if let error = errorMessage {
                Text(error).font(Theme.Typography.caption).foregroundStyle(.red)
            }
        } header: {
            SettingsPageHeader("iCloud 同步")
        }
        .confirmationDialog("选择同步文件夹", isPresented: $showingFolderPickerTip, titleVisibility: .visible) {
            Button("去选择") {
                presentDirectoryPicker()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请选择目标位置（例如 iCloud Drive 里的「歌曲」），点右上角「保存/存储」。Lyra 会把同步文件夹放到这里并取得目录授权；若提示已存在同名文件夹，选择合并即可。")
        }
    }

    private func choice(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Bool,
                        set: @escaping (Bool) -> Void) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Toggle(title, isOn: Binding(get: { isOn }, set: set))
            Text(detail)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var waitingPlugins: some View {
        let waiting = plugins.pluginsAwaitingApproval
        if !waiting.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Button("启用同步的插件（\(waiting.count)）") { confirmsPlugins = true }
                Text(waiting.map(\.manifest.name.localized).joined(separator: "、"))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            .confirmationDialog("启用其他设备同步的插件？", isPresented: $confirmsPlugins, titleVisibility: .visible) {
                Button("启用") { plugins.approveSyncedPlugins() }
            } message: {
                Text("你在其他设备上启用过这些插件。以后在其他设备上启用的插件和更新，也会在本机自动启用。插件的权限可在插件页查看。")
            }
        }
    }

    private func manualButton(_ title: LocalizedStringKey, systemImage: String, activity: SyncService.ManualActivity,
                              done: String.LocalizationValue, action: @escaping () async -> Bool) -> some View {
        Button {
            Task {
                let succeeded = await action()
                ToastCenter.shared.show(succeeded ? String(localized: done)
                                                  : sync.errorMessage ?? String(localized: "同步未完成，请稍后再试"))
            }
        } label: {
            HStack {
                Label(title, systemImage: systemImage)
                #if os(iOS)
                Spacer()
                #endif
                if sync.manualActivity == activity { ProgressView().controlSize(.small) }
            }
            .contentShape(Rectangle())
        }
        .disabled(sync.manualActivity != nil)
    }

    private var folderRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                if let name = sync.directoryName { Text("同步文件夹：\(name)") }
                if let date = sync.lastSyncedAt {
                    Text("上次同步：\(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("更换") { pickDirectory() }
                .buttonStyle(.borderless)
        }
    }

    private func pickDirectory() {
        showingFolderPickerTip = true
    }

    private func presentDirectoryPicker() {
        // iOS 27 的打开模式选择器没有目录确认控件，改用保存/移动目录：
        // 系统移动一个名为 Lyra 的临时目录到用户选择的位置，返回移动后的
        // 目录 URL（带安全作用域），之后 SyncRepository 直接把它当作同步根。
        #if os(iOS)
        fileImporter.presentDirectoryDestination(named: CodaIdentity.syncDirectoryName) { result in
            handleDirectoryResult(result)
        }
        #else
        fileImporter.present([.folder], allowsMultipleSelection: false) { result in
            handleDirectoryResult(result)
        }
        #endif
    }

    private func handleDirectoryResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let directories):
            guard let directory = directories.first else {
                connectionError = String(localized: "没有获取到所选文件夹，请重试")
                return
            }
            connectionError = nil
            // 在 picker 回调里同步开启安全作用域，避免等待异步任务时
            // File Provider 的临时授权失效；随后由同步仓库接管并在断开时释放。
            // 二改 beta68：目录选择器已在 delegate 回调内开启并持有安全作用域，这里直接
            // 接管，不要重复 start（重复 stop 次数不匹配会泄漏作用域）；没有开启成功时
            // 再兜底尝试一次。
            let scopeStarted = fileImporter.takeDirectoryScopeStarted()
                || directory.startAccessingSecurityScopedResource()
            RunLog.info(.storage, "目录保存返回：名称=\(directory.lastPathComponent)，安全作用域=\(scopeStarted)")
            // 随后由同步仓库接管并在断开时释放。
            Task { await sync.connect(to: directory, scopeStarted: scopeStarted) }
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {
                connectionError = error.localizedDescription
            }
        }
    }
}
