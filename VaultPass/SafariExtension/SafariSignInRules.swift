import Foundation

/// Providers whose own sign-in pages VaultPass may continue automatically after the user clicks
/// "Sign in with <provider> — <username>" in the Safari popover. Compiled into the app (policy:
/// `SafariSignInFlows`) and the Safari extension (driver), so both use one list.
///
/// Security goal: a credential for the linked provider login is released only to a page whose
/// Safari-reported top-level origin is EXACTLY one of these HTTPS origins. Exact string
/// membership rejects look-alikes (accounts.google.com.evil.test, accounts-google.com, other
/// ports, http, upper-case or punycode spellings) without any suffix logic.
nonisolated enum SafariSignInProvider: String, CaseIterable, Sendable {
    case google, apple, microsoft, github, facebook, kakao, naver, line
    case x, linkedin, slack, discord, yahooJapan = "yahoo-japan", paypal, amazon
    /// No fixed sign-in origin (every company has its own) or no web form at all: VaultPass
    /// presses the site's button and hands over. No credential is ever released for these.
    case okta, toss, pass, sso

    var origins: Set<String> {
        switch self {
        case .google: ["https://accounts.google.com"]
        case .apple: ["https://appleid.apple.com"]
        case .microsoft: ["https://login.microsoftonline.com", "https://login.live.com", "https://login.microsoft.com"]
        case .github: ["https://github.com"]
        case .facebook: ["https://www.facebook.com", "https://m.facebook.com"]
        case .kakao: ["https://accounts.kakao.com", "https://kauth.kakao.com"]
        case .naver: ["https://nid.naver.com"]
        case .line: ["https://access.line.me"]
        case .x: ["https://x.com", "https://twitter.com", "https://api.x.com", "https://api.twitter.com"]
        case .linkedin: ["https://www.linkedin.com"]
        case .slack: ["https://slack.com"]
        case .discord: ["https://discord.com"]
        case .yahooJapan: ["https://login.yahoo.co.jp"]
        case .paypal: ["https://www.paypal.com"]
        case .amazon: ["https://www.amazon.com", "https://www.amazon.co.jp", "https://www.amazon.co.uk", "https://www.amazon.de",
                       "https://www.amazon.fr", "https://www.amazon.it", "https://www.amazon.es", "https://www.amazon.com.br"]
        case .okta, .toss, .pass, .sso: []
        }
    }

    /// Apple's web form is served from a cross-origin frame (and Safari may offer its own
    /// system sheet instead). VaultPass fills top frames only, so for Apple it presses the site's
    /// button and hands over; no Apple credential is ever released.
    var fillsCredentials: Bool { self != .apple && !origins.isEmpty }

    var name: String {
        switch self {
        case .google: "Google"
        case .apple: "Apple"
        case .microsoft: "Microsoft"
        case .github: "GitHub"
        case .facebook: "Facebook"
        case .kakao: "Kakao"
        case .naver: "NAVER"
        case .line: "LINE"
        case .x: "X"
        case .linkedin: "LinkedIn"
        case .slack: "Slack"
        case .discord: "Discord"
        case .yahooJapan: "Yahoo! JAPAN"
        case .paypal: "PayPal"
        case .amazon: "Amazon"
        case .okta: "Okta"
        case .toss: "Toss"
        case .pass: "PASS"
        case .sso: "single sign-on"
        }
    }

    /// How the provider's name appears on a site's button (Latin script as whole words).
    var words: [String] {
        switch self {
        case .google: ["google", "구글", "グーグル", "谷歌"]
        case .apple: ["apple", "애플", "アップル", "苹果", "蘋果"]
        case .microsoft: ["microsoft", "마이크로소프트", "マイクロソフト", "微软", "微軟"]
        case .github: ["github", "깃허브"]
        case .facebook: ["facebook", "페이스북", "フェイスブック", "脸书", "臉書"]
        case .kakao: ["kakao", "kakaotalk", "카카오", "カカオ"]
        case .naver: ["naver", "네이버", "ネイバー"]
        case .line: ["line"]
        case .x: ["x", "twitter", "엑스로", "트위터", "ツイッター", "推特"]
        case .linkedin: ["linkedin", "링크드인", "リンクトイン", "领英", "領英"]
        case .slack: ["slack", "슬랙"]
        case .discord: ["discord", "디스코드", "ディスコード"]
        case .yahooJapan: ["yahoo! japan", "yahoo!japan", "yahoo japan", "ヤフー"]
        case .paypal: ["paypal", "페이팔", "ペイパル", "贝宝"]
        case .amazon: ["amazon", "아마존", "アマゾン", "亚马逊", "亞馬遜"]
        case .okta: ["okta"]
        case .toss: ["toss", "토스"]
        case .pass: ["pass 인증", "pass로", "pass 로", "pass 앱", "pass앱", "pass인증", "패스 인증", "패스로", "패스 앱"]
        case .sso: ["sso", "saml", "single sign-on", "single sign on", "enterprise sign-in", "통합 로그인", "통합로그인", "シングルサインオン",
                    "单点登录", "單一登入", "單一簽入", "einmaliges anmelden", "authentification unique", "inicio de sesión único"]
        }
    }

    /// Names that alone, as a button's whole label, can only mean the provider. "X" closes
    /// dialogs on many sites, so the letter needs sign-in wording next to it.
    var nameOnlyWords: [String] {
        switch self {
        case .x: ["twitter", "트위터", "ツイッター", "x (twitter)", "twitter / x"]
        case .pass: []
        case .sso: ["sso", "saml", "single sign-on", "single sign on", "saml sso"]
        default: words
        }
    }

    /// Phrases naming the provider that are not a sign-in (payments, stores, repositories).
    var exclude: [String] {
        switch self {
        case .google: ["google pay", "google play", "google maps", "google calendar", "google drive"]
        case .apple: ["apple pay", "apple music", "apple tv", "app store", "apple watch"]
        case .microsoft: ["microsoft store", "microsoft edge"]
        case .github: ["star", "fork", "sponsor", "view on github", "github repository"]
        case .facebook: ["like", "messenger", "facebook page"]
        case .kakao: ["kakaopay", "kakao pay", "카카오페이", "카카오톡 공유", "카카오톡 채널", "채널 추가", "kakao channel"]
        case .naver: ["네이버페이", "네이버 페이", "naver pay", "네이버 블로그", "naver blog", "네이버 예약"]
        case .line: ["line pay", "line official", "line works", "友だち追加", "友達追加", "add friend"]
        case .x: ["post on x", "tweet", "ツイート", "트윗"]
        case .linkedin: ["linkedin page"]
        case .slack: ["add to slack", "slack community", "join our slack", "join slack"]
        case .discord: ["discord server", "discord community", "join our discord", "join discord"]
        case .yahooJapan: ["yahoo!ショッピング", "paypay"]
        // "Continue with PayPal" on a shop is a payment, not a sign-in.
        case .paypal: ["pay with", "checkout", "check out", "continue with paypal", "continue to paypal", "buy", "결제", "支払", "支付", "付款", "bezahlen",
                       "payer", "pagar", "paga con"]
        case .amazon: ["amazon pay", "amazon music", "amazon prime", "buy on amazon", "amazon store", "amazonで購入", "amazonペイ"]
        case .okta: []
        case .sso: ["documentation", "docs", "learn more", "pricing", "help", "what is", "configure", "set up"]
        case .toss: ["토스페이", "toss pay", "tosspay", "toss payments", "토스증권"]
        case .pass: ["boarding pass", "day pass", "season pass"]
        }
    }

    /// Ids and class names that provider SDKs put on their buttons, compared as written.
    var markers: Set<String> {
        switch self {
        case .google: ["abcRioButton", "google-signin", "btn-google", "gsi-material-button"]
        case .apple: ["appleid-signin", "signin-with-apple-button", "btn-apple"]
        case .microsoft: ["btn-microsoft"]
        case .github: ["btn-github"]
        case .facebook: ["btn-facebook", "fb-login-button"]
        case .kakao: ["btn-kakao", "kakao-login", "kakao-login-btn"]
        case .naver: ["naverIdLogin", "naverIdLogin_loginButton", "naver_id_login", "btn-naver"]
        case .line: ["btn-line"]
        case .x: ["btn-twitter"]
        case .linkedin: ["btn-linkedin"]
        case .slack: ["btn-slack"]
        case .discord: ["btn-discord"]
        case .yahooJapan: ["btn-yahoo", "yjid-login"]
        case .paypal: ["lippButton"]
        case .amazon: ["LoginWithAmazon", "btn-amazon"]
        case .okta: ["btn-okta"]
        case .toss, .pass, .sso: []
        }
    }

    /// The provider's name as it appears inside ids, classes and data attributes
    /// ("login-google", "google_oauth2", "kakaoLoginBtn"), in lower case.
    var slugs: Set<String> {
        switch self {
        case .x: ["twitter"]
        // "pass" in markup almost always means a password.
        case .pass: []
        case .apple: ["apple", "appleid"]
        case .microsoft: ["microsoft", "azure", "azuread", "entra", "msft", "microsoftonline"]
        case .yahooJapan: ["yahoojapan", "yahoojp", "yjid"]
        case .sso: ["sso", "saml"]
        default: [rawValue]
        }
    }

    /// Hosts that exist only to sign in: a link there needs no wording. The providers' main
    /// sites are not in this list, because a link to them is usually a profile page.
    var signInHosts: Set<String> {
        switch self {
        case .google: ["accounts.google.com"]
        case .apple: ["appleid.apple.com"]
        case .microsoft: ["login.microsoftonline.com", "login.live.com", "login.microsoft.com"]
        case .kakao: ["accounts.kakao.com", "kauth.kakao.com"]
        case .naver: ["nid.naver.com"]
        case .line: ["access.line.me"]
        case .yahooJapan: ["login.yahoo.co.jp", "auth.login.yahoo.co.jp"]
        default: []
        }
    }

    /// Parent domains whose subdomains are companies' own sign-in pages.
    var tenantDomains: [String] {
        switch self {
        case .okta, .sso: ["okta.com", "oktapreview.com", "okta-emea.com"]
        case .slack: ["slack.com"]
        default: []
        }
    }

    /// Origins of the provider's own button frames (Google Identity Services, Facebook).
    var frameOrigins: Set<String> {
        switch self {
        case .google: ["https://accounts.google.com"]
        case .apple: ["https://appleid.apple.com"]
        case .facebook: ["https://www.facebook.com"]
        default: []
        }
    }

    static func forOrigin(_ origin: String) -> SafariSignInProvider? {
        allCases.first { $0.origins.contains(origin) }
    }

    /// The provider that a "Sign in with" text on an item names ("Google", "카카오"), or nil.
    static func named(_ text: String) -> SafariSignInProvider? {
        let label = SafariSignInRules.normal(text)
        let exact = allCases.filter { provider in
            SafariSignInRules.normal(provider.name) == label || provider.rawValue == label || provider.words.contains(label)
                || (provider == .pass && ["pass", "패스"].contains(label))
        }
        return exact.count == 1 ? exact[0] : nil
    }
}

