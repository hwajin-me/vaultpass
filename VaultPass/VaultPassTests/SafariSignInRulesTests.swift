import XCTest
@testable import VaultPass

/// Builds content-script snapshot replies (the JSON `SafariPageSnapshot(json:)` decodes), so the
/// tests exercise the same decoding the extension uses.
struct SignInPage {
    var origin: String
    var text = ""
    var formCount = 1
    var isTop = true
    var truncated = false
    private(set) var fields: [[String: SafariJSON]] = []
    private(set) var controls: [[String: SafariJSON]] = []
    private(set) var frames: [[String: SafariJSON]] = []
    private var counter = 0

    init(_ origin: String, text: String = "") { self.origin = origin; self.text = text }

    static func rect(x: Double = 20, y: Double = 100, width: Double = 120, height: Double = 30) -> SafariJSON {
        .object(["x": .number(x), "y": .number(y), "width": .number(width), "height": .number(height)])
    }
    static func visibility(_ rect: SafariJSON, hidden: Bool = false, opacity: Double = 1, covered: Bool = false) -> SafariJSON {
        .object(["rendered": .bool(true), "hiddenByStyle": .bool(hidden), "opacity": .number(opacity), "visibleRect": rect,
                 "clipped": .bool(false), "sampledPoints": .number(covered ? 4 : 0), "ownPoints": .number(0)])
    }

    @discardableResult
    mutating func field(_ type: String, name: String = "", id: String = "", autocomplete: String = "", form: Int? = 0,
                        maxLength: Int? = nil, readOnly: Bool = false, ariaLabel: String = "", hidden: Bool = false, hasValue: Bool = false) -> Int {
        counter += 1
        let rect = Self.rect(y: Double(60 + 40 * counter))
        var object: [String: SafariJSON] = ["element": .number(Double(counter)), "tag": .string("input"), "type": .string(type),
                                            "name": .string(name), "idAttribute": .string(id), "autocomplete": .string(autocomplete),
                                            "ariaLabel": .string(ariaLabel), "disabled": .bool(false), "readOnly": .bool(readOnly),
                                            "rect": rect, "visibility": Self.visibility(rect, hidden: hidden)]
        if let form { object["form"] = .number(Double(form)) }
        if let maxLength { object["maxLength"] = .number(Double(maxLength)) }
        if hasValue { object["hasValue"] = .bool(true) }
        fields.append(object)
        return counter
    }

    @discardableResult
    mutating func control(_ text: String, tag: String = "button", ariaLabel: String = "", imageAlt: String = "", classes: [String] = [],
                          id: String = "", dataProvider: String = "", host: String = "", scheme: String = "", form: Int? = nil,
                          landmark: String = "", disabled: Bool = false, hidden: Bool = false, opacity: Double = 1, covered: Bool = false,
                          rect: SafariJSON? = nil) -> Int {
        counter += 1
        let rect = rect ?? Self.rect(y: Double(60 + 40 * counter))
        var object: [String: SafariJSON] = ["element": .number(Double(counter)), "tag": .string(tag), "text": .string(text),
                                            "ariaLabel": .string(ariaLabel), "imageAlt": .string(imageAlt), "idAttribute": .string(id),
                                            "classes": .array(classes.map { .string($0) }), "dataProvider": .string(dataProvider),
                                            "hrefHost": .string(host), "hrefScheme": .string(scheme), "disabled": .bool(disabled),
                                            "rect": rect, "visibility": Self.visibility(rect, hidden: hidden, opacity: opacity, covered: covered)]
        if let form { object["form"] = .number(Double(form)) }
        if !landmark.isEmpty { object["landmark"] = .string(landmark) }
        controls.append(object)
        return counter
    }

    mutating func frame(_ origin: String) {
        let rect = Self.rect()
        frames.append(["srcOrigin": .string(origin), "rect": rect, "visibility": Self.visibility(rect)])
    }

    func json(document: String = "document-1", sequence: Int = 1) -> [String: SafariJSON] {
        ["document": .string(document), "sequence": .number(Double(sequence)), "scriptOrigin": .string(origin), "isTop": .bool(isTop),
         "viewport": .object(["x": .number(0), "y": .number(0), "width": .number(1200), "height": .number(900)]),
         "formCount": .number(Double(formCount)), "fields": .array(fields.map { .object($0) }),
         "controls": .array(controls.map { .object($0) }), "frames": .array(frames.map { .object($0) }),
         "pageText": .string(text), "truncated": .bool(truncated)]
    }

