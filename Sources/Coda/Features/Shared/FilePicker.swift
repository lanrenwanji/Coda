import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// The app's file picker: every file or folder pick goes through one of these
/// instead of a view's own `.fileImporter` (SwiftUI mixes several up in one
/// hierarchy). Host it once per screen with `.filePickerHost(_:)`.
///
/// On iOS it presents `UIDocumentPickerViewController` directly: SwiftUI's
/// `fileImporter` on iOS 26+ can leave a script file unselectable, while the
/// UIKit picker with `.item`, multiple selection (which adds the 打开 button)
/// and `asCopy` lets any file be picked and read after the picker closes.
/// Folder picks use the designated initializer with `asCopy: false` and single
/// selection. The convenience initializer on iOS 27 can fall into file mode
/// (folder rows only show a disclosure chevron and cannot be selected); the
/// explicit non-copy initializer returns the folder's security-scoped URL.
@MainActor
final class FilePicker: ObservableObject {
    struct Request {
        let allowedContentTypes: [UTType]
        /// Copy picked files into the app's sandbox (files only, never folders).
        let asCopy: Bool
        let allowsMultipleSelection: Bool
        let completion: @MainActor (Result<[URL], Error>) -> Void

        var picksFolder: Bool { allowedContentTypes.contains(.folder) }
    }

    @Published var isPresented = false
    @Published private(set) var request: Request?

    /// iOS 导出/移动目录选择器用完后要清理的临时根目录。
    #if os(iOS)
    private var exportCleanupRoot: URL?
    /// 导出目录选择器返回时已在 delegate 回调内开启的安全作用域，交给调用方接管。
    private var pendingDirectoryScopeStarted = false

    func takeDirectoryScopeStarted() -> Bool {
        defer { pendingDirectoryScopeStarted = false }
        return pendingDirectoryScopeStarted
    }
    #endif

    func present(_ allowedContentTypes: [UTType], asCopy: Bool = false, allowsMultipleSelection: Bool = false,
                 completion: @escaping @MainActor (Result<[URL], Error>) -> Void) {
        let request = Request(allowedContentTypes: allowedContentTypes, asCopy: asCopy,
                              allowsMultipleSelection: allowsMultipleSelection, completion: completion)
        #if os(iOS)
        presentDocumentPicker(request)
        #else
        self.request = request
        isPresented = true
        #endif
    }

    /// 用系统「保存/移动」选择器把临时目录移入目标位置，返回移动后的目录 URL。
    /// iOS 27 的「打开」文件夹选择器只允许进入目录、没有选择控件；「保存/移动」
    /// 模式会返回目标目录且宿主有访问权限，可用于创建同步根并保存安全书签。
    func presentDirectoryDestination(named folderName: String,
                                     completion: @escaping @MainActor (Result<[URL], Error>) -> Void) {
        #if os(iOS)
        presentExportDirectoryPicker(named: folderName, completion: completion)
        #else
        present([.folder], allowsMultipleSelection: false, completion: completion)
        #endif
    }