/// Steps on the provider's pages. Each may be used at most once per flow: retrying a rejected
/// password risks locking the account, so a repeated request is refused.
nonisolated enum SafariSignInStep: String, CaseIterable, Sendable {
    case account, username, password, otp
}

/// What a provider page asks for. Everything except the four step states is a stop.
nonisolated enum SafariSignInPageState: String, Sendable {
    case consent, captcha, passkey, approval, error, change, password, otp, sms, username, chooser, unknown

    var step: SafariSignInStep? {
        switch self {
        case .chooser: .account
        case .username: .username
        case .password: .password
        case .otp: .otp
        default: nil
        }
    }
}

nonisolated struct SafariSignInView: Equatable, Sendable {
    let state: SafariSignInPageState
    /// Changes when the page moves on: state, path, field shape and account tiles.
    let signature: String
}

/// Result of looking for the provider's button on the starting site.
nonisolated enum SafariSignInButton: Equatable, Sendable {
    case press(Int)
    case ambiguous, none, signup, foreign, frame
}

/// What to do for one released step, planned on one snapshot. Values live only in the plan.
nonisolated enum SafariSignInPlan: Equatable, Sendable {
    case fill([SafariFillCommand.Assignment], press: Int)
    case press(Int)
    /// A reason code for `SafariSignInMessages`.
    case stop(String)
}