    var snapshot: SafariPageSnapshot { SafariPageSnapshot(json: json())! }
}

final class SafariSignInRulesTests: XCTestCase {
    private let shop = "https://shop.test"
    private let google = "https://accounts.google.com"

    private func find(_ build: (inout SignInPage) -> Void, provider: SafariSignInProvider = .google) -> SafariSignInButton {
        var page = SignInPage(shop)
        build(&page)
        return SafariSignInRules.findButton(page.snapshot, provider: provider, siteOrigin: shop)
    }
    private func state(_ page: SignInPage) -> SafariSignInPageState {
        SafariSignInRules.classify(page.snapshot, path: "/x").state
    }

    // MARK: Origins

    func testProviderOriginsAreExact() {
        XCTAssertEqual(SafariSignInProvider.forOrigin(google), .google)
        for lookalike in ["https://accounts.google.com.evil.test", "https://accounts-google.com", "http://accounts.google.com",
                          "https://accounts.google.com:8443", "https://ACCOUNTS.google.com", "https://evil.test"] {
            XCTAssertNil(SafariSignInProvider.forOrigin(lookalike), lookalike)
        }
        for provider in SafariSignInProvider.allCases {
            for origin in provider.origins { XCTAssertTrue(origin.hasPrefix("https://") && !origin.dropFirst(8).contains("/"), origin) }
        }
    }

    // MARK: The site's button

    func testSignInLabelsInSupportedLanguages() {
        for label in ["Sign in with Google", "Continue with Google", "Log in with Google", "구글로 로그인", "Google 계정으로 계속하기",
                      "Googleでログイン", "Mit Google anmelden", "Se connecter avec Google", "Iniciar sesión con Google",
                      "Accedi con Google", "Entrar com Google", "Inloggen met Google"] {
            var element = 0
            XCTAssertEqual(find { element = $0.control(label) }, .press(element), label)
        }
    }

    func testSignUpAmbiguityAndVisibility() {
        XCTAssertEqual(find { $0.control("Sign up with Google") }, .signup)
        for label in ["구글로 회원가입", "Googleで新規登録", "Mit Google registrieren"] { XCTAssertEqual(find { $0.control(label) }, .signup, label) }
        var signIn = 0
        XCTAssertEqual(find { $0.control("Sign up with Google"); signIn = $0.control("Sign in with Google") }, .press(signIn))
        XCTAssertEqual(find { $0.control("Continue with Google"); $0.control("Sign in with Google", tag: "a", host: "shop.test", scheme: "https") }, .ambiguous)
        var visible = 0
        XCTAssertEqual(find { $0.control("Continue with Google", hidden: true); visible = $0.control("Continue with Google") }, .press(visible))
        XCTAssertEqual(find { $0.control("Sign in with Google", disabled: true) }, .none)
        XCTAssertEqual(find { $0.control("Sign in with Google", opacity: 0) }, .none)
        XCTAssertEqual(find { $0.control("Sign in with Google", covered: true) }, .none)
        XCTAssertEqual(find { $0.control("Sign in with Google", rect: SignInPage.rect(x: -500)) }, .none)
        XCTAssertEqual(find { $0.control("Welcome") }, .none)
    }

    func testAdsForeignAndLookAlikeTargetsAreRefused() {
        XCTAssertEqual(find { $0.control("Sign in with Google", classes: ["advert-slot"]) }, .none)
        XCTAssertEqual(find { $0.control("Sign in with Google", id: "div-gpt-ad-1") }, .none)
        for (host, scheme) in [("ads.example.net", "https"), ("accounts.google.com.evil.test", "https"), ("accounts.google.com", "http")] {
            XCTAssertEqual(find { $0.control("Sign in with Google", tag: "a", host: host, scheme: scheme) }, .foreign, host)
        }
        for (host, scheme) in [("accounts.google.com", "https"), ("shop.test", "https"), ("auth.shop.test", "https"), ("", "javascript")] {
            var element = 0
            XCTAssertEqual(find { element = $0.control("Sign in with Google", tag: "a", host: host, scheme: scheme) }, .press(element), host)
        }
    }

