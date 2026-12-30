import AppKit
import CryptoKit
import Foundation
import Observation
import WebKit

/// Microsoft Entra (Azure AD) sign-in for the configured Outlook/Spark account, the public-client flow
/// Outlook uses: authorization code with PKCE, no client secret (a native app can't keep one). Tokens live
/// in the Keychain; Graph.swift makes the calls. Client ID, tenant and redirect URI are all set in Settings —
/// use your OWN app registration's values. The sign-in page runs in Ubercal's own window (a WKWebView), which
/// stops the navigation to the redirect URI and reads the code from it, so the redirect can be any URI the
/// registration allows — https or a custom scheme — and no scheme is claimed system-wide.
@MainActor @Observable
final class Entra: NSObject {
    struct Config: Equatable {
        var clientID: String
        var tenantID: String
        /// Must be listed under the app registration → Authentication → Mobile & desktop → Redirect URIs.
        var redirectURI: String
        var scopes: [String]

        static let scheme = "msauth.com.romadinov.ubercal"
        // Use the specific Spark tenant ID for better compatibility with the organization's
        // authentication settings.
        static let `default` = Config(
            clientID: "d3590ed6-52b3-4102-aeff-aad2292ab01c",   // Microsoft Account Service (MAS)
            tenantID: "f6b3cec6-a862-4a40-9ab4-00d6e11e6f0f",   // Spark
            redirectURI: "https://login.microsoftonline.com/f6b3cec6-a862-4a40-9ab4-00d6e11e6f0f/oauth2/nativeclient",
            scopes: ["openid", "profile", "offline_access", "Calendars.ReadWrite"])

        var authorizeURL: URL { URL(string: "https://login.microsoftonline.com/\(tenantID)/oauth2/v2.0/authorize")! }
        var tokenURL: URL { URL(string: "https://login.microsoftonline.com/\(tenantID)/oauth2/v2.0/token")! }
    }

    enum State: Equatable { case signedOut, signingIn, signedIn(String), error(String) }

    private(set) var state: State = .signedOut
    var config: Config {
        didSet {
            guard config != oldValue else { return }
            Keychain.setJSON(config, "config")
        }
    }

    private var tokens: Tokens? { didSet { tokens.map { Keychain.setJSON($0, "tokens") } } }
    /// The open sign-in window, retained while the user is signing in.
    private var signInWindow: SignInWindow?

    override init() {
        config = Keychain.json(Config.self, "config") ?? .default
        super.init()
        tokens = Keychain.json(Tokens.self, "tokens")
        if let t = tokens { state = .signedIn(t.account ?? "Outlook") }
    }

    var isSignedIn: Bool { tokens != nil }
    /// False until a client ID is supplied; sign-in can't start without one.
    var isConfigured: Bool { !config.clientID.trimmingCharacters(in: .whitespaces).isEmpty }

    // MARK: Sign in / out

    func signIn() async {
        if let open = signInWindow { open.bringToFront(); return }
        state = .signingIn
        let verifier = Self.pkceVerifier()
        let challenge = Self.pkceChallenge(verifier)
        var c = URLComponents(url: config.authorizeURL, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "client_id", value: config.clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: config.redirectURI),
            .init(name: "scope", value: config.scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "select_account"),
        ]
        guard let url = c.url else { state = .error("Couldn't build the sign-in URL."); return }

        do {
            let callback = try await webAuth(url: url, redirectURI: config.redirectURI)
            guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "code" })?.value else {
                let err = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "error_description" })?.value
                state = .error(err ?? "Sign-in didn't return a code.")
                return
            }
            try await exchange(code: code, verifier: verifier)
        } catch AuthError.cancelled {
            state = isSignedIn ? .signedIn(tokens?.account ?? "Outlook") : .signedOut
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func signOut() {
        tokens = nil
        Keychain.delete("tokens")
        state = .signedOut
    }

    /// A fresh access token, refreshing if it's within a minute of expiry. nil ⇒ sign-in needed.
    func accessToken() async -> String? {
        guard let t = tokens else { return nil }
        if t.expiry.timeIntervalSinceNow > 60 { return t.accessToken }
        guard let refresh = t.refreshToken else { signOut(); return nil }
        do {
            try await exchange(refreshToken: refresh)
            return tokens?.accessToken
        } catch {
            if (error as? AuthError) == .invalidGrant { signOut() }
            else { state = .error(error.localizedDescription) }
            return nil
        }
    }

    // MARK: Token endpoint

    enum AuthError: Error, Equatable, LocalizedError {
        case invalidGrant, cancelled, http(String)
        var errorDescription: String? {
            switch self {
            case .invalidGrant: "The sign-in has expired."
            case .cancelled: "Sign-in was cancelled."
            case .http(let message): message
            }
        }
    }

    private func exchange(code: String, verifier: String) async throws {
        try await token(form: [
            "client_id": config.clientID, "grant_type": "authorization_code", "code": code,
            "redirect_uri": config.redirectURI, "code_verifier": verifier,
            "scope": config.scopes.joined(separator: " "),
        ])
    }

    private func exchange(refreshToken: String) async throws {
        try await token(form: [
            "client_id": config.clientID, "grant_type": "refresh_token", "refresh_token": refreshToken,
            "scope": config.scopes.joined(separator: " "),
        ])
    }

    private func token(form: [String: String]) async throws {
        var req = URLRequest(url: config.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\(Self.formEncode($0.value))" }.joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw AuthError.http("No response") }
        if http.statusCode != 200 {
            let body = (try? JSONDecoder().decode(TokenError.self, from: data))
            if body?.error == "invalid_grant" { throw AuthError.invalidGrant }
            throw AuthError.http(body?.errorDescription ?? "Token request failed (\(http.statusCode)).")
        }
        let r = try JSONDecoder().decode(TokenResponse.self, from: data)
        let account = Self.account(fromIDToken: r.idToken) ?? tokens?.account
        tokens = Tokens(accessToken: r.accessToken,
                        refreshToken: r.refreshToken ?? tokens?.refreshToken,
                        expiry: Date().addingTimeInterval(TimeInterval(r.expiresIn)),
                        account: account)
        state = .signedIn(account ?? "Outlook")
    }

    // MARK: Sign-in window

    /// Shows the sign-in page in its own window and returns the redirect URL Microsoft sends the user to.
    private func webAuth(url: URL, redirectURI: String) async throws -> URL {
        defer { signInWindow = nil }
        return try await withCheckedThrowingContinuation { cont in
            let window = SignInWindow(redirectURI: redirectURI) { cont.resume(with: $0) }
            signInWindow = window
            window.open(url)
        }
    }

    // MARK: PKCE & helpers

    private static func pkceVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }
    private static func pkceChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func formEncode(_ s: String) -> String {
        var cs = CharacterSet.alphanumerics; cs.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: cs) ?? s
    }

    /// The signed-in address, read from the ID token's unverified payload (display only).
    private static func account(fromIDToken token: String?) -> String? {
        guard let parts = token?.split(separator: "."), parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["preferred_username"] ?? json["upn"] ?? json["email"]) as? String
    }
}

