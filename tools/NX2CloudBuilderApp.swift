import SwiftUI
import Security
import TweetNacl

let kCurrentAppVersion = "2.3.1"

@main
struct NX2CloudBuilderApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

enum AppLang: String, CaseIterable, Identifiable {
    case zhHant = "繁體中文"
    case zhHans = "简体中文"
    case en = "English"
    var id: String { rawValue }
}

struct L10n {
    let lang: AppLang
    func t(_ hant: String, _ hans: String, _ en: String) -> String {
        switch lang {
        case .zhHant: return hant
        case .zhHans: return hans
        case .en: return en
        }
    }
}

enum BuildMode: String, CaseIterable, Identifiable, Codable {
    case hotload = "build_nx2apple2.yml"
    case standalone = "build_nx2apple.yml"
    case shellOnly = "build_nx2apple_shell.yml"
    var id: String { rawValue }

    var needsGameInputs: Bool {
        self == .hotload || self == .standalone
    }

    func title(_ l: L10n) -> String {
        switch self {
        case .hotload:
            return l.t("共享殼熱載入 (Framework + 合併IMG)", "共享壳热加载 (Framework + 合并IMG)", "Shared Shell Hotload (Framework + Merged IMG)")
        case .standalone:
            return l.t("獨立完整包 (完整IPA + 分離IMG)", "独立完整包 (完整IPA + 分离IMG)", "Standalone Package (IPA + Separate IMG)")
        case .shellOnly:
            return l.t("純淨共享殼主程式 (無遊戲底座IPA)", "纯净共享壳主程序 (无游戏底座IPA)", "Clean Shared Shell App (Base Shell IPA)")
        }
    }

    func subtitle(_ l: L10n) -> String {
        switch self {
        case .hotload:
            return l.t("完整編譯著色器並合併至 IMG，適合多遊戲共享殼", "完整编译着色器并合并至 IMG，适合多游戏共享壳", "Compiles full Metal shaders into merged IMG for Shared Shell")
        case .standalone:
            return l.t("適合 15GB+ 超大型遊戲，直接匯入 LiveContainer", "适合 15GB+ 超大型游戏，直接导入 LiveContainer", "Best for 15GB+ games, import directly into LiveContainer")
        case .shellOnly:
            return l.t("僅編譯最新乾淨共享殼底座，不需填入任何遊戲連結", "仅编译最新干净共享壳底座，不需填入任何游戏链接", "Builds clean shell base IPA without any game files")
        }
    }
}

struct BuildProfile: Codable, Identifiable, Equatable {
    var id: String { releaseTag }
    var releaseTag: String
    var targetRepo: String
    var mode: BuildMode
    var gameUrl1: String
    var gameUrl2: String
    var updateUrl: String
    var dlcUrl: String
    var keysUrl: String
    var zipPass: String
    var updatedAt: Date
}

struct WorkflowRun: Codable, Identifiable {
    let id: Int
    let name: String?
    let status: String
    let conclusion: String?
    let created_at: String
    let html_url: String
}

struct ReleaseAsset: Codable, Identifiable {
    let id: Int
    let name: String
    let size: Int
    let browser_download_url: String
}

struct GitHubRelease: Codable {
    let tag_name: String
    let name: String?
    let assets: [ReleaseAsset]
}
@MainActor
class BuilderViewModel: ObservableObject {
    @AppStorage("appLang") var appLang: AppLang = .zhHant
    @AppStorage("builderRepo") var builderRepo = "abc09-lab/NX2Apple"
    @AppStorage("targetRepo") var targetRepo = ""
    @AppStorage("releaseTag") var releaseTag = "game-new"
    @AppStorage("selectedMode") var selectedMode: BuildMode = .hotload

    @Published var githubToken = ""
    @Published var gameUrl1 = ""
    @Published var gameUrl2 = "none"
    @Published var updateUrl = "none"
    @Published var dlcUrl = "none"
    @Published var keysUrl = "none"
    @Published var zipPass = "none"

    @Published var statusLog = ""
    @Published var isWorking = false
    @Published var autoPolling = true
    @Published var connectionOk: Bool? = nil
    @Published var recentRuns: [WorkflowRun] = []
    @Published var latestAssets: [ReleaseAsset] = []
    @Published var savedProfiles: [BuildProfile] = []

    @Published var remoteAppVersion: String? = nil
    @Published var updateDownloadUrl: String? = nil
    @Published var hasNewUpdate = false
    @Published var diagnosticMessage: String? = nil

    private var pollTask: Task<Void, Never>? = nil
    private var autoRetryCount = 0
    var l: L10n { L10n(lang: appLang) }

    private var apiRoot: String {
        let host = ["api", "github", "com"].joined(separator: ".")
        return "https://" + host + "/repos"
    }

    private var templateRoot: String {
        let host = ["raw", "githubusercontent", "com"].joined(separator: ".")
        return "https://" + host + "/abc09-lab/NX2CloudBuilder/main/templates"
    }