    func testNestedNamesAndProviderSpecificMarkup() {
        // A link around its button: one press, on the inner element.
        var inner = 0
        XCTAssertEqual(find {
            $0.control("Sign in with Google", tag: "a", host: "shop.test", scheme: "https", rect: SignInPage.rect(x: 10, y: 100, width: 200, height: 50))
            inner = $0.control("Sign in with Google", rect: SignInPage.rect(x: 20, y: 110, width: 150, height: 30))
        }, .press(inner))
        XCTAssertEqual(find({ $0.control("GitHub", tag: "a", host: "github.com", scheme: "https") }, provider: .github), .none)
        XCTAssertEqual(find { $0.control("Sign in with Apple") }, .none)
        XCTAssertEqual(find { $0.control("Pay with Google Pay") }, .none)
        XCTAssertEqual(find({ $0.control("Star on GitHub", tag: "a", host: "github.com", scheme: "https") }, provider: .github), .none)
        XCTAssertEqual(find({ $0.control("Sign in online") }, provider: .line), .none)
        var element = 0
        XCTAssertEqual(find({ element = $0.control("LINEでログイン") }, provider: .line), .press(element))
        XCTAssertEqual(find { element = $0.control("", classes: ["abcRioButton"]) }, .press(element))
        XCTAssertEqual(find { $0.frame("https://accounts.google.com") }, .frame)
        XCTAssertEqual(find({ element = $0.control("", tag: "a", imageAlt: "네이버 아이디로 로그인", id: "naverIdLogin_loginButton", scheme: "javascript") }, provider: .naver), .press(element))
        XCTAssertEqual(find({ element = $0.control("카카오 로그인") }, provider: .kakao), .press(element))
        XCTAssertEqual(find({ $0.control("카카오페이로 결제") }, provider: .kakao), .none)
        XCTAssertEqual(find({ element = $0.control("", id: "appleid-signin") }, provider: .apple), .press(element))
    }

    func testEveryProviderInSeveralLanguages() {
        let labels: [(String, SafariSignInProvider)] = [
            ("Sign in with Apple", .apple), ("Microsoft로 로그인", .microsoft), ("Mit Microsoft anmelden", .microsoft), ("使用 Google 登录", .google),
            ("使用谷歌登录", .google), ("Continuer avec Facebook", .facebook), ("Sign in with X", .x), ("Twitterでログイン", .x),
            ("Continuar con LinkedIn", .linkedin), ("Sign in with Slack", .slack), ("Entrar com Discord", .discord),
            ("Yahoo! JAPAN IDでログイン", .yahooJapan), ("Log in with PayPal", .paypal), ("Accedi con Amazon", .amazon), ("Log in with Okta", .okta),
            ("네이버로 로그인", .naver), ("Sign in with NAVER", .naver), ("카카오로 로그인", .kakao),
            ("토스로 로그인", .toss), ("PASS 인증하기", .pass), ("Sign in with SSO", .sso), ("Use single sign-on", .sso), ("シングルサインオン", .sso),
        ]
        for (label, provider) in labels {
            var element = 0
            XCTAssertEqual(find({ element = $0.control(label) }, provider: provider), .press(element), label)
        }
    }

    func testMarkupAndSignInHostsNeedNoWording() {
        var element = 0
        XCTAssertEqual(find({ element = $0.control("", dataProvider: "google-oauth2") }), .press(element))
        XCTAssertEqual(find({ element = $0.control("", classes: ["kakaoLoginBtn"]) }, provider: .kakao), .press(element))
        XCTAssertEqual(find({ element = $0.control("", classes: ["sign-in-github"]) }, provider: .github), .press(element))
        XCTAssertEqual(find({ element = $0.control("", tag: "a", classes: ["login-naver"], host: "shop.test", scheme: "https") }, provider: .naver), .press(element))
        XCTAssertEqual(find({ element = $0.control("", tag: "a", imageAlt: "G", host: "accounts.google.com", scheme: "https") }), .press(element))
        // One class says "line", another says "login": not a LINE button.
        XCTAssertEqual(find({ $0.control("Enter", classes: ["under-line", "login-button"]) }, provider: .line), .none)
        XCTAssertEqual(find({ $0.control("Show password", classes: ["login-pass"]) }, provider: .pass), .none)
    }