/// Pure sign-in rules on page snapshots: no page script decides anything.
nonisolated enum SafariSignInRules {
    /// More candidates than this are ambiguous anyway.
    static let candidateLimit = 40

    // MARK: Vocabulary (lower case, NFKC): en, ko, ja, zh, de, fr, es, it, pt, nl.

    static let signIn = ["sign in", "sign-in", "signin", "log in", "log-in", "login", "continue with", "connect with", "sign on",
                         "로그인", "계속하기", "으로 계속", "인증하기", "登录", "登陆", "登入", "登錄", "继续使用", "繼續使用", "로 계속", "시작하기",
                         "ログイン", "サインイン", "で続ける", "で続行", "でつづける",
                         "anmelden", "einloggen", "weiter mit", "fortfahren mit",
                         "se connecter", "connexion", "continuer avec",
                         "iniciar sesión", "inicia sesión", "continuar con", "acceder con", "ingresar con",
                         "accedi", "continua con", "entrar com", "continuar com", "fazer login", "iniciar sessão",
                         "inloggen", "aanmelden", "doorgaan met"]
    static let signUp = ["sign up", "sign-up", "signup", "register", "create account", "create an account", "join",
                         "회원가입", "가입", "注册", "註冊", "新規登録", "登録", "アカウント作成",
                         "registrieren", "konto erstellen", "s'inscrire", "inscription", "créer un compte",
                         "registrarse", "regístrate", "crear cuenta", "crear una cuenta", "registrati", "crea account", "crea un account",
                         "cadastre", "cadastrar", "criar conta", "registre-se", "registreren", "account aanmaken"]
    static let next = ["next", "continue", "sign in", "log in", "login", "verify", "submit",
                       "다음", "계속", "로그인", "확인", "下一步", "继续", "繼續", "登录", "登入", "验证", "驗證", "次へ", "続行", "ログイン", "サインイン", "確認",
                       "weiter", "anmelden", "bestätigen", "suivant", "continuer", "se connecter", "valider", "vérifier",
                       "siguiente", "continuar", "iniciar sesión", "verificar", "avanti", "continua", "accedi", "verifica",
                       "avançar", "próximo", "entrar", "volgende", "doorgaan", "inloggen", "verifiëren"]
    static let avoid = ["forgot", "reset", "trouble", "help", "another way", "try another", "passkey", "security key", "qr code",
                        "magic link", "email me", "send code", "text me", "cancel", "back",
                        "찾기", "잊", "다른 방법", "취소", "忘记", "忘記", "其他方式", "取消", "验证码", "驗證碼", "通行密钥", "通行金鑰", "扫码", "掃碼", "忘れ", "別の方法", "キャンセル",
                        "vergessen", "abbrechen", "oublié", "annuler", "olvidaste", "cancelar", "dimenticat", "annulla",
                        "esqueceu", "vergeten", "annuleren"]
    static let another = ["其他帐号", "其他账号", "其他帳號", "其他帳戶", "其他账户", "use another account", "use a different account", "another account", "different account", "add account",
                          "다른 계정", "別のアカウント", "anderes konto", "autre compte", "otra cuenta", "altro account",
                          "outra conta", "ander account"]
    static let consent = ["想要访问", "想要存取", "请求访问", "要求存取", "请求授权", "wants to access", "wants access", "would like to access", "will allow", "allow access", "grant access",
                          "is requesting", "will share", "will receive", "wants to use your", "authorize",
                          "액세스하려고", "권한", "공유합니다", "제공합니다", "동의하고 계속",
                          "アクセスをリクエスト", "にアクセス", "共有します", "許可",
                          "möchte auf", "zugriff", "souhaite accéder", "partagera", "quiere acceder", "compartirá",
                          "vuole accedere", "condividerà", "quer acessar", "compartilhará", "wil toegang"]
    /// Approval wording: never pressed by VaultPass, in any step.
    static let grant = ["allow", "authorize", "authorise", "accept", "approve", "grant", "agree", "consent", "continue as", "trust",
                        "허용", "동의", "승인", "수락", "允许", "允許", "授权", "授權", "批准", "接受", "許可", "同意", "承認", "承諾",
                        "zulassen", "erlauben", "autorisieren", "akzeptieren", "zustimmen", "genehmigen",
                        "autoriser", "accepter", "approuver", "j'accepte", "permitir", "autorizar", "aceptar", "aprobar",
                        "consenti", "autorizza", "accetta", "approva", "aceitar", "aprovar",
                        "toestaan", "autoriseren", "accepteren", "goedkeuren", "akkoord"]
    /// Buttons that confirm a consent screen besides explicit approval wording.
    static let proceed = ["continue", "confirm", "继续", "繼續", "계속", "続行", "weiter", "continuer", "continuar", "continua", "doorgaan"]
    static let passkey = ["passkey", "security key", "use your phone or tablet", "touch id", "face id", "windows hello",
                          "패스키", "보안 키", "通行密钥", "通行金鑰", "安全密钥", "安全金鑰", "パスキー", "セキュリティ キー", "セキュリティキー", "sicherheitsschlüssel",
                          "clé de sécurité", "llave de seguridad", "chiave di sicurezza", "chave de segurança", "beveiligingssleutel"]
    static let approval = ["check your phone", "approve sign in", "approve the sign-in", "approve the request", "tap yes",
                           "open the authenticator app", "confirm it's you",
                           "在手机上确认", "查看你的手机", "查看您的手機", "휴대전화를 확인", "휴대폰을 확인", "로그인 요청을 승인", "スマートフォンを確認", "サインイン要求を承認",
                           "handy prüfen", "vérifiez votre téléphone", "revisa tu teléfono", "controlla il telefono",
                           "verifique seu telefone", "controleer je telefoon"]
    static let authenticator = ["authenticator", "authentication app", "인증 앱", "身份验证器", "驗證器", "otp 앱", "인증기", "認証アプリ", "authentifizierungs",
                                "application d'authentification", "aplicación de autenticación", "app di autenticazione",
                                "aplicativo autenticador", "authenticatie-app", "two-factor app", "2fa app", "totp"]
    static let sms = ["text message", "sms", "sent a code", "sent to your phone", "we sent", "emailed", "문자", "메시지로", "短信", "簡訊", "发送至", "已傳送",
                      "ショートメッセージ", "メールで", "per sms", "par sms", "por sms", "via sms", "por correo"]
    static let change = ["change your password", "change password", "update your password", "create a new password", "new password",
                         "비밀번호 변경", "새 비밀번호", "修改密码", "更改密碼", "新密码", "新密碼", "パスワードを変更", "新しいパスワード", "passwort ändern", "neues passwort",
                         "changer votre mot de passe", "nouveau mot de passe", "cambiar contraseña", "nueva contraseña",
                         "cambia password", "nuova password", "alterar senha", "nova senha", "wachtwoord wijzigen", "nieuw wachtwoord"]
    static let captcha = ["captcha", "人机验证", "真人驗證", "type the text you hear or see", "자동입력 방지", "画像認証", "i'm not a robot"]
    /// Visible error wording (the snapshot carries text, not alert roles).
    static let errors = ["wrong password", "incorrect password", "password is incorrect", "password was incorrect",
                         "incorrect username or password", "couldn't find your", "could not find your", "doesn't exist",
                         "account or password is incorrect", "enter a valid", "too many attempts", "try again later",
                         "密码错误", "密码不正确", "密碼錯誤", "密碼不正確", "找不到您的", "请稍后再试", "請稍後再試", "잘못된 비밀번호", "비밀번호가 잘못", "비밀번호가 올바르지", "찾을 수 없습니다", "잠시 후 다시",
                         "パスワードが正しくありません", "パスワードが間違って", "見つかりません", "しばらくしてから",
                         "falsches passwort", "passwort ist falsch", "mot de passe incorrect", "contraseña incorrecta",
                         "password errata", "password non corretta", "senha incorreta", "wachtwoord is onjuist", "onjuist wachtwoord"]
    /// Never a sign-in, whatever else the label says: sharing and following.
    static let social = ["share", "follow", "follow us", "subscribe", "invite", "공유", "팔로우", "구독", "シェア", "共有", "フォロー", "分享", "关注", "關注",
                         "teilen", "folgen", "abonnieren", "partager", "suivre", "compartir", "síguenos", "seguir en", "condividi", "seguici",
                         "compartilhar", "compartilhe", "siga-nos"]
    /// Adding a provider to an account that is already signed in (or removing it).
    static let linking = ["link account", "link your", "link my", "link a ", "linked", "unlink", "connect account", "connect your", "disconnect", "add account",
                          "연동", "연결", "連携", "紐付け", "绑定", "綁定", "关联", "關聯", "解绑",
                          "verknüpfen", "verbinden", "trennen", "associer", "lier", "dissocier", "vincular", "desvincular", "collega", "scollega"]
    /// Buttons that sign in with a passkey, and wording for creating one instead.
    static let passkeyButton = ["passkey", "passkeys", "패스키", "パスキー", "通行密钥", "通行密鑰", "通行金鑰", "clé d'accès", "clé d'identification",
                                "llave de acceso", "clave de acceso", "chave de acesso"]
    static let passkeySetup = ["create", "add", "set up", "setup", "register", "manage", "learn more", "what is", "만들기", "등록", "추가", "관리",
                               "作成", "登録", "追加", "管理", "创建", "建立", "添加", "新增", "erstellen", "hinzufügen", "créer", "ajouter", "crear", "añadir",
                               "crea", "aggiungi", "criar", "adicionar"]
    static let adMarkers = ["advert", "sponsor", "google_ads", "div-gpt-ad", "adsbygoogle"]

    // MARK: Text

    static func normal(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        return folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Latin phrases as whole words ("line" never matches "online"); other scripts as
    /// substrings, since they do not separate words with spaces. `text` must be `normal`.
    static func has(_ text: String, _ phrases: [String]) -> Bool {
        phrases.contains { phrase in
            guard phrase.allSatisfy(\.isASCII) else { return text.contains(phrase) }
            var start = text.startIndex
            while let range = text.range(of: phrase, range: start..<text.endIndex) {
                let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
                let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
                if !isWordCharacter(before) && !isWordCharacter(after) { return true }
                start = text.index(after: range.lowerBound)
            }
            return false
        }
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        guard let character, character.isASCII else { return false }
        return character.isLetter || character.isNumber
    }

    static func emails(_ text: String) -> [String] {
        let pattern = #/[a-z0-9._%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}/#
        return text.lowercased().matches(of: pattern).map { String($0.output) }
    }

    static func controlLabel(_ control: SafariControlSnapshot) -> String {
        normal([control.ariaLabel, control.title, control.dataProvider, control.text, control.imageAlt].joined(separator: " "))
    }

    // MARK: Visibility

    /// Visible, on the page horizontally, not clipped, not covered, not transparent:
    /// off-canvas, microscopic or covered elements are a known way to make a script act on
    /// something the user cannot see.
    static func usable(_ rect: SafariRect, _ visibility: SafariVisibility, viewport: SafariRect) -> Bool {
        guard visibility.rendered, !visibility.hiddenByStyle, !visibility.clipped, visibility.opacity >= 0.1,
              visibility.visibleRect.width >= 4, visibility.visibleRect.height >= 4,
              rect.maxX > 0, rect.x < viewport.width else { return false }
        return visibility.sampledPoints == 0 || visibility.ownPoints > 0
    }

    static func usable(_ field: SafariFieldSnapshot, in snapshot: SafariPageSnapshot) -> Bool {
        !field.disabled && usable(field.rect, field.visibility, viewport: snapshot.viewport)
    }

    static func usable(_ control: SafariControlSnapshot, in snapshot: SafariPageSnapshot) -> Bool {
        !control.disabled && usable(control.rect, control.visibility, viewport: snapshot.viewport)
    }

    // MARK: The site's provider button

    /// A control with its label worked out once: one page is searched for many providers.
    nonisolated struct Candidate: Sendable {
        let control: SafariControlSnapshot
        let label: String
        /// Lower-case parts of the id and of each class ("kakaoLoginBtn" → kakao, login, btn).
        let tokens: [Set<String>]
        let isSignIn: Bool
        let isSignUp: Bool
    }

    /// Controls that could be a sign-in button at all. Left out: anything invisible, adverts,
    /// footer links (social profiles), sharing, and linking an account already signed in.
    static func signInCandidates(_ snapshot: SafariPageSnapshot) -> [Candidate] {
        snapshot.controls.compactMap { control in
            guard control.landmark != "footer", usable(control, in: snapshot) else { return nil }
            let names = [control.idAttribute] + control.classes
            if names.contains(where: { name in let lower = name.lowercased(); return adMarkers.contains { lower.contains($0) } }) { return nil }
            let label = controlLabel(control)
            guard !has(label, social) else { return nil }
            let isSignIn = has(label, signIn)
            guard isSignIn || !has(label, linking) else { return nil }
            return Candidate(control: control, label: label, tokens: names.map(tokens), isSignIn: isSignIn,
                             isSignUp: has(label, signUp) && !isSignIn)
        }
    }

    private static let signInTokens: Set<String> = ["login", "logon", "signin", "oauth", "oauth2", "openid", "oidc", "sso", "auth", "sns"]

    static func tokens(_ name: String) -> Set<String> {
        var parts: [String] = []
        var current = ""
        var previousLower = false
        func close() {
            if !current.isEmpty { parts.append(current) }
            current = ""
        }
        for character in name {
            guard character.isASCII, character.isLetter || character.isNumber else {
                close()
                previousLower = false
                continue
            }
            if character.isUppercase && previousLower { close() }
            current += character.lowercased()
            previousLower = character.isLowercase
        }
        close()
        // "sign-in", "log_in" and "signIn" are one word in two parts.
        let joined = zip(parts, parts.dropFirst()).map { $0 + $1 }.filter(["signin", "login", "signon", "logon"].contains)
        return Set(parts + joined)
    }

    /// Markup that only a sign-in button carries: the provider's SDK names, its data
    /// attribute, "google" together with "login" in one id or class, or a link to its sign-in host.
    private static func hasMarkup(_ candidate: Candidate, provider: SafariSignInProvider) -> Bool {
        let control = candidate.control
        if provider.markers.contains(control.idAttribute) || !provider.markers.isDisjoint(with: control.classes) { return true }
        if control.dataProvider == provider.rawValue || !provider.slugs.isDisjoint(with: tokens(control.dataProvider)) { return true }
        if provider.signInHosts.contains(control.hrefHost) || provider.signInHosts.contains(control.formActionHost) { return true }
        // "sso" names both the provider and the act; it needs a second sign-in word.
        let acts = signInTokens.subtracting(provider.slugs)
        return candidate.tokens.contains { !provider.slugs.isDisjoint(with: $0) && !acts.isDisjoint(with: $0) }
    }

    /// The address or the fields say "sign in" (`path` is Safari's, not the page's): only there
    /// does a button saying just "Google" mean "sign in with Google".
    static func isSignInPage(_ snapshot: SafariPageSnapshot, path: String) -> Bool {
        guard SafariPageAnalysis.newPasswordForm(snapshot) == nil else { return false }
        if path.split(separator: "/").contains(where: { !signInTokens.isDisjoint(with: tokens(String($0))) }) { return true }
        return snapshot.fields.contains { field in
            usable(field, in: snapshot) && (isPassword(field) || field.autocomplete.contains("username") || field.autocomplete.contains("webauthn"))
        }
    }

    /// The one confident "Sign in with <provider>" control on the starting site, or why not.
    static func findButton(_ snapshot: SafariPageSnapshot, provider: SafariSignInProvider, siteOrigin: String,
                           path: String = "/") -> SafariSignInButton {
        findButton(snapshot, provider: provider, siteOrigin: siteOrigin, candidates: signInCandidates(snapshot),
                   namesSuffice: isSignInPage(snapshot, path: path))
    }

    /// Every provider with a button (or its own frame) on the page.
    static func providers(on snapshot: SafariPageSnapshot, siteOrigin: String, path: String = "/") -> Set<SafariSignInProvider> {
        let candidates = signInCandidates(snapshot)
        let namesSuffice = isSignInPage(snapshot, path: path)
        return Set(SafariSignInProvider.allCases.filter { provider in
            switch findButton(snapshot, provider: provider, siteOrigin: siteOrigin, candidates: candidates, namesSuffice: namesSuffice) {
            case .press, .frame, .ambiguous: true
            case .none, .signup, .foreign: false
            }
        })
    }

    private static func findButton(_ snapshot: SafariPageSnapshot, provider: SafariSignInProvider, siteOrigin: String,
                                   candidates: [Candidate], namesSuffice: Bool) -> SafariSignInButton {
        var certain: [SafariControlSnapshot] = [], named: [SafariControlSnapshot] = []
        var signups = 0, foreign = 0
        for candidate in candidates {
            let label = candidate.label, control = candidate.control
            if has(label, provider.exclude) { continue }
            let marked = hasMarkup(candidate, provider: provider)
            let mentioned = has(label, provider.words)
            guard mentioned || marked else { continue }
            if candidate.isSignUp { signups += 1; continue }
            // A name alone (an icon labelled "Google", a link to a profile) is not enough
            // without SDK markup, unless the page is a sign-in page and the label says nothing else.
            // "Single sign-on" is sign-in wording by itself.
            let saysSignIn = mentioned && (candidate.isSignIn || provider == .sso)
            let nameAlone = !marked && !saysSignIn
            if nameAlone {
                guard namesSuffice, control.landmark.isEmpty, provider.nameOnlyWords.contains(label),
                      control.hrefHost.isEmpty || staysOnSite(control.hrefHost, siteOrigin) else { continue }
            }
            guard allowedTarget(control, provider: provider, siteOrigin: siteOrigin) else { foreign += 1; continue }
            if nameAlone { named.append(control) } else { certain.append(control) }
            if certain.count + named.count > candidateLimit { return .ambiguous }
        }
        let found = innermost(certain.isEmpty ? named : certain)
        if found.count > 1 { return .ambiguous }
        if let only = found.first { return .press(only.element) }
        let framed = snapshot.frames.contains { provider.frameOrigins.contains($0.srcOrigin) && usable($0.rect, $0.visibility, viewport: snapshot.viewport) }
        if framed { return .frame }
        if foreign > 0 { return .foreign }
        if signups > 0 { return .signup }
        return .none
    }

    private static func staysOnSite(_ hostAndPort: String, _ siteOrigin: String) -> Bool {
        guard let host = URLComponents(string: "https://" + hostAndPort)?.host else { return false }
        return sameSiteHost(host, siteOrigin)
    }

    /// Same host, another host of the same registrable domain, or the provider's sign-in hosts.
    /// Anything else (ads, trackers, look-alike hosts) is refused. Script links stay on the page.
    static func allowedTarget(_ control: SafariControlSnapshot, provider: SafariSignInProvider, siteOrigin: String) -> Bool {
        let scheme = control.hrefScheme.lowercased()
        guard !control.hrefHost.isEmpty, ["http", "https"].contains(scheme) else { return true }
        guard let site = URLComponents(string: siteOrigin), let siteHost = site.host?.lowercased() else { return false }
        let host = control.hrefHost.lowercased()
        let sitePort = site.port.map { ":\($0)" } ?? ""
        if scheme == site.scheme && (host == siteHost + sitePort || host == siteHost) { return true }
        guard scheme == "https" else { return false }
        if provider.origins.contains("https://" + host) || provider.signInHosts.contains(host) { return true }
        if provider.tenantDomains.contains(where: { host.hasSuffix("." + $0) }) { return true }
        // A port other than the site's own is another server.
        return !host.contains(":") && sameSiteHost(host, siteOrigin)
    }

    /// Nested candidates with one label (a link around its button): keep the innermost by
    /// geometry, since the snapshot carries no ancestry. Linear per candidate pair, bounded.
    static func innermost(_ controls: [SafariControlSnapshot]) -> [SafariControlSnapshot] {
        controls.filter { outer in
            !controls.contains { inner in
                inner.element != outer.element && controlLabel(inner) == controlLabel(outer) && contains(outer.rect, inner.rect)
                    && inner.rect.width * inner.rect.height < outer.rect.width * outer.rect.height
            }
        }
    }

    private static func contains(_ outer: SafariRect, _ inner: SafariRect) -> Bool {
        inner.x >= outer.x && inner.y >= outer.y && inner.maxX <= outer.maxX && inner.maxY <= outer.maxY
    }

    // MARK: Provider pages

    static func isPassword(_ field: SafariFieldSnapshot) -> Bool { field.tag == "input" && field.type == "password" }

    static func isCode(_ field: SafariFieldSnapshot) -> Bool {
        guard field.tag == "input", ["text", "tel", "number", ""].contains(field.type) else { return false }
        if field.autocomplete.lowercased().contains("one-time-code") { return true }
        let hint = [field.name, field.idAttribute, field.ariaLabel].joined(separator: " ").lowercased()
        if hint.contains("captcha") { return false }
        return hint.contains(#/(otp|totp|2fa|mfa|one.?time|verification.?code|auth.?code|app_otp|pin_code|\bcode\b)/#)
    }

    static func isUser(_ field: SafariFieldSnapshot) -> Bool {
        guard field.tag == "input", ["text", "email", "tel", ""].contains(field.type), !isCode(field) else { return false }
        let auto = field.autocomplete.lowercased()
        if auto.contains(#/\b(username|email)\b/#) || field.type == "email" { return true }
        let hint = [field.name, field.idAttribute, field.ariaLabel].joined(separator: " ").lowercased()
        if !hint.contains("search"), [field.label, field.ariaLabel, field.placeholder].contains(where: {
            ["아이디", "로그인 아이디", "이메일 또는 아이디", "아이디 또는 이메일"].contains($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }) { return true }
        return !hint.contains("search") && hint.contains(#/(user|login|email|identifier|account|mail|phone|loginfmt|session\[)/#)
    }

    /// Account tiles: controls whose name holds an email address, except "use another account".
    static func tiles(_ snapshot: SafariPageSnapshot) -> [(control: SafariControlSnapshot, emails: [String])] {
        var result: [(control: SafariControlSnapshot, emails: [String])] = []
        for control in snapshot.controls where result.count < candidateLimit {
            let label = controlLabel(control)
            guard !has(label, another) else { continue }
            let found = emails(label)
            if !found.isEmpty && usable(control, in: snapshot) { result.append((control, found)) }
        }
        let kept = Set(innermost(result.map { $0.control }).map(\.element))
        return result.filter { kept.contains($0.control.element) }
    }

    private static func consentScreen(_ text: String, _ snapshot: SafariPageSnapshot) -> Bool {
        // Some providers print "will share your name…" on ordinary sign-in pages too; a consent
        // screen is that wording plus a button that would approve it.
        guard has(text, consent) else { return false }
        return snapshot.controls.contains { control in
            let label = controlLabel(control)
            return usable(control, in: snapshot) && (has(label, grant) || has(label, proceed))
        }
    }

    private static func captchaPresent(_ text: String, _ snapshot: SafariPageSnapshot) -> Bool {
        if has(text, captcha) { return true }
        let frameHosts = ["hcaptcha.com", "challenges.cloudflare.com", "arkoselabs.com", "funcaptcha.com", "recaptcha.net"]
        if snapshot.frames.contains(where: { frame in
            let host = URLComponents(string: frame.srcOrigin)?.host?.lowercased() ?? ""
            return frameHosts.contains { host == $0 || host.hasSuffix("." + $0) } && usable(frame.rect, frame.visibility, viewport: snapshot.viewport)
        }) { return true }
        if snapshot.fields.contains(where: { $0.hint.lowercased().contains("captcha") && usable($0, in: snapshot) }) { return true }
        return snapshot.controls.contains { control in
            control.classes.contains { $0.lowercased().contains("captcha") } && usable(control, in: snapshot)
        }
    }

    /// What the provider page asks for now. Consent and other stops come first, before any
    /// credential field, so a form holding a field and an approval button is a stop.
    static func classify(_ snapshot: SafariPageSnapshot, path: String) -> SafariSignInView {
        let text = normal(snapshot.pageText)
        let inputs = snapshot.fields.filter { usable($0, in: snapshot) }
        let passwords = inputs.filter(isPassword)
        let codes = inputs.filter(isCode)
        let users = inputs.filter(isUser)
        let tileCount = tiles(snapshot).count
        let shape = ([path, String(tileCount)] + inputs.map { "\($0.type):\($0.name):\($0.idAttribute)" }).joined(separator: "|")
        func view(_ state: SafariSignInPageState) -> SafariSignInView { SafariSignInView(state: state, signature: state.rawValue + "|" + shape) }
        if consentScreen(text, snapshot) { return view(.consent) }
        if captchaPresent(text, snapshot) { return view(.captcha) }
        let fieldCount = passwords.count + codes.count + users.count
        if fieldCount == 0 && has(text, passkey) { return view(.passkey) }
        if fieldCount == 0 && has(text, approval) { return view(.approval) }
        if has(text, errors) { return view(.error) }
        if passwords.contains(where: { $0.autocomplete.lowercased().contains("new-password") }) || (!passwords.isEmpty && has(text, change)) {
            return view(.change)
        }
        if !passwords.isEmpty { return view(.password) }
        if !codes.isEmpty { return view(has(text, authenticator) || !has(text, sms) ? .otp : .sms) }
        if !users.isEmpty { return view(.username) }
        if tileCount > 0 { return view(.chooser) }
        return view(.unknown)
    }

    // MARK: Steps

    /// The one control named Next / Sign in for `field`: in its form, else outside any form.
    /// Approval, sign-up, forgot, cancel and "another account" wording is never pressed; more
    /// than one candidate means stop.
    static func submit(for field: SafariFieldSnapshot, in snapshot: SafariPageSnapshot) -> Int? {
        let named = snapshot.controls.filter { control in
            let label = controlLabel(control)
            return usable(control, in: snapshot) && has(label, next) && !has(label, avoid) && !has(label, signUp)
                && !has(label, another) && !has(label, grant)
        }
        // The snapshot carries no ancestry: the field's own form first; outside any form, only
        // form-less controls close to the field (never a button of another form).
        let inForm = field.form.map { form in named.filter { $0.form == form } } ?? []
        let scope = inForm.isEmpty ? named.filter { $0.form == nil && near($0.rect, field.rect) } : inForm
        return scope.count == 1 ? scope[0].element : nil
    }

    /// Within one block of the sign-in form: horizontally overlapping (with slack) and at most
    /// 320 points away vertically.
    static func near(_ control: SafariRect, _ field: SafariRect) -> Bool {
        let horizontal = control.x <= field.maxX + 240 && control.maxX >= field.x - 240
        let vertical = control.y <= field.maxY + 320 && control.maxY >= field.y - 320
        return horizontal && vertical
    }

    /// nil when the page text shows the linked account; "wrongAccount" when it shows another
    /// email address; "identity" when the account cannot be verified at all.
    static func identityProblem(_ username: String, pageText: String) -> String? {
        let wanted = normal(username)
        guard !wanted.isEmpty else { return "identity" }
        let shown = emails(pageText)
        if wanted.contains("@") && !shown.isEmpty && !shown.contains(wanted) { return "wrongAccount" }
        return has(normal(pageText), [wanted]) ? nil : "identity"
    }

    /// Hosts that a provider URL says it will return to (`redirect_uri`, also nested in
    /// `continue`, `return_to`, `next` or `followup` URLs, up to three levels). Empty when the
    /// URL does not expose them.
    static func returnHosts(_ url: URL) -> [String] {
        var hosts: [String] = []
        var queue: [(String, Int)] = [(url.absoluteString, 0)]
        while let entry = queue.popLast() {
            let (text, depth) = entry
            guard depth < 4, let components = URLComponents(string: text) else { continue }
            for item in components.queryItems ?? [] {
                guard let value = item.value, !value.isEmpty else { continue }
                switch item.name.lowercased() {
                case "redirect_uri", "redirect_url":
                    if let host = URLComponents(string: value)?.host?.lowercased() { hosts.append(host) }
                case "continue", "return_to", "next", "followup", "returnurl":
                    let absolute = value.hasPrefix("/") ? (components.scheme ?? "https") + "://" + (components.host ?? "") + value : value
                    queue.append((absolute, depth + 1))
                default: break
                }
            }
        }
        return hosts
    }

    /// The site itself or another host of its registrable domain, HTTPS unless it is the site.
    static func sameSite(_ origin: String, _ siteOrigin: String) -> Bool {
        if origin == siteOrigin { return true }
        guard origin.hasPrefix("https://"), let host = URLComponents(string: origin)?.host?.lowercased() else { return false }
        return sameSiteHost(host, siteOrigin)
    }

    static func sameSiteHost(_ host: String, _ siteOrigin: String) -> Bool {
        guard let site = URLComponents(string: siteOrigin)?.host?.lowercased() else { return false }
        let base = site.hasPrefix("www.") ? String(site.dropFirst(4)) : site
        if host == site || host == base || host.hasSuffix("." + base) { return true }
        // "accounts.example.co.kr" for "m.example.co.kr": one registrable domain, one owner.
        // Hosts under a public suffix ("alice.github.io", "bob.github.io") never compare equal.
        guard let own = PublicSuffixList.shared.registrableDomain(for: site) else { return false }
        return own == PublicSuffixList.shared.registrableDomain(for: host)
    }

    /// false when the provider URL names return addresses and none belongs to the starting site:
    /// that sign-in is for another site.
    static func returnsTo(_ url: URL, siteOrigin: String) -> Bool {
        let hosts = returnHosts(url)
        return hosts.isEmpty || hosts.contains { sameSiteHost($0, siteOrigin) }
    }

    private static func one(_ fields: [SafariFieldSnapshot]) -> SafariFieldSnapshot? {
        if fields.count == 1 { return fields[0] }
        let preferred = fields.filter { $0.autocomplete.lowercased().contains(#/\b(username|email|one-time-code)\b/#) || $0.type == "email" }
        return preferred.count == 1 ? preferred[0] : nil
    }

    /// Plans one released step on the snapshot it was classified from. The plan names exact
    /// snapshot elements; the content script refuses it for another document or snapshot.
    static func plan(_ step: SafariSignInStep, snapshot: SafariPageSnapshot, values: [String: String]) -> SafariSignInPlan {
        let inputs = snapshot.fields.filter { usable($0, in: snapshot) }
        let username = values["username"] ?? ""
        switch step {
        case .account:
            let want = username.lowercased()
            let matches = tiles(snapshot).filter { $0.emails.contains(want) }
            if matches.count == 1 { return .press(matches[0].control.element) }
            if matches.count > 1 { return .stop("unknown") }
            let others = snapshot.controls.filter { usable($0, in: snapshot) && has(controlLabel($0), another) }
            return others.count == 1 ? .press(others[0].element) : .stop("wrongAccount")
        case .username:
            guard !username.isEmpty, let field = one(inputs.filter(isUser)), !field.readOnly else { return .stop("unknown") }
            guard let press = submit(for: field, in: snapshot) else { return .stop("noSubmit") }
            return .fill([SafariFillCommand.Assignment(element: field.element, value: username)], press: press)
        case .password:
            let passwords = inputs.filter { isPassword($0) && !$0.autocomplete.lowercased().contains("new-password") }
            guard passwords.count == 1, let password = values["current-password"], !password.isEmpty else { return .stop("unknown") }
            let field = passwords[0]
            var assignments: [SafariFillCommand.Assignment] = []
            let user = one(inputs.filter { isUser($0) && $0.form == field.form })
            if let user, !user.readOnly, !username.isEmpty {
                // An editable identity box gets the linked username, replacing whatever it holds.
                assignments.append(SafariFillCommand.Assignment(element: user.element, value: username))
            } else {
                // The provider shows which account is signing in (read-only box or text). Snapshots
                // never carry field values, so the page text must name the linked username, and no
                // other email address may be shown instead; otherwise the identity is unverified.
                if let code = identityProblem(username, pageText: snapshot.pageText) { return .stop(code) }
            }
            guard let press = submit(for: field, in: snapshot) else { return .stop("noSubmit") }
            assignments.append(SafariFillCommand.Assignment(element: field.element, value: password))
            return .fill(assignments, press: press)
        case .otp:
            let code = values["one-time-code"] ?? ""
            let boxes = inputs.filter(isCode)
            guard !code.isEmpty else { return .stop("unknown") }
            if boxes.count > 1, boxes.count == code.count, boxes.allSatisfy({ $0.maxLength == 1 }) {
                guard let press = submit(for: boxes[boxes.count - 1], in: snapshot) else { return .stop("noSubmit") }
                return .fill(zip(boxes, code).map { SafariFillCommand.Assignment(element: $0.element, value: String($1)) }, press: press)
            }
            guard let field = one(boxes) else { return .stop("unknown") }
            guard let press = submit(for: field, in: snapshot) else { return .stop("noSubmit") }
            return .fill([SafariFillCommand.Assignment(element: field.element, value: code)], press: press)
        }
    }
}

/// User-facing reasons. No value from the vault appears in any of them; only the provider's
/// public name or host.
nonisolated enum SafariSignInMessages {
    static func text(_ code: String, provider: String?, host: String? = nil) -> String {
        let p = provider ?? "the provider"
        let site = host ?? "that website"
        switch code {
        case "websiteAccess":
            return "VaultPass needs access to \(site) to continue. In Safari, choose VaultPass in the toolbar on that page and allow it on this website (or Safari Settings › Extensions › VaultPass › Edit Websites), then choose the sign-in again."
        case "reprompt": return "This login asks for your master password first, so VaultPass does not sign in automatically. Choose the \(p) button and fill by hand."
        case "hidden": return "Your organization hides this password, so VaultPass does not sign in automatically. Choose the \(p) button and sign in by hand."
        case "uri": return "VaultPass signs in automatically only when the \(p) login in VaultPass has the provider’s sign-in address (for example https://accounts.google.com) as a website."
        case "chain": return "This login links through another linked login. VaultPass signs in automatically for one link only; choose the button yourself."
        case "link": return "The linked \(p) login is missing or is not a login. Check the “Sign in with” link in VaultPass."
        case "unavailable": return "VaultPass is not running. Open it, unlock your vault and choose the sign-in again."
        case "untrusted": return "VaultPass could not be verified. Install VaultPass and its Safari extension from the same signed build."
        case "none": return "VaultPass found no “Sign in with \(p)” button on this page. Nothing was clicked."
        case "ambiguous": return "This page has more than one \(p) sign-in button. Nothing was clicked; choose the right one yourself."
        case "signup": return "This page offers only a sign-up button for \(p). VaultPass only signs in; nothing was clicked."
        case "foreign": return "The \(p) button on this page leads to another website, so VaultPass did not click it."
        case "frame": return "\(p) draws its button inside its own frame here, which VaultPass does not press. Choose it yourself; VaultPass continues on \(p)’s page."
        case "clicked": return "VaultPass chose the \(p) button. It continues on \(p)’s sign-in page and stops at anything that needs you."
        case "apple": return "VaultPass chose the Apple button. Sign in with Apple continues in Apple’s own window or system sheet: finish it yourself."
        case "handover": return "VaultPass chose the \(p) button. Finish the sign-in yourself: VaultPass fills nothing on that page."
        case "frameHandover": return "\(p) draws its button inside its own frame here, which VaultPass does not press. Choose it yourself."
        case "noNavigation": return "The site did not open \(p)’s sign-in. Choose the button yourself; VaultPass continues on \(p)’s page for two minutes."
        case "changed": return "The page changed before VaultPass could act. Nothing was clicked."
        case "consent": return "VaultPass stopped: \(p) asks you to allow access or confirm sharing. Review it and continue yourself."
        case "captcha": return "VaultPass stopped: \(p) shows a CAPTCHA or another human check. Complete it yourself."
        case "passkey": return "VaultPass stopped: \(p) asks for a passkey or security key. Continue on this device yourself."
        case "approval": return "VaultPass stopped: \(p) asks you to approve the sign-in on another device."
        case "sms": return "VaultPass stopped: \(p) sent a code by text message or email. Enter it yourself."
        case "otpMissing": return "VaultPass stopped: \(p) asks for a one-time code, and the linked login has none. Enter it yourself."
        case "change": return "VaultPass stopped: \(p) asks you to change your password. Do it yourself, then update the login in VaultPass."
        case "error": return "VaultPass stopped: \(p) shows an error. VaultPass does not retry; check the page."
        case "again": return "VaultPass stopped: \(p) asked for the same step again. VaultPass tries each step once only, to avoid locking your account."
        case "identity": return "VaultPass stopped: it could not confirm that \(p) shows the linked account. Continue yourself."
        case "windows": return "VaultPass stopped: more than one \(p) sign-in window opened. Choose the right one and continue yourself."
        case "wrongSite": return "VaultPass stopped: this \(p) sign-in returns to a different website than the one you started from."
        case "wrongAccount": return "VaultPass stopped: \(p) shows a different account than the linked login. Switch accounts yourself."
        case "unknown": return "VaultPass stopped: it does not recognise this \(p) page. Continue yourself."
        case "noSubmit": return "VaultPass stopped before filling: it found no single Next or Sign in button. Continue yourself."
        case "missing": return "VaultPass stopped: the linked \(p) login has no value for this step. Continue yourself."
        case "stalled": return "VaultPass stopped: \(p) did not move on after VaultPass’s step. Continue yourself."
        case "expired": return "VaultPass stopped: the two-minute sign-in window ended, or VaultPass was locked or switched accounts."
        case "appBusy": return "VaultPass is busy and did not answer in time. Choose the sign-in again in a moment."
        case "locked": return "VaultPass stopped: VaultPass is locked. Unlock it and choose the sign-in again."
        case "left": return "VaultPass stopped: the sign-in moved to another website."
        case "closed": return "\(p)’s sign-in window closed. Check the site to see whether you are signed in."
        case "cancelled": return "The sign-in was cancelled."
        case "success": return "Signed in through \(p). VaultPass’s part is done."
        case "finished": return "\(p)’s sign-in ended and returned you to a site. Check that you are signed in."
        default: return "VaultPass refused this sign-in step. Nothing more was filled."
        }
    }
}

/// How a page offers a passkey sign-in.
nonisolated enum SafariPasskeyOffer: Equatable, Sendable {
    /// A field takes passkeys from AutoFill (`autocomplete="… webauthn"`, conditional UI).
    case autofill
    /// A button or link starts it.
    case button
}

/// What one page asks for, in the order the popover should offer it. Facts come from the
/// snapshot; nothing here reads a value.
nonisolated struct SafariPageOffer: Equatable, Sendable {
    /// Kinds to list, most likely first. The later ones belong to the same form.
    var kinds: [SafariFillKind] = []
    /// A form that creates an account or sets a new password.
    var isSignUp = false
    var passkey: SafariPasskeyOffer?
    /// Providers whose "Sign in with" button is on the page.
    var providers: Set<SafariSignInProvider> = []
    var hasPasswordField = false
    /// The user name box, when the user already typed in it.
    var typedUser: Int?

    init() {}

    init(_ snapshot: SafariPageSnapshot, siteOrigin: String, path: String = "/") {
        let entries = SafariPageAnalysis.entries(snapshot)
        var firstSeen: [SafariFillKind: Int] = [:]
        var cardFields = 0
        var focused: SafariFillKind?
        for (index, entry) in entries.enumerated() {
            guard let key = entry.key else { continue }
            if key.hasPrefix("cc-") { cardFields += 1 }
            guard let kind = Self.kind(key, entry.field) else { continue }
            if firstSeen[kind] == nil { firstSeen[kind] = index }
            if entry.field.element == snapshot.focusedField { focused = kind }
        }
        hasPasswordField = entries.contains { $0.field.type == "password" && $0.key == "current-password" }
        let form = SafariPageAnalysis.newPasswordForm(snapshot)
        let changes = form.map { form in
            SafariPageAnalysis.passwordForms(snapshot).contains { entry in
                entry.passwords.contains { box in form.boxes.contains { $0.element == box.field.element } }
                    && entry.passwords.contains { $0.role == .current }
            }
        } ?? false
        isSignUp = form != nil && !changes
        // One card field next to a sign-in form can be a stray label; two are a payment form,
        // which counts more than the sign-in box in the shop's header.
        let isPayment = cardFields >= 2
        let documents = SafariFillKind.documents.filter { firstSeen[$0] != nil }
        var order: [SafariFillKind] = []
        func add(_ kind: SafariFillKind) { if firstSeen[kind] != nil, !order.contains(kind) { order.append(kind) } }
        if let focused { order.append(focused) }
        add(.otp)
        if isPayment { add(.card) }
        // A national or document number names the form ("passport", "visa application").
        if !hasPasswordField { documents.forEach(add) }
        add(.login)
        add(.card)
        add(.identity)
        documents.forEach(add)
        // An e-mail box and a new password carry no kind of their own.
        if order.isEmpty && isSignUp { order = [.login] }
        if let first = order.first {
            kinds = [first] + Self.companions(of: first, isSignUp: isSignUp).filter { firstSeen[$0] != nil }
        }
        finish(snapshot, siteOrigin: siteOrigin, path: path)
    }

    private mutating func finish(_ snapshot: SafariPageSnapshot, siteOrigin: String, path: String) {
        providers = SafariSignInRules.providers(on: snapshot, siteOrigin: siteOrigin, path: path)
        passkey = Self.passkey(snapshot)
        typedUser = snapshot.fields.first { field in
            field.tag == "input" && ["text", "email", "tel"].contains(field.type) && field.hasValue
                && SafariPageAnalysis.usable(field, viewport: snapshot.viewport) && Self.isUserBox(field, hasPassword: hasPasswordField)
        }?.element
    }

    /// Listed together because one form asks for both: a checkout for card and address, a
    /// passport form for the number and the holder's details.
    private static func companions(of kind: SafariFillKind, isSignUp: Bool) -> [SafariFillKind] {
        switch kind {
        case .card: [.identity]
        case .identity: isSignUp ? [] : [.card]
        case .login: isSignUp ? [.identity] : []
        case .otp: []
        default: [.identity]
        }
    }

    private static func kind(_ key: String, _ field: SafariFieldSnapshot) -> SafariFillKind? {
        switch key {
        case "one-time-code": return .otp
        case "username": return .login
        case "current-password": return field.type == "password" ? .login : nil
        case "national-ambiguous", "kr-license-serial", "document-issued", "document-expiry", "email": return nil
        default:
            if key.hasPrefix("cc-") { return .card }
            if let document = SafariFillKind.documents.first(where: { $0.rawValue == key }) { return document }
            return key.hasPrefix("tel") ? nil : .identity
        }
    }

    private static func isUserBox(_ field: SafariFieldSnapshot, hasPassword: Bool) -> Bool {
        let key = SafariPageAnalysis.key(for: field)
        return key == "username" || (key == "email" && hasPassword)
    }

    private static func passkey(_ snapshot: SafariPageSnapshot) -> SafariPasskeyOffer? {
        let takesPasskeys = snapshot.fields.contains { field in
            field.autocomplete.lowercased().split(whereSeparator: \.isWhitespace).contains("webauthn") && SafariSignInRules.usable(field, in: snapshot)
        }
        if takesPasskeys { return .autofill }
        let hasButton = snapshot.controls.contains { control in
            guard control.landmark != "footer" else { return false }
            let label = SafariSignInRules.controlLabel(control)
            return SafariSignInRules.has(label, SafariSignInRules.passkeyButton) && !SafariSignInRules.has(label, SafariSignInRules.passkeySetup)
                && SafariSignInRules.usable(control, in: snapshot)
        }
        return hasButton ? .button : nil
    }
}
