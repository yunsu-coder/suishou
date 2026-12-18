import Foundation

/// 手动更新（本地仓库）—— 针对这台开发机上的迭代场景：
/// 菜单「检查更新」→ 比对当前构建与本地仓库 → 有更新就退出 → 后台重建并替换安装 → 自动重启。
///
/// 构建时 `build-app.sh` 会把 `build-info.json` 打进 App（提交号 / 构建时间 / 仓库路径），
/// 更新源就是这份仓库：仓库里有什么（含未提交改动）就重建什么 —— 不用再手动"重新安装"。
enum AppUpdater {
    struct BuildInfo: Codable {
        let gitSHA: String
        let sourceHash: String?
        let builtAt: String
        let dirty: Bool
        let repoPath: String
    }

    enum Outcome {
        case upToDate(sha: String)
        case relaunching
        case updating(from: String, to: String)
        case notConfigured(String)   // 没有 build-info / 仓库不可用 → 如实说明
        case failed(String)
    }

    /// "有没有新东西"：提交号不同，或工作树有未提交改动（改 bug 的间隙里也算）
    static func needsUpdate(buildSHA: String, repoHead: String, repoDirty: Bool) -> Bool {
        buildSHA != repoHead || repoDirty
    }

    // A later build may replace the bundle while this process is still running.
    static let runningInfo = buildInfo()

    static func buildInfo() -> BuildInfo? {
        guard let url = Bundle.main.url(forResource: "build-info", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(BuildInfo.self, from: data) else { return nil }
        return info
    }

    /// 手动检查 +（有更新时）启动"退出 → 重建 → 重启"流程。必须在主线程调用。
    static func checkAndUpdate() -> Outcome {
        guard let info = runningInfo else {
            return .notConfigured(_L("这一份不是从本地仓库构建的（缺 build-info），无法用本地更新",
                                     "This copy wasn't built from the local repo — local update unavailable"))
        }
        let repo = URL(fileURLWithPath: info.repoPath)
        guard FileManager.default.fileExists(atPath: repo.appendingPathComponent("scripts/build-app.sh").path) else {
            return .notConfigured(_L("本地仓库找不到：\(info.repoPath)", "Local repo not found: \(info.repoPath)"))
        }
        guard let head = git(["rev-parse", "--short", "HEAD"], in: repo) else {
            return .failed(_L("读取仓库状态失败（git 不可用？）", "Failed to read repo state (git unavailable?)"))
        }
        let preview = Bundle.main.bundleIdentifier == "com.gzhysu.marknote.preview"
        let target = preview ? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/随手优化版.app") : Bundle.main.bundleURL
        let hash = output("/bin/bash", [repo.appendingPathComponent("scripts/build-app.sh").path, "--fingerprint"])?.trimmed
        let installed = (try? Data(contentsOf: target.appendingPathComponent("Contents/Resources/build-info.json")))
            .flatMap { try? JSONDecoder().decode(BuildInfo.self, from: $0) }
        let matching = hash?.count == 64 && installed?.sourceHash == hash && installed?.repoPath == info.repoPath
            && FileManager.default.isExecutableFile(atPath: target.appendingPathComponent("Contents/MacOS/MarkNote").path)
        let dirty = !(git(["status", "--porcelain", "--", "Sources", "Package.swift", "scripts/build-app.sh"], in: repo) ?? "").trimmed.isEmpty
        let changed = hash?.count == 64 ? info.sourceHash != hash : needsUpdate(buildSHA: info.gitSHA, repoHead: head.trimmed, repoDirty: dirty)
        guard changed || (preview && !matching) else {
            return .upToDate(sha: info.gitSHA)
        }
        do {
            try launchUpdateScript(repo: repo, preview: preview, reopenOnly: matching)
        } catch {
            return .failed(_L("启动更新脚本失败：\(error.localizedDescription)",
                              "Failed to launch updater: \(error.localizedDescription)"))
        }
        if matching { return .relaunching }
        return .updating(from: info.gitSHA, to: head.trimmed + (dirty ? "+" : ""))
    }

    // MARK: - 内部

    private static func git(_ args: [String], in repo: URL) -> String? {
        output("/usr/bin/git", ["-C", repo.path] + args)
    }

    private static func output(_ executable: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 更新脚本正文（独立出来便于单测）：等 App 退出 → 重建 → 重新打开原位置
    static func updateScriptText(repo: URL, appPath: String, preview: Bool = false, reopenOnly: Bool = false) -> String {
        func quote(_ value: String) -> String {
            let escaped = value.map { [34, 36, 92, 96].contains(Int($0.asciiValue ?? 0)) ? "\\\($0)" : String($0) }.joined()
            return "\"" + escaped + "\""
        }
        let command = reopenOnly ? "true" : "/bin/bash ./scripts/build-app.sh" + (preview ? " --preview" : "")
        let target = preview ? NSHomeDirectory() + "/Applications/随手优化版.app" : appPath
        return """
        #!/bin/bash
        export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
        for i in {1..120}; do
          kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null || break
          sleep 0.25
        done
        kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null && exit 1
        mkdir -p "$HOME/Library/Logs"
        exec >> "$HOME/Library/Logs/随手-更新.log" 2>&1
        if cd \(quote(repo.path)) && \(command); then
          open \(quote(target))
        else
          echo "[$(date)] 更新失败，重新打开旧版"
          open \(quote(appPath))
        fi
        """
    }

    private static func launchUpdateScript(repo: URL, preview: Bool, reopenOnly: Bool) throws {
        let script = updateScriptText(repo: repo, appPath: Bundle.main.bundleURL.path,
                                      preview: preview, reopenOnly: reopenOnly)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        p.arguments = ["/bin/bash", "-c", script]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}
