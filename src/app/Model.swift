import AppKit
import CryptoKit
import Darwin
import Observation

// The one-click installer: it runs the same diapatch steps as install.sh, `diatweaks update` and `diatweaks restore`,
// from the DiaTweaks.zip release it carries, so nobody needs Terminal, Apple's developer tools or Rust.

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let support = home.appendingPathComponent("Library/Application Support/DiaPatches")
    static let diapatch = support.appendingPathComponent("bin/diapatch")
    static let diatweaks = support.appendingPathComponent("bin/diatweaks")
    static let staged = support.appendingPathComponent("staged/DiaTweaks")
    static let lock = support.appendingPathComponent(".diatweaks.lock")
    static let releasePlist = support.appendingPathComponent("release.plist")
    static let repo = URL(string: "https://github.com/yinerx/DiaTweaks")!
    static let appManagement = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    static func plist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

enum Shell {
    // Streams stdout and stderr together to onOutput; with quiet, keeps stdout only and drops stderr.
    static func run(_ tool: URL, _ args: [String], env: [String: String] = [:], quiet: Bool = false,
                    onOutput: (@Sendable (String) -> Void)? = nil) async throws -> (status: Int32, output: String) {
        try await Task.detached {
            let process = Process()
            process.executableURL = tool
            process.arguments = args
            process.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = quiet ? FileHandle.nullDevice as Any : pipe as Any
            process.standardInput = FileHandle.nullDevice
            try process.run()
            var data = Data()
            let reader = pipe.fileHandleForReading
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                data.append(chunk)
                onOutput?(String(decoding: chunk, as: UTF8.self))
            }
            process.waitUntilExit()
            return (status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        }.value
    }

    static func lastLines(_ text: String, _ count: Int = 6) -> String {
        text.split(whereSeparator: \.isNewline).suffix(count).joined(separator: "\n")
    }
}

// The diatweaks command takes the same lock, so the app and a Terminal run never patch Dia at the same time.
final class FileLock {
    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    static func acquire() async throws -> FileLock {
        try FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        let fd = open(Paths.lock.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw Failure("无法打开 \(Paths.lock.path)：\(String(cString: strerror(errno)))") }
        for _ in 0..<50 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return FileLock(fd: fd) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        close(fd)
        throw Failure("另一个 DiaTweaks 操作（比如终端里的 diatweaks 命令）还在进行。等它结束后再试。")
    }
}

enum Dia {
    static let bundleID = "company.thebrowser.dia"