    private var profilesFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nx2_build_profiles.json")
    }

    init() {
        githubToken = KeychainHelper.load(key: "gh_pat") ?? ""
        loadProfiles()
    }

    func saveToken() {
        KeychainHelper.save(key: "gh_pat", value: githubToken.trimmingCharacters(in: .whitespacesAndNewlines))
        statusLog = l.t("Token 已安全加密存入 iOS 鑰匙圈", "Token 已安全加密存入 iOS 钥匙圈", "Token securely saved to iOS Keychain")
    }

    func loadProfiles() {
        guard let data = try? Data(contentsOf: profilesFileURL),
              let list = try? JSONDecoder().decode([BuildProfile].self, from: data) else {
            return
        }
        self.savedProfiles = list.sorted { $0.updatedAt > $1.updatedAt }
    }

    func persistProfiles() {
        if let data = try? JSONEncoder().encode(savedProfiles) {
            try? data.write(to: profilesFileURL, options: .atomic)
        }
    }

    func saveCurrentAsProfile(cleanTag: String) {
        guard selectedMode.needsGameInputs, !cleanTag.isEmpty else { return }
        let profile = BuildProfile(
            releaseTag: cleanTag,
            targetRepo: targetRepo.trimmingCharacters(in: .whitespacesAndNewlines),
            mode: selectedMode,
            gameUrl1: cleanUrl(gameUrl1, allowNone: false),
            gameUrl2: cleanUrl(gameUrl2, allowNone: true),
            updateUrl: cleanUrl(updateUrl, allowNone: true),
            dlcUrl: cleanUrl(dlcUrl, allowNone: true),
            keysUrl: cleanUrl(keysUrl, allowNone: true),
            zipPass: zipPass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "none" : zipPass.trimmingCharacters(in: .whitespacesAndNewlines),
            updatedAt: Date()
        )
        if let idx = savedProfiles.firstIndex(where: { $0.releaseTag.lowercased() == cleanTag.lowercased() }) {
            savedProfiles[idx] = profile
        } else {
            savedProfiles.insert(profile, at: 0)
        }
        persistProfiles()
    }

    func applyProfile(_ p: BuildProfile) {
        self.releaseTag = p.releaseTag
        if !p.targetRepo.isEmpty { self.targetRepo = p.targetRepo }
        self.selectedMode = p.mode
        self.gameUrl1 = p.gameUrl1
        self.gameUrl2 = p.gameUrl2
        self.updateUrl = p.updateUrl
        self.dlcUrl = p.dlcUrl
        self.keysUrl = p.keysUrl
        self.zipPass = p.zipPass
        self.statusLog = l.t("已載入配置：" + p.releaseTag, "已载入配置：" + p.releaseTag, "Loaded profile: " + p.releaseTag)
        Task { await refreshStatus() }
    }

    func updateProfile(_ updated: BuildProfile) {
        if let idx = savedProfiles.firstIndex(where: { $0.id == updated.id }) {
            var item = updated
            item.updatedAt = Date()
            savedProfiles[idx] = item
            persistProfiles()
        }
    }

    func deleteProfile(_ p: BuildProfile) {
        savedProfiles.removeAll { $0.id == p.id }
        persistProfiles()
    }

    func exportProfilesJSON() -> String {
        guard let data = try? JSONEncoder().encode(savedProfiles),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }

    func importProfilesJSON(_ jsonStr: String) -> Bool {
        guard let data = jsonStr.data(using: .utf8),
              let list = try? JSONDecoder().decode([BuildProfile].self, from: data) else { return false }
        for item in list {
            if let idx = savedProfiles.firstIndex(where: { $0.releaseTag.lowercased() == item.releaseTag.lowercased() }) {
                savedProfiles[idx] = item
            } else {
                savedProfiles.append(item)
            }
        }
        savedProfiles.sort { $0.updatedAt > $1.updatedAt }
        persistProfiles()
        return true
    }

    func cleanUrl(_ raw: String, allowNone: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "none" {
            return allowNone ? "none" : ""
        }
        if let range = trimmed.range(of: "https://") ?? trimmed.range(of: "http://") {
            let sub = String(trimmed[range.lowerBound...])
            return sub.components(separatedBy: .whitespacesAndNewlines).first ?? sub
        }
        return trimmed
    }

    func sanitizeTag(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = trimmed.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
        return cleaned.isEmpty ? "game-build" : cleaned
    }
    func checkForAppUpdate() async {
        guard let url = URL(string: "\(apiRoot)/abc09-lab/NX2CloudBuilder/releases/tags/cloud-builder-app") else { return }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if !githubToken.isEmpty {
            req.setValue("Bearer \(githubToken)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let rel = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
            return
        }
        let rawTitle = rel.name ?? ""
        let ver = rawTitle.components(separatedBy: "v").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? kCurrentAppVersion
        self.remoteAppVersion = ver
        if let ipa = rel.assets.first(where: { $0.name.hasSuffix(".ipa") }) {
            self.updateDownloadUrl = ipa.browser_download_url
        }
        self.hasNewUpdate = (!ver.isEmpty && ver.compare(kCurrentAppVersion, options: .numeric) == .orderedDescending)
    }

    func deployWorkflows() async {
        guard !githubToken.isEmpty, !builderRepo.isEmpty else {
            statusLog = l.t("請先填寫構建倉庫與 Token", "请先填写构建仓库与 Token", "Please enter Builder Repo & Token first")
            return
        }
        saveToken()
        isWorking = true
        defer { isWorking = false }

        let files = ["build_nx2apple.yml", "build_nx2apple2.yml", "build_nx2apple_shell.yml"]
        do {
            for (idx, file) in files.enumerated() {
                statusLog = l.t("正在部署工作流 (\(idx + 1)/3): \(file)...",
                                "正在部署工作流 (\(idx + 1)/3): \(file)...",
                                "Deploying workflow (\(idx + 1)/3): \(file)...")
                guard let tplUrl = URL(string: "\(templateRoot)/\(file)") else { continue }
                let (tplData, tplResp) = try await URLSession.shared.data(from: tplUrl)
                guard (tplResp as? HTTPURLResponse)?.statusCode == 200 else {
                    throw NSError(domain: "Template", code: 404, userInfo: [NSLocalizedDescriptionKey: "404 \(file)"])
                }

                let targetUrl = URL(string: "\(apiRoot)/\(builderRepo)/contents/.github/workflows/\(file)")!
                var existingSha: String? = nil
                if let (getData, getResp) = try? await authorizedRequest(url: targetUrl),
                   (getResp as? HTTPURLResponse)?.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: getData) as? [String: Any] {
                    existingSha = json["sha"] as? String
                }

                var payload: [String: Any] = [
                    "message": "Setup \(file) via NX2CloudBuilder",
                    "content": tplData.base64EncodedString()
                ]
                if let sha = existingSha { payload["sha"] = sha }

                var req = URLRequest(url: targetUrl)
                req.httpMethod = "PUT"
                req.httpBody = try JSONSerialization.data(withJSONObject: payload)
                _ = try await authorizedRequest(request: req)
            }
            statusLog = l.t("3 個雲端工作流已自動部署至你的倉庫！",
                            "3 个云端工作流已自动部署至你的仓库！",
                            "All 3 workflows deployed to your repository!")
            await refreshStatus()
        } catch {
            let msg = error.localizedDescription
            statusLog = l.t("部署失敗：", "部署失败：", "Deploy failed: ") + msg
            diagnosticMessage = diagnoseError(text: msg)
        }
    }

    private func preflightCheckAndInitRepo(_ repo: String) async throws {
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRepo.isEmpty else { return }
        let repoUrl = URL(string: "\(apiRoot)/\(cleanRepo)")!
        let (data, _) = try await authorizedRequest(url: repoUrl)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let size = json["size"] as? Int, size == 0 {
            let readmeUrl = URL(string: "\(apiRoot)/\(cleanRepo)/contents/README.md")!
            let contentB64 = Data("# \(cleanRepo)\nPrivate release storage.\n".utf8).base64EncodedString()
            var req = URLRequest(url: readmeUrl)
            req.httpMethod = "PUT"
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "message": "Initialize repository via NX2CloudBuilder",
                "content": contentB64
            ])
            _ = try? await authorizedRequest(request: req)
        }
    }

    func startCloudBuild() async {
        guard !githubToken.isEmpty else {
            statusLog = l.t("請先填寫 GitHub PAT Token", "请先填写 GitHub PAT Token", "Please enter GitHub PAT Token first")
            return
        }
        let cleanedUrl1 = cleanUrl(gameUrl1, allowNone: false)
        let cleanTag = sanitizeTag(releaseTag)
        if selectedMode.needsGameInputs && (cleanedUrl1.isEmpty || cleanTag.isEmpty) {
            statusLog = l.t("請填寫版本標籤與有效的遊戲主連結", "请填写版本标签与有效的游戏主链接", "Please enter Release Tag and valid Game URL 1")
            return
        }

        self.releaseTag = cleanTag
        self.gameUrl1 = cleanedUrl1
        saveToken()
        saveCurrentAsProfile(cleanTag: cleanTag)
        diagnosticMessage = nil
        autoRetryCount = 0
        isWorking = true
        defer { isWorking = false }

        do {
            statusLog = l.t("1/4 正在檢查目標倉庫並自動初始化...", "1/4 正在检查目标仓库并自动初始化...", "1/4 Preflight checking target repository...")
            if !targetRepo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await preflightCheckAndInitRepo(targetRepo)
            }

            statusLog = l.t("2/4 正在獲取倉庫 Curve25519 公鑰...", "2/4 正在获取仓库 Curve25519 公钥...", "2/4 Fetching repository public key...")
            let (keyId, publicKeyData) = try await fetchRepoPublicKey()

            statusLog = l.t("3/4 正在本地端對端加密構築參數...", "3/4 正在本地端对端加密构筑参数...", "3/4 Encrypting build secrets locally...")
            var secrets: [String: String] = [:]
            if !targetRepo.isEmpty {
                secrets["TARGET_REPO"] = targetRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if selectedMode.needsGameInputs {
                secrets["RELEASE_TAG"] = cleanTag
                secrets["GAME_URL_1"] = cleanedUrl1
                secrets["GAME_URL_2"] = cleanUrl(gameUrl2, allowNone: true)
                secrets["UPDATE_URL"] = cleanUrl(updateUrl, allowNone: true)
                secrets["DLC_URL"] = cleanUrl(dlcUrl, allowNone: true)
                secrets["PROD_KEYS_URL"] = cleanUrl(keysUrl, allowNone: true)
                let p = zipPass.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["GAME_ZIP_PASS"] = p.isEmpty ? "none" : p
            }

            for (name, val) in secrets {
                let encryptedB64 = try encryptSecret(value: val, publicKeyData: publicKeyData)
                try await putSecret(name: name, encryptedValue: encryptedB64, keyId: keyId)
            }

            statusLog = l.t("4/4 正在點火啟動雲端 macOS ARM64 編譯...", "4/4 正在点火启动云端 macOS ARM64 编译...", "4/4 Dispatching cloud macOS ARM64 runner...")
            try await triggerWorkflow(fileName: selectedMode.rawValue)
            statusLog = l.t("已成功點火！雲端 Mac 正在編譯中（已保存配置）", "已成功点火！云端 Mac 正在编译中（已保存配置）", "Build started! Profile auto-saved")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refreshStatus()
            startPollingIfNeeded()
        } catch {
            let msg = error.localizedDescription
            statusLog = l.t("錯誤：", "错误：", "Error: ") + msg
            diagnosticMessage = diagnoseError(text: msg)
        }
    }

    func startPollingIfNeeded() {
        pollTask?.cancel()
        guard autoPolling else { return }
        let hasActive = recentRuns.contains { $0.status == "in_progress" || $0.status == "queued" }
        guard hasActive else { return }
        pollTask = Task {
            while !Task.isCancelled && autoPolling {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await refreshStatus()
                if let latest = recentRuns.first,
                   (latest.conclusion == "failure" || latest.conclusion == "cancelled"),
                   autoRetryCount < 2 {
                    if await isRunnerQueueFailure(runId: latest.id) {
                        autoRetryCount += 1
                        let countStr = String(autoRetryCount)
                        statusLog = l.t("雲端 Mac 排隊超時，自動重新排隊 (" + countStr + "/2)...",
                                        "云端 Mac 排队超时，自动重新排队 (" + countStr + "/2)...",
                                        "Runner queue error, auto-retrying (" + countStr + "/2)...")
                        await rerunWorkflow(runId: latest.id)
                        continue
                    }
                }
                let stillActive = recentRuns.contains { $0.status == "in_progress" || $0.status == "queued" }
                if !stillActive { break }
            }
        }
    }

    private func isRunnerQueueFailure(runId: Int) async -> Bool {
        guard let url = URL(string: "\(apiRoot)/\(builderRepo)/actions/runs/\(runId)/jobs"),
              let (data, _) = try? await authorizedRequest(url: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jobs = json["jobs"] as? [[String: Any]] else {
            return false
        }
        return jobs.isEmpty || (jobs.first?["steps"] as? [Any])?.isEmpty == true
    }

    private func rerunWorkflow(runId: Int) async {
        guard let url = URL(string: "\(apiRoot)/\(builderRepo)/actions/runs/\(runId)/rerun") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        _ = try? await authorizedRequest(request: req)
    }

    func refreshStatus() async {
        await checkForAppUpdate()
        guard !githubToken.isEmpty else { return }
        do {
            let runsUrl = URL(string: "\(apiRoot)/\(builderRepo)/actions/runs?per_page=6")!
            let (data, _) = try await authorizedRequest(url: runsUrl)
            struct RunsResp: Codable { let workflow_runs: [WorkflowRun] }
            let decoded = try JSONDecoder().decode(RunsResp.self, from: data)
            self.recentRuns = decoded.workflow_runs
            self.connectionOk = true
            if statusLog.isEmpty {
                statusLog = l.t("已連線至雲端構建引擎", "已连接至云端构建引擎", "Connected to Cloud Engine")
            }

            let activeTag = selectedMode == .shellOnly ? "nx2apple-shell" : sanitizeTag(releaseTag)
            if !targetRepo.isEmpty && !activeTag.isEmpty {
                let relUrl = URL(string: "\(apiRoot)/\(targetRepo)/releases/tags/\(activeTag)")!
                if let (relData, resp) = try? await authorizedRequest(url: relUrl),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let rel = try? JSONDecoder().decode(GitHubRelease.self, from: relData) {
                    self.latestAssets = rel.assets
                } else {
                    self.latestAssets = []
                }
            }
            startPollingIfNeeded()
        } catch {
            self.connectionOk = false
            let msg = error.localizedDescription
            statusLog = l.t("連線失敗：", "连接失败：", "Connection failed: ") + msg
            diagnosticMessage = diagnoseError(text: msg)
        }
    }

    func inspectRunFailure(_ run: WorkflowRun) async {
        diagnosticMessage = l.t("正在拉取失敗任務日誌分析原因...", "正在拉取失败任务日志分析原因...", "Analyzing failed workflow logs...")
        do {
            let jobsUrl = URL(string: "\(apiRoot)/\(builderRepo)/actions/runs/\(run.id)/jobs")!
            let (data, _) = try await authorizedRequest(url: jobsUrl)
            struct StepInfo: Codable { let name: String; let conclusion: String? }
            struct JobInfo: Codable { let id: Int; let name: String; let conclusion: String?; let steps: [StepInfo]? }
            struct JobsResp: Codable { let jobs: [JobInfo] }
            let decoded = try JSONDecoder().decode(JobsResp.self, from: data)

            guard let failedJob = decoded.jobs.first(where: { $0.conclusion == "failure" }) ?? decoded.jobs.first else {
                diagnosticMessage = l.t("找不到失敗工作細節，請點擊「網頁日誌」檢查。", "找不到失败工作细节，请点击“网页日志”检查。", "No job details found. Open web log to inspect.")
                return
            }
            let failedStepName = failedJob.steps?.first(where: { $0.conclusion == "failure" })?.name ?? "Unknown Step"

            let logUrl = URL(string: "\(apiRoot)/\(builderRepo)/actions/jobs/\(failedJob.id)/logs")!
            var logSample = ""
            if let (logData, _) = try? await authorizedRequest(url: logUrl),
               let fullLog = String(data: logData, encoding: .utf8) {
                logSample = String(fullLog.suffix(6000))
            }
            let advice = diagnoseError(text: failedStepName + "\n" + logSample)
            diagnosticMessage = l.t("失敗步驟：[" + failedStepName + "]\n", "失败步骤：[" + failedStepName + "]\n", "Failed Step: [" + failedStepName + "]\n") + advice
        } catch {
            diagnosticMessage = diagnoseError(text: error.localizedDescription)
        }
    }
    func diagnoseError(text: String) -> String {
        let low = text.lowercased()
        if low.contains("not acquired by runner") || low.contains("internal server error") {
            return l.t("【雲端伺服器排隊波動】GitHub macOS 機器分配超時，系統會自動重試或請直接重跑一次即可。",
                       "【云端服务器排队波动】GitHub macOS 机器分配超时，系统会自动重试或请直接重跑一次即可。",
                       "[GitHub Runner Queue Glitch] Hosted macOS runner timed out acquiring a machine. Auto-retrying or simply re-run.")
        }
        if low.contains("repository is empty") {
            return l.t("【成品倉庫為空 HTTP 422】新私人倉庫不能空白，請先建立任意檔案（如 README.md）再重試。",
                       "【成品仓库为空 HTTP 422】新私人仓库不能空白，请先新建任意文件（如 README.md）再重试。",
                       "[Empty Repo 422] Target repo cannot be empty. Add a README.md first.")
        }
        if low.contains("tag_name is not well-formed") || low.contains("422") {
            return l.t("【版本標籤無效 HTTP 422】RELEASE_TAG 不可含空格，請用英數與連字號（如 silksong-v1）。",
                       "【版本标签无效 HTTP 422】RELEASE_TAG 不可含空格，请用英数与连字符（如 silksong-v1）。",
                       "[Invalid Tag 422] RELEASE_TAG cannot contain spaces. Use hyphens (e.g. silksong-v1).")
        }
        if low.contains("403") || low.contains("resource not accessible") {
            return l.t("【權限不足 HTTP 403】請確認 Token 已授權構建與成品倉庫，並開啟 Actions/Secrets/Contents/Workflows 寫入。",
                       "【权限不足 HTTP 403】请确认 Token 已授权构建与成品仓库，并开启 Actions/Secrets/Contents/Workflows 写入。",
                       "[403 Forbidden] Grant repo access & Read/Write for Actions, Secrets, Contents, Workflows.")
        }
        if low.contains("401") || low.contains("bad credentials") {
            return l.t("【Token 無效或過期 HTTP 401】請重新生成 PAT Token 並儲存。",
                       "【Token 无效或过期 HTTP 401】请重新生成 PAT Token 并保存。",
                       "[401 Unauthorized] Regenerate your PAT Token and save it.")
        }
        if low.contains("cannot open the file as archive") || low.contains("curl: (22)") || low.contains("curl: (6)") {
            return l.t("【下載連結無效】雲端無法解壓，請勿貼入網頁預覽頁，建議改用支持直鏈的服務。",
                       "【下载链接无效】云端无法解压，请勿贴入网页预览页，建议改用支持直链的服务。",
                       "[Bad Link] Extraction failed. Use a true direct file URL, not a web landing page.")
        }
        if low.contains("404") || (low.contains("workflow") && low.contains("not found")) {
            return l.t("【找不到工作流 404】請檢查倉庫名稱並先按「一鍵部署工作流」。",
                       "【找不到工作流 404】请检查仓库名称并先按“一键部署工作流”。",
                       "[404 Not Found] Check repo name and tap 'Deploy Workflows' first.")
        }
        if low.contains("no space left") {
            return l.t("【雲端磁碟空間不足】建議改用「共享殼熱載入」或精簡 DLC。",
                       "【云端磁盘空间不足】建议改用“共享壳热加载”或精简 DLC。",
                       "[Disk Full] Try Hotload mode or omit optional DLCs.")
        }
        return l.t("【未知錯誤】請點擊「網頁日誌」檢查紅字報錯行。",
                   "【未知错误】请点击“网页日志”检查红字报错行。",
                   "[Unknown Error] Tap 'Web Log' to inspect the error line.")
    }

    private func fetchRepoPublicKey() async throws -> (String, Data) {
        let url = URL(string: "\(apiRoot)/\(builderRepo)/actions/secrets/public-key")!
        let (data, _) = try await authorizedRequest(url: url)
        struct PubKeyResp: Codable { let key_id: String; let key: String }
        let res = try JSONDecoder().decode(PubKeyResp.self, from: data)
        guard let keyData = Data(base64Encoded: res.key) else { throw URLError(.badServerResponse) }
        return (res.key_id, keyData)
    }

    private func encryptSecret(value: String, publicKeyData: Data) throws -> String {
        let epk = try NaclBox.keyPair()
        var nonceInput = Data(epk.publicKey)
        nonceInput.append(publicKeyData)
        let nonce = Blake2b192.hash(nonceInput)
        let cipher = try NaclBox.box(message: Data(value.utf8), nonce: nonce, publicKey: publicKeyData, secretKey: epk.secretKey)
        var out = Data(epk.publicKey)
        out.append(cipher)
        return out.base64EncodedString()
    }

    private func putSecret(name: String, encryptedValue: String, keyId: String) async throws {
        let url = URL(string: "\(apiRoot)/\(builderRepo)/actions/secrets/\(name)")!
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["encrypted_value": encryptedValue, "key_id": keyId])
        _ = try await authorizedRequest(request: req)
    }

    private func triggerWorkflow(fileName: String) async throws {
        let url = URL(string: "\(apiRoot)/\(builderRepo)/actions/workflows/\(fileName)/dispatches")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ref": "main"])
        _ = try await authorizedRequest(request: req)
    }

    private func authorizedRequest(url: URL) async throws -> (Data, URLResponse) {
        try await authorizedRequest(request: URLRequest(url: url))
    }

    private func authorizedRequest(request: URLRequest) async throws -> (Data, URLResponse) {
        var req = request
        req.setValue("Bearer \(githubToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GitHubAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return (data, resp)
    }
}
enum Blake2b192 {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
    ]
    private static let sigmaHex = "000102030405060708090a0b0c0d0e0f0e0a0408090f0d06010c00020b0705030b080c0005020f0d0a0e030607010904070903010d0c0b0e0206050a04000f080900050702040a0f0e010b0c0608030d020c060a000b0803040d07050f0e01090c05010f0e0d040a000706030902080b0d0b070e0c01030905000f040806020a060f0e090b0300080c020d0701040a050a020804070601050f0b090e030c0d00000102030405060708090a0b0c0d0e0f0e0a0408090f0d06010c00020b070503"

    private static func sigmaRow(_ r: Int) -> [Int] {
        let chars = Array(sigmaHex)
        return (0..<16).map { i in
            let idx = (r * 16 + i) * 2
            return Int(String(chars[idx...idx+1]), radix: 16)!
        }
    }

    static func hash(_ input: Data) -> Data {
        var h = iv
        h[0] ^= 0x01010018
        var buf = [UInt8](input)
        let total = buf.count
        let padLen = (total == 0) ? 128 : ((128 - (total % 128)) % 128)
        buf.append(contentsOf: repeatElement(0, count: padLen))
        let blocks = buf.count / 128
        for b in 0..<blocks {
            let isLast = (b == blocks - 1)
            let t = UInt64(isLast ? total : (b + 1) * 128)
            var m = [UInt64](repeating: 0, count: 16)
            for i in 0..<16 {
                let off = b * 128 + i * 8
                var w: UInt64 = 0
                for j in 0..<8 { w |= UInt64(buf[off + j]) << (8 * j) }
                m[i] = w
            }
            var v = h + iv
            v[12] ^= t
            if isLast { v[14] = ~v[14] }
            func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
                v[a] = v[a] &+ v[b] &+ x; v[d] = ((v[d] ^ v[a]) >> 32) | ((v[d] ^ v[a]) << 32)
                v[c] = v[c] &+ v[d];      v[b] = ((v[b] ^ v[c]) >> 24) | ((v[b] ^ v[c]) << 40)
                v[a] = v[a] &+ v[b] &+ y; v[d] = ((v[d] ^ v[a]) >> 16) | ((v[d] ^ v[a]) << 48)
                v[c] = v[c] &+ v[d];      v[b] = ((v[b] ^ v[c]) >> 63) | ((v[b] ^ v[c]) << 1)
            }
            for r in 0..<12 {
                let s = sigmaRow(r)
                g(0,4,8,12,m[s[0]],m[s[1]]); g(1,5,9,13,m[s[2]],m[s[3]])
                g(2,6,10,14,m[s[4]],m[s[5]]); g(3,7,11,15,m[s[6]],m[s[7]])
                g(0,5,10,15,m[s[8]],m[s[9]]); g(1,6,11,12,m[s[10]],m[s[11]])
                g(2,7,8,13,m[s[12]],m[s[13]]); g(3,4,9,14,m[s[14]],m[s[15]])
            }
            for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
        }
        var out = Data()
        for i in 0..<3 {
            var w = h[i]
            for _ in 0..<8 { out.append(UInt8(w & 0xff)); w >>= 8 }
        }
        return out
    }
}

