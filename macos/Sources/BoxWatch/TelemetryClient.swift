import CryptoKit
import Foundation
import Security

final class PinnedCertDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let expectedSha256: String

    init(expectedSha256: String) {
        self.expectedSha256 = expectedSha256
            .lowercased()
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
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

private enum CurlMtlsClient {
    struct Paths {
        let clientCert: String
        let clientKey: String
        let serverCert: String?
    }

    static func resolvePaths(expectedServerSha256: String) -> Paths? {
        let dir = ConfigStore.configDirectory
        let certPath = dir.appendingPathComponent("client-cert.pem").path
        let keyPath = dir.appendingPathComponent("client-key.pem").path
        let fm = FileManager.default
        guard fm.fileExists(atPath: certPath), fm.fileExists(atPath: keyPath) else {
            return nil
        }

        let serverCertCandidate = dir.appendingPathComponent("server-cert.pem").path
        var verifiedServerCert: String? = nil
        if fm.fileExists(atPath: serverCertCandidate),
           let pem = try? String(contentsOfFile: serverCertCandidate, encoding: .utf8),
           let der = pemToDer(pem) {
            let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            let want = expectedServerSha256
                .lowercased()
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if want.isEmpty || hex == want {
                verifiedServerCert = serverCertCandidate
            }
        }

        return Paths(clientCert: certPath, clientKey: keyPath, serverCert: verifiedServerCert)
    }

    private static func pemToDer(_ pem: String) -> Data? {
        let lines = pem
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        return Data(base64Encoded: lines)
    }

    static func fetchStatus(url: String, paths: Paths, expectedServerSha256: String) async throws -> (Data, Int) {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")

                var args = [
                    "--silent",
                    "--show-error",
                    "--connect-timeout", "3",
                    "--max-time", "4",
                    "--cert", paths.clientCert,
                    "--key", paths.clientKey,
                    "-H", "Accept: application/json",
                    "-w", "\n%{http_code}",
                ]

                if let serverCert = paths.serverCert {
                    args += ["--cacert", serverCert]
                } else if !expectedServerSha256.isEmpty {
                    // Server cert PEM not cached yet; refuse unpinned fallback
                    cont.resume(throwing: NSError(
                        domain: "BoxWatch",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Missing ~/.config/boxwatch/server-cert.pem matching SHA-256 pin"]
                    ))
                    return
                }
                args.append(url)
                proc.arguments = args

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                } catch {
                    cont.resume(throwing: error)
                    return
                }

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                if proc.terminationStatus != 0 {
                    let msg = String(data: errData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "curl failed (\(proc.terminationStatus))"
                    cont.resume(throwing: NSError(
                        domain: "BoxWatch",
                        code: Int(proc.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: msg]
                    ))
                    return
                }

                // Split trailing "\n<http_code>"
                guard let lastNewline = outData.lastIndex(of: 0x0A) else {
                    cont.resume(throwing: NSError(
                        domain: "BoxWatch",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "Malformed response from collector"]
                    ))
                    return
                }
                let body = outData[..<lastNewline]
                let codeStr = String(data: outData[outData.index(after: lastNewline)...], encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
                let statusCode = Int(codeStr) ?? 0
                cont.resume(returning: (Data(body), statusCode))
            }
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
    private var session: URLSession

    init() {
        let loaded = ConfigStore.load()
        self.config = loaded
        self.session = Self.makeSession(pin: loaded.certSha256)
        startPolling()
    }

    private static func makeSession(pin: String) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: PinnedCertDelegate(expectedSha256: pin), delegateQueue: nil)
    }

    func updateConfig(_ newConfig: BoxWatchConfig) {
        self.config = newConfig
        ConfigStore.save(newConfig)
        self.session.invalidateAndCancel()
        self.session = Self.makeSession(pin: newConfig.certSha256)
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
        let statusUrl = "\(base)/v1/status"
        guard !base.isEmpty, let url = URL(string: statusUrl) else {
            errorMessage = "Configure collector URL in Settings"
            return
        }

        let mtlsPaths = CurlMtlsClient.resolvePaths(expectedServerSha256: config.certSha256)
        let useBearer = !config.token.isEmpty
        guard useBearer || mtlsPaths != nil else {
            errorMessage = "Configure client certificate or bearer token in Settings"
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let data: Data
            let statusCode: Int

            if let paths = mtlsPaths, !useBearer {
                (data, statusCode) = try await CurlMtlsClient.fetchStatus(
                    url: statusUrl,
                    paths: paths,
                    expectedServerSha256: config.certSha256
                )
            } else {
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                let (d, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    errorMessage = "Invalid HTTP response"
                    return
                }
                data = d
                statusCode = http.statusCode
            }

            if statusCode == 401 {
                errorMessage = "Unauthorized (check client cert or bearer token)"
                return
            }
            guard (200..<300).contains(statusCode) else {
                errorMessage = "Collector returned HTTP \(statusCode)"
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
