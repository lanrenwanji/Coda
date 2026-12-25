#if os(iOS) && canImport(Hotd0g)
import SwiftUI
import UIKit

/// Settings › hotd0g：blobswap 沙盒扩展助手。激活后本进程可读写
/// Media / Library / 其它 App 容器，并把签发出的沙盒令牌显示出来供复制。
struct Hotd0gView: View {
    @StateObject private var model = Hotd0gModel()
    @State private var confirmsClearToken = false

    var body: some View {
        Form {
            Group {
                Section {
                    requirementRow(title: "证书带 Siri 权限",
                                   detail: "com.apple.developer.siri",
                                   ok: model.siriGranted)
                    requirementRow(title: "签名与 Bundle ID 匹配",
                                   detail: Bundle.main.bundleIdentifier ?? "—",
                                   ok: model.bundleMatches)
                    requirementRow(title: "已开启 iCloud 云盘",
                                   detail: model.iCloudAvailable ? nil : "请在系统设置中开启后重试",
                                   ok: model.iCloudAvailable)
                    requirementRow(title: "系统版本 iOS 16+",
                                   detail: ProcessInfo.processInfo.operatingSystemVersionString,
                                   ok: model.systemSupported)
                } header: {
                    SettingsPageHeader("hotd0g")
                } footer: {
                    Text("hotd0g 通过系统 Siri 服务的 XPC 接口伪造书签来换取本进程的沙盒扩展令牌。只有用带 Siri 权限、且与 App 自身 Bundle ID 匹配的证书签名时才连得上；普通证书或免费证书会被沙盒中断（xpc conn interrupted）。素材与逻辑来自开源项目 blobswap（GPL-3.0）。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    HStack(spacing: 10) {
                        Image(systemName: model.phase.symbol)
                            .foregroundStyle(statusColor)
                        Text(model.phase.title)
                            .font(.headline)
                        Spacer()
                        if model.phase == .checking {
                            ProgressView()
                        }
                    }

                    Button {
                        model.activate()
                    } label: {
                        HStack {
                            Image(systemName: model.phase == .active ? "checkmark.circle.fill" : "bolt.fill")
                            Text(model.phase == .active ? "已激活" : "激活")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canActivate)

                    switch model.phase {
                    case .active:
                        Text(model.outcomes.contains { !$0.ok }
                             ? "已激活，但有路径没拿到权限，见下方「路径结果」。"
                             : "激活成功，三个路径都已可读写。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(model.outcomes.contains { !$0.ok } ? .orange : .green)
                    case .failed:
                        Text("激活失败，先看一下下方日志：常见原因是证书没有 Siri 权限，或 Bundle ID 与描述文件不匹配。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.orange)
                    case .idle, .checking:
                        EmptyView()
                    }
                } header: {
                    Text("激活")
                } footer: {
                    Text("依次为「其它 App 容器」「Media」「Library」三个路径申请令牌，再为第一个路径签发可复制的令牌。失败的路径会先丢弃 XPC 连接再重试一次。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if model.outcomes.isEmpty {
                        Text("尚未激活")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.outcomes) { outcome in
                            HStack(spacing: 12) {
                                Image(systemName: outcome.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(outcome.ok ? Color.green : Color.orange)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(outcome.name)
                                    Text(outcome.path)
                                        .font(Theme.Typography.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                                Text(outcome.ok ? "可读写" : "未拿到")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(outcome.ok ? Color.green : Color.orange)
                            }
                        }
                    }
                } header: {
                    Text("路径结果")
                } footer: {
                    Text("Library 常被 Photos 的 File Provider 扩展拒绝（日志里是 Couldn't communicate with a helper application），这是 Photos 扩展自身沙盒的边界，不是签名问题；其它 App 容器与 Media 不受影响。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if model.token.isEmpty {
                        Text("暂无令牌")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(model.token)
                            .font(.system(.footnote, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .contextMenu {
                                Text("Class: \(model.tokenClass)")
                                Text("Path: \(model.tokenPath)")
                                Button {
                                    model.copyToken()
                                } label: {
                                    Label("复制令牌", systemImage: "doc.on.doc")
                                }
                            }

                        Button {
                            model.copyToken()
                        } label: {
                            Label("复制令牌", systemImage: "doc.on.doc")
                        }

                        Button(role: .destructive) {
                            confirmsClearToken = true
                        } label: {
                            Label("清除令牌", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                    }
                } header: {
                    Text("令牌")
                } footer: {
                    Text("令牌只在本次运行内有效，重启 App 后需要重新激活。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if model.logText.isEmpty {
                        Text("暂无输出")
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            Text(model.logText)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 320)

                        Button {
                            model.copyLog()
                        } label: {
                            Label("复制日志", systemImage: "doc.on.doc")
                        }

                        Button(role: .destructive) {
                            model.clearLog()
                        } label: {
                            Label("清空日志", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                    }
                } header: {
                    Text("日志")
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        .navigationTitle("hotd0g")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.loadProvision() }
        .confirmationDialog("清除 hotd0g 令牌？", isPresented: $confirmsClearToken, titleVisibility: .visible) {
            Button("清除", role: .destructive) { model.clearToken() }
        } message: {
            Text("清除后需重新激活才能再次申请沙盒令牌。")
        }
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle, .checking: return .secondary
        case .active: return .green
        case .failed: return .orange
        }
    }

    private func requirementRow(title: String, detail: String?, ok: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(ok ? Color.green : Color.orange)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
#endif