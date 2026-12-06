import SwiftUI
import CryptoKit
import Security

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
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hotload: return "共享殼熱載入 (Framework + 合併IMG)"
        case .standalone: return "獨立包裝 (完整IPA + 分離IMG)"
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
        guard !githubToken.isEmpty, !gameUrl1.isEmpty, !releaseTag.isEmpty else {
            statusLog = "請先填寫 GitHub Token、遊戲標籤同遊戲連結"
            return
        }
        saveToken()
        isWorking = true
        defer { isWorking = false }
        
        do {
            statusLog = "1/3 正在獲取倉庫加密公鑰..."
            let (keyId, publicKeyData) = try await fetchRepoPublicKey()
            
            statusLog = "2/3 正在加密寫入雲端構築參數..."
            var secrets: [String: String] = [
                "RELEASE_TAG": releaseTag.trimmingCharacters(in: .whitespacesAndNewlines),
                "GAME_URL_1": gameUrl1.trimmingCharacters(in: .whitespacesAndNewlines),
                "GAME_URL_2": gameUrl2.isEmpty ? "none" : gameUrl2.trimmingCharacters(in: .whitespacesAndNewlines),
                "UPDATE_URL": updateUrl.isEmpty ? "none" : updateUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                "DLC_URL": dlcUrl.isEmpty ? "none" : dlcUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                "PROD_KEYS_URL": keysUrl.isEmpty ? "none" : keysUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                "GAME_ZIP_PASS": zipPass.isEmpty ? "none" : zipPass.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
            if !targetRepo.isEmpty {
                secrets["TARGET_REPO"] = targetRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            
            for (name, val) in secrets {
                let encryptedB64 = try encryptSecret(value: val, publicKeyData: publicKeyData)
                try await putSecret(name: name, encryptedValue: encryptedB64, keyId: keyId)
            }
            
            statusLog = "3/3 正在點火啟動雲端 macOS ARM64 編譯..."
            try await triggerWorkflow(fileName: selectedMode.rawValue)
            statusLog = "已成功啟動！雲端 Mac 正在編譯（約 4–50 分鐘）"
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refreshStatus()
        } catch {
            statusLog = "發生錯誤：\(error.localizedDescription)"
        }
    }
    
    func refreshStatus() async {
        guard !githubToken.isEmpty else { return }
        do {
            let runsUrl = URL(string: "https://github.com")!
            let (data, _) = try await authorizedRequest(url: runsUrl)
            struct RunsResp: Codable { let workflow_runs: [WorkflowRun] }
            let decoded = try JSONDecoder().decode(RunsResp.self, from: data)
            self.recentRuns = decoded.workflow_runs
            
            if !targetRepo.isEmpty && !releaseTag.isEmpty {
                let relUrl = URL(string: "https://github.com")!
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
        let url = URL(string: "https://github.com")!
        let (data, _) = try await authorizedRequest(url: url)
        struct PubKeyResp: Codable { let key_id: String; let key: String }
        let res = try JSONDecoder().decode(PubKeyResp.self, from: data)
        guard let keyData = Data(base64Encoded: res.key) else { throw URLError(.badServerResponse) }
        return (res.key_id, keyData)
    }
    
    private func encryptSecret(value: String, publicKeyData: Data) throws -> String {
        let recipientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyData)
        let ephemeralPrivate = Curve25519.KeyAgreement.PrivateKey()
        let ephemeralPublic = ephemeralPrivate.publicKey.rawRepresentation
        
        // Libsodium crypto_box_seal 兼容 Blake2b nonce + XSalsa20Poly1305 或 CryptoKit 封裝
        let sealed = try SealedBoxSodium.seal(message: Data(value.utf8), recipientPublicKey: recipientKey.rawRepresentation, ephemeralPrivateKey: ephemeralPrivate)
        return sealed.base64EncodedString()
    }
    
    private func putSecret(name: String, encryptedValue: String, keyId: String) async throws {
        let url = URL(string: "https://github.com")!
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        let body = ["encrypted_value": encryptedValue, "key_id": keyId]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await authorizedRequest(request: req)
    }
    
    private func triggerWorkflow(fileName: String) async throws {
        let url = URL(string: "https://github.com")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ref": "main"])
        _ = try await authorizedRequest(request: req)
    }
    
    private func authorizedRequest(url: URL) async throws -> (Data, URLResponse) {
        return try await authorizedRequest(request: URLRequest(url: url))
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
// 請確保上方 BuilderViewModel 內的 encryptSecret 使用以下實現：
// private func encryptSecret(value: String, publicKeyData: Data) throws -> String {
//     let sealed = try NaclBox.seal(message: Data(value.utf8), recipientPublicKey: publicKeyData)
//     return sealed.base64EncodedString()
// }

import TweetNacl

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
                    Button("儲存 Token 至本機鑰匙圈") {
                        vm.saveToken()
                    }
                }
                
                Section("2. 選擇構建模式與遊戲資訊") {
                    Picker("輸出模式", selection: $vm.selectedMode) {
                        ForEach(BuildMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    TextField("版本標籤 RELEASE_TAG (例: mario-v1)", text: $vm.releaseTag)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("遊戲主連結 GAME_URL_1 (必填)", text: $vm.gameUrl1)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("分卷連結 GAME_URL_2 (可選，預設 none)", text: $vm.gameUrl2)
                        .textInputAutocapitalization(.never)
                    TextField("更新檔 UPDATE_URL (可選，預設 none)", text: $vm.updateUrl)
                        .textInputAutocapitalization(.never)
                    TextField("DLC 連結 DLC_URL (可選，預設 none)", text: $vm.dlcUrl)
                        .textInputAutocapitalization(.never)
                    TextField("Keys 連結 PROD_KEYS_URL (可選，預設 none)", text: $vm.keysUrl)
                        .textInputAutocapitalization(.never)
                    TextField("解壓密碼 GAME_ZIP_PASS (可選，預設 none)", text: $vm.zipPass)
                        .textInputAutocapitalization(.never)
                }
                
                Section("3. 一鍵啟動雲端編譯") {
                    Button {
                        Task { await vm.startCloudBuild() }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.isWorking {
                                ProgressView().padding(.trailing, 8)
                            }
                            Text(vm.isWorking ? "正在加密配置並點火..." : "一鍵加密參數並開始雲端構築")
                                .bold()
                            Spacer()
                        }
                    }
                    .disabled(vm.isWorking)
                    
                    Text("狀態：\(vm.statusLog)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                
                Section("4. 雲端構建進度與成品下載") {
                    Button("刷新最新進度與下載連結") {
                        Task { await vm.refreshStatus() }
                    }
                    ForEach(vm.recentRuns) { run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.name ?? "Workflow Run")
                                .font(.subheadline).bold()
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
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("NX2 雲端一鍵構建器")
            .task {
                await vm.refreshStatus()
            }
        }
    }
}

enum KeychainHelper {
    static func save(key: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecValueData as String: data
        ]
        SecItemAdd(attrs as CFDictionary, nil)
    }
    
    static func load(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