    func testSocialLinksSharingAndAccountLinkingAreNeverPressed() {
        for (label, provider) in [("Share on Facebook", SafariSignInProvider.facebook), ("페이스북 공유", .facebook), ("Follow us on X", .x), ("X", .x),
                                  ("Link your Google account", .google), ("Connect your Slack", .slack), ("카카오 계정 연동", .kakao), ("LINE連携", .line),
                                  ("Join our Discord server", .discord), ("Continue with PayPal", .paypal), ("Amazon Pay", .amazon)] {
            XCTAssertEqual(find({ $0.field("password"); $0.control(label) }, provider: provider), .none, label)
        }
        XCTAssertEqual(find({ $0.field("password"); $0.control("Facebook", tag: "a", host: "www.facebook.com", scheme: "https", landmark: "footer") },
                            provider: .facebook), .none)
        XCTAssertEqual(find({ $0.field("password"); $0.control("Facebook", tag: "a", host: "www.facebook.com", scheme: "https") }, provider: .facebook), .none)
    }

    func testANameAloneCountsOnlyOnASignInPage() {
        var element = 0
        XCTAssertEqual(find { $0.control("Google") }, .none)
        XCTAssertEqual(find { $0.field("password"); element = $0.control("Google") }, .press(element))
        var page = SignInPage(shop)
        element = page.control("Google")
        XCTAssertEqual(SafariSignInRules.findButton(page.snapshot, provider: .google, siteOrigin: shop, path: "/blog/google"), .none)
        for path in ["/login", "/users/sign-in", "/users/sign_in", "/ko/signIn", "/oauth/authorize"] {
            XCTAssertEqual(SafariSignInRules.findButton(page.snapshot, provider: .google, siteOrigin: shop, path: path), .press(element), path)
        }
        // Wording wins over a bare name.
        var worded = 0
        XCTAssertEqual(find { $0.field("password"); $0.control("Google"); worded = $0.control("Sign in with Google") }, .press(worded))
        page.control("GitHub")
        XCTAssertEqual(SafariSignInRules.providers(on: page.snapshot, siteOrigin: shop, path: "/login"), [.google, .github])
    }

    // MARK: What the page asks for

    private func offer(_ path: String = "/", _ build: (inout SignInPage) -> Void) -> SafariPageOffer {
        var page = SignInPage(shop)
        build(&page)
        return SafariPageOffer(page.snapshot, siteOrigin: shop, path: path)
    }

    func testOfferFollowsTheForm() {
        XCTAssertEqual(offer { $0.field("text", autocomplete: "username"); $0.field("password", autocomplete: "current-password") }.kinds, [.login])
        // A shop's header may hold a sign-in box; the payment form is what the page is about.
        let checkout = offer {
            $0.field("text", autocomplete: "username"); $0.field("password", autocomplete: "current-password")
            $0.field("text", autocomplete: "cc-number", form: nil); $0.field("text", autocomplete: "cc-csc", form: nil)
            $0.field("text", autocomplete: "address-line1", form: nil)
        }
        XCTAssertEqual(checkout.kinds, [.card, .identity])
        XCTAssertEqual(offer { $0.field("text", autocomplete: "given-name"); $0.field("text", ariaLabel: "Passport number") }.kinds, [.passport, .identity])
        XCTAssertEqual(offer { $0.field("text", autocomplete: "one-time-code") }.kinds, [.otp])
        XCTAssertEqual(offer { _ in }.kinds, [])
    }

    func testSignUpAndChangePasswordForms() {
        let signUp = offer { $0.field("email", autocomplete: "email"); $0.field("password", autocomplete: "new-password") }
        XCTAssertTrue(signUp.isSignUp)
        XCTAssertEqual(signUp.kinds, [.login])
        let change = offer { $0.field("password", autocomplete: "current-password"); $0.field("password", autocomplete: "new-password") }
        XCTAssertFalse(change.isSignUp)
        XCTAssertFalse(offer { $0.field("password") }.isSignUp)
    }

