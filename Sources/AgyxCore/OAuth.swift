import CryptoKit
import Foundation
import Network

/// Google OAuth with agy's own client. Its client ID (GCP project 1071006060) and
/// secret are read from the installed agy binary at runtime, so none of it lives in
/// this repo; the pairing is cached in the keychain and rediscovered when agy changes.
public enum OAuth {
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    static let authURL = "https://accounts.google.com/o/oauth2/v2/auth"
    static let clientCacheAccount = "__client__"
    static let scopes = [
        "openid", "email", "profile",
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/aicode",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs",
    ]

    public struct Client: Codable, Sendable {
        var clientID: String
        var clientSecret: String
        var binSize: Int64
        var binMtime: Int64

        enum CodingKeys: String, CodingKey {
            case clientID = "client_id", clientSecret = "client_secret", binSize = "bin_size", binMtime = "bin_mtime"
        }
    }

    // MARK: client discovery

    static func client() async throws -> Client {
        let bin = URL(fileURLWithPath: try Agy.path()).resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: bin.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        if let v = try? Store.keychain.get(service: Store.service, account: clientCacheAccount),
           let c = try? JSONDecoder().decode(Client.self, from: Data(v.utf8)),
           c.binSize == size, c.binMtime == mtime, !c.clientID.isEmpty {
            return c
        }
        let (id, secrets) = try scan(bin)
        for s in secrets where try await pairs(id: id, secret: s) {
            let c = Client(clientID: id, clientSecret: s, binSize: size, binMtime: mtime)
            if let data = try? JSONEncoder().encode(c) {
                try? Store.keychain.set(service: Store.service, account: clientCacheAccount, value: String(decoding: data, as: UTF8.self))
            }
            return c
        }
        throw AgyxError.failed("none of the client secrets in the agy binary pair with its client ID")
    }

    /// Finds the client ID and candidate secrets in the agy binary.
    static func scan(_ url: URL) throws -> (String, [String]) {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let idSuffix = Array(".apps.googleusercontent.com".utf8)
        var clientID: String?
        var secrets: [String] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            func isLowerAlnum(_ c: UInt8) -> Bool { (c >= 97 && c <= 122) || (c >= 48 && c <= 57) }
            func isSecretChar(_ c: UInt8) -> Bool {
                (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 45 || c == 95
            }
            func find(_ needle: [UInt8], from: Int) -> Int? {
                guard from < n, let base = raw.baseAddress else { return nil }
                return needle.withUnsafeBytes { nb -> Int? in
                    guard let p = memmem(base + from, n - from, nb.baseAddress, needle.count) else { return nil }
                    return base.distance(to: UnsafeRawPointer(p))
                }
            }
            // <1071006060 digits>-<32 [a-z0-9]>.apps.googleusercontent.com
            var at = 0
            while clientID == nil, let i = find(Array("1071006060".utf8), from: at) {
                at = i + 1
                var j = i + 10
                while j < n, b[j] >= 48, b[j] <= 57 { j += 1 }
                guard j < n, b[j] == 45 else { continue }
                let k = j + 1
                guard k + 32 + idSuffix.count <= n, (k..<k + 32).allSatisfy({ isLowerAlnum(b[$0]) }) else { continue }
                if Array(b[(k + 32)..<(k + 32 + idSuffix.count)]) == idSuffix {
                    clientID = String(decoding: b[i..<(k + 32 + idSuffix.count)], as: UTF8.self)
                }
            }
            // GOCSPX-<28 chars>
            at = 0
            while let i = find(Array("GOCSPX-".utf8), from: at) {
                at = i + 1
                let s = i + 7
                guard s + 28 <= n, (s..<s + 28).allSatisfy({ isSecretChar(b[$0]) }) else { continue }
                let v = String(decoding: b[i..<(s + 28)], as: UTF8.self)
                if !secrets.contains(v) { secrets.append(v) }
            }
        }
        guard let clientID else { throw AgyxError.failed("could not find agy's OAuth client ID in the agy binary") }
        return (clientID, secrets.sorted())
    }

    /// A wrong secret gets invalid_client; the right one gets invalid_grant for a dummy refresh token.
    static func pairs(id: String, secret: String) async throws -> Bool {
        let (data, _) = try await post(tokenURL, form: [
            "grant_type": "refresh_token", "refresh_token": "1//agyx-probe",
            "client_id": id, "client_secret": secret,
        ])
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return obj?["error"] as? String == "invalid_grant"
    }

    static func post(_ url: URL, form: [String: String]) async throws -> (Data, Int) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        req.httpBody = Data(form.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&").utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    struct TokenResponse: Decodable {
        var access_token: String
        var token_type: String?
        var refresh_token: String?
        var expires_in: Int?
        var id_token: String?
        var error: String?
    }

    // MARK: tokens