    fileprivate func finish(_ result: Result<[URL], Error>) {
        guard let request else { return }
        self.request = nil
        // Let the picker finish dismissing first: an alert presented while it
        // is still on screen is dropped, leaving the pick with no feedback.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            request.completion(result)
        }
    }

    #if os(iOS)
    /// The picker holds its delegate weakly.
    private var pickerDelegate: PickerDelegate?

    private func presentExportDirectoryPicker(named folderName: String,
                                              completion: @escaping @MainActor (Result<[URL], Error>) -> Void) {
        guard let presenter = Self.topViewController() else {
            RunLog.warning(.storage, "文件选择器无法找到顶层页面")
            completion(.failure(CocoaError(.fileReadUnknown)))
            return
        }
        let request = Request(allowedContentTypes: [.folder], asCopy: false,
                              allowsMultipleSelection: false, completion: completion)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LyraExport-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let staged = root.appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
            // Files 对空目录的移动兼容性不稳定，放一个隐藏占位文件，返回后立即删掉。
            try Data("Lyra".utf8).write(to: staged.appendingPathComponent(".lyra-folder-placeholder"))
        } catch {
            RunLog.warning(.storage, "创建导出目录失败：\(error.localizedDescription)")
            completion(.failure(error))
            return
        }
        exportCleanupRoot = root
        let picker = UIDocumentPickerViewController(forExporting: [staged], asCopy: false)
        picker.allowsMultipleSelection = false
        // 关闭 iPad 上的 popover 形态，避免移动目录时布局异常。
        picker.modalPresentationStyle = .formSheet
        RunLog.info(.storage, "打开目录保存选择器：名称=\(folderName)，模式=移动(asCopy=false)")
        let delegate = PickerDelegate { [weak self] urls in
            guard let self else { return }
            self.pickerDelegate = nil
            self.cleanupExportTemp()
            if let urls, let directory = urls.first {
                // 二改 beta68：必须在 delegate 回调内立刻开启安全作用域并一直持有；
                // 等 400ms 延迟后再开启时，选择器返回的临时扩展可能已失效（start 仍可能
                // 返回 true，但保存出的书签重启解析报 257）。
                let started = directory.startAccessingSecurityScopedResource()
                self.pendingDirectoryScopeStarted = started
                RunLog.info(.storage, "目录回调立即开启安全作用域：\(started)，名称=\(directory.lastPathComponent)")
                self.finish(.success([directory]))
            } else {
                self.pendingDirectoryScopeStarted = false
                self.request = nil
            }
        }
        pickerDelegate = delegate
        picker.delegate = delegate
        self.request = request
        presenter.present(picker, animated: true)
    }

    // 注意：不要在这里先对选择器返回的目录 start/stopAccessingSecurityScopedResource。
    // 一旦释放安全作用域，调用方再次 start 会失败，随后保存出的书签在重启后解析时报
    // NSCocoaErrorDomain 257。占位文件交给 SyncRepository 在作用域保持期间清理。

    private func cleanupExportTemp() {
        if let root = exportCleanupRoot {
            try? FileManager.default.removeItem(at: root)
            exportCleanupRoot = nil
        }
    }

    private func presentDocumentPicker(_ request: Request) {
        guard let presenter = Self.topViewController() else {
            RunLog.warning(.storage, "文件选择器无法找到顶层页面")
            request.completion(.failure(CocoaError(.fileReadUnknown)))
            return
        }
        let picker: UIDocumentPickerViewController
        if request.picksFolder {
            // 必须显式传 asCopy: false 使用指定初始化器，并且保持单选。
            // iOS 27 上便捷初始化器会落进文件模式：文件夹行只有箭头、没有选择圆圈。
            picker = UIDocumentPickerViewController(forOpeningContentTypes: request.allowedContentTypes,
                                                    asCopy: false)
            // 二改 beta70：iOS 27 单选文件夹模式只显示箭头、无法勾选目录；多选模式
            // 会给文件夹行显示选择圆圈，用户勾选目录后点右上角「打开」即可返回
            // 真正的打开模式安全作用域 URL（这种 URL 才能保存成跨启动书签）。
            picker.allowsMultipleSelection = true
        } else {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: request.allowedContentTypes,
                                                    asCopy: request.asCopy)
            picker.allowsMultipleSelection = request.allowsMultipleSelection
        }
        RunLog.info(.storage, "打开文件选择器：类型=\(request.allowedContentTypes.map(\.identifier).joined(separator: ","))，文件夹=\(request.picksFolder)，多选=\(picker.allowsMultipleSelection)，asCopy=false=\(request.picksFolder)")
        let delegate = PickerDelegate { [weak self] urls in
            guard let self else { return }
            self.pickerDelegate = nil
            if let urls {
                // 二改 beta70：打开模式的目录授权也必须在 delegate 回调内立刻
                // startAccessing 并一直持有，不能等 400ms 延迟回调后。
                if request.picksFolder, let directory = urls.first {
                    let started = directory.startAccessingSecurityScopedResource()
                    self.pendingDirectoryScopeStarted = started
                    RunLog.info(.storage, "目录回调立即开启安全作用域：\(started)，名称=\(directory.lastPathComponent)")
                }
                self.finish(.success(urls))
            } else { self.request = nil }
        }
        pickerDelegate = delegate
        picker.delegate = delegate
        self.request = request
        presenter.present(picker, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        /// The picked URLs, or nil when cancelled.
        let onFinish: @MainActor ([URL]?) -> Void
        init(onFinish: @escaping @MainActor ([URL]?) -> Void) { self.onFinish = onFinish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            RunLog.info(.storage, "文件选择器返回 \(urls.count) 项：\(Self.summary(urls))")
            let onFinish = self.onFinish
            Task { @MainActor in onFinish(urls) }
        }

        /// iOS 27 的文件夹单选模式会回调旧版单选方法；两个回调都接上，
        /// 避免只有数组回调时「打开」后没有任何结果。
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
            RunLog.info(.storage, "文件选择器返回单选 1 项：\(Self.summary([url]))")
            let onFinish = self.onFinish
            Task { @MainActor in onFinish([url]) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            RunLog.info(.storage, "文件选择器已取消")
            let onFinish = self.onFinish
            Task { @MainActor in onFinish(nil) }
        }

        private static func summary(_ urls: [URL]) -> String {
            urls.map { url in
                let directory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? "目录" : "文件"
                return "\(directory) \(url.lastPathComponent.isEmpty ? "未命名" : url.lastPathComponent)"
            }.joined(separator: "、")
        }
    }
    #endif
}

private struct FilePickerHost: ViewModifier {
    @ObservedObject var importer: FilePicker

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .fileImporter(isPresented: $importer.isPresented,
                          allowedContentTypes: importer.request?.allowedContentTypes ?? [.data],
                          allowsMultipleSelection: importer.request?.allowsMultipleSelection ?? false) { result in
                importer.finish(result)
            }
            #endif
            .environmentObject(importer)
    }
}

extension View {
    /// Hosts `picker`'s presentation (the macOS `fileImporter`) and hands it
    /// to descendants as an environment object.
    func filePickerHost(_ picker: FilePicker) -> some View {
        modifier(FilePickerHost(importer: picker))
    }
}