// MARK: - Sign-in window

/// A window holding the Microsoft sign-in page. It watches every navigation and, when the page heads for the
/// redirect URI, cancels that load and hands the URL (with the code or the error) to `completion`. Closing
/// the window cancels the sign-in. `completion` is called exactly once.
@MainActor
private final class SignInWindow: NSObject, WKNavigationDelegate, NSWindowDelegate {
    private static let size = NSSize(width: 520, height: 720)

    private let redirectURI: String
    private var completion: ((Result<URL, Error>) -> Void)?
    private let window: NSWindow
    private let webView: WKWebView
    /// Ubercal is a menu bar app; it has to become a regular app for the window to take keyboard focus.
    private var restorePolicy: NSApplication.ActivationPolicy?

    init(redirectURI: String, completion: @escaping (Result<URL, Error>) -> Void) {
        self.redirectURI = redirectURI
        self.completion = completion
        let frame = NSRect(origin: .zero, size: Self.size)
        webView = EditableWebView(frame: frame, configuration: WKWebViewConfiguration())
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Sign in to Outlook"
        window.contentMinSize = NSSize(width: 400, height: 500)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.delegate = self
        webView.navigationDelegate = self
    }

    func open(_ url: URL) {
        if NSApp.activationPolicy() != .regular {
            restorePolicy = NSApp.activationPolicy()
            NSApp.setActivationPolicy(.regular)
        }
        webView.load(URLRequest(url: url))
        window.center()
        bringToFront()
    }

    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(webView)
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let completion else { return }
        self.completion = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        window.delegate = nil
        window.close()
        // Only go back to a menu bar app if no other window (the main window) needs the Dock icon.
        if let restorePolicy, !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
            NSApp.setActivationPolicy(restorePolicy)
        }
        completion(result)
    }

    /// The scheme and host of a URL come back lower-cased, so compare without case.
    private func isRedirect(_ url: URL) -> Bool {
        url.absoluteString.lowercased().hasPrefix(redirectURI.lowercased())
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.targetFrame?.isMainFrame != false,
              let url = navigationAction.request.url, isRedirect(url) else { return .allow }
        finish(.success(url))
        return .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        // Cancelled loads (ours, or the page replacing its own) are not failures.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        finish(.failure(Entra.AuthError.http("Couldn't load the sign-in page: \(error.localizedDescription)")))
    }

    func windowWillClose(_ notification: Notification) {
        finish(.failure(Entra.AuthError.cancelled))
    }
}

/// Cmd+X/C/V/A/Z normally reach a web view as key equivalents of the Edit menu. Ubercal has no Edit menu,
/// so send the editing actions straight to the page — otherwise nothing can be pasted into the sign-in form.
private final class EditableWebView: WKWebView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command || flags == [.command, .shift] {
            let action: Selector? = switch (event.charactersIgnoringModifiers?.lowercased(), flags.contains(.shift)) {
            case ("x", false): #selector(NSText.cut(_:))
            case ("c", false): #selector(NSText.copy(_:))
            case ("v", false): #selector(NSText.paste(_:))
            case ("a", false): #selector(NSText.selectAll(_:))
            case ("z", false): Selector(("undo:"))
            case ("z", true): Selector(("redo:"))
            default: nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Wire types

private struct Tokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiry: Date
    var account: String?
}
private struct TokenResponse: Decodable {
    let accessToken: String, refreshToken: String?, idToken: String?, expiresIn: Int
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token", expiresIn = "expires_in"
    }
}
private struct TokenError: Decodable {
    let error: String?, errorDescription: String?
    enum CodingKeys: String, CodingKey { case error, errorDescription = "error_description" }
}

extension Entra.Config: Codable {}

// MARK: - Keychain

/// Tokens and config are stored as the user's login-keychain generic passwords, readable only by this signed app.
enum Keychain {
    private static let service = "com.romadinov.ubercal.entra"

    static func setJSON<T: Encodable>(_ value: T, _ account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                     kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func json<T: Decodable>(_ type: T.Type, _ account: String) -> T? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                     kSecAttrService as String: service, kSecAttrAccount as String: account,
                                     kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func delete(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
    }
}
