import Foundation

/// The kinds of username the generator makes (Bitwarden's username generator types).
nonisolated enum UsernameKind: String, CaseIterable, Equatable, Hashable, Sendable {
    /// A random word from the EFF list, e.g. "Unhappily4821".
    case randomWord
    /// The user's address with a random tag: "alex+k3x9q2mf@example.com".
    case plusAddressedEmail
    /// A random address at the user's catch-all domain: "k3x9q2mf@example.com".
    case catchAllEmail
    /// A new alias created by an email forwarding service.
    case forwardedAlias

    var title: String {
        switch self {
        case .randomWord: "Random Word"
        case .plusAddressedEmail: "Plus-Addressed Email"
        case .catchAllEmail: "Catch-All Email"
        case .forwardedAlias: "Forwarded Email Alias"
        }
    }
}

/// Email forwarding services that create aliases, with the same APIs the Bitwarden clients use
/// (each client is in Data/Network/EmailForwarders.swift, with its endpoint).
nonisolated enum EmailForwarderService: String, CaseIterable, Equatable, Hashable, Sendable {
    case simpleLogin
    case addyIO
    case firefoxRelay
    case fastmail
    case duckDuckGo
    case forwardEmail

    var displayName: String {
        switch self {
        case .simpleLogin: "SimpleLogin"
        case .addyIO: "addy.io"
        case .firefoxRelay: "Firefox Relay"
        case .fastmail: "Fastmail"
        case .duckDuckGo: "DuckDuckGo"
        case .forwardEmail: "Forward Email"
        }
    }

    /// The domain the alias is created under is part of the request (addy.io: the alias
    /// domain, e.g. "anonaddy.me"; Forward Email: a domain set up in the account).
    var requiresDomain: Bool { self == .addyIO || self == .forwardEmail }

    /// Self-hosted servers are supported (SimpleLogin and addy.io are open source).
    var allowsCustomServer: Bool { self == .simpleLogin || self == .addyIO }

    /// What the service calls the credential the user pastes in.
    var tokenLabel: String {
        switch self {
        case .simpleLogin, .addyIO, .forwardEmail: "API Key"
        case .firefoxRelay, .fastmail, .duckDuckGo: "API Token"
        }
    }
}

/// One alias request. `website` is the site the login is for, when known; services that
/// support it record it with the alias.
nonisolated struct ForwarderRequest: Equatable, Sendable {
    let service: EmailForwarderService
    let token: String
    var domain: String?
    var serverURL: URL?
    var website: String?

    init(service: EmailForwarderService, token: String, domain: String? = nil, serverURL: URL? = nil,
         website: String? = nil) {
        self.service = service
        self.token = token
        self.domain = domain
        self.serverURL = serverURL
        self.website = website
    }
}

/// Why an alias could not be made. A service's own message is shown as it was sent.
nonisolated enum ForwarderError: Error, Equatable, LocalizedError {
    case noServiceChosen
    case missingToken(EmailForwarderService)
    case missingDomain(EmailForwarderService)
    case invalidServer(EmailForwarderService)
    /// The service refused the token (HTTP 401/403 without a message of its own).
    case unauthorized(EmailForwarderService)
    /// The service's own explanation.
    case service(EmailForwarderService, message: String)
    /// The answer had no alias in it.
    case invalidResponse(EmailForwarderService)
    case network(EmailForwarderService, message: String)

    var errorDescription: String? {
        switch self {
        case .noServiceChosen:
            "Choose an email forwarding service in Settings > Generator."
        case .missingToken(let service):
            "Enter your \(service.displayName) \(service.tokenLabel) in Settings > Generator."
        case .missingDomain(let service):
            "Enter the \(service.displayName) domain to create aliases in, in Settings > Generator."
        case .invalidServer(let service):
            "The \(service.displayName) server address is not a valid https:// address."
        case .unauthorized(let service):
            "\(service.displayName) did not accept the \(service.tokenLabel). Check it in Settings > Generator."
        case .service(let service, let message):
            "\(service.displayName): \(message)"
        case .invalidResponse(let service):
            "\(service.displayName) answered without an alias."
        case .network(let service, let message):
            "\(service.displayName) could not be reached: \(message)"
        }
    }
}

/// Username generator preferences (not secret; the forwarder token is in the Keychain).
/// Persisted to `UserDefaults` as individual keys, like `PasswordGeneratorConfig`.
nonisolated struct UsernameGeneratorPreferences: Equatable, Sendable {
    var capitalizeWord = false
    var includeNumberInWord = false
    var includeSymbolInWord = false
    /// The address plus-addressing tags, e.g. "alex@example.com".
    var plusAddressEmail = ""
    /// The domain whose catch-all inbox receives every address, e.g. "example.com".
    var catchAllDomain = ""
    var forwarder: EmailForwarderService?
    /// addy.io alias domain or Forward Email domain.
    var forwarderDomain = ""
    /// Self-hosted SimpleLogin or addy.io server; empty for the hosted service.
    var forwarderServer = ""

    private enum Key {
        static let capitalizeWord = "usergen.capitalizeWord"
        static let includeNumberInWord = "usergen.includeNumberInWord"
        static let includeSymbolInWord = "usergen.includeSymbolInWord"
        static let plusAddressEmail = "usergen.plusAddressEmail"
        static let catchAllDomain = "usergen.catchAllDomain"
        static let forwarder = "usergen.forwarder"
        static let forwarderDomain = "usergen.forwarderDomain"
        static let forwarderServer = "usergen.forwarderServer"
    }

    func save(to defaults: UserDefaults) {
        defaults.set(capitalizeWord, forKey: Key.capitalizeWord)
        defaults.set(includeNumberInWord, forKey: Key.includeNumberInWord)
        defaults.set(includeSymbolInWord, forKey: Key.includeSymbolInWord)
        defaults.set(plusAddressEmail, forKey: Key.plusAddressEmail)
        defaults.set(catchAllDomain, forKey: Key.catchAllDomain)
        defaults.set(forwarder?.rawValue, forKey: Key.forwarder)
        defaults.set(forwarderDomain, forKey: Key.forwarderDomain)
        defaults.set(forwarderServer, forKey: Key.forwarderServer)
    }

    static func load(from defaults: UserDefaults) -> UsernameGeneratorPreferences {
        var preferences = UsernameGeneratorPreferences()
        preferences.capitalizeWord = defaults.bool(forKey: Key.capitalizeWord)
        preferences.includeNumberInWord = defaults.bool(forKey: Key.includeNumberInWord)
        preferences.includeSymbolInWord = defaults.bool(forKey: Key.includeSymbolInWord)
        preferences.plusAddressEmail = defaults.string(forKey: Key.plusAddressEmail) ?? ""
        preferences.catchAllDomain = defaults.string(forKey: Key.catchAllDomain) ?? ""
        preferences.forwarder = defaults.string(forKey: Key.forwarder).flatMap(EmailForwarderService.init(rawValue:))
        preferences.forwarderDomain = defaults.string(forKey: Key.forwarderDomain) ?? ""
        preferences.forwarderServer = defaults.string(forKey: Key.forwarderServer) ?? ""
        return preferences
    }
}