    /// A valid access token for the account, refreshed and saved when needed.
    public static func freshToken(for email: String) async throws -> OAuthToken {
        var t = try Store.token(for: email)
        if t.isFresh { return t }
        guard let rt = t.refreshToken, !rt.isEmpty else { throw AgyxError.failed("\(email): no refresh token saved") }
        let c = try await client()
        let (data, code) = try await post(tokenURL, form: [
            "grant_type": "refresh_token", "refresh_token": rt,
            "client_id": c.clientID, "client_secret": c.clientSecret,
        ])
        guard code == 200, let r = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if obj?["error"] as? String == "invalid_grant" {
                throw AgyxError.failed("\(email): sign-in expired or revoked; add the account again")
            }
            throw AgyxError.failed("\(email): token refresh failed (HTTP \(code))")
        }
        t = OAuthToken(accessToken: r.access_token, tokenType: r.token_type ?? "Bearer",
                       refreshToken: r.refresh_token ?? rt,
                       expiry: Date().addingTimeInterval(TimeInterval(r.expires_in ?? 3600)))
        try? Store.saveToken(t, for: email)
        return t
    }

    // MARK: browser sign-in

    /// Signs an account in through the browser (loopback redirect + PKCE) and returns
    /// its email and token. `open` is called with the URL to show the user.
    public static func signIn(hint: String? = nil, open: @Sendable (URL) -> Void) async throws -> (String, OAuthToken) {
        let c = try await client()
        let server = try await LoopbackServer.start()
        defer { server.stop() }
        let redirect = "http://127.0.0.1:\(server.port)/callback"
        let verifier = randomURLSafe(32)
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = randomURLSafe(16)
        var comps = URLComponents(string: authURL)!
        comps.queryItems = [
            .init(name: "client_id", value: c.clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scopes.joined(separator: " ")),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        if let hint, !hint.isEmpty { comps.queryItems?.append(.init(name: "login_hint", value: hint)) }
        open(comps.url!)

        let q = try await server.waitForCallback(timeout: 300)
        guard q["state"] == state else { throw AgyxError.failed("sign-in state mismatch") }
        if let e = q["error"] { throw AgyxError.failed("authorization failed: \(e)") }
        guard let code = q["code"] else { throw AgyxError.failed("no authorization code in callback") }

        let (data, status) = try await post(tokenURL, form: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
            "client_id": c.clientID, "client_secret": c.clientSecret, "code_verifier": verifier,
        ])
        guard status == 200, let r = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            throw AgyxError.failed("code exchange failed (HTTP \(status)): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        guard let rt = r.refresh_token else { throw AgyxError.failed("Google returned no refresh token") }
        guard let email = r.id_token.flatMap(emailFromIDToken) else {
            throw AgyxError.failed("could not read the account email from the ID token")
        }
        let t = OAuthToken(accessToken: r.access_token, tokenType: r.token_type ?? "Bearer", refreshToken: rt,
                           expiry: Date().addingTimeInterval(TimeInterval(r.expires_in ?? 3600)))
        return (email, t)
    }

    static func emailFromIDToken(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var s = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return obj["email"] as? String
    }

    static func randomURLSafe(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return base64URL(Data(b))
    }
}

/// A one-shot HTTP listener on 127.0.0.1 for the OAuth redirect.
final class LoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "agyx.loopback")
    private var result: Result<[String: String], Error>?
    private var waiter: CheckedContinuation<[String: String], Error>?
    private var ready: CheckedContinuation<Void, Error>?
    private(set) var port: UInt16 = 0

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> LoopbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = LoopbackServer(listener: try NWListener(using: params))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            server.ready = cont
            // The handler runs on `server.queue`, which owns `ready`.
            server.listener.stateUpdateHandler = { state in
                guard let c = server.ready else { return }
                switch state {
                case .ready:
                    server.ready = nil
                    server.port = server.listener.port?.rawValue ?? 0
                    c.resume()
                case .failed(let e):
                    server.ready = nil
                    c.resume(throwing: e)
                default: break
                }
            }
            server.listener.newConnectionHandler = { conn in server.handle(conn) }
            server.listener.start(queue: server.queue)
        }
        return server
    }

    func stop() { listener.cancel() }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, _, _ in
            let req = String(decoding: data ?? Data(), as: UTF8.self)
            let target = req.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let comps = URLComponents(string: "http://127.0.0.1" + target)
            guard comps?.path == "/callback" else {
                respond(conn, status: "404 Not Found", body: "not found")
                return
            }
            var q: [String: String] = [:]
            for item in comps?.queryItems ?? [] { q[item.name] = item.value ?? "" }
            let ok = q["code"] != nil && q["error"] == nil
            respond(conn, status: "200 OK", body: ok
                ? "<!doctype html><meta charset=utf-8><title>agyx</title><body style=\"font:15px -apple-system;padding:40px\">Signed in. You can close this tab.</body>"
                : "<!doctype html><meta charset=utf-8><title>agyx</title><body style=\"font:15px -apple-system;padding:40px\">Sign-in failed: \(q["error"] ?? "unknown")</body>")
            finish(.success(q))
        }
    }

    private func respond(_ conn: NWConnection, status: String, body: String) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    private func finish(_ r: Result<[String: String], Error>) {
        // Called on `queue`.
        guard result == nil else { return }
        result = r
        if let w = waiter {
            waiter = nil
            w.resume(with: r)
        }
    }

    func waitForCallback(timeout: TimeInterval) async throws -> [String: String] {
        queue.asyncAfter(deadline: .now() + timeout) { [self] in
            finish(.failure(AgyxError.failed("timed out waiting for sign-in")))
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async { [self] in
                    if let r = result { cont.resume(with: r) } else { waiter = cont }
                }
            }
        } onCancel: {
            queue.async { [self] in finish(.failure(CancellationError())) }
        }
    }
}