struct ContentView: View {
    @StateObject private var vm = BuilderViewModel()
    @State private var showGuide = false
    @State private var showProfiles = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.05, green: 0.06, blue: 0.09).ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        headerBanner
                        if vm.hasNewUpdate, let urlStr = vm.updateDownloadUrl, let url = URL(string: urlStr) {
                            updateBanner(url: url)
                        }
                        languageBar
                        githubCard
                        buildConfigCard
                        launchButtonCard
                        statusAndAssetsCard
                    }
                    .padding()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showProfiles = true } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.badge.gearshape")
                            Text("\(vm.savedProfiles.count)").font(.caption).bold()
                        }
                        .foregroundStyle(.cyan)
                    }
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Image(systemName: "cpu.fill").foregroundStyle(.cyan)
                        Text("NX2 CLOUD ENGINE").font(.headline).tracking(1.2)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showGuide = true } label: {
                        Image(systemName: "questionmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.cyan)
                    }
                }
            }
            .sheet(isPresented: $showGuide) {
                GuideSheetView(l: vm.l)
            }
            .sheet(isPresented: $showProfiles) {
                ProfilesManagerView(vm: vm)
            }
            .task { await vm.refreshStatus() }
        }
    }

    private var headerBanner: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(vm.l.t("雲端 ARM64 自動構建控制台", "云端 ARM64 自动构建控制台", "Cloud ARM64 Build Console"))
                        .font(.headline).bold().foregroundStyle(.white)
                    Text("v" + kCurrentAppVersion)
                        .font(.caption2).bold()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.25))
                        .foregroundStyle(.cyan)
                        .clipShape(Capsule())
                }
                Text(vm.l.t("無需電腦 · 自動記憶配置 · 20秒自動輪詢", "无需电脑 · 自动记忆配置 · 20秒自动轮询", "Zero-PC · Auto Profiles · 20s Auto-Poll"))
                    .font(.caption).foregroundStyle(.cyan.opacity(0.85))
            }
            Spacer()
            Button {
                Task { await vm.checkForAppUpdate() }
            } label: {
                VStack(spacing: 3) {
                    Circle()
                        .fill(vm.connectionOk == true ? Color.green : (vm.connectionOk == false ? Color.red : Color.gray))
                        .frame(width: 9, height: 9)
                    Text(vm.l.t("檢查更新", "检查更新", "Update"))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(colors: [Color.cyan.opacity(0.18), Color.blue.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.cyan.opacity(0.3), lineWidth: 1))
        )
    }

    private func updateBanner(url: URL) -> some View {
        let ver = vm.remoteAppVersion ?? ""
        return Link(destination: url) {
            HStack {
                Image(systemName: "arrow.down.app.fill").font(.title3).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.l.t("發現新版本 v" + ver + " 可供下載！",
                                "发现新版本 v" + ver + " 可供下载！",
                                "New Version v" + ver + " Available!"))
                        .font(.subheadline).bold().foregroundStyle(.white)
                    Text(vm.l.t("點擊直接下載最新 NX2CloudBuilder.ipa", "点击直接下载最新 NX2CloudBuilder.ipa", "Tap to download latest NX2CloudBuilder.ipa"))
                        .font(.caption2).foregroundStyle(.green)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.green)
            }
            .padding(12)
            .background(Color.green.opacity(0.16))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.5), lineWidth: 1))
            .cornerRadius(12)
        }
    }

    private var languageBar: some View {
        Picker("Language", selection: $vm.appLang) {
            ForEach(AppLang.allCases) { lang in
                Text(lang.rawValue).tag(lang)
            }
        }
        .pickerStyle(.segmented)
    }
    private var githubCard: some View {
        TechCard(title: vm.l.t("01 · GitHub 雲端憑證", "01 · GitHub 云端凭证", "01 · GitHub Credentials"), icon: "key.shield.fill") {
            LabeledField(label: vm.l.t("構建倉庫 (Fork 的 NX2Apple)", "构建仓库 (Fork 的 NX2Apple)", "Builder Repo (Forked NX2Apple)"),
                         placeholder: "your-name/NX2Apple", text: $vm.builderRepo)
            LabeledField(label: vm.l.t("私人成品倉庫 (Target Private Repo)", "私人成品仓库 (Target Private Repo)", "Target Private Repo"),
                         placeholder: "your-name/your-private-repo", text: $vm.targetRepo)
            VStack(alignment: .leading, spacing: 6) {
                Text("GitHub PAT Token").font(.caption).foregroundStyle(.secondary)
                HStack {
                    SecureField("ghp_xxxxxxxxxxxxxxxxxxxx", text: $vm.githubToken)
                        .textFieldStyle(.plain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        if let clip = UIPasteboard.general.string { vm.githubToken = clip }
                    } label: {
                        Image(systemName: "doc.on.clipboard").foregroundStyle(.cyan)
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.06))
                .cornerRadius(10)
            }
            HStack(spacing: 10) {
                Button {
                    vm.saveToken()
                    Task { await vm.refreshStatus() }
                } label: {
                    Label(vm.l.t("儲存並測試", "保存并测试", "Verify"), systemImage: "checkmark.seal.fill")
                        .font(.caption).bold()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan.opacity(0.25))

                Button {
                    Task { await vm.deployWorkflows() }
                } label: {
                    Label(vm.l.t("一鍵部署工作流", "一键部署工作流", "Deploy Workflows"), systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard")
                        .font(.caption).bold()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple.opacity(0.35))
                .disabled(vm.isWorking)
            }
            Text(vm.l.t("⚠️ 成品倉庫請務必設為 Private；切勿公開分享遊戲檔案或版權金鑰。",
                        "⚠️ 成品仓库请务必设为 Private；切勿公开分享游戏文件或版权密钥。",
                        "⚠️ Keep target repo Private; never share copyrighted files or keys."))
                .font(.caption2)
                .foregroundStyle(.orange.opacity(0.9))
        }
    }

    private var buildConfigCard: some View {
        TechCard(title: vm.l.t("02 · 構建模式與資源配置", "02 · 构建模式与资源配置", "02 · Build Mode & Game Assets"), icon: "slider.horizontal.3") {
            if !vm.savedProfiles.isEmpty {
                Menu {
                    ForEach(vm.savedProfiles) { prof in
                        Button {
                            vm.applyProfile(prof)
                        } label: {
                            Text(prof.releaseTag + " (" + prof.mode.title(vm.l) + ")")
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.cyan)
                        Text(vm.l.t("📂 快速回填歷史遊戲配置 (\(vm.savedProfiles.count) 筆)",
                                    "📂 快速回填历史游戏配置 (\(vm.savedProfiles.count) 笔)",
                                    "📂 Load Saved Game Profile (\(vm.savedProfiles.count))"))
                            .font(.caption).bold().foregroundStyle(.cyan)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.cyan)
                    }
                    .padding(10)
                    .background(Color.cyan.opacity(0.14))
                    .cornerRadius(10)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(vm.l.t("選擇輸出模式", "选择输出模式", "Output Target Mode")).font(.caption).foregroundStyle(.secondary)
                Picker("Mode", selection: $vm.selectedMode) {
                    ForEach(BuildMode.allCases) { mode in
                        Text(mode.title(vm.l)).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.white.opacity(0.06))
                .cornerRadius(10)

                Text(vm.selectedMode.subtitle(vm.l))
                    .font(.caption2)
                    .foregroundStyle(.cyan.opacity(0.9))
            }

            if vm.selectedMode.needsGameInputs {
                LabeledField(label: vm.l.t("版本標籤 · RELEASE_TAG（自動過濾空格）", "版本标签 · RELEASE_TAG（自动过滤空格）", "Release Tag · RELEASE_TAG (Auto-sanitized)"),
                             placeholder: "silksong-v1", text: $vm.releaseTag)
                LabeledField(label: vm.l.t("遊戲主連結 · GAME_URL_1（必須真實檔案直鏈）", "游戏主链接 · GAME_URL_1（必须真实文件直链）", "Main Game URL · GAME_URL_1 (Direct file link)"),
                             placeholder: "https://...", text: $vm.gameUrl1, allowPaste: true)
                LabeledField(label: vm.l.t("分卷第2檔 · GAME_URL_2（無則保持 none）", "分卷第2档 · GAME_URL_2（无则保持 none）", "Split Part 2 · GAME_URL_2 (Optional)"),
                             placeholder: "none", text: $vm.gameUrl2, allowPaste: true)
                LabeledField(label: vm.l.t("遊戲更新檔 · UPDATE_URL（無則保持 none）", "游戏更新档 · UPDATE_URL（无则保持 none）", "Game Update · UPDATE_URL (Optional)"),
                             placeholder: "none", text: $vm.updateUrl, allowPaste: true)
                LabeledField(label: vm.l.t("DLC 擴充包 · DLC_URL（無則保持 none）", "DLC 扩展包 · DLC_URL（无则保持 none）", "DLC Package · DLC_URL (Optional)"),
                             placeholder: "none", text: $vm.dlcUrl, allowPaste: true)
                LabeledField(label: vm.l.t("金鑰檔案 · PROD_KEYS_URL（無則保持 none）", "密钥文件 · PROD_KEYS_URL（无则保持 none）", "Prod Keys URL · PROD_KEYS_URL (Optional)"),
                             placeholder: "none", text: $vm.keysUrl, allowPaste: true)
                LabeledField(label: vm.l.t("壓縮包密碼 · GAME_ZIP_PASS（無則保持 none）", "压缩包密码 · GAME_ZIP_PASS（无则保持 none）", "Archive Password · GAME_ZIP_PASS (Optional)"),
                             placeholder: "none", text: $vm.zipPass, allowPaste: true)
            }
        }
    }
    private var launchButtonCard: some View {
        VStack(spacing: 10) {
            Button {
                Task { await vm.startCloudBuild() }
            } label: {
                HStack(spacing: 10) {
                    if vm.isWorking {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: "bolt.fill")
                    }
                    Text(vm.isWorking
                         ? vm.l.t("正在體檢、加密並點火...", "正在体检、加密并点火...", "Preflight, Encrypting & Dispatching...")
                         : vm.l.t("一鍵加密並啟動雲端構建", "一键加密并启动云端构建", "Encrypt & Start Cloud Build"))
                        .bold()
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    LinearGradient(colors: [.cyan, Color(red: 0.2, green: 0.85, blue: 0.75)], startPoint: .leading, endPoint: .trailing)
                )
                .cornerRadius(14)
                .shadow(color: .cyan.opacity(0.4), radius: 10, y: 4)
            }
            .disabled(vm.isWorking)

            if !vm.statusLog.isEmpty {
                Text(vm.statusLog)
                    .font(.caption)
                    .foregroundStyle(.cyan)
                    .multilineTextAlignment(.center)
            }

            if let diag = vm.diagnosticMessage {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "stethoscope").foregroundStyle(.red)
                        Text(vm.l.t("智能錯誤診斷與解決建議", "智能错误诊断与解决建议", "Smart Error Diagnosis")).font(.caption).bold().foregroundStyle(.red)
                        Spacer()
                        Button { vm.diagnosticMessage = nil } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.gray)
                        }
                    }
                    Text(diag).font(.caption2).foregroundStyle(.white)
                }
                .padding(12)
                .background(Color.red.opacity(0.15))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.45), lineWidth: 1))
                .cornerRadius(12)
            }
        }
    }

    private var statusAndAssetsCard: some View {
        TechCard(title: vm.l.t("03 · 雲端構建任務與成品下載", "03 · 云端构建任务与成品下载", "03 · Cloud Tasks & Downloads"), icon: "arrow.down.doc.fill") {
            Toggle(isOn: $vm.autoPolling) {
                Text(vm.l.t("編譯進行中每 20 秒自動刷新進度", "编译进行中每 20 秒自动刷新进度", "Auto-refresh every 20s while running"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .tint(.cyan)
            .onChange(of: vm.autoPolling) { _, _ in vm.startPollingIfNeeded() }

            Button {
                Task { await vm.refreshStatus() }
            } label: {
                Label(vm.l.t("立即刷新任務進度與下載清單", "立即刷新任务进度与下载清单", "Refresh Status & Download Links"), systemImage: "arrow.clockwise")
                    .font(.subheadline).bold()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .tint(.cyan)

            if !vm.latestAssets.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(vm.l.t("可下載成品分卷：", "可下载成品分卷：", "Ready Release Assets:"))
                        .font(.caption).bold().foregroundStyle(.green)
                    ForEach(vm.latestAssets) { asset in
                        if let url = URL(string: asset.browser_download_url) {
                            Link(destination: url) {
                                HStack {
                                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                                    Text(asset.name).font(.footnote).lineLimit(1)
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(asset.size), countStyle: .file))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(10)
                                .background(Color.green.opacity(0.12))
                                .cornerRadius(10)
                            }
                        }
                    }
                }
            }

            VStack(spacing: 8) {
                ForEach(vm.recentRuns) { run in
                    RunRowView(run: run, vm: vm)
                }
            }
        }
    }
}

