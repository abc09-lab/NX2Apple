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
