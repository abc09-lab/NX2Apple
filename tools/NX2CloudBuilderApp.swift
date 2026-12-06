import SwiftUI
import Security
import TweetNacl

@main
struct NX2CloudBuilderApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

enum BuildMode: String, CaseIterable, Identifiable {
    case hotload = "build_nx2apple2.yml"
    case standalone = "build_nx2apple.yml"
    case shellOnly = "build_nx2apple_shell.yml"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hotload: return "共享殼熱載入 (Framework + 合併IMG)"
        case .standalone: return "獨立包裝 (完整IPA + 分離IMG)"
        case .shellOnly: return "純淨共享殼主程式 (無遊戲底座IPA)"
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
    let assets: [ReleaseAsset]
}

@MainActor
class BuilderViewModel: ObservableObject {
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

    @Published var statusLog = "準備就緒"
    @Published var isWorking = false
    @Published var recentRuns: [WorkflowRun] = []
    @Published var latestAssets: [ReleaseAsset] = []

    init() {
        githubToken = KeychainHelper.load(key: "gh_pat") ?? ""
    }

    func saveToken() {
        KeychainHelper.save(key: "gh_pat", value: githubToken.trimmingCharacters(in: .whitespacesAndNewlines))
        statusLog = "Token 已安全儲存至 iOS 鑰匙圈"
    }

