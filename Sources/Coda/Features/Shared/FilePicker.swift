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
/// Folder picks stay single-selection: iOS 26's multi-select folder picker
/// only confirms checked rows, so navigating into a folder never lets the user
/// pick that folder itself.
@MainActor
final class FilePicker: ObservableObject {
    struct Request {
        let allowedContentTypes: [UTType]
        /// Copy picked files into the app's sandbox (files only, never folders).
        let asCopy: Bool
        let allowsMultipleSelection: Bool
        let completion: @MainActor (Result<[URL], Error>) -> Void

        /// iOS 26's folder picker cannot confirm the directory currently open
        /// when multiple selection is enabled: tapping a folder enters it, and
        /// the 打开 button only applies to checked rows, leaving an empty leaf
        /// folder with no way to select it.
        var picksFolder: Bool { allowedContentTypes.contains(.folder) }
    }

    @Published var isPresented = false
    @Published private(set) var request: Request?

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

    private func presentDocumentPicker(_ request: Request) {
        guard let presenter = Self.topViewController() else {
            RunLog.warning(.storage, "文件选择器无法找到顶层页面")
            request.completion(.failure(CocoaError(.fileReadUnknown)))
            return
        }
        let picker: UIDocumentPickerViewController
        if request.picksFolder {
            // 文件夹必须走不带 asCopy 的目录初始化器：带 asCopy 的构造器
            // 会把它当成普通“打开文件”选择器，右上角只有“打开”，没有选中文件夹的确认流程。
            picker = UIDocumentPickerViewController(forOpeningContentTypes: request.allowedContentTypes)
        } else {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: request.allowedContentTypes,
                                                    asCopy: request.asCopy)
        }
        picker.allowsMultipleSelection = request.allowsMultipleSelection && !request.picksFolder
        RunLog.info(.storage, "打开文件选择器：类型=\(request.allowedContentTypes.map(\.identifier).joined(separator: ","))，文件夹=\(request.picksFolder)，多选=\(picker.allowsMultipleSelection)")
        let delegate = PickerDelegate { [weak self] urls in
            guard let self else { return }
            self.pickerDelegate = nil
            if let urls { self.finish(.success(urls)) } else { self.request = nil }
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
