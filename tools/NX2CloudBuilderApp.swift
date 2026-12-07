import SwiftUI
import Security
import TweetNacl

let kCurrentAppVersion = "2.2.0"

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

enum BuildMode: String, CaseIterable, Identifiable {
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
            return l.t("適合多遊戲統一管理，自動合併 DMMSLTR1 著色器", "适合多游戏统一管理，自动合并 DMMSLTR1 着色器", "Best for multi-game shell, auto-merges DMMSLTR1 shaders")
        case .standalone:
            return l.t("適合 15GB+ 超大型遊戲，直接匯入 LiveContainer", "适合 15GB+ 超大型游戏，直接导入 LiveContainer", "Best for 15GB+ games, import directly into LiveContainer")
        case .shellOnly:
            return l.t("僅編譯最新乾淨共享殼底座，不需填入任何遊戲連結", "仅编译最新干净共享壳底座，不需填入任何游戏链接", "Builds clean shell base IPA without any game files")
        }
    }
}

    func subtitle(_ l: L10n) -> String {
        switch self {
        case .hotload:
            return l.t("適合多遊戲統一管理，自動合併 DMMSLTR1 著色器", "适合多游戏统一管理，自动合并 DMMSLTR1 着色器", "Best for multi-game shell, auto-merges DMMSLTR1 shaders")
        case .standalone:
            return l.t("適合 15GB+ 超大型遊戲，直接匯入 LiveContainer", "适合 15GB+ 超大型游戏，直接导入 LiveContainer", "Best for 15GB+ games, import directly into LiveContainer")
        case .shellOnly:
            return l.t("僅編譯最新乾淨共享殼底座，不需填入任何遊戲連結", "仅编译最新干净共享壳底座，不需填入任何游戏链接", "Builds clean shell base IPA without any game files")
        case .builderApp:
            return l.t("在雲端重新編譯本 iOS 控制端 App 並上傳至成品倉庫", "在云端重新编译本 iOS 控制端 App 并上传至成品仓库", "Rebuilds this iOS controller IPA on cloud Mac")
        }
    }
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
    @Published var connectionOk: Bool? = nil
    @Published var recentRuns: [WorkflowRun] = []
    @Published var latestAssets: [ReleaseAsset] = []

    @Published var remoteAppVersion: String? = nil
    @Published var updateDownloadUrl: String? = nil
    @Published var hasNewUpdate = false
    @Published var diagnosticMessage: String? = nil

    var l: L10n { L10n(lang: appLang) }

    private var apiRoot: String {
        let host = ["api", "github", "com"].joined(separator: ".")
        return "https://\(host)/repos"
    }

    private var templateRoot: String {
        let host = ["raw", "githubusercontent", "com"].joined(separator: ".")
        return "https://\(host)/abc09-lab/NX2CloudBuilder/main/templates"
    }

    init() {
        githubToken = KeychainHelper.load(key: "gh_pat") ?? ""
    }

    func saveToken() {
        KeychainHelper.save(key: "gh_pat", value: githubToken.trimmingCharacters(in: .whitespacesAndNewlines))
        statusLog = l.t("Token 已安全加密存入 iOS 鑰匙圈", "Token 已安全加密存入 iOS 钥匙圈", "Token securely saved to iOS Keychain")
    }

    func checkForAppUpdate() async {
        let url = URL(string: "\(apiRoot)/abc09-lab/NX2CloudBuilder/releases/tags/cloud-builder-app")!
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
        self.hasNewUpdate = (ver != kCurrentAppVersion && !ver.isEmpty)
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
                statusLog = l.t("正在部署工作流 (\(idx + 1)/4): \(file)...",
                                "正在部署工作流 (\(idx + 1)/4): \(file)...",
                                "Deploying workflow (\(idx + 1)/4): \(file)...")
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
            statusLog = l.t("4 個雲端工作流已自動部署至你的倉庫！",
                            "4 个云端工作流已自动部署至你的仓库！",
                            "All 4 workflows deployed to your repository!")
            await refreshStatus()
        } catch {
            let msg = error.localizedDescription
            statusLog = l.t("部署失敗：", "部署失败：", "Deploy failed: ") + msg
            diagnosticMessage = diagnoseError(text: msg)
        }
    }

    func startCloudBuild() async {
        guard !githubToken.isEmpty else {
            statusLog = l.t("請先填寫 GitHub PAT Token", "请先填写 GitHub PAT Token", "Please enter GitHub PAT Token first")
            return
        }
        if selectedMode.needsGameInputs && (gameUrl1.isEmpty || releaseTag.isEmpty) {
            statusLog = l.t("請填寫版本標籤與遊戲主連結", "请填写版本标签与游戏主链接", "Please enter Release Tag and Game URL 1")
            return
        }
        saveToken()
        diagnosticMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            statusLog = l.t("1/3 正在獲取倉庫 Curve25519 公鑰...", "1/3 正在获取仓库 Curve25519 公钥...", "1/3 Fetching repository public key...")
            let (keyId, publicKeyData) = try await fetchRepoPublicKey()

            statusLog = l.t("2/3 正在本地端對端加密構築參數...", "2/3 正在本地端对端加密构筑参数...", "2/3 Encrypting build secrets locally...")
            var secrets: [String: String] = [:]
            if !targetRepo.isEmpty {
                secrets["TARGET_REPO"] = targetRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if selectedMode.needsGameInputs {
                secrets["RELEASE_TAG"] = releaseTag.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["GAME_URL_1"] = gameUrl1.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["GAME_URL_2"] = gameUrl2.isEmpty ? "none" : gameUrl2.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["UPDATE_URL"] = updateUrl.isEmpty ? "none" : updateUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["DLC_URL"] = dlcUrl.isEmpty ? "none" : dlcUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["PROD_KEYS_URL"] = keysUrl.isEmpty ? "none" : keysUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                secrets["GAME_ZIP_PASS"] = zipPass.isEmpty ? "none" : zipPass.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            for (name, val) in secrets {
                let encryptedB64 = try encryptSecret(value: val, publicKeyData: publicKeyData)
                try await putSecret(name: name, encryptedValue: encryptedB64, keyId: keyId)
            }

            statusLog = l.t("3/3 正在點火啟動雲端 macOS ARM64 編譯...", "3/3 正在点火启动云端 macOS ARM64 编译...", "3/3 Dispatching cloud macOS ARM64 runner...")
            try await triggerWorkflow(fileName: selectedMode.rawValue)
            statusLog = l.t("已成功點火！雲端 Mac 正在編譯中", "已成功点火！云端 Mac 正在编译中", "Build started! Cloud Mac is compiling")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refreshStatus()
        } catch {
            let msg = error.localizedDescription
            statusLog = l.t("錯誤：", "错误：", "Error: ") + msg
            diagnosticMessage = diagnoseError(text: msg)
        }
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

            let activeTag: String = {
                switch selectedMode {
                case .shellOnly: return "nx2apple-shell"
                case .builderApp: return "cloud-builder-app"
                default: return releaseTag
                }
            }()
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
        if low.contains("403") || low.contains("resource not accessible") {
            return l.t("【權限不足 HTTP 403】請檢查 Token 是否已授權該倉庫（包含成品倉庫），並確保 Fine-grained Token 已開啟 Actions、Secrets、Contents、Workflows 為 Read and write。",
                       "【权限不足 HTTP 403】请检查 Token 是否已授权该仓库（包含成品仓库），并确保 Fine-grained Token 已开启 Actions、Secrets、Contents、Workflows 为 Read and write。",
                       "[Permission Denied 403] Ensure your Token grants access to both builder & target repos, with Actions, Secrets, Contents, and Workflows set to Read & write.")
        }
        if low.contains("401") || low.contains("bad credentials") {
            return l.t("【Token 無效或過期 HTTP 401】請重新生成 GitHub PAT Token 並貼入第 01 區儲存。",
                       "【Token 无效或过期 HTTP 401】请重新生成 GitHub PAT Token 并贴入第 01 区保存。",
                       "[Invalid/Expired Token 401] Regenerate your GitHub PAT Token and save it in Section 01.")
        }
        if low.contains("cannot open the file as archive") || low.contains("curl: (22)") || low.contains("curl: (6)") || low.contains("fetch game") {
            return l.t("【下載連結無效或非真實直鏈】雲端無法解壓該檔案，通常因為貼入了網頁預覽頁（如 Google Drive / Mega）。請改用 Buzzheavier 複製真實檔案直鏈！",
                       "【下载链接无效或非真实直链】云端无法解压该文件，通常因为贴入了网页预览页（如 Google Drive / Mega）。请改用 Buzzheavier 复制真实文件直链！",
                       "[Invalid Download Link] Archive extraction failed—likely a web preview page (Google Drive/Mega). Use a true direct file URL such as Buzzheavier.")
        }
        if low.contains("404") || (low.contains("workflow") && low.contains("not found")) {
            return l.t("【找不到工作流或倉庫 404】請檢查倉庫名稱格式（用戶名/倉庫名），並先點擊第 01 區的「一鍵部署工作流」。",
                       "【找不到工作流或仓库 404】请检查仓库名称格式（用户名/仓库名），并先点击第 01 区的“一键部署工作流”。",
                       "[Not Found 404] Verify 'owner/repo' format and tap 'Deploy Workflows' in Section 01 first.")
        }
        if low.contains("no space left") {
            return l.t("【雲端磁碟空間不足】遊戲體積過大，建議改選「共享殼熱載入」模式或精簡不必要 DLC。",
                       "【云端磁盘空间不足】游戏体积过大，建议改选“共享壳热加载”模式或精简不必要 DLC。",
                       "[Disk Full] Game archive exceeds runner disk space. Try Hotload mode or omit optional DLCs.")
        }
        if low.contains("prod.keys") || (low.contains("key") && low.contains("decrypt")) {
            return l.t("【解密失敗】請確認 PROD_KEYS_URL 填入有效的最新 prod.keys 直鏈。",
                       "【解密失败】请确认 PROD_KEYS_URL 填入有效的最新 prod.keys 直链。",
                       "[Decryption Failed] Ensure PROD_KEYS_URL points to a valid, up-to-date prod.keys direct link.")
        }
        return l.t("【未知錯誤】建議點擊該任務的「查看網頁日誌」檢查具體紅字報錯行。",
                   "【未知错误】建议点击该任务的“查看网页日志”检查具体红字报错行。",
                   "[Unknown Error] Tap 'Open Web Log' on the run to inspect the exact error line.")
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
            .task { await vm.refreshStatus() }
        }
    }

    private var headerBanner: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(vm.l.t("雲端 ARM64 自動構建控制台", "云端 ARM64 自动构建控制台", "Cloud ARM64 Build Console"))
                        .font(.headline).bold().foregroundStyle(.white)
                    Text("v\(kCurrentAppVersion)")
                        .font(.caption2).bold()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.25))
                        .foregroundStyle(.cyan)
                        .clipShape(Capsule())
                }
                Text(vm.l.t("無需電腦 · 端對端公鑰加密 · 智能錯誤診斷", "无需电脑 · 端对端公钥加密 · 智能错误诊断", "Zero-PC · E2E Encrypted · Smart Diagnostics"))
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
        TechCard(title: vm.l.t("01 · GitHub 雲端憑證（自動加密保存）", "01 · GitHub 云端凭证（自动加密保存）", "01 · GitHub Cloud Credentials"), icon: "key.shield.fill") {
            LabeledField(label: vm.l.t("構建倉庫（填寫你自己 Fork 的 NX2Apple）", "构建仓库（填写你自己 Fork 的 NX2Apple）", "Builder Repo (Your own Fork of NX2Apple)"),
                         placeholder: "your-name/NX2Apple", text: $vm.builderRepo)
            LabeledField(label: vm.l.t("私人成品倉庫 (Target Private Repo)", "私人成品仓库 (Target Private Repo)", "Target Private Repository"),
                         placeholder: "your-name/your-private-repo", text: $vm.targetRepo)
            VStack(alignment: .leading, spacing: 6) {
                Text("GitHub PAT Token (repo + workflow)").font(.caption).foregroundStyle(.secondary)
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
            Text(vm.l.t("⚠️ 合規提醒：成品倉庫請務必設為 Private；請合理使用雲端算力，勿公開分享遊戲檔案或版權金鑰。",
                        "⚠️ 合规提醒：成品仓库请务必设为 Private；请合理使用云端算力，勿公开分享游戏文件或版权密钥。",
                        "⚠️ Notice: Keep target repo Private; use cloud runners responsibly & never share copyrighted files."))
                .font(.caption2)
                .foregroundStyle(.orange.opacity(0.9))
        }
    }

    private var buildConfigCard: some View {
        TechCard(title: vm.l.t("02 · 構建模式與資源配置", "02 · 构建模式与资源配置", "02 · Build Mode & Game Assets"), icon: "slider.horizontal.3") {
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
                LabeledField(label: vm.l.t("版本標籤 · RELEASE_TAG（每隻遊戲用不同代號）", "版本标签 · RELEASE_TAG（每款游戏用不同代号）", "Release Tag · RELEASE_TAG (Unique per game)"),
                             placeholder: "mario-v1", text: $vm.releaseTag)
                LabeledField(label: vm.l.t("遊戲主連結 · GAME_URL_1（必填真實直鏈，推薦 Buzzheavier）", "游戏主链接 · GAME_URL_1（必填真实直链，推荐 Buzzheavier）", "Main Game URL · GAME_URL_1 (Direct link, e.g. Buzzheavier)"),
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
                         ? vm.l.t("正在加密參數並點火...", "正在加密参数并点火...", "Encrypting & Dispatching...")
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
            Button {
                Task { await vm.refreshStatus() }
            } label: {
                Label(vm.l.t("刷新最新任務進度與下載清單", "刷新最新任务进度与下载清单", "Refresh Status & Download Links"), systemImage: "arrow.clockwise")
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

struct GuideSheetView: View {
    let l: L10n
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    step("1", l.t("準備個人倉庫（只需一次）", "准备个人仓库（只需一次）", "Prepare Personal Repos (Once)"),
                         l.t("• 前往 GitHub 搜尋原作者 LNPANDY/NX2Apple 並點擊 Fork 到你自己帳號下（保持 Public 可享無限免費 Actions 時數）。\n• 另外新建一個 Private（私人）倉庫，專門接收編譯好的遊戲成品。",
                             "• 前往 GitHub 搜索原作者 LNPANDY/NX2Apple 并点击 Fork 到你自己账号下（保持 Public 可享无限免费 Actions 时长）。\n• 另外新建一个 Private（私人）仓库，专门接收编译好的游戏成品。",
                             "• Fork LNPANDY/NX2Apple to your own GitHub account (keep Public for free unlimited Actions minutes).\n• Create a separate Private repository to store your compiled game releases."))
                    step("2", l.t("取得 GitHub PAT Token（支援兩種）", "取得 GitHub PAT Token（支持两种）", "Get GitHub PAT Token (2 Options)"),
                         l.t("前往 GitHub Settings -> Developer settings -> Personal access tokens，任選一種建立並貼入第 1 區儲存：\n• 方式 A（Fine-grained 精細權限，推薦）：授權範圍選取你 Fork 的 NX2Apple 與私人成品倉庫，並在 Repository permissions 加入 Actions、Secrets、Contents、Workflows 四項（全部設為 Read and write）。\n• 方式 B（Classic 傳統權限）：直接勾選 repo 與 workflow 兩項即可。",
                             "前往 GitHub Settings -> Developer settings -> Personal access tokens，任选一种新建并贴入第 1 区保存：\n• 方式 A（Fine-grained 精细权限，推荐）：授权范围选取你 Fork 的 NX2Apple 与私人成品仓库，并在 Repository permissions 加入 Actions、Secrets、Contents、Workflows 四项（全部设为 Read and write）。\n• 方式 B（Classic 传统权限）：直接勾选 repo 与 workflow 两项即可。",
                             "In GitHub Settings -> Developer settings -> Personal access tokens, create either type and save in Section 1:\n• Option A (Fine-grained, Recommended): Select your forked NX2Apple & target repos, and set Actions, Secrets, Contents, and Workflows to Read and write.\n• Option B (Classic): Check 'repo' and 'workflow' scopes."))
                    step("3", l.t("一鍵部署雲端工作流 (.yml)", "一键部署云端工作流 (.yml)", "One-Tap Deploy Workflows (.yml)"),
                         l.t("填好你 Fork 的倉庫名稱與 Token 後，點擊第 1 區的「一鍵部署工作流」，App 會自動將 4 個雲端編譯腳本寫入你的倉庫。",
                             "填好你 Fork 的仓库名称与 Token 后，点击第 1 区的“一键部署工作流”，App 会自动将 4 个云端编译脚本写入你的仓库。",
                             "After entering your forked repo & Token, tap 'Deploy Workflows' in Section 1 to automatically install all 4 cloud build scripts."))
                    step("4", l.t("🔗 下載連結要求與網盤建議（必讀）", "🔗 下载链接要求与网盘建议（必读）", "🔗 Direct Download Link Rules & Tips"),
                         l.t("• 必須使用真實檔案直鏈（Direct Link）：雲端透過 curl 拉取，若填入網頁預覽頁會下載到 HTML 並失敗。\n• 實測推薦：測試期間實測 Buzzheavier (buzzheavier.com) 真實直鏈速度與穩定度最佳（請在下載頁面觸發下載後從瀏覽器下載管理員複製真實檔案直鏈，而非分享網頁網址）。\n• 其他網址限制：Google Drive（大檔有掃描確認頁）、Mega、MediaFire、百度網盤等均不支援直接 curl 下載。\n• 免責聲明（頭盔）：上述第三方網盤僅作技術相容性測試參考，與本專案無任何關聯；第三方服務之穩定性與連結有效期由服務商決定，請僅用於傳輸個人合法備份。",
                             "• 必须使用真实文件直链（Direct Link）：云端通过 curl 拉取，若填入网页预览页会下载到 HTML 并失败。\n• 实测推荐：测试期间实测 Buzzheavier (buzzheavier.com) 真实直链速度与稳定度最佳（请在下载页面触发下载后从浏览器下载管理器复制真实文件直链，而非分享网页网址）。\n• 其他网址限制：Google Drive（大文件有扫描确认页）、Mega、MediaFire、百度网盘等均不支持直接 curl 下载。\n• 免责声明：上述第三方网盘仅作技术兼容性测试参考，与本开源项目无任何关联；第三方服务的稳定性与链接有效期由服务商决定，请仅用于传输个人合法备份。",
                             "• True Direct Links Only: Runner fetches via curl; web landing pages download HTML and fail.\n• Tested Host: Tested with Buzzheavier (buzzheavier.com) direct file URLs for great speed and stability (copy the actual file URL from your browser's download manager, not the landing page).\n• Unsupported Hosts: Google Drive (large-file scan warning), Mega, MediaFire, Baidu, etc. block direct curl.\n• Disclaimer: Third-party hosts are mentioned purely for technical reference and are unaffiliated with this project. Use only your own legal backups."))
                    step("5", l.t("🛠️ 常見問題排解（FAQ）", "🛠️ 常见问题排解（FAQ）", "🛠️ Troubleshooting FAQ"),
                         l.t("• 報 HTTP 403 權限錯誤：檢查 Fine-grained Token 是否同時勾選了構建倉庫與成品倉庫，並開啟 Workflows / Contents 寫入權限。\n• 共享殼提示「更新數據 / 無法啟動」：請確認選擇「共享殼熱載入」模式（自動合併 DMMSLTR1 著色器尾部），並將 Frameworks 與 games 兩個資料夾放入共享殼 Documents 目錄，且已在 App 內導入 .p12 證書。\n• 安裝 .ipa 提示壓縮檔不完整：本工作流已內置 codesign 與標準 7z 打包；若仍失敗請檢查網絡是否下載中斷。",
                             "• 报 HTTP 403 权限错误：检查 Fine-grained Token 是否同时勾选了构建仓库与成品仓库，并开启 Workflows / Contents 写入权限。\n• 共享壳提示“更新数据 / 无法启动”：请确认选择“共享壳热加载”模式（自动合并 DMMSLTR1 着色器尾部），并将 Frameworks 与 games 两个文件夹放入共享壳 Documents 目录，且已在 App 内导入 .p12 证书。\n• 安装 .ipa 提示压缩包不完整：本工作流已内置 codesign 与标准 7z 打包；若仍失败请检查网络是否下载中断。",
                             "• HTTP 403 Error: Ensure your Token includes both builder & target repos with Workflows & Contents write access.\n• Shared Shell 'Update Data' Prompt: Use 'Shared Shell Hotload' mode (auto-merges DMMSLTR1 trailer), place both Frameworks & games folders into Documents, and import your .p12 certificate.\n• Corrupt IPA Error: Ensure download completed fully without browser interruption."))
                    step("6", l.t("⚠️ 平台合規與版權提醒", "⚠️ 平台合规与版权提醒", "⚠️ Compliance & Copyright Notice"),
                         l.t("• 請勿將成品倉庫設為 Public，亦切勿在公開倉庫分享任何遊戲本體或金鑰檔案。\n• 善用雲端快取（每款遊戲填寫獨立 RELEASE_TAG，最多保留 4 款快取，重編僅需約 4 分鐘），合理使用 GitHub Actions 免費算力。",
                             "• 请勿将成品仓库设为 Public，亦切勿在公开仓库分享任何游戏本体或密钥文件。\n• 善用云端缓存（每款游戏填写独立 RELEASE_TAG，最多保留 4 款缓存，重编仅需约 4 分钟），合理使用 GitHub Actions 免费算力。",
                             "• Never set your release repo to Public or share copyrighted game/key files.\n• Use unique RELEASE_TAGs (caches up to 4 games for ~4-min rebuilds) and use GitHub Actions compute responsibly."))
                }
                .padding()
            }
            .navigationTitle(l.t("使用教學與問題排解", "使用教学与问题排解", "User Guide & FAQ"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(l.t("完成", "完成", "Done")) { dismiss() }
                }
            }
        }
    }

    private func step(_ num: String, _ title: String, _ desc: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(num).font(.headline).bold()
                .frame(width: 28, height: 28)
                .background(Color.cyan.opacity(0.25))
                .foregroundStyle(.cyan).clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline).bold()
                Text(desc).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding().frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05)).cornerRadius(12)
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