struct RunRowView: View {
    let run: WorkflowRun
    var vm: BuilderViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(run.name ?? "Workflow").font(.footnote).bold().foregroundStyle(.white)
                    Text(run.created_at.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: ""))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                StatusBadge(status: run.status, conclusion: run.conclusion)
            }
            if run.conclusion == "failure" {
                HStack(spacing: 8) {
                    Button {
                        Task { await vm.inspectRunFailure(run) }
                    } label: {
                        Label(vm.l.t("一鍵診斷失敗原因", "一键诊断失败原因", "Diagnose Failure"), systemImage: "stethoscope")
                            .font(.caption2).bold()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red.opacity(0.35))

                    if let webUrl = URL(string: run.html_url) {
                        Link(destination: webUrl) {
                            Label(vm.l.t("網頁日誌", "网页日志", "Web Log"), systemImage: "safari")
                                .font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .tint(.gray)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .cornerRadius(10)
    }
}

struct TechCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(.cyan)
                Text(title).font(.subheadline).bold().foregroundStyle(.white)
            }
            content
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.09, green: 0.11, blue: 0.16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.08), lineWidth: 1))
        )
    }
}

struct LabeledField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var allowPaste: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if allowPaste {
                    Button {
                        if let clip = UIPasteboard.general.string { text = clip }
                    } label: {
                        Image(systemName: "doc.on.clipboard").font(.caption).foregroundStyle(.cyan)
                    }
                    if !text.isEmpty && text != "none" {
                        Button { text = "none" } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.gray)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.06))
            .cornerRadius(10)
        }
    }
}

