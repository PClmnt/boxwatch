import CryptoKit
import Foundation
import Security

final class PinnedCertDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let expectedSha256: String
    private let clientCredential: URLCredential?

    init(expectedSha256: String, clientP12Path: String?) {
        self.expectedSha256 = expectedSha256
            .lowercased()
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientCredential = Self.loadClientCredential(path: clientP12Path)
    }

    private static func loadClientCredential(path: String?) -> URLCredential? {
        let resolved: String
        if let path, !path.isEmpty {
            resolved = (path as NSString).expandingTildeInPath
        } else {
            resolved = ConfigStore.configDirectory.appendingPathComponent("client.p12").path
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: resolved)) else {
            return nil
        }
        var items: CFArray?
        var status: OSStatus = errSecAuthFailed
        for pass in ["boxwatch", ""] {
            let options: NSDictionary = [kSecImportExportPassphrase as String: pass]
            items = nil
            status = SecPKCS12Import(data as CFData, options, &items)
            if status == errSecSuccess { break }
        }
        guard status == errSecSuccess,
              let arr = items as? [[String: Any]],
              let first = arr.first,
              let identityObj = first[kSecImportItemIdentity as String] else {
            return nil
        }
        let identity = identityObj as! SecIdentity
        let certs = first[kSecImportItemCertChain as String] as? [SecCertificate]
        return URLCredential(identity: identity, certificates: certs, persistence: .forSession)
    }

    var hasClientIdentity: Bool {
        clientCredential != nil
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod

        if method == NSURLAuthenticationMethodClientCertificate {
            if let cred = clientCredential {
                completionHandler(.useCredential, cred)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }

        guard method == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if expectedSha256.isEmpty {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der)
        let hex = digest.map { String(format: "%02x", $0) }.joined()

        if hex == expectedSha256 {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

@MainActor
@Observable
final class BoxWatchModel {
    var config: BoxWatchConfig
    var hosts: [HostEnvelope] = []
    var serverTs: Double = Date().timeIntervalSince1970
    var collectorRssKb: Int = 0
    var lastSuccess: Date?
    var errorMessage: String?
    var isRefreshing: Bool = false

    private var pollTask: Task<Void, Never>?
    private var delegate: PinnedCertDelegate
    private var session: URLSession

    init() {
        let loaded = ConfigStore.load()
        self.config = loaded
        let del = PinnedCertDelegate(expectedSha256: loaded.certSha256, clientP12Path: loaded.clientP12Path)
        self.delegate = del
        self.session = Self.makeSession(delegate: del)
        startPolling()
    }

    private static func makeSession(delegate: PinnedCertDelegate) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    func updateConfig(_ newConfig: BoxWatchConfig) {
        self.config = newConfig
        ConfigStore.save(newConfig)
        self.session.invalidateAndCancel()
        let del = PinnedCertDelegate(expectedSha256: newConfig.certSha256, clientP12Path: newConfig.clientP12Path)
        self.delegate = del
        self.session = Self.makeSession(delegate: del)
        startPolling()
    }

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshOnce()
                let interval = max(1, min(60, self.config.pollIntervalSec))
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func refreshOnce() async {
        let base = config.collectorUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, let url = URL(string: "\(base)/v1/status") else {
            errorMessage = "Configure collector URL in Settings"
            return
        }
        guard !config.token.isEmpty || delegate.hasClientIdentity else {
            errorMessage = "Configure client certificate or bearer token in Settings"
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        if !config.token.isEmpty {
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                errorMessage = "Invalid HTTP response"
                return
            }
            if http.statusCode == 401 {
                errorMessage = "Unauthorized (check bearer token)"
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                errorMessage = "Collector returned HTTP \(http.statusCode)"
                return
            }

            let decoded = try JSONDecoder().decode(StatusResponse.self, from: data)
            self.serverTs = decoded.serverTs
            self.collectorRssKb = decoded.collectorRssKb
            self.hosts = decoded.hosts.sorted { a, b in
                let rank: (String) -> Int = { id in
                    let l = id.lowercased()
                    if l.contains("omarchy") { return 0 }
                    if l.contains("hetzner") { return 1 }
                    return 2
                }
                let ra = rank(a.id), rb = rank(b.id)
                return ra != rb ? ra < rb : a.metrics.label < b.metrics.label
            }
            let wasDisconnected = (self.lastSuccess == nil || self.errorMessage != nil)
            self.lastSuccess = Date()
            self.errorMessage = nil
            if wasDisconnected {
                let names = self.hosts.map(\.metrics.label).joined(separator: ", ")
                NSLog("BoxWatch: connected (%d hosts: %@)", self.hosts.count, names)
            }
        } catch is CancellationError {
            return
        } catch {
            if self.errorMessage != error.localizedDescription {
                NSLog("BoxWatch: refresh error: %@", error.localizedDescription)
            }
            self.errorMessage = error.localizedDescription
        }
    }

    var menuBarSummaryText: String {
        if hosts.isEmpty {
            return errorMessage == nil ? "…" : "!"
        }
        let parts = hosts.map { h -> String in
            let tag = h.metrics.shortTag
            let health = h.health(serverTs: serverTs)
            if health == .offline {
                return "\(tag) off"
            }
            switch config.menuBarMode {
            case .cpu:
                return "\(tag) \(Int(h.metrics.cpuPct.rounded()))%"
            case .ram:
                return "\(tag) \(Int(h.metrics.memPct.rounded()))%"
            case .both:
                return "\(tag) \(Int(h.metrics.cpuPct.rounded()))/\(Int(h.metrics.memPct.rounded()))%"
            case .iconOnly:
                return ""
            }
        }
        return parts.joined(separator: " · ")
    }

    var worstHealth: BoxHealth {
        if hosts.isEmpty {
            return errorMessage == nil ? .stale : .offline
        }
        var worst: BoxHealth = .healthy
        for h in hosts {
            let s = h.health(serverTs: serverTs)
            switch (worst, s) {
            case (_, .offline): worst = .offline
            case (.offline, _): break
            case (_, .critical): worst = .critical
            case (.critical, _): break
            case (_, .stale): worst = .stale
            case (.stale, _): break
            case (_, .warning): worst = .warning
            default: break
            }
        }
        return worst
    }
}
