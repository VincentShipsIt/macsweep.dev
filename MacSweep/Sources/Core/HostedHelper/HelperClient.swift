import Foundation

public enum HelperError: LocalizedError, Equatable {
    case invalidServer
    case notPaired
    case alreadyPaired
    case pairingDenied
    case pairingExpired
    case revoked
    /// The adviser no longer waits for this job's result.
    case jobClosed
    case alreadyRunning
    case unavailable
    case unexpectedResponse
    case keychain

    public var errorDescription: String? {
        switch self {
        case .invalidServer: return "The server must be an https address."
        case .notPaired: return "This Mac is not paired. Run: macsweep helper pair"
        case .alreadyPaired: return "This Mac is already paired. Run macsweep helper unpair first."
        case .pairingDenied: return "Pairing was cancelled in the browser."
        case .pairingExpired: return "The pairing code expired. Run macsweep helper pair again."
        case .revoked: return "This Mac was unpaired. Run macsweep helper pair to connect it again."
        case .jobClosed: return "The adviser is no longer waiting for this result."
        case .alreadyRunning: return "Another macsweep helper is already running on this Mac."
        case .unavailable: return "The adviser can't be reached right now."
        case .unexpectedResponse: return "The adviser sent an answer MacSweep doesn't understand."
        case .keychain: return "The pairing could not be saved in your Keychain."
        }
    }
}

struct HelperCredential: Codable, Equatable {
    let server: URL
    let macID: String
    let secret: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date

    func isSamePairing(as other: HelperCredential) -> Bool {
        server == other.server && macID == other.macID
    }
}

struct HelperJob: Decodable, Equatable {
    struct Params: Decodable, Equatable {
        let modules: [String]?
        let scanId: String?
        let findingIds: [String]?
    }

    let id: UUID
    let kind: String
    let params: Params
}

/// Outbound HTTPS calls to the adviser. Nothing here listens for connections.
struct HelperClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let clientID = "macsweep-helper"
    private static let deviceGrant = "urn:ietf:params:oauth:grant-type:device_code"

    let server: URL
    var transport: Transport = HelperClient.session

    init(server: URL, transport: @escaping Transport = HelperClient.session) throws {
        let isLoopback = ["localhost", "127.0.0.1"].contains(server.host() ?? "")
        guard server.host() != nil, server.user() == nil,
              server.scheme == "https" || (server.scheme == "http" && isLoopback) else {
            throw HelperError.invalidServer
        }
        self.server = server
        self.transport = transport
    }

    // MARK: - Pairing

    struct PairingCode: Decodable {
        let device_code: String
        let user_code: String
        let verification_uri_complete: String
        let expires_in: Double
        let interval: Double?
    }

    struct Tokens: Decodable {
        let access_token: String
        let refresh_token: String
        let expires_in: Double
    }

    func startPairing() async throws -> PairingCode {
        let code: PairingCode = try decode(try await json("POST", "api/auth/device/code", [
            "client_id": Self.clientID,
            "scope": "offline_access macsweep:helper",
            "resource": server.appending(path: "api/helper").absoluteString
        ]))
        // The browser must open the server the person chose, not another site.
        guard let page = URL(string: code.verification_uri_complete),
              page.scheme == server.scheme, page.host() == server.host(), page.port == server.port else {
            throw HelperError.unexpectedResponse
        }
        return code
    }

    func waitForApproval(
        _ code: PairingCode,
        sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws -> Tokens {
        var interval = max(1, code.interval ?? 5)
        var waited = 0.0
        while waited < code.expires_in {
            try await sleep(interval)
            waited += interval
            let (data, response) = try await token(["grant_type": Self.deviceGrant, "device_code": code.device_code])
            if response.statusCode == 200 { return try decode((data, response)) }
            switch (try? JSONDecoder().decode([String: String].self, from: data))?["error"] {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "access_denied": throw HelperError.pairingDenied
            case "expired_token": throw HelperError.pairingExpired
            default: throw HelperError.unexpectedResponse
            }
        }
        throw HelperError.pairingExpired
    }

    func register(name: String, tokens: Tokens, now: Date = Date()) async throws -> HelperCredential {
        struct Registered: Decodable { let macId: String; let secret: String }
        let mac: Registered = try decode(try await json(
            "POST", "api/helper/devices", ["name": String(name.prefix(60))],
            headers: ["Authorization": "Bearer \(tokens.access_token)"]
        ))
        return HelperCredential(
            server: server, macID: mac.macId, secret: mac.secret,
            accessToken: tokens.access_token, refreshToken: tokens.refresh_token,
            expiresAt: now.addingTimeInterval(tokens.expires_in)
        )
    }

    func refresh(_ credential: HelperCredential, now: Date = Date()) async throws -> HelperCredential {
        let (data, response) = try await token(["grant_type": "refresh_token", "refresh_token": credential.refreshToken])
        if response.statusCode == 400 || response.statusCode == 401 { throw HelperError.revoked }
        let tokens: Tokens = try decode((data, response))
        var updated = credential
        updated.accessToken = tokens.access_token
        updated.refreshToken = tokens.refresh_token
        updated.expiresAt = now.addingTimeInterval(tokens.expires_in)
        return updated
    }

    // MARK: - Jobs

    func nextJob(_ credential: HelperCredential) async throws -> HelperJob? {
        let answer = try await json("POST", "api/helper/jobs/next", [:], headers: Self.headers(credential))
        return answer.1.statusCode == 204 ? nil : try decode(answer)
    }

    func send(_ body: some Encodable, for job: UUID, as credential: HelperCredential) async throws {
        var request = request("PUT", "api/helper/jobs/\(job.uuidString.lowercased())/result", Self.headers(credential))
        request.httpBody = try JSONEncoder().encode(body)
        let response = try await perform(request).1
        if response.statusCode == 404 || response.statusCode == 409 { throw HelperError.jobClosed }
        try Self.check(response)
    }

    func unpair(_ credential: HelperCredential) async throws {
        try Self.check(try await perform(request("DELETE", "api/helper/devices/self", Self.headers(credential))).1)
    }

    // MARK: - Requests

    private static func headers(_ credential: HelperCredential) -> [String: String] {
        [
            "Authorization": "Bearer \(credential.accessToken)",
            "X-MacSweep-Device": credential.macID,
            "X-MacSweep-Secret": credential.secret
        ]
    }

    private func request(_ method: String, _ path: String, _ headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: server.appending(path: path), timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func json(
        _ method: String, _ path: String, _ body: [String: String], headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        var request = request(method, path, headers)
        request.httpBody = try JSONEncoder().encode(body)
        return try await perform(request)
    }

    private func token(_ fields: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var request = request("POST", "api/auth/oauth2/token")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = Data(fields.merging(["client_id": Self.clientID]) { $1 }.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        return try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport(request)
        } catch let error as HelperError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HelperError.unavailable
        }
    }

    private func decode<T: Decodable>(_ answer: (Data, HTTPURLResponse)) throws -> T {
        try Self.check(answer.1)
        guard let value = try? JSONDecoder().decode(T.self, from: answer.0) else { throw HelperError.unexpectedResponse }
        return value
    }

    private static func check(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401: throw HelperError.revoked
        case 429, 500...: throw HelperError.unavailable
        default: throw HelperError.unexpectedResponse
        }
    }

    /// No cookies, cache or redirects: a redirect would carry the device secret
    /// to another address.
    static let session: Transport = { request in
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw HelperError.unexpectedResponse }
        return (data, response)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }
}