struct StatusBadge: View {
    let status: String
    let conclusion: String?

    var body: some View {
        let color: Color = {
            if conclusion == "success" { return .green }
            if conclusion == "failure" || conclusion == "cancelled" { return .red }
            return .orange
        }()
        Text((conclusion ?? status).uppercased())
            .font(.caption2).bold()
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}
struct ProfilesManagerView: View {
    @ObservedObject var vm: BuilderViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var editingProfile: BuildProfile? = nil
    @State private var showBackupAlert = false
    @State private var backupNote = ""

    var filtered: [BuildProfile] {
        if searchText.isEmpty { return vm.savedProfiles }
        return vm.savedProfiles.filter {
            $0.releaseTag.localizedCaseInsensitiveContains(searchText) ||
            $0.targetRepo.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = vm.exportProfilesJSON()
                            backupNote = vm.l.t("已複製全部配置 JSON 至剪貼板！", "已复制全部配置 JSON 至剪贴板！", "All profiles JSON copied!")
                            showBackupAlert = true
                        } label: {
                            Label(vm.l.t("備份全部配置", "备份全部配置", "Export All"), systemImage: "square.and.arrow.up")
                                .font(.caption).bold()
                        }
                        .buttonStyle(.bordered)
                        .tint(.cyan)

                        Button {
                            if let clip = UIPasteboard.general.string, vm.importProfilesJSON(clip) {
                                backupNote = vm.l.t("成功從剪貼板還原配置！", "成功从剪贴板还原配置！", "Profiles restored from clipboard!")
                            } else {
                                backupNote = vm.l.t("剪貼板無有效配置 JSON", "剪贴板无有效配置 JSON", "No valid JSON in clipboard")
                            }
                            showBackupAlert = true
                        } label: {
                            Label(vm.l.t("從剪貼板還原", "从剪贴板还原", "Import JSON"), systemImage: "square.and.arrow.down")
                                .font(.caption).bold()
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)
                    }
                }

