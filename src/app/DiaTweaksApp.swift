import AppKit
import SwiftUI

@main
struct DiaTweaksApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("DiaTweaks", id: "main") {
            ContentView(model: Model.shared)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Quitting mid-run would leave diapatch going with nobody to report how it ended.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Model.shared.busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "DiaTweaks 还在工作"
        alert.informativeText = "等它完成后再退出，免得 Dia 停在一半。"
        alert.runModal()
        return .terminateCancel
    }
}

struct ContentView: View {
    let model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            status
            actions
            progress
            if !model.log.isEmpty {
                DisclosureGroup("详细信息") {
                    ScrollView {
                        Text(model.log)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                }
            }
            Divider()
            footer
        }
        .padding(24)
        .frame(width: 540)
        .onAppear { model.refresh() }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("DiaTweaks").font(.title.bold())
                Text("让 Dia 更顺手的小改进，Dia 更新后依然有效。").foregroundStyle(.secondary)
            }
        }
    }

    private var status: some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Dia").foregroundStyle(.secondary)
                    Text(diaLine)
                }
                GridRow {
                    Text("DiaTweaks").foregroundStyle(.secondary)
                    Text(tweaksLine)
                }
                if model.installed && model.installedFromFork {
                    GridRow {
                        Text("更新").foregroundStyle(.secondary)
                        Text(updateLine)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    @ViewBuilder private var actions: some View {
        HStack {
            if model.dia == nil {
                Button("下载 Dia") { NSWorkspace.shared.open(URL(string: "https://www.diabrowser.com")!) }
                    .buttonStyle(.borderedProminent)
                Button("重新检查") { model.refresh() }
            } else if !model.installed {
                Button("安装 DiaTweaks") { Task { await model.install() } }
                    .buttonStyle(.borderedProminent)
            } else if !model.installedFromFork {
                Button("换成中文版") { Task { await model.install() } }
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button("卸载…", role: .destructive) { Task { await model.uninstall() } }
            } else if !model.diaPatched {
                Button("重新打补丁") { Task { await model.repatch() } }
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button("卸载…", role: .destructive) { Task { await model.uninstall() } }
            } else {
                Button(model.updates?.anything == true ? "更新" : "已是最新") { Task { await model.update() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.updates?.anything != true)
                Button("检查更新") { Task { await model.checkForUpdates() } }
                    .disabled(model.checking)
                Spacer()
                Button("卸载…", role: .destructive) { Task { await model.uninstall() } }
            }
        }
        .controlSize(.large)
        .disabled(model.busy)
    }

    @ViewBuilder private var progress: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .working(let text):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(text)
            }
        case .done(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(text).textSelection(.enabled)
            }
        case .failed(let text):
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(text).textSelection(.enabled)
                }
                if model.needsAppManagement {
                    Text("macOS 阻止了 DiaTweaks 替换 Dia。在 系统设置 → 隐私与安全性 → App 管理 里打开 DiaTweaks，然后再试一次。")
                        .foregroundStyle(.secondary)
                    Button("打开系统设置") { NSWorkspace.shared.open(Paths.appManagement) }
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("第一次安装后，如果 macOS 询问“Dia Safe Storage”，输入登录密码并点「始终允许」。安装后在 Dia 的 设置 → 补丁 里开关 Tweak。")
            HStack(spacing: 12) {
                Link("GitHub", destination: Paths.repo)
                Text("本 App 内置 DiaTweaks \(model.bundledTag)")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    private var diaLine: String {
        guard let dia = model.dia else { return "未安装" }
        if model.diaOnDiskImage { return "还在磁盘映像里：先把 Dia.app 拖进“应用程序”文件夹" }
        let version = model.diaVersion ?? dia.path
        return model.diaPatched ? "\(version) · 已打补丁" : "\(version) · 未打补丁"
    }

    private var tweaksLine: String {
        guard model.installed else { return "未安装" }
        let version = model.installedTag ?? "从源码构建"
        return model.installedFromFork ? version : "\(version) · 上游英文版，更新也来自上游"
    }

    private var updateLine: String {
        if model.checking { return "正在检查…" }
        guard let updates = model.updates else { return "—" }
        var parts: [String] = []
        if let staged = updates.tweaksStaged {
            parts.append("DiaTweaks \(staged) 已下载，待安装")
        } else if updates.tweaksAvailable {
            parts.append("DiaTweaks \(updates.tweaksLatest ?? "") 可更新")
        }
        if let staged = updates.diaStaged {
            parts.append("Dia \(staged) 已下载，待安装")
        } else if updates.diaAvailable {
            parts.append(updates.diaUnpatchable == nil ? "Dia \(updates.diaLatest ?? "") 可更新" : "Dia \(updates.diaLatest ?? "") 暂不支持")
        }
        if !parts.isEmpty { return parts.joined(separator: "\n") }
        if let problem = updates.problem { return "无法检查：\(problem)" }
        return "已是最新"
    }
}