    func testPasskeyOffers() {
        XCTAssertEqual(offer { $0.field("text", autocomplete: "USERNAME WebAuthn") }.passkey, .autofill)
        XCTAssertEqual(offer { $0.field("text", autocomplete: "username webauthn") }.passkey, .autofill)
        for label in ["Sign in with a passkey", "패스키로 로그인", "パスキーでログイン", "使用通行密钥登录"] {
            XCTAssertEqual(offer { $0.control(label) }.passkey, .button, label)
        }
        for label in ["Create a passkey", "패스키 만들기", "What is a passkey?"] { XCTAssertNil(offer { $0.control(label) }.passkey, label) }
        XCTAssertNil(offer { $0.control("Sign in with a passkey", hidden: true) }.passkey)
    }

    // MARK: Provider pages

    func testChooserPicksTheLinkedAccountOrAnotherAccount() {
        var page = SignInPage(google, text: "Choose an account. To continue, Google will share your name and email address with Shop.")
        let alice = page.control("Alice alice@example.com", tag: "div")
        page.control("Bob bob@example.com", tag: "div")
        page.control("Use another account", tag: "div")
        XCTAssertEqual(state(page), .chooser)
        XCTAssertEqual(SafariSignInRules.plan(.account, snapshot: page.snapshot, values: ["username": "Alice@Example.com"]), .press(alice))
        var other = SignInPage(google)
        other.control("bob@example.com", tag: "div")
        let another = other.control("다른 계정 사용", tag: "div")
        XCTAssertEqual(SafariSignInRules.plan(.account, snapshot: other.snapshot, values: ["username": "alice@example.com"]), .press(another))
        var none = SignInPage(google)
        none.control("bob@example.com", tag: "div")
        XCTAssertEqual(SafariSignInRules.plan(.account, snapshot: none.snapshot, values: ["username": "alice@example.com"]), .stop("wrongAccount"))
    }

    func testUsernameStepPressesOnlyNext() {
        var page = SignInPage(google)
        let email = page.field("email", name: "identifier", autocomplete: "username", form: nil)
        page.control("Forgot email?")
        page.control("Create account")
        let next = page.control("Next")
        XCTAssertEqual(state(page), .username)
        XCTAssertEqual(SafariSignInRules.plan(.username, snapshot: page.snapshot, values: ["username": "alice@example.com"]),
                       .fill([.init(element: email, value: "alice@example.com")], press: next))
        for label in ["다음", "次へ"] {
            var localized = SignInPage(google)
            let field = localized.field("email", form: nil)
            let button = localized.control(label)
            XCTAssertEqual(SafariSignInRules.plan(.username, snapshot: localized.snapshot, values: ["username": "a@b.test"]),
                           .fill([.init(element: field, value: "a@b.test")], press: button), label)
        }
    }