                if filtered.isEmpty {
                    Text(vm.l.t("尚無已儲存的遊戲配置，啟動一次構建後會自動記錄於此。",
                                "尚无已保存的游戏配置，启动一次构建后会自动记录于此。",
                                "No saved profiles yet. Profiles auto-save whenever you start a build."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(filtered) { prof in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(prof.releaseTag).font(.headline).foregroundStyle(.cyan)
                                Spacer()
                                Text(prof.mode.title(vm.l)).font(.caption2).foregroundStyle(.secondary)
                            }
                            if !prof.targetRepo.isEmpty {
                                Text("Repo: " + prof.targetRepo).font(.caption2).foregroundStyle(.gray)
                            }
                            Text(prof.gameUrl1).font(.caption2).lineLimit(1).foregroundStyle(.white.opacity(0.8))

                            HStack(spacing: 10) {
                                Button {
                                    vm.applyProfile(prof)
                                    dismiss()
                                } label: {
                                    Label(vm.l.t("載入使用", "载入使用", "Load"), systemImage: "arrow.uturn.left.circle.fill")
                                        .font(.caption2).bold()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.cyan.opacity(0.3))

                                Button {
                                    editingProfile = prof
                                } label: {
                                    Label(vm.l.t("檢視 / 修改項目", "查看 / 修改项目", "Inspect / Edit"), systemImage: "pencil.circle")
                                        .font(.caption2)
                                }
                                .buttonStyle(.bordered)
                                .tint(.orange)

                                Spacer()

                                Button(role: .destructive) {
                                    vm.deleteProfile(prof)
                                } label: {
                                    Image(systemName: "trash").font(.caption)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .searchable(text: $searchText, prompt: vm.l.t("搜尋標籤或倉庫...", "搜索标签或仓库...", "Search tag or repo..."))
            .navigationTitle(vm.l.t("歷史配置管理庫", "历史配置管理库", "Saved Build Profiles"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(vm.l.t("完成", "完成", "Done")) { dismiss() }
                }
            }
            .sheet(item: $editingProfile) { item in
                ProfileDetailEditor(profile: item, l: vm.l) { updated in
                    vm.updateProfile(updated)
                }
            }
            .alert(backupNote, isPresented: $showBackupAlert) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}
struct ProfileDetailEditor: View {
    @State var profile: BuildProfile
    let l: L10n
    var onSave: (BuildProfile) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(l.t("基本配置（點擊圖示可單獨複製或貼上）", "基本配置（点击图标可单独复制或贴上）", "Basic Settings (Tap icons to copy/paste)"))) {
                    editRow(title: "RELEASE_TAG", text: $profile.releaseTag)
                    editRow(title: "TARGET_REPO", text: $profile.targetRepo)
                    Picker(l.t("輸出模式", "输出模式", "Build Mode"), selection: $profile.mode) {
                        ForEach(BuildMode.allCases) { m in
                            Text(m.title(l)).tag(m)
                        }
                    }
                }
                Section(header: Text(l.t("資源連結與參數（逐項檢視與修改）", "资源链接与参数（逐项查看与修改）", "Asset URLs & Secrets"))) {
                    editRow(title: "GAME_URL_1", text: $profile.gameUrl1)
                    editRow(title: "GAME_URL_2", text: $profile.gameUrl2)
                    editRow(title: "UPDATE_URL", text: $profile.updateUrl)
                    editRow(title: "DLC_URL", text: $profile.dlcUrl)
                    editRow(title: "PROD_KEYS_URL", text: $profile.keysUrl)
                    editRow(title: "GAME_ZIP_PASS", text: $profile.zipPass)
                }
            }
            .navigationTitle(profile.releaseTag)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(l.t("取消", "取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(l.t("儲存修改", "保存修改", "Save")) {
                        onSave(profile)
                        dismiss()
                    }
                    .bold()
                }
            }
        }
    }