    func startCloudBuild() async {
        guard !githubToken.isEmpty else {
            statusLog = "請先填寫 GitHub PAT Token"
            return
        }
        if selectedMode != .shellOnly && (gameUrl1.isEmpty || releaseTag.isEmpty) {
            statusLog = "請填寫遊戲標籤與遊戲主連結"
            return
        }
        saveToken()
        isWorking = true
        defer { isWorking = false }

        do {
            statusLog = "1/3 正在獲取倉庫加密公鑰..."
            let (keyId, publicKeyData) = try await fetchRepoPublicKey()

            statusLog = "2/3 正在加密寫入雲端構築參數..."
            var secrets: [String: String] = [:]
            if !targetRepo.isEmpty {
                secrets["TARGET_REPO"] = targetRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if selectedMode != .shellOnly {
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

            statusLog = "3/3 正在點火啟動雲端 macOS ARM64 編譯..."
            try await triggerWorkflow(fileName: selectedMode.rawValue)
            statusLog = "已成功啟動！雲端 Mac 正在編譯中"
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refreshStatus()
        } catch {
            statusLog = "發生錯誤：\(error.localizedDescription)"
        }
    }
    private var apiRoot: String {
        ["https:/", "https://github.com", "repos"].joined(separator: "/")
    }

    func refreshStatus() async {
        guard !githubToken.isEmpty else { return }
        let base = ["https:/", "https://github.com", "repos"].joined(separator: "/")
        do {
            let runsUrl = URL(string: "\(base)/\(builderRepo)/actions/runs?per_page=5")!
            let (data, _) = try await authorizedRequest(url: runsUrl)
            struct RunsResp: Codable { let workflow_runs: [WorkflowRun] }
            let decoded = try JSONDecoder().decode(RunsResp.self, from: data)
            self.recentRuns = decoded.workflow_runs

            let activeTag = selectedMode == .shellOnly ? "nx2apple-shell" : releaseTag
            if !targetRepo.isEmpty && !activeTag.isEmpty {
                let relUrl = URL(string: "\(base)/\(targetRepo)/releases/tags/\(activeTag)")!
                if let (relData, resp) = try? await authorizedRequest(url: relUrl),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let rel = try? JSONDecoder().decode(GitHubRelease.self, from: relData) {
                    self.latestAssets = rel.assets
                }
            }
        } catch {
            statusLog = "刷新狀態失敗：\(error.localizedDescription)"
        }
    }

    private func fetchRepoPublicKey() async throws -> (String, Data) {
        let base = ["https:/", "https://github.com", "repos"].joined(separator: "/")
        let url = URL(string: "\(base)/\(builderRepo)/actions/secrets/public-key")!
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
        let base = ["https:/", "https://github.com", "repos"].joined(separator: "/")
        let url = URL(string: "\(base)/\(builderRepo)/actions/secrets/\(name)")!
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["encrypted_value": encryptedValue, "key_id": keyId])
        _ = try await authorizedRequest(request: req)
    }

    private func triggerWorkflow(fileName: String) async throws {
        let base = ["https:/", "https://github.com", "repos"].joined(separator: "/")
        let url = URL(string: "\(base)/\(builderRepo)/actions/workflows/\(fileName)/dispatches")!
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

    var body: some View {
        NavigationStack {
            Form {
                Section("1. GitHub 雲端設定 (僅需填寫一次)") {
                    TextField("構建倉庫 (例: abc09-lab/NX2Apple)", text: $vm.builderRepo)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("私人成品倉庫 (例: abc09-lab/private-repo)", text: $vm.targetRepo)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("GitHub PAT Token (ghp_...)", text: $vm.githubToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("儲存 Token 至本機鑰匙圈") { vm.saveToken() }
                }
                Section("2. 選擇構建模式與遊戲資訊") {
                    Picker("輸出模式", selection: $vm.selectedMode) {
                        ForEach(BuildMode.allCases) { mode in Text(mode.title).tag(mode) }
                    }
                    if vm.selectedMode != .shellOnly {
                        TextField("版本標籤 RELEASE_TAG (例: mario-v1)", text: $vm.releaseTag)
                            .textInputAutocapitalization(.never)
                        TextField("遊戲主連結 GAME_URL_1 (必填)", text: $vm.gameUrl1)
                            .textInputAutocapitalization(.never)
                        TextField("分卷連結 GAME_URL_2 (預設 none)", text: $vm.gameUrl2)
                            .textInputAutocapitalization(.never)
                        TextField("更新檔 UPDATE_URL (預設 none)", text: $vm.updateUrl)
                            .textInputAutocapitalization(.never)
                        TextField("DLC 連結 DLC_URL (預設 none)", text: $vm.dlcUrl)
                            .textInputAutocapitalization(.never)
                        TextField("Keys 連結 PROD_KEYS_URL (預設 none)", text: $vm.keysUrl)
                            .textInputAutocapitalization(.never)
                        TextField("解壓密碼 GAME_ZIP_PASS (預設 none)", text: $vm.zipPass)
                            .textInputAutocapitalization(.never)
                    }
                }
                Section("3. 一鍵啟動雲端編譯") {
                    Button { Task { await vm.startCloudBuild() } } label: {
                        HStack {
                            Spacer()
                            if vm.isWorking { ProgressView().padding(.trailing, 8) }
                            Text(vm.isWorking ? "正在加密配置並點火..." : "一鍵加密參數並開始雲端構築").bold()
                            Spacer()
                        }
                    }.disabled(vm.isWorking)
                    Text("狀態：\(vm.statusLog)").font(.footnote).foregroundStyle(.secondary)
                }
                Section("4. 雲端構建進度與成品下載") {
                    Button("刷新最新進度與下載連結") { Task { await vm.refreshStatus() } }
                    ForEach(vm.recentRuns) { run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.name ?? "Workflow Run").font(.subheadline).bold()
                            Text("狀態: \(run.status) | 結果: \(run.conclusion ?? "進行中")")
                                .font(.caption)
                                .foregroundStyle(run.conclusion == "success" ? .green : .orange)
                        }
                    }
                    ForEach(vm.latestAssets) { asset in
                        Link(destination: URL(string: asset.browser_download_url)!) {
                            HStack {
                                Image(systemName: "arrow.down.circle.fill")
                                Text(asset.name)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(asset.size), countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("NX2 雲端一鍵構建器")
            .task { await vm.refreshStatus() }
        }
    }
}

enum KeychainHelper {
    static func save(key: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
        let attrs: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecValueData as String: data]
        SecItemAdd(attrs as CFDictionary, nil)
    }
    static func load(key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
