import AppKit
import CryptoKit
import Foundation
import LiveWallpaperCore
import Network
import Security

private struct YouTubeCredentials {
    let clientID: String
    let clientSecret: String?
}

private struct YouTubeTokenResponse: Decodable {
    let accessToken: String
    let expiresIn: Double
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
    }
}

private struct YouTubePlaylistItemsResponse: Decodable {
    let items: [YouTubePlaylistAPIItem]
}

private struct YouTubePlaylistAPIItem: Decodable {
    let id: String
    let snippet: YouTubePlaylistSnippet
}

private struct YouTubePlaylistSnippet: Decodable {
    let position: Int
}

final class YouTubePlaylistAPI {
    enum APIError: LocalizedError {
        case notConfigured
        case authorizationBusy
        case authorizationCancelled
        case authorizationTimedOut
        case invalidAuthorizationResponse
        case ambiguousPlaylistItem
        case response(Int, String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "YouTube OAuthクライアントが未設定です"
            case .authorizationBusy:
                return "YouTube認証を処理中です"
            case .authorizationCancelled:
                return "YouTube認証がキャンセルされました"
            case .authorizationTimedOut:
                return "YouTube認証がタイムアウトしました"
            case .invalidAuthorizationResponse:
                return "YouTube認証の応答を確認できませんでした"
            case .ambiguousPlaylistItem:
                return "同じ動画が複数あるため削除対象を特定できませんでした"
            case let .response(status, message):
                return message.isEmpty ? "YouTube APIエラー（HTTP \(status)）" : message
            }
        }
    }

    private static let keychainService = "com.local.livewallpaper.youtube-oauth"
    private static let keychainAccount = "refresh-token"
    private var accessToken: String?
    private var accessTokenExpiry = Date.distantPast
    private var listener: NWListener?
    private var authorizationCompletion: ((Result<String, Error>) -> Void)?
    private var authorizationState = ""
    private var codeVerifier = ""
    private var redirectURI = ""
    private var timeout: DispatchWorkItem?

    var isConfigured: Bool {
        credentials != nil
    }

    func clearAuthorization() {
        accessToken = nil
        accessTokenExpiry = .distantPast
        deleteRefreshToken()
    }

    func delete(
        videoID: String,
        playlistID: String,
        position: Int,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        withAccessToken { [weak self] tokenResult in
            guard let self else { return }
            switch tokenResult {
            case let .success(token):
                self.findPlaylistItemID(
                    videoID: videoID,
                    playlistID: playlistID,
                    position: position,
                    token: token
                ) { result in
                    switch result {
                    case let .success(itemID):
                        self.deletePlaylistItem(itemID, token: token, completion: completion)
                    case let .failure(error):
                        completion(.failure(error))
                    }
                }
            case let .failure(error):
                completion(.failure(error))
            }
        }
    }

    private var credentials: YouTubeCredentials? {
        let environment = ProcessInfo.processInfo.environment
        let clientID = environment["YOUTUBE_OAUTH_CLIENT_ID"]
            ?? Bundle.main.object(forInfoDictionaryKey: "YouTubeOAuthClientID") as? String
            ?? ""
        let clientSecret = environment["YOUTUBE_OAUTH_CLIENT_SECRET"]
            ?? Bundle.main.object(forInfoDictionaryKey: "YouTubeOAuthClientSecret") as? String
        guard !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return YouTubeCredentials(
            clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
            clientSecret: clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        )
    }

    private func withAccessToken(completion: @escaping (Result<String, Error>) -> Void) {
        if let accessToken, accessTokenExpiry > Date().addingTimeInterval(60) {
            completion(.success(accessToken))
            return
        }
        guard let credentials else {
            completion(.failure(APIError.notConfigured))
            return
        }
        if let refreshToken = loadRefreshToken() {
            exchangeToken(
                parameters: tokenParameters(
                    credentials: credentials,
                    extra: ["refresh_token": refreshToken, "grant_type": "refresh_token"]
                )
            ) { [weak self] result in
                if case .failure = result {
                    self?.authorize(completion: completion)
                } else {
                    self?.store(result: result, completion: completion)
                }
            }
        } else {
            authorize(completion: completion)
        }
    }

    private func authorize(completion: @escaping (Result<String, Error>) -> Void) {
        guard let credentials else {
            completion(.failure(APIError.notConfigured))
            return
        }
        guard listener == nil else {
            completion(.failure(APIError.authorizationBusy))
            return
        }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            authorizationCompletion = completion
            authorizationState = Self.randomToken(byteCount: 24)
            codeVerifier = Self.randomToken(byteCount: 32)
            listener.newConnectionHandler = { [weak self] connection in
                self?.receiveAuthorization(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else {
                        self.finishAuthorization(.failure(APIError.invalidAuthorizationResponse))
                        return
                    }
                    self.openAuthorizationPage(credentials: credentials, port: port)
                case let .failed(error):
                    self.finishAuthorization(.failure(error))
                default:
                    break
                }
            }
            listener.start(queue: .main)
            let timeout = DispatchWorkItem { [weak self] in
                self?.finishAuthorization(.failure(APIError.authorizationTimedOut))
            }
            self.timeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: timeout)
        } catch {
            completion(.failure(error))
        }
    }

    private func openAuthorizationPage(credentials: YouTubeCredentials, port: NWEndpoint.Port) {
        redirectURI = "http://127.0.0.1:\(port.rawValue)"
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        let challenge = Data(SHA256.hash(data: Data(codeVerifier.utf8))).base64URLEncodedString()
        components.queryItems = [
            URLQueryItem(name: "client_id", value: credentials.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/youtube"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: authorizationState),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let url = components.url, NSWorkspace.shared.open(url) else {
            finishAuthorization(.failure(APIError.invalidAuthorizationResponse))
            return
        }
    }

    private func receiveAuthorization(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                  let requestLine = request.split(separator: "\r\n").first else {
                connection.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2,
                  let components = URLComponents(string: "http://127.0.0.1\(parts[1])") else {
                self.respond(to: connection, status: "400 Bad Request", message: "認証応答を確認できませんでした")
                return
            }
            let values = (components.queryItems ?? []).reduce(into: [String: String]()) {
                $0[$1.name] = $1.value ?? ""
            }
            guard values["state"] == self.authorizationState else {
                self.respond(to: connection, status: "400 Bad Request", message: "認証状態が一致しません")
                return
            }
            if values["error"] != nil {
                self.respond(to: connection, status: "200 OK", message: "認証をキャンセルしました")
                self.finishAuthorization(.failure(APIError.authorizationCancelled))
                return
            }
            guard let code = values["code"], !code.isEmpty else {
                self.respond(to: connection, status: "400 Bad Request", message: "認証コードがありません")
                self.finishAuthorization(.failure(APIError.invalidAuthorizationResponse))
                return
            }
            self.respond(to: connection, status: "200 OK", message: "認証しました。このタブを閉じてLive Wallpaperに戻ってください")
            self.listener?.cancel()
            self.listener = nil
            self.exchangeAuthorizationCode(code)
        }
    }

    private func respond(to connection: NWConnection, status: String, message: String) {
        let body = "<meta charset=\"utf-8\"><title>Live Wallpaper</title><p>\(message)</p>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func exchangeAuthorizationCode(_ code: String) {
        guard let credentials else {
            finishAuthorization(.failure(APIError.notConfigured))
            return
        }
        let extra = [
            "code": code,
            "code_verifier": codeVerifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI
        ]
        exchangeToken(parameters: tokenParameters(credentials: credentials, extra: extra)) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(response):
                self.saveRefreshToken(response.refreshToken)
                self.accessToken = response.accessToken
                self.accessTokenExpiry = Date().addingTimeInterval(response.expiresIn)
                self.finishAuthorization(.success(response.accessToken))
            case let .failure(error):
                self.finishAuthorization(.failure(error))
            }
        }
    }

    private func finishAuthorization(_ result: Result<String, Error>) {
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        let completion = authorizationCompletion
        authorizationCompletion = nil
        completion?(result)
    }

    private func tokenParameters(credentials: YouTubeCredentials, extra: [String: String]) -> [String: String] {
        var parameters = extra
        parameters["client_id"] = credentials.clientID
        if let secret = credentials.clientSecret {
            parameters["client_secret"] = secret
        }
        return parameters
    }

    private func exchangeToken(
        parameters: [String: String],
        completion: @escaping (Result<YouTubeTokenResponse, Error>) -> Void
    ) {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formData(parameters)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data else {
                completion(.failure(APIError.invalidAuthorizationResponse))
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                completion(.failure(APIError.response(http.statusCode, Self.errorMessage(data))))
                return
            }
            do {
                completion(.success(try JSONDecoder().decode(YouTubeTokenResponse.self, from: data)))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    private func store(
        result: Result<YouTubeTokenResponse, Error>,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        switch result {
        case let .success(response):
            saveRefreshToken(response.refreshToken)
            accessToken = response.accessToken
            accessTokenExpiry = Date().addingTimeInterval(response.expiresIn)
            completion(.success(response.accessToken))
        case let .failure(error):
            completion(.failure(error))
        }
    }

    private func findPlaylistItemID(
        videoID: String,
        playlistID: String,
        position: Int,
        token: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/playlistItems")!
        components.queryItems = [
            URLQueryItem(name: "part", value: "id,snippet"),
            URLQueryItem(name: "playlistId", value: playlistID),
            URLQueryItem(name: "videoId", value: videoID),
            URLQueryItem(name: "maxResults", value: "50")
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data else {
                completion(.failure(APIError.invalidAuthorizationResponse))
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                completion(.failure(APIError.response(http.statusCode, Self.errorMessage(data))))
                return
            }
            do {
                let items = try JSONDecoder().decode(YouTubePlaylistItemsResponse.self, from: data).items
                    .map { (id: $0.id, position: $0.snippet.position) }
                guard let itemID = WallpaperSource.playlistItemID(items, preferredPosition: position) else {
                    completion(.failure(APIError.ambiguousPlaylistItem))
                    return
                }
                completion(.success(itemID))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    private func deletePlaylistItem(
        _ itemID: String,
        token: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/playlistItems")!
        components.queryItems = [URLQueryItem(name: "id", value: itemID)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(APIError.invalidAuthorizationResponse))
                return
            }
            guard http.statusCode == 204 else {
                completion(.failure(APIError.response(http.statusCode, Self.errorMessage(data ?? Data()))))
                return
            }
            completion(.success(()))
        }.resume()
    }

    private func loadRefreshToken() -> String? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func saveRefreshToken(_ token: String?) {
        guard let token, let data = token.data(using: .utf8) else { return }
        deleteRefreshToken()
        var query = keychainQuery
        query[kSecValueData as String] = data
        SecItemAdd(query as CFDictionary, nil)
    }

    private func deleteRefreshToken() {
        SecItemDelete(keychainQuery as CFDictionary)
    }

    private var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount
        ]
    }

    private static func randomToken(byteCount: Int) -> String {
        var data = Data(count: byteCount)
        let status = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, byteCount, bytes.baseAddress!)
        }
        if status == errSecSuccess {
            return data.base64URLEncodedString()
        }
        return (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
    }

    private static func formData(_ parameters: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }

    private static func errorMessage(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        if let error = object["error"] as? [String: Any] {
            return error["message"] as? String ?? error["status"] as? String ?? ""
        }
        return object["error_description"] as? String ?? object["error"] as? String ?? ""
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