    // Where diapatch itself looks, in the same order.
    static func find() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let remembered = try? String(contentsOf: Paths.support.appendingPathComponent("dia-app"), encoding: .utf8) {
            let path = remembered.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { candidates.append(URL(fileURLWithPath: path)) }
        }
        candidates += [URL(fileURLWithPath: "/Applications/Dia.app"), Paths.home.appendingPathComponent("Applications/Dia.app")]
        if let found = candidates.first(where: { fm.fileExists(atPath: $0.path) }) { return found }
        let caches = Paths.home.appendingPathComponent("Library/Caches/DiaPatches").path + "/"
        return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID).first { url in
            let path = url.standardizedFileURL.path
            return !path.hasPrefix(Paths.support.path + "/") && !path.hasPrefix(caches) && !path.contains("/.Trash")
        }
    }

    static func info(_ app: URL) -> [String: Any]? { Paths.plist(app.appendingPathComponent("Contents/Info.plist")) }

    static func version(_ info: [String: Any]?) -> String? {
        guard let short = info?["CFBundleShortVersionString"] as? String else { return nil }
        return (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
    }

    private static func processes(under app: URL) -> [pid_t] {
        let root = app.resolvingSymlinksInPath().path + "/"
        var pids = [pid_t](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(max(count, 0))).filter { pid in
            proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 && String(cString: buffer).hasPrefix(root)
        }
    }

    static func isRunning(_ app: URL) -> Bool { !processes(under: app).isEmpty }

    // Like ⌘Q, so Dia saves its windows; a kill would put it in safe mode.
    static func quit(_ app: URL) async throws {
        let root = app.resolvingSymlinksInPath().path
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.bundleURL?.resolvingSymlinksInPath().path == root }
        running.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(running.isEmpty ? 5 : 60)
        while isRunning(app) {
            if Date() > deadline {
                throw Failure(running.isEmpty ? "Dia 的后台进程还在运行。稍等片刻或手动退出它，然后再试。"
                                              : "Dia 没有退出。如果它弹出了对话框，请先处理并退出 Dia，然后再试。")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }
}

// Dia installs a staged update when it quits. These markers are moved aside while the app quits Dia,
// so that update can't race the run that follows (the same as `diatweaks restore`).
struct StagedMarkers {
    private var moved: [(URL, URL)] = []

    static func stash() -> StagedMarkers {
        var markers = StagedMarkers()
        for (name, aside) in [("staged/ready", "staged/.ready.restore"),
                              ("staged/DiaTweaks/release.plist", "staged/DiaTweaks/.release.plist.restore")] {
            let source = Paths.support.appendingPathComponent(name), stash = Paths.support.appendingPathComponent(aside)
            // A run that stopped halfway left the marker aside: put it back so this run owns it again.
            if !Paths.exists(source) && Paths.exists(stash) && rename(stash.path, source.path) != 0 { continue }
            if rename(source.path, stash.path) == 0 { markers.moved.append((source, stash)) }
        }
        return markers
    }

    func restore() { for (source, stash) in moved { rename(stash.path, source.path) } }
    func discard() { for (_, stash) in moved { unlink(stash.path) } }
}

struct UpdateInfo {
    var diaLatest: String?
    var diaAvailable = false
    var diaStaged: String?
    var diaUnpatchable: String?
    var tweaksLatest: String?
    var tweaksAvailable = false
    var tweaksStaged: String?
    var problem: String?

    init(problem: String? = nil) { self.problem = problem }

    // The output of `diapatch check --json`.
    init(json: [String: Any]) {
        let dia = json["dia"] as? [String: Any] ?? [:], tweaks = json["tweaks"] as? [String: Any] ?? [:]
        diaLatest = dia["latest"] as? String
        diaAvailable = dia["available"] as? Bool ?? false
        diaStaged = dia["staged"] as? String
        diaUnpatchable = dia["unpatchable"] as? String
        tweaksLatest = tweaks["latest"] as? String
        tweaksAvailable = tweaks["available"] as? Bool ?? false
        tweaksStaged = tweaks["staged"] as? String
        problem = (tweaks["error"] as? String) ?? (dia["error"] as? String)
    }

    var diaUpdatable: Bool { diaAvailable && diaUnpatchable == nil }
    var tweaksChanged: Bool { tweaksAvailable || tweaksStaged != nil }
    var diaChanged: Bool { diaUpdatable || diaStaged != nil }
    var anything: Bool { tweaksChanged || diaChanged }
}

enum Phase: Equatable {
    case idle, working(String), done(String), failed(String)
}

@MainActor @Observable
final class Model {
    static let shared = Model()

    var dia: URL?
    var diaVersion: String?
    var diaPatched = false
    var installed = false
    var installedTag: String?
    // Upstream's diapatch updates to upstream's English releases, so the app offers to replace it.
    var installedFromFork = false
    var updates: UpdateInfo?
    var checking = false
    var phase = Phase.idle
    var log = ""
    var needsAppManagement = false

    let bundledTag = Bundle.main.object(forInfoDictionaryKey: "DTReleaseTag") as? String ?? "?"
    var busy: Bool {
        if case .working = phase { return true }
        return false
    }
    var diaOnDiskImage: Bool { dia?.path.hasPrefix("/Volumes/") == true }

    private var diaEnv: [String: String] {
        guard let dia, dia.path != "/Applications/Dia.app" else { return [:] }
        return ["DIAPATCH_APP": dia.path]
    }

    func refresh(checkUpdates: Bool = true) {
        dia = Dia.find()
        let info = dia.flatMap(Dia.info)
        diaVersion = Dia.version(info)
        diaPatched = info?["DiaPatches"] as? Bool ?? false
        installed = FileManager.default.isExecutableFile(atPath: Paths.diapatch.path)
        installedTag = Paths.plist(Paths.releasePlist)?["tag"] as? String
        installedFromFork = installed && Self.updatesFromFork(Paths.diapatch)
        if !installedFromFork { updates = nil }
        if checkUpdates && installedFromFork { Task { await checkForUpdates() } }
    }

    func checkForUpdates() async {
        guard installedFromFork, !checking else { return }
        checking = true
        defer { checking = false }
        updates = await fetchUpdates()
    }

    private func fetchUpdates() async -> UpdateInfo {
        do {
            let result = try await Shell.run(Paths.diapatch, ["check", "--json"], env: diaEnv, quiet: true)
            guard result.status == 0,
                  let json = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
            else { return UpdateInfo(problem: "无法检查更新") }
            return UpdateInfo(json: json)
        } catch {
            return UpdateInfo(problem: error.localizedDescription)
        }
    }

    // diapatch keeps its release URL as plain text, so the fork's own build contains the fork's address.
    private static func updatesFromFork(_ diapatch: URL) -> Bool {
        guard let binary = try? Data(contentsOf: diapatch, options: .mappedIfSafe) else { return false }
        return binary.range(of: Data((Paths.repo.host! + Paths.repo.path).utf8)) != nil
    }

    // MARK: Actions

    // Also replaces an install that updates from upstream, so Settings shows Chinese and stays that way.
    func install() async {
        guard let dia = usableDia() else { return }
        if installed {
            guard confirm("换成中文版 DiaTweaks？",
                          "用本 App 内置的 DiaTweaks \(bundledTag) 替换现在的版本，以后从 yinerx/DiaTweaks 获取更新。你的 Tweak 设置会保留。Dia 会退出，打好补丁后自动重新打开。",
                          "替换")
            else { return }
        } else if Dia.isRunning(dia) {
            guard confirm("安装 DiaTweaks？", "Dia 会退出，打好补丁后自动重新打开。", "安装") else { return }
        }
        await perform {
            let lock = try await FileLock.acquire()
            defer { withExtendedLifetime(lock) {} }
            self.step("正在准备 DiaTweaks \(self.bundledTag)…")
            try await self.stageBundled()
            // Not run from staged/: diapatch re-signs and moves those files while it runs.
            let runner = try self.copyRunner(Paths.staged.appendingPathComponent("diapatch"))
            defer { try? FileManager.default.removeItem(at: runner.deletingLastPathComponent()) }
            self.step("正在安装 DiaTweaks…")
            try await self.diapatch(runner, ["apply", "--tweaks"], "没能安装 DiaTweaks。")
            self.linkCommand()
            try await self.patch(dia)
            return "安装完成。在 Dia 的 设置 → 补丁 里打开想要的 Tweak。"
        }
    }

    func repatch() async {
        guard let dia = usableDia(),
              !Dia.isRunning(dia) || confirm("重新给 Dia 打补丁？", "Dia 会退出，打好补丁后自动重新打开。", "打补丁")
        else { return }
        await perform {
            let lock = try await FileLock.acquire()
            defer { withExtendedLifetime(lock) {} }
            try await self.patch(dia)
            return "已重新给 Dia 打好补丁。"
        }
    }

    // `diatweaks update` for DiaTweaks, then `diatweaks update-dia` for Dia.
    func update() async {
        guard let dia = usableDia() else { return }
        await perform {
            let lock = try await FileLock.acquire()
            defer { withExtendedLifetime(lock) {} }
            self.step("正在检查更新…")
            let info = await self.fetchUpdates()
            if !info.anything, let problem = info.problem { throw Failure("无法检查更新：\(problem)") }
            guard info.anything else { return "DiaTweaks 和 Dia 都已是最新版本。" }
            if info.tweaksAvailable {
                self.step("正在下载 DiaTweaks \(info.tweaksLatest ?? "")…")
                try await self.diapatch(Paths.diapatch, ["self-update"], "没能下载 DiaTweaks 更新。")
            }
            if info.tweaksChanged {
                self.step("正在安装 DiaTweaks…")
                try await self.diapatch(Paths.diapatch, ["apply", "--tweaks"], "没能安装 DiaTweaks 更新。")
            }
            if info.diaUpdatable {
                self.step("正在下载 Dia \(info.diaLatest ?? "") 并打补丁，可能要几分钟…")
                try await self.diapatch(Paths.diapatch, ["update"], "没能更新 Dia。")
            }
            if info.tweaksChanged {
                try await self.patch(dia)
            } else {
                try await self.quitDia(dia, keepStaged: true)
                self.step("正在安装 Dia…")
                try await self.diapatch(Paths.diapatch, ["apply", "--relaunch"], "没能安装 Dia 更新。")
            }
            var done = "更新完成。"
            if info.diaAvailable, let reason = info.diaUnpatchable {
                done += "Dia \(info.diaLatest ?? "") 暂时没有更新：\(reason)"
            }
            return done
        }
    }

    func uninstall() async {
        let alert = NSAlert()
        alert.messageText = "卸载 DiaTweaks？"
        alert.informativeText = "Dia 会退出，换回官方原版后重新打开，并恢复自己的自动更新。DiaTweaks 的文件和 diatweaks 命令会被删除；你的 Tweak 设置和本地 Tweak 会保留，以后重新安装时还在。"
        let certificate = NSButton(checkboxWithTitle: "同时删除钥匙串里的“DiaPatches Local Signing”证书", target: nil, action: nil)
        certificate.state = .on
        alert.accessoryView = certificate
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let deleteCertificate = certificate.state == .on
        await perform {
            let lock = try await FileLock.acquire()
            defer { withExtendedLifetime(lock) {} }
            let dia = self.dia
            let wasRunning = dia.map(Dia.isRunning) ?? false
            if let dia { try await self.quitDia(dia, keepStaged: false) }
            self.step("正在恢复官方版 Dia…")
            try await self.diapatch(Paths.diapatch, ["uninstall", "--purge"] + (wasRunning ? ["--relaunch"] : []), "没能恢复官方版 Dia。")
            if deleteCertificate {
                self.step("正在删除签名证书…")
                await self.deleteSigningIdentity()
            }
            return "已卸载。Dia 已换回官方原版。"
        }
    }

    // MARK: Steps

    private func perform(_ body: () async throws -> String) async {
        guard !busy else { return }
        log = ""
        needsAppManagement = false
        phase = .working("请稍候…")
        do {
            let message = try await body()
            phase = .done(message)
        } catch {
            phase = .failed(error.localizedDescription)
            needsAppManagement = log.contains("App Management") || error.localizedDescription.contains("App Management")
        }
        refresh()
    }

    private func step(_ text: String) {
        phase = .working(text)
        log += "\n▸ \(text)\n"
    }

    private func usableDia() -> URL? {
        refresh(checkUpdates: false)
        guard let dia else {
            phase = .failed("没找到 Dia。先从 diabrowser.com 下载 Dia，把它放进“应用程序”文件夹，再回来安装。")
            return nil
        }
        if diaOnDiskImage {
            phase = .failed("Dia 还在磁盘映像里运行（\(dia.path)）。先把 Dia.app 拖进“应用程序”文件夹，再回来安装。")
            return nil
        }
        return dia
    }

    private func confirm(_ title: String, _ text: String, _ button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @discardableResult
    private func diapatch(_ tool: URL, _ args: [String], _ failure: String) async throws -> String {
        log += "$ diapatch \(args.joined(separator: " "))\n"
        let result = try await Shell.run(tool, args, env: diaEnv) { text in
            Task { @MainActor in Model.shared.log += text }
        }
        guard result.status == 0 else {
            let detail = Shell.lastLines(result.output)
            throw Failure(detail.isEmpty ? failure : "\(failure)\n\(detail)")
        }
        return result.output
    }

    private func quitDia(_ dia: URL, keepStaged: Bool) async throws {
        guard Dia.isRunning(dia) else { return }
        step("正在退出 Dia…")
        let markers = StagedMarkers.stash()
        do {
            try await Dia.quit(dia)
        } catch {
            markers.restore()
            throw error
        }
        if keepStaged { markers.restore() } else { markers.discard() }
    }

    // `diapatch install --relaunch`, after quitting Dia here, so macOS doesn't ask to let this app control Dia.
    private func patch(_ dia: URL) async throws {
        try await quitDia(dia, keepStaged: true)
        step("正在给 Dia 打补丁，可能要一两分钟…")
        try await diapatch(Paths.diapatch, ["install", "--relaunch"], "没能给 Dia 打补丁。")
    }

    // Unpacks the release this app carries where `diapatch self-update` would put a download, with the
    // digest GitHub lists for it, so `apply --tweaks` installs it and later updates know which release it is.
    private func stageBundled() async throws {
        let fm = FileManager.default
        let required = ["diapatch", "diatweaks", "DiaPatches.dylib", "patches.json", "app-icons"]
        let complete = { (dir: URL) in required.allSatisfy { Paths.exists(dir.appendingPathComponent($0)) } }
        // Always this app's own release: one staged already may be upstream's English one. If the fork has a
        // newer release, `apply --tweaks` downloads and installs that instead.
        guard let zip = Bundle.main.url(forResource: "DiaTweaks", withExtension: "zip") else {
            throw Failure("这个 App 里缺少 DiaTweaks.zip，请重新下载 DiaTweaks.dmg。")
        }
        let bytes = try Data(contentsOf: zip, options: .mappedIfSafe)
        let digest = "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let building = Paths.support.appendingPathComponent("staged/DiaTweaks.building")
        try? fm.removeItem(at: building)
        try fm.createDirectory(at: building, withIntermediateDirectories: true)
        let unzip = try await Shell.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, building.path])
        guard unzip.status == 0 else { throw Failure("没能解压 DiaTweaks：\(Shell.lastLines(unzip.output))") }
        // Copied out of a downloaded disk image, the files would otherwise keep its quarantine.
        _ = try? await Shell.run(URL(fileURLWithPath: "/usr/bin/xattr"), ["-dr", "com.apple.quarantine", building.path])
        guard complete(building) else { throw Failure("内置的 DiaTweaks.zip 不完整，请重新下载 DiaTweaks.dmg。") }
        let release = try PropertyListSerialization.data(fromPropertyList: ["digest": digest, "tag": bundledTag], format: .xml, options: 0)
        try release.write(to: building.appendingPathComponent("release.plist"))
        try? fm.removeItem(at: Paths.staged)
        try fm.moveItem(at: building, to: Paths.staged)
    }

    private func copyRunner(_ source: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiaTweaks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let runner = dir.appendingPathComponent("diapatch")
        try FileManager.default.copyItem(at: source, to: runner)
        removexattr(runner.path, "com.apple.quarantine", 0)
        return runner
    }

    // Where install.sh links the diatweaks command; a diatweaks that isn't DiaTweaks' own is left alone.
    private func linkCommand() {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: Paths.diatweaks.path) else { return }
        let dir = ["/opt/homebrew/bin", "/usr/local/bin"].first { fm.isWritableFile(atPath: $0) }
            ?? Paths.home.appendingPathComponent(".local/bin").path
        let link = URL(fileURLWithPath: dir).appendingPathComponent("diatweaks")
        if let target = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            guard target.hasPrefix(Paths.support.path + "/") else { return }
            try? fm.removeItem(at: link)
        } else if Paths.exists(link) {
            return
        }
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if (try? fm.createSymbolicLink(at: link, withDestinationURL: Paths.diatweaks)) != nil {
            log += "已把 diatweaks 命令链接到 \(link.path)\n"
        }
    }

    private func deleteSigningIdentity() async {
        let security = URL(fileURLWithPath: "/usr/bin/security")
        guard let list = try? await Shell.run(security, ["find-identity", "-p", "codesigning"], quiet: true).output,
              let pattern = try? NSRegularExpression(pattern: "([0-9A-F]{40}) \"DiaPatches Local Signing\"")
        else { return }
        let hashes = Set(pattern.matches(in: list, range: NSRange(list.startIndex..., in: list)).compactMap { match in
            Range(match.range(at: 1), in: list).map { range in String(list[range]) }
        })
        for hash in hashes {
            let identity = try? await Shell.run(security, ["delete-identity", "-Z", hash])
            if identity?.status != 0 { _ = try? await Shell.run(security, ["delete-certificate", "-Z", hash]) }
            log += "已删除签名证书 \(hash.prefix(8))…\n"
        }
    }
}