    private func editRow(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).bold().foregroundStyle(.cyan)
                Spacer()
                Button {
                    UIPasteboard.general.string = text.wrappedValue
                } label: {
                    Label(l.t("複製", "复制", "Copy"), systemImage: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)

                Button {
                    if let clip = UIPasteboard.general.string { text.wrappedValue = clip }
                } label: {
                    Label(l.t("貼上", "贴上", "Paste"), systemImage: "doc.on.clipboard")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
            TextField(title, text: text)
                .font(.footnote)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.vertical, 2)
    }
}
struct GuideSheetView: View {
    let l: L10n
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(l.t("1 · 倉庫與 Token", "1 · 仓库与 Token", "1 · Repos & Token")) {
                    Text(l.t("Fork 原作者 LNPANDY/NX2Apple (Public)，另建 Private 成品倉庫。填入支援 repo/workflow 的 PAT Token 後點「一鍵部署工作流」。",
                             "Fork 原作者 LNPANDY/NX2Apple (Public)，另建 Private 成品仓库。填入支持 repo/workflow 的 PAT Token 后点“一键部署工作流”。",
                             "Fork LNPANDY/NX2Apple (Public) & create a Private release repo. Save PAT Token & tap Deploy Workflows."))
                }
                Section(l.t("2 · 直鏈限制與免責", "2 · 直链限制与免责", "2 · Direct Links & Notice")) {
                    Text(l.t("必須使用真實直鏈（避免需要網頁點擊或掃描確認的網盤分享頁）。第三方託管服務僅作技術相容性測試參考，與本工具無關，請僅使用個人合法備份。",
                             "必须使用真实直链（避免需要网页点击或扫描确认的网盘分享页）。第三方托管服务仅作技术兼容性测试参考，与本工具无关，请仅使用个人合法备份。",
                             "Use true direct file links (landing pages fail). Third-party hosts are unaffiliated technical references; use legal backups only."))
                }
                Section(l.t("3 · 共享殼匯入與避坑指南", "3 · 共享壳导入与避坑指南", "3 · Shared Shell & Tips")) {
                    Text(l.t("• 匯入 Frameworks 與 games 後，請先至共享殼設定匯入 .p12 證書進行本地簽名。\n• 切換不同遊戲前，請先上滑徹底關閉共享殼後台再重開，避免跨遊戲框架殘留閃退。\n• 每次啟動會自動記憶配置至左上角資料夾分頁。",
                             "• 导入 Frameworks 与 games 后，请先至共享壳设置导入 .p12 证书进行本地签名。\n• 切换不同游戏前，请先上滑彻底关闭共享壳后台再重开，避免跨游戏框架残留闪退。\n• 每次启动会自动记忆配置至左上角文件夹分页。",
                             "• Import your .p12 certificate in Shared Shell Settings to sign Frameworks locally.\n• Force-close the Shared Shell app before switching to a different game.\n• Builds auto-save to the top-left Profiles manager."))
                }
            }
            .navigationTitle(l.t("使用教學與排錯", "使用教学与排错", "User Guide & FAQ"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(l.t("完成", "完成", "Done")) { dismiss() }
                }
            }
        }
    }
}

enum KeychainHelper {
    static func save(key: String, value: String) {
        let data = Data(value.utf8)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        SecItemAdd([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecValueData as String: data] as CFDictionary, nil)
    }
    static func load(key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