    func testPasswordStepRefusesAnotherSignedInAccount() {
        var page = SignInPage(google, text: "Welcome alice@example.com")
        let password = page.field("password", name: "Passwd", autocomplete: "current-password")
        let next = page.control("Next", form: 0)
        XCTAssertEqual(state(page), .password)
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: page.snapshot, values: ["username": "alice@example.com", "current-password": "pw"]),
                       .fill([.init(element: password, value: "pw")], press: next))
        page.text = "Welcome bob@example.com"
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: page.snapshot, values: ["username": "alice@example.com", "current-password": "pw"]),
                       .stop("wrongAccount"))
        // Microsoft-style read-only identity box naming another account in the page text.
        var ms = SignInPage("https://login.microsoftonline.com", text: "bob@example.com Enter password")
        ms.field("email", readOnly: true)
        ms.field("password")
        ms.control("Sign in", tag: "input", form: 0)
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: ms.snapshot, values: ["username": "alice@example.com", "current-password": "x"]),
                       .stop("wrongAccount"))
    }

    func testGitHubSingleFormFillsBothAndNeverThePasskeyButton() {
        var page = SignInPage("https://github.com")
        let login = page.field("text", name: "login", autocomplete: "username")
        let password = page.field("password", name: "password")
        let submit = page.control("Sign in", tag: "input", form: 0)
        page.control("Sign in with a passkey")
        XCTAssertEqual(state(page), .password)
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: page.snapshot, values: ["username": "alice", "current-password": "pw"]),
                       .fill([.init(element: login, value: "alice"), .init(element: password, value: "pw")], press: submit))
    }

    func testCodesFromAuthenticatorSplitBoxesAndSMS() {
        var page = SignInPage(google, text: "Get a verification code from the Google Authenticator app")
        let code = page.field("tel", name: "totpPin", autocomplete: "one-time-code")
        let next = page.control("Next", form: 0)
        XCTAssertEqual(state(page), .otp)
        XCTAssertEqual(SafariSignInRules.plan(.otp, snapshot: page.snapshot, values: ["one-time-code": "123456"]),
                       .fill([.init(element: code, value: "123456")], press: next))
        var split = SignInPage(google)
        let boxes = (0..<6).map { split.field("text", name: "otp\($0)", autocomplete: "one-time-code", maxLength: 1) }
        let verify = split.control("Verify", form: 0)
        XCTAssertEqual(SafariSignInRules.plan(.otp, snapshot: split.snapshot, values: ["one-time-code": "654321"]),
                       .fill(zip(boxes, "654321").map { SafariFillCommand.Assignment(element: $0, value: String($1)) }, press: verify))
        var sms = SignInPage(google, text: "Google sent a text message with a 6-digit verification code to your phone")
        sms.field("tel", name: "code")
        XCTAssertEqual(state(sms), .sms)
    }

    func testStopsComeBeforeCredentials() {
        var consent = SignInPage(google, text: "Shop wants to access your Google Account")
        consent.control("alice@example.com")
        consent.control("Allow")
        consent.control("Cancel")
        XCTAssertEqual(state(consent), .consent)
        // A credential field next to an approval button is still consent.
        var trap = SignInPage(google, text: "Shop wants to access your Google Account")
        trap.field("password")
        trap.control("Allow", form: 0)
        XCTAssertEqual(state(trap), .consent)
        var korean = SignInPage(google, text: "Shop 앱이 Google 계정에 액세스하려고 합니다")
        korean.control("계속")
        XCTAssertEqual(state(korean), .consent)
        var facebook = SignInPage("https://www.facebook.com", text: "Shop will receive your name and profile picture.")
        facebook.control("Continue as Alice")
        XCTAssertEqual(state(facebook), .consent)
        var captcha = SignInPage(google, text: "Type the text you hear or see")
        captcha.field("email")
        XCTAssertEqual(state(captcha), .captcha)
        var hcaptcha = SignInPage("https://github.com")
        hcaptcha.field("password")
        hcaptcha.frame("https://newassets.hcaptcha.com")
        XCTAssertEqual(state(hcaptcha), .captcha)
        XCTAssertEqual(state(SignInPage(google, text: "Use your passkey to confirm it’s really you")), .passkey)
        XCTAssertEqual(state(SignInPage(google, text: "Check your phone. Google sent a notification to your Pixel.")), .approval)
        var change = SignInPage(google)
        change.field("password", autocomplete: "new-password")
        XCTAssertEqual(state(change), .change)
        var error = SignInPage(google, text: "Wrong password. Try again or click Forgot password to reset it.")
        error.field("password")
        XCTAssertEqual(state(error), .error)
        XCTAssertEqual(state(SignInPage(google, text: "Something unrelated")), .unknown)
        // Sharing wording without an approving button is an ordinary page (Google's identifier page).
        var identifier = SignInPage(google, text: "To continue, Google will share your name and email address with Shop.")
        identifier.field("email", form: nil)
        identifier.control("Next")
        XCTAssertEqual(state(identifier), .username)
    }

    func testOnlyANamedNextButtonIsPressed() {
        // The page names the linked account, so only the submit rule can stop the step.
        let values = ["username": "alice", "current-password": "x"]
        for label in ["Allow", "Go", "허용", "Zulassen", "Autoriser", "Permitir", "Consenti", "Aceitar", "Toestaan"] {
            var page = SignInPage(google, text: "alice")
            page.field("password")
            page.control(label, form: 0)
            XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: page.snapshot, values: values), .stop("noSubmit"), label)
        }
        var two = SignInPage(google, text: "alice")
        two.field("password")
        two.control("Next", form: 0)
        two.control("Next", form: 0, rect: SignInPage.rect(x: 400))
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: two.snapshot, values: values), .stop("noSubmit"))
    }

    func testIdentityMustBeVerifiedBeforeThePassword() {
        let values = ["username": "alice", "current-password": "pw"]
        // A read-only identity box: snapshots carry no values, so the page text must name it.
        var unverified = SignInPage("https://login.microsoftonline.com", text: "Enter password")
        unverified.field("text", name: "login", readOnly: true)
        unverified.field("password")
        unverified.control("Sign in", tag: "input", form: 0)
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: unverified.snapshot, values: values), .stop("identity"))
        var verified = unverified
        verified.text = "alice Enter password"
        guard case .fill(let assignments, _) = SafariSignInRules.plan(.password, snapshot: verified.snapshot, values: values) else {
            return XCTFail("expected a fill")
        }
        XCTAssertEqual(assignments.map(\.value), ["pw"])
        // No identity box and no name on the page: not verifiable.
        var bare = SignInPage(google, text: "Enter your password")
        bare.field("password")
        bare.control("Next", form: 0)
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: bare.snapshot, values: values), .stop("identity"))
        XCTAssertEqual(SafariSignInRules.plan(.password, snapshot: bare.snapshot, values: ["current-password": "pw"]), .stop("identity"))
        XCTAssertEqual(SafariSignInRules.identityProblem("alice", pageText: "malice signed in"), "identity")
        XCTAssertNil(SafariSignInRules.identityProblem("Alice@Example.com", pageText: "Hi alice@example.com"))
    }

    func testFormlessFieldsPressOnlyNearbyFormlessButtons() {
        var otherForm = SignInPage(google)
        otherForm.field("email", form: nil)
        otherForm.control("Next", form: 0)
        XCTAssertEqual(SafariSignInRules.plan(.username, snapshot: otherForm.snapshot, values: ["username": "a@b.test"]), .stop("noSubmit"))
        var far = SignInPage(google)
        far.field("email", form: nil)
        far.control("Next", rect: SignInPage.rect(y: 2000))
        XCTAssertEqual(SafariSignInRules.plan(.username, snapshot: far.snapshot, values: ["username": "a@b.test"]), .stop("noSubmit"))
    }

    func testReturnAddressesMustBelongToTheStartingSite() {
        let google = URL(string: "https://accounts.google.com/v3/signin/identifier?continue=https%3A%2F%2Faccounts.google.com%2Fsignin%2Foauth%2Fconsent%3Fclient_id%3D1%26redirect_uri%3Dhttps%253A%252F%252Fshop.test%252Fcb")!
        XCTAssertEqual(SafariSignInRules.returnHosts(google), ["shop.test"])
        XCTAssertTrue(SafariSignInRules.returnsTo(google, siteOrigin: shop))
        XCTAssertFalse(SafariSignInRules.returnsTo(google, siteOrigin: "https://evil.test"))
        let github = URL(string: "https://github.com/login?return_to=%2Flogin%2Foauth%2Fauthorize%3Fclient_id%3D1%26redirect_uri%3Dhttps%253A%252F%252Fauth.shop.test%252Fcb")!
        XCTAssertTrue(SafariSignInRules.returnsTo(github, siteOrigin: "https://www.shop.test"))
        XCTAssertFalse(SafariSignInRules.returnsTo(github, siteOrigin: "https://other.test"))
        XCTAssertTrue(SafariSignInRules.returnsTo(URL(string: "https://accounts.google.com/challenge/pwd")!, siteOrigin: shop))
        XCTAssertFalse(SafariSignInRules.sameSite("https://shop.test.evil.test", shop))
        XCTAssertTrue(SafariSignInRules.sameSite("https://auth.shop.test", shop))
    }

    func testEveryStopHasItsOwnExplanation() {
        let fallback = SafariSignInMessages.text("rejected", provider: "Google")
        for code in ["consent", "captcha", "passkey", "approval", "sms", "change", "error", "unknown", "again", "wrongAccount", "noSubmit",
                     "stalled", "otpMissing", "expired", "locked", "appBusy", "left", "closed", "success", "finished", "none", "ambiguous", "signup",
                     "foreign", "frame", "clicked", "apple", "websiteAccess", "reprompt", "hidden", "uri", "chain", "link", "unavailable",
                     "untrusted", "missing", "noNavigation", "changed", "cancelled", "identity", "windows", "wrongSite", "handover", "frameHandover"] {
            XCTAssertNotEqual(SafariSignInMessages.text(code, provider: "Google"), fallback, code)
        }
        XCTAssertTrue(SafariSignInMessages.text("websiteAccess", provider: "Google", host: "accounts.google.com").contains("accounts.google.com"))
    }
}
