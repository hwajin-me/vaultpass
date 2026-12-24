/* VaultPass in form fields on iPhone and iPad: an icon at the end of a focused sign-in, e-mail,
   card, address or ID-number field, and the short list it opens (this site's logins, cards,
   identities, or the identities holding that ID number). Off unless the user turned on "Show
   VaultPass in form fields" in VaultPass's settings; then the first focused sign-in field
   asks once, and nothing else runs until the user taps.
   Security:
   - Top frame, HTTPS only. The page cannot reach the icon or the list: both live in a closed
     shadow root on a host whose inline style is set again at every showing.
   - Only the user's own taps count (`isTrusted`): a page that focuses a field by script gets
     the icon at most, never a list or a fill.
   - Clickjacking: a tap on the list counts only once the list stood still and uncovered for
     SETTLE ms; a change the page makes to the host withdraws trust until it is shown again.
   - The list holds item names and usernames only (a card: its brand and last four digits).
     Choosing one asks VaultPass to fill: it checks the page's address again and fills through
     the same checked path as the popup. A card or an ID number needs a second tap on a row that
     names what goes to which site, after the list stood still again (`CONFIRM`). */
(() => {
    'use strict';
    if (window !== window.top || location.protocol !== 'https:' || globalThis.__vaultpassInline) return;
    globalThis.__vaultpassInline = true;
    const SETTLE = 500;
    const STATE_TRIES = 3, STATE_RETRY = 400;
    const SIZE = 28;
    // Drawn here, not loaded from the extension: a web-accessible image would let any page detect VaultPass.
    const glyph = shape => 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#007aff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' + shape + '</svg>');
    const KEY_ICON = glyph('<circle cx="8" cy="15" r="4"/><path d="M10.8 12.2 20 3m-3 3 2 2m-4 0 2 2"/>');
    const CARD_ICON = glyph('<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 10h18M7 15h4"/>');
    const PERSON_ICON = glyph('<circle cx="12" cy="8" r="4"/><path d="M4 21c0-4 3.6-6 8-6s8 2 8 6"/>');
    const text = (key, fallback) => { try { return browser.i18n.getMessage(key) || fallback; } catch { return fallback; } };
    // The ID number a confirmation names (messages.json keys).
    const KIND_NAMES = {'passport-number': 'kindPassport', 'license-number': 'kindLicense', ssn: 'kindSSN', 'kr-rrn': 'kindKRResident',
                        'jp-my-number': 'kindJPMyNumber', 'jp-residence-card': 'kindJPResidence'};
    let kind = 'login';
    let state = 'unknown';      // 'unknown' | 'asking' | 'on' | 'off'
    let field = null;
    let host = null, ui = null, guard = null;
    let fieldRevision = 0;
    let shownAt = 0, trusted = false, frame = 0, working = false;

    // Longer than any Face ID wait background.js allows: an answer that never comes (iOS ended
    // the extension's worker) must not leave "Opening VaultPass…" and a dead icon behind.
    const ASK_LIMIT = 90000;
    function ask(op, extra = {}) {
        let timer = 0;
        const late = new Promise(resolve => { timer = setTimeout(() => resolve({status: 'failed'}), ASK_LIMIT); });
        const answer = browser.runtime.sendMessage(Object.assign({type: 'vaultpass.inline', op}, extra))
            .then(reply => reply && typeof reply === 'object' ? reply : {status: 'failed'}, () => ({status: 'failed'}));
        return Promise.race([answer, late]).finally(() => clearTimeout(timer));
    }

    /** Still the focused element of its own document or shadow root. */
    function hasFocus(el) { return !!el?.isConnected && el.getRootNode().activeElement === el; }

    /* A fill asks the page twice, through this script (background.js `answered`): for its
       snapshot, then to fill the values VaultPass planned for it. The page script that answers
       lives in this same isolated world (bridge.js `__vaultpassPage`), out of the page's reach.
       Not a message from the extension to the tab: Safari on iPhone drops those while this
       script's own question waits, so such a fill always failed there. */
    async function converse(reply) {
        // The values are in the page now (or nowhere): this script keeps no copy, on every path.
        const wipe = value => { if (value && typeof value === 'object') for (const key of Object.keys(value)) delete value[key]; };
        try {
            for (let turn = 0; reply.status === 'page' && turn < 2; turn++) {
                let answer = null;
                const payload = reply.payload;
                try {
                    const page = globalThis.__vaultpassPage;
                    answer = typeof page === 'function' ? await page({name: reply.name, payload}) : null;
                } catch { answer = null; }
                finally { wipe(payload); }
                reply = await ask('page', {ticket: reply.ticket, reply: answer && typeof answer === 'object' ? answer : null});
            }
            return reply.status === 'page' ? {status: 'failed'} : reply;
        } finally { if (reply?.status === 'page') wipe(reply.payload); }
    }

    /* field-kind:start — the same text in vaultpass-page.js and the iOS inline.js
       (Scripts/test-safari-inline.cjs compares them and runs both on its field table).
       What a focused field would be filled with: 'login', 'email' (logins and identities: an
       e-mail box with no password next to it), 'card', 'identity' or an ID number's token, and
       whether it takes a new password (then the list offers one). Null: no icon.
       Words are the field's name, id, placeholder, aria-label and label text. Order matters:
       the site's own autocomplete tokens first, then ID numbers by name (a strong signal), then
       fields that never get an icon (codes, search, coupons, PINs), then the weaker word lists. */
    const FIELD_TYPES = new Set(['text', 'email', 'tel', 'password', 'number', 'date']);
    // One-time codes (filled from the toolbar; an icon would cover the digits), search, coupons,
    // gift and loyalty cards, quantities and PINs: no icon.
    const FIELD_SKIP = /one[-_ ]?time|otp|totp|2fa|mfa|verif|passcode|auth[-_ ]?code|sms[-_ ]?code|인증|認証|captcha|search|query|keyword|^q$|검색|検索|coupon|promo|voucher|gift|loyalty|reward|qty|quantity|수량|쿠폰|(^|[^a-z])pin([^a-z]|$)|(ip|wallet|mac|btc|eth|crypto)[-_ ]?address/i;
    const FIELD_LOGIN = /user|login|log[-_ ]?in|sign[-_ ]?in|(^|[^a-z])account(?!ing|ant|[-_ ]?(num|no|iban|routing))|(^|[\s_-])u?id(\s|$)|아이디|ユーザー|ログイン|benutzer/i;
    const FIELD_EMAIL = /e-?mail|이메일|메일|メール|邮箱/i;
    const FIELD_CARD = /card[-_ ]?(num|no|holder|name)|credit[-_ ]?card|(^|[^a-z])cc[-_ ]?(num|name|exp|csc|cvv)|cvv|cvc|(^|[^a-z])csc([^a-z]|$)|(^|[^a-z])expir|(^|[^a-z])exp[-_ ]?(month|year|mm|yy)([^a-z]|$)|카드\s*번호|카드\s*소유자|유효\s*기간|カード番号|有効期限|kartennummer/i;
    const FIELD_IDENTITY = /(first|last|full|given|family|sur)[-_ ]?name|(^|\s)name(\s|$)|address|street|(^|[^a-z])city|(^|[^a-z])zip|postal|(^|[^a-z])(tele)?phone|mobile|country|company|organi[sz]ation|birth|(^|[^a-z])dob([^a-z]|$)|vorname|nachname|stra(ss|ß)e|(^|[^a-z])plz([^a-z]|$)|telefon|geburt|주소|우편|도로명|이름|성명|전화|휴대폰|핸드폰|연락처|생년월일|생일|회사|郵便|住所|電話|氏名|名前|生年月日|誕生日|会社/i;
    // A second box asking to repeat what was typed: the page compares the two, no icon.
    const FIELD_REPEAT = /confirm|retype|re-?enter|repeat|again|(^|[^a-z])re[-_ ]?(e?mail|pass|pw|phone)|확인|再入力/i;
    const FIELD_PHONE = /phone|mobile|(^|[^a-z])tel([^a-z]|$)|전화|휴대폰|핸드폰|연락처|電話|携帯|手机|手機/i;
    const FIELD_BIRTH = /birth|(^|[^a-z])dob([^a-z]|$)|geburt|생년|생일|生年|誕生|生日/i;
    const FIELD_DOCUMENTS = [
        [/주민\s*(등록)?\s*번호|주민등록|외국인\s*등록\s*번호|resident[-_ ]?(registration|reg)|(^|[^a-z])rrn|jumin/i, 'kr-rrn'],
        [/個人番号|マイナンバー|(^|[^a-z])my[-_ ]?number|individual[-_ ]?number/i, 'jp-my-number'],
        [/在留カード|residence[-_ ]?card|zairyu/i, 'jp-residence-card'],
        [/passport(?![-_ ]?(exp|issu|date|country|nation|birth|photo|place|valid|until))|여권\s*번호|旅券番号|パスポート番号/i, 'passport-number'],
        [/driv\w*[-_ ]?licen[cs]e(?![-_ ]?(state|region|country|class|exp|issu|photo|valid|until))|licen[cs]e[-_ ]?(number|num|no)(?![a-z])|운전\s*면허|면허\s*번호|運転免許|免許証/i, 'license-number'],
        [/(^|[^a-z])ssn|social[-_ ]?security/i, 'ssn'],
    ];
    const FIELD_DOCUMENT_OTHER = /passport|licen[cs]e|여권|면허|旅券|免許|在留カード/i;
    const FIELD_DOCUMENT_TOKENS = new Set(['passport-number', 'license-number', 'ssn', 'kr-rrn', 'jp-my-number', 'jp-residence-card']);
    const FIELD_IDENTITY_TOKENS = /^(name|given-name|family-name|additional-name|honorific-prefix|honorific-suffix|organization|street-address|address-line[123]|address-level[1-4]|country|country-name|postal-code|tel|tel-national|bday|bday-day|bday-month|bday-year|sex)$/;

    function fieldWords(el) {
        const labels = Array.from(el.labels || [], label => label.textContent || '').join(' ');
        return [el.name, el.id, el.getAttribute('placeholder'), el.getAttribute('aria-label'), labels]
            .filter(Boolean).join(' ').replace(/\s+/g, ' ').slice(0, 300);
    }

    /* The inputs of the field's form, those outside it that name it with form="…" included,
       or of its document or shadow root when it has no form. */
    function fieldInputs(el) {
        if (el.form) return Array.from(el.form.elements || []).filter(input => input.tagName === 'INPUT');
        // No form: the nearest ancestor that also holds a password box (a sign-in panel beside a
        // sign-up panel stays apart), else the whole document or shadow root.
        let scope = el.parentElement;
        for (let depth = 0; scope && depth < 6; depth++, scope = scope.parentElement) {
            if (scope.querySelector('input[type=password]')) return Array.from(scope.querySelectorAll('input'));
        }
        return Array.from(el.getRootNode().querySelectorAll('input'));
    }

    /* The box a sign-in form's user name goes in, however it is named: the last text box
       before the form's first password box. */
    function fieldBeforePassword(el, inputs) {
        const password = inputs.findIndex(input => input.type === 'password' && !(input.getClientRects && input.getClientRects().length === 0));
        for (let i = password - 1; i >= 0; i--) {
            const input = inputs[i];
            // Hidden boxes (honeypots for bots) are not where a user name goes.
            if (input.type === 'hidden' || input.disabled || (input.getClientRects && input.getClientRects().length === 0)) continue;
            return input === el && ['text', 'email', 'tel', ''].includes(input.getAttribute('type') || '');
        }
        return false;
    }

    // What a form is for, from its own words. Sign-up: offer identities and a new password,
    // never a saved login; sign-in: the site's logins.
    const FIELD_SIGNUP = /sign[-_ ]?up|register(?!ed)|registration|(^|[^a-z])join(?!ed|\s+(the|our|in|us\s+(on|at)))|create[-_ ]?(an[-_ ]?|a[-_ ]?|new[-_ ]?|your[-_ ]?|my[-_ ]?)?(free[-_ ]?)?account|new[-_ ]?account|enrol|회원\s*가입|가입|계정\s*(만들기|생성)|新規登録|会員登録|アカウント(作成|登録)|注册/i;
    const FIELD_ELSEWHERE = /(sign|log)[-_ ]?(in|up)\s+(with|using|via)|continue\s+with|(으로|로)\s*(로그인|시작|계속)|で(ログイン|続ける)/i;
    const FIELD_SIGNIN = /(^|[^a-z])(sign[-_ ]?in|log[-_ ]?in|logon)|로그인|ログイン|登录|登入/i;

    function fieldVisible(input) {
        return !input.disabled && !(input.getClientRects && input.getClientRects().length === 0);
    }

    /* 'signup' or 'signin' (also a sign-in's first step, and the default): autocomplete tokens,
       then the submit buttons' text, then the form's id, name, action and class, then the number
       of password boxes and of personal-detail boxes. */
    function fieldIntent(el, inputs, passwords) {
        const tokens = inputs.flatMap(input => (input.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/));
        // A new password (sign-up, or a change-password form's new and confirm boxes) first.
        if (tokens.includes('new-password')) return 'signup';
        if (tokens.includes('current-password')) return 'signin';
        if (passwords >= 2) return 'signup';
        const form = el.form;
        if (form) {
            // The form's own submit buttons only: a "Create account" or "Sign in" button beside them
            // (type=button) usually leads to the other form, so it says nothing about this one.
            const label = button => (button.textContent || button.value || button.getAttribute('aria-label') || button.getAttribute('alt') || '').slice(0, 80);
            // "Sign in with Google" and the like sign in elsewhere: they say nothing about this form.
            const submits = Array.from(form.querySelectorAll('button, input[type=submit], input[type=image]')).slice(0, 12)
                .filter(button => button.type === 'submit' || button.type === 'image').map(label)
                .filter(text => !FIELD_ELSEWHERE.test(text)).join(' ');
            const signIn = FIELD_SIGNIN.test(submits), signUp = FIELD_SIGNUP.test(submits);
            // Both ("Create account", "Sign in with Google"): the form's other signals decide.
            if (signIn !== signUp) return signIn ? 'signin' : 'signup';
            const attributes = [form.id, form.getAttribute('name'), form.getAttribute('action'), form.getAttribute('class')].filter(Boolean).join(' ');
            if (FIELD_SIGNIN.test(attributes)) return 'signin';
            if (FIELD_SIGNUP.test(attributes)) return 'signup';
        }
        const details = inputs.filter(input => input !== el && input.type !== 'password' && fieldVisible(input)
                                               && FIELD_IDENTITY.test(fieldWords(input))).length;
        return passwords === 1 && details >= 2 ? 'signup' : 'signin';
    }

    function fieldKind(el) {
        if (!el || el.tagName !== 'INPUT' || el.disabled || el.readOnly) return null;
        const type = (el.type || 'text').toLowerCase();
        if (!FIELD_TYPES.has(type)) return null;
        const tokens = (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/).filter(Boolean);
        if (tokens.includes('one-time-code')) return null;
        const role = (el.getAttribute('role') || '').toLowerCase();
        if (role === 'searchbox' || role === 'combobox' || el.closest('[role=search],search')) return null;
        const inputs = fieldInputs(el);
        // Shown, enabled password boxes only: a hidden second form must not make a sign-in look like a sign-up.
        const passwords = inputs.filter(input => input.type === 'password' && fieldVisible(input)).length;
        const login = fresh => ({kind: 'login', fresh});
        // Card and ID number tokens first: such boxes are often type=password (a CVC, an SSN).
        if (tokens.some(t => t.startsWith('cc-'))) return {kind: 'card', fresh: false};
        const documentToken = tokens.find(t => FIELD_DOCUMENT_TOKENS.has(t));
        if (documentToken) return {kind: documentToken, fresh: false};
        if (type === 'password') {
            if (tokens.includes('current-password')) return login(false);
            // A sign-up's password box: VaultPass offers a new password there.
            return login(tokens.includes('new-password') || fieldIntent(el, inputs, passwords) === 'signup');
        }
        const signUp = fieldIntent(el, inputs, passwords) === 'signup';
        // A sign-up's user name is a new one: no saved login goes there.
        if (tokens.includes('username') || tokens.includes('webauthn')) return signUp ? null : login(false);
        const words = fieldWords(el);
        const identity = {kind: 'identity', fresh: false};
        // Birthday pickers only: no other kind fills a date.
        if (type === 'date') return tokens.some(t => t.startsWith('bday')) || FIELD_BIRTH.test(words) ? identity : null;
        const hasPassword = passwords > 0;
        // The user name of a sign-in: the box before its only password box, a phone number or a
        // box labelled "Name" included when it is the form's only text box. On a sign-up form
        // (more boxes) a name or address there stays an identity.
        const textBoxes = inputs.filter(input => ['text', 'email', 'tel', ''].includes(input.getAttribute('type') || '')
                                                 && !(input.getClientRects && input.getClientRects().length === 0)).length;
        const signInName = !signUp && passwords === 1 && fieldBeforePassword(el, inputs);
        const loneSignIn = signInName && textBoxes === 1;
        // A second box asking to repeat an address: the page compares the two, no icon. Not the
        // user name of a sign-in, whatever its name says.
        // The only text box of a sign-in is its user name, whatever its name says.
        if (FIELD_REPEAT.test(words) && !loneSignIn) return null;
        // E-mail: a sign-up's is the user's own (identities fill the form); a sign-in's is the user
        // name; alone, either the first step of a sign-in or a form asking for an address.
        const email = signUp ? identity : {kind: hasPassword ? 'login' : 'email', fresh: false};
        if (tokens.includes('email')) return email;
        if (loneSignIn && tokens.some(t => t.startsWith('tel'))) return login(false);
        if (tokens.some(t => FIELD_IDENTITY_TOKENS.test(t))) return identity;
        for (const [pattern, kind] of FIELD_DOCUMENTS) if (pattern.test(words)) return {kind, fresh: false};
        // Other boxes about an ID document (its expiry, issuing state): VaultPass fills its number only.
        if (FIELD_DOCUMENT_OTHER.test(words) && !loneSignIn) return null;
        if (FIELD_SKIP.test(words)) return null;
        // autocomplete=off on a short numeric box: a code, however it is named.
        const numeric = el.inputMode === 'numeric' || type === 'number' || /\\d|0-9/.test(el.pattern || '');
        if (tokens.includes('off') && numeric && el.maxLength > 0 && el.maxLength <= 8 && !FIELD_BIRTH.test(words)) return null;
        // A lone sign-in box labelled just "Name" is the user name; "First name" or a card number is not.
        const bareName = /^(name|이름|성명|名前)$/i.test(words.trim());
        if (loneSignIn && !FIELD_CARD.test(words) && (!FIELD_IDENTITY.test(words) || FIELD_PHONE.test(words) || bareName)) return login(false);
        if (type === 'email' || FIELD_EMAIL.test(words)) return email;
        if (FIELD_LOGIN.test(words)) return signUp ? null : login(false);
        if (FIELD_CARD.test(words)) return {kind: 'card', fresh: false};
        if (signInName && !FIELD_IDENTITY.test(words)) return login(false);
        if (FIELD_IDENTITY.test(words) || type === 'tel') return identity;
        return null;
    }
    /* field-kind:end */

    function make() {
        host = document.createElement('vaultpass-inline');
        const root = host.attachShadow({mode: 'closed'});
        const style = document.createElement('style');
        style.textContent = `
            :host { all: initial; }
            .icon { position: fixed; width: ${SIZE}px; height: ${SIZE}px; border: 0; border-radius: 8px; padding: 0;
                background: rgba(120,120,128,.16) center/18px no-repeat; cursor: pointer;
                background-image: url("${KEY_ICON}"); -webkit-tap-highlight-color: transparent; }
            /* A compact, system-styled list. Its own colours for light and dark: the host resets
               everything (all: initial), so Canvas would stay light on a dark page. Secondary text
               keeps 4.5:1 contrast on both surfaces (WCAG AA). */
            .menu { --surface: #fff; --ink: #000; --muted: #6c6c70; --line: rgba(60,60,67,.18); --press: rgba(120,120,128,.16);
                --accent: #007aff; --shadow: 0 6px 20px rgba(0,0,0,.14), 0 1px 3px rgba(0,0,0,.08);
                position: fixed; box-sizing: border-box; width: min(272px, calc(100vw - 16px));
                border-radius: 12px; padding: 4px 0; margin: 0; list-style: none; color-scheme: light dark;
                font: 15px/1.25 -apple-system, system-ui, sans-serif; color: var(--ink); background: var(--surface);
                border: .5px solid var(--line); box-shadow: var(--shadow); overflow-y: auto; overscroll-behavior: contain; }
            @media (prefers-color-scheme: dark) {
                .menu { --surface: #2c2c2e; --ink: #fff; --muted: #aeaeb2; --line: rgba(255,255,255,.14); --press: rgba(120,120,128,.32);
                    --accent: #0a84ff; --shadow: 0 6px 20px rgba(0,0,0,.5), 0 1px 3px rgba(0,0,0,.3); }
            }
            .menu li + li { border-top: .5px solid var(--line); }
            /* 44 px rows: Apple's smallest comfortable touch target. */
            .menu button { display: flex; align-items: center; gap: 10px; box-sizing: border-box; width: 100%; min-height: 44px;
                text-align: start; border: 0; border-radius: 0; background: none; padding: 7px 12px; margin: 0;
                font: inherit; color: inherit; -webkit-tap-highlight-color: transparent; cursor: pointer; }
            .menu button:active { background: var(--press); }
            .menu button:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px; }
            .menu .glyph { flex: none; width: 18px; height: 18px; background: center/18px no-repeat; }
            .menu .glyph.login { background-image: url("${KEY_ICON}"); }
            .menu .glyph.card { background-image: url("${CARD_ICON}"); }
            .menu .glyph.identity { background-image: url("${PERSON_ICON}"); }
            .menu .text { display: flex; flex-direction: column; min-width: 0; }
            .menu .name, .menu .detail { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
            .menu .detail { font-size: 13px; color: var(--muted); }
            .menu .note { padding: 10px 12px; font-size: 13px; color: var(--muted); }
            /* A confirmation names what goes to which site: read in full, not faded. */
            .menu .note.ask { font-size: 15px; color: var(--ink); }
        `;
        const icon = document.createElement('button');
        icon.className = 'icon';
        icon.type = 'button';
        icon.setAttribute('aria-label', text('inlineButton', 'Fill with VaultPass'));
        const menu = document.createElement('ul');
        menu.className = 'menu';
        menu.hidden = true;
        menu.setAttribute('role', 'menu');
        root.append(style, icon, menu);
        ui = {icon, menu};
        // Pointer events only reach the host through the shadow root; preventDefault keeps the
        // field focused (a blur would hide everything before the tap lands).
        icon.addEventListener('pointerdown', event => event.preventDefault());
        menu.addEventListener('pointerdown', event => event.preventDefault());
        icon.addEventListener('click', event => { if (event.isTrusted) openList(event); });
    }

    function place() {
        if (!host || !field || !field.isConnected) return hide();
        const box = field.getBoundingClientRect();
        // Fixed positions count from the layout viewport; with the keyboard up iOS scrolls the
        // visual viewport inside it, and client rectangles may count from either. The host sits at
        // the layout viewport's corner, so its own rectangle converts between the two.
        const origin = host.getBoundingClientRect();
        const view = window.visualViewport;
        const viewTop = origin.top + (view ? view.offsetTop : 0);
        const viewLeft = origin.left + (view ? view.offsetLeft : 0);
        const viewBottom = viewTop + (view ? view.height : innerHeight);
        const viewRight = viewLeft + (view ? view.width : innerWidth);
        if (box.width < SIZE * 2 || box.height < 16 || box.bottom < viewTop || box.top > viewBottom) {
            // Scrolled out of sight: the list does not float over the page meanwhile, and once
            // back it must stand still again before a tap counts.
            ui.icon.hidden = true; ui.menu.style.visibility = 'hidden'; return;
        }
        if (ui.menu.style.visibility === 'hidden') { ui.menu.style.visibility = ''; shownAt = performance.now(); }
        ui.icon.hidden = false;
        const iconLeft = `${Math.round(box.right - SIZE - 4 - origin.left)}px`;
        const iconTop = `${Math.round(box.top + (box.height - SIZE) / 2 - origin.top)}px`;
        if (ui.icon.style.left !== iconLeft || ui.icon.style.top !== iconTop) shownAt = performance.now();
        ui.icon.style.left = iconLeft;
        ui.icon.style.top = iconTop;
        // Below the box; above it when the keyboard leaves no room below; else as low as the
        // visible area allows (over the box if need be), never under the keyboard or Safari's bars.
        // A long list scrolls within what the keyboard leaves visible.
        const room = `${Math.min(196, Math.max(0, Math.floor(viewBottom - viewTop - 12)))}px`;
        if (ui.menu.style.maxHeight !== room) ui.menu.style.maxHeight = room;
        const width = Math.max(0, Math.min(272, Math.floor(viewRight - viewLeft - 16)));
        ui.menu.style.width = `${width}px`;
        const height = ui.menu.hidden ? 0 : ui.menu.offsetHeight;
        let y = box.bottom + 6;
        if (y + height > viewBottom) y = box.top - 6 - height >= viewTop ? box.top - 6 - height : Math.max(viewTop, viewBottom - height);
        const x = Math.max(viewLeft + 8, Math.min(box.left, viewRight - width - 8));
        const left = `${Math.round(x - origin.left)}px`;
        const top = `${Math.round(y - origin.top)}px`;
        // A list that moved (the page scrolled or moved the field) must stand still again before a
        // tap counts: otherwise a page could slide a settled row under a tap meant for itself.
        if (ui.menu.style.left !== left || ui.menu.style.top !== top) shownAt = performance.now();
        ui.menu.style.left = left;
        ui.menu.style.top = top;
    }

    // Placement runs every frame only for a short burst after something moved (scroll, resize,
    // the keyboard, the field or list changing size), then a slow tick catches a page that moves
    // the field without any event. A loop on every frame for as long as a field had focus cost
    // battery on heavy pages and forced layout each frame.
    let burstUntil = 0, tick = 0, sized = null, listening = false;
    const BURST = 600, TICK = 300;
    function nudge() { if (field) follow(); }
    function follow() {
        burstUntil = performance.now() + BURST;
        if (frame) return;
        const step = () => {
            frame = 0;
            place();
            if (field && host?.isConnected && performance.now() < burstUntil) frame = requestAnimationFrame(step);
        };
        frame = requestAnimationFrame(step);
    }
    function track(el) {
        if (!listening) {
            listening = true;
            addEventListener('scroll', nudge, {capture: true, passive: true});
            addEventListener('resize', nudge, {passive: true});
            window.visualViewport?.addEventListener('scroll', nudge, {passive: true});
            window.visualViewport?.addEventListener('resize', nudge, {passive: true});
        }
        sized?.disconnect();
        if (typeof ResizeObserver === 'function') {
            sized = new ResizeObserver(nudge);
            sized.observe(el);
            if (ui) sized.observe(ui.menu);
        }
        clearInterval(tick);
        tick = setInterval(() => { if (field && host?.isConnected) place(); }, TICK);
        follow();
    }
    function untrack() {
        cancelAnimationFrame(frame); frame = 0;
        clearInterval(tick); tick = 0;
        sized?.disconnect(); sized = null;
    }

    function show(el) {
        fieldRevision++;
        field = el;
        shownAt = performance.now();
        if (!host) make();
        // Set again each time: the page may have restyled the element meanwhile.
        host.setAttribute('style', 'all: initial !important; position: fixed !important; inset: 0 auto auto 0 !important; z-index: 2147483647 !important; display: block !important;');
        if (!host.isConnected) document.documentElement.append(host);
        if (host.popover !== undefined && !host.hasAttribute('popover')) host.setAttribute('popover', 'manual');
        try { if (host.matches && !host.matches(':popover-open')) host.showPopover?.(); } catch {}
        ui.menu.hidden = true;
        trusted = true;
        guard?.disconnect();
        guard = new MutationObserver(() => { trusted = false; });
        guard.observe(host, {attributes: true});
        track(el);
    }

    function hide() {
        untrack();
        guard?.disconnect(); guard = null;
        if (host?.isConnected) { try { host.hidePopover?.(); } catch {} host.remove(); }
        if (ui) { ui.menu.hidden = true; ui.menu.replaceChildren(); }
        field = null;
    }

    /** The tap landed on the list itself, nothing of the page covers that point, and the list
        stood still long enough (clickjacking). */
    function safe(event, icon = false) {
        if (!trusted || !ui || (icon ? ui.icon.hidden : ui.menu.hidden) || performance.now() - shownAt < SETTLE) return false;
        if (document.visibilityState !== 'visible') return false;
        // A click from the keyboard or VoiceOver (detail 0) has no pointer position: the chosen
        // row's own centre is checked instead.
        let x = event?.clientX, y = event?.clientY;
        if (event?.detail === 0) {
            const row = event.composedPath?.()[0]?.getBoundingClientRect?.();
            if (!row) return false;
            x = row.left + row.width / 2; y = row.top + row.height / 2;
        }
        if (!Number.isFinite(x) || !Number.isFinite(y)) return false;
        // The page cannot make the list faint, filtered, moved or clipped and still have taps count.
        for (let el = host; el; el = el.parentElement) {
            const s = getComputedStyle(el);
            const masked = [s.maskImage, s.webkitMaskImage].some(v => v && v !== 'none');
            const moved = [s.scale, s.rotate, s.translate].some(v => v && v !== 'none');
            if (parseFloat(s.opacity) < 1 || s.visibility !== 'visible' || s.display === 'none' || s.filter !== 'none'
                || s.transform !== 'none' || moved || s.clipPath !== 'none' || masked) return false;
        }
        const hit = document.elementsFromPoint(x, y);
        return hit.length > 0 && hit[0] === host;
    }

    function note(message) {
        const li = document.createElement('li');
        li.className = 'note';
        li.textContent = message;
        ui.menu.replaceChildren(li);
        ui.menu.hidden = false;
        shownAt = performance.now();
    }

    async function openList(event) {
        if (working || !field) return;
        working = true;
        const settledAt = shownAt;
        const quick = kind === 'login' && ui.menu.hidden && safe(event, true);
        if (!quick) note(text('inlineLoading', 'Opening VaultPass…'));
        const asked = field, askedKind = kind, revision = fieldRevision;
        try {
            const reply = await ask('open', {kind});
            // Another field took focus meanwhile: these rows were for the one asked about.
            if (!field || field !== asked || revision !== fieldRevision) return;
            if (reply.status === 'ok' && Array.isArray(reply.items)) {
                if (quick && reply.single === true && reply.items.length === 1 && reply.items[0].kind === 'login'
                    && shownAt === settledAt && hasFocus(asked) && safe(event, true)) {
                    working = false;
                    return await choose(reply.items[0], false, true);
                }
                const rows = reply.items.map(row => {
                    const li = document.createElement('li');
                    const button = document.createElement('button');
                    button.type = 'button';
                    button.setAttribute('role', 'menuitem');
                    // The kind's small picture (decorative: the name says what the row is).
                    const picture = document.createElement('span');
                    picture.className = 'glyph ' + (row.kind === 'login' ? 'login' : row.kind === 'card' ? 'card' : 'identity');
                    picture.setAttribute('aria-hidden', 'true');
                    const words = document.createElement('span');
                    words.className = 'text';
                    const name = document.createElement('span');
                    name.className = 'name';
                    name.textContent = row.name;
                    words.append(name);
                    if (row.username) {
                        const detail = document.createElement('span');
                        detail.className = 'detail';
                        detail.textContent = row.username;
                        words.append(detail);
                    }
                    button.append(picture, words);
                    button.addEventListener('click', event => { if (event.isTrusted && safe(event)) choose(row); });
                    li.append(button);
                    return li;
                });
                ui.menu.replaceChildren(...rows);
                ui.menu.hidden = false;
                shownAt = performance.now();
                trusted = true;
            } else {
                note(reply.status === 'empty' ? (askedKind === 'login' ? text('inlineEmpty', 'No VaultPass logins for this site') : text('inlineEmptyItems', 'Nothing saved in VaultPass fits this field'))
                    : reply.status === 'off' ? text('inlineOff', 'Turned off in VaultPass settings')
                    : text('inlineOpenFailed', 'VaultPass could not open. Try the VaultPass button in Safari.'));
            }
        } finally { working = false; }
    }

    /** A card or ID number: what goes to which site, then a second tap once the list stood still. */
    function confirmChoice(row) {
        const question = document.createElement('li');
        question.className = 'note ask';
        const what = text(KIND_NAMES[row.kind] || 'kindNumber', 'ID number');
        // split/join, not replace: an item name may hold `$&` and the like.
        question.textContent = text(row.kind === 'card' ? 'inlineConfirmCard' : 'inlineConfirmNumber',
            row.kind === 'card' ? 'Fill the card “{item}” into {site}? The site can read the card number once filled.'
                                : 'Fill the {kind} from “{item}” into {site}? The site can read it once filled.')
            .split('{item}').join(row.name).split('{site}').join(location.host).split('{kind}').join(what);
        const fill = document.createElement('button');
        fill.type = 'button';
        fill.setAttribute('role', 'menuitem');
        fill.textContent = text('inlineConfirmFill', 'Fill');
        fill.addEventListener('click', event => { if (event.isTrusted && safe(event)) choose(row, true); });
        const cancel = document.createElement('button');
        cancel.type = 'button';
        cancel.setAttribute('role', 'menuitem');
        cancel.textContent = text('inlineCancel', 'Cancel');
        cancel.addEventListener('click', event => { if (event.isTrusted) hide(); });
        const items = [fill, cancel].map(button => { const li = document.createElement('li'); li.append(button); return li; });
        ui.menu.replaceChildren(question, ...items);
        shownAt = performance.now();
    }

    async function choose(row, confirmed = false, automatic = false) {
        if (working) return;
        working = true;
        const target = field;
        hide();
        try {
            const reply = await converse(await ask('fill', row.field ? {item: row.id, kind: row.kind, confirmed, field: row.field}
                                                                      : {item: row.id, kind: row.kind, confirmed, automatic}));
            // A card or ID number: VaultPass asks first, then the second tap confirms (`confirmChoice`).
            // Asked again too when a confirmation came too late (VaultPass forgets it after 30 s).
            // Only back on the field the user is still in: a menu for a field they left would
            // float over the page with nothing left to close it.
            if (reply.status === 'confirm' && hasFocus(target)) {
                show(target);
                confirmChoice(row);
                ui.menu.hidden = false;
                return;
            }
            if (reply.status !== 'ok' && hasFocus(target)) {
                show(target);
                note(text('inlineFailed', 'VaultPass could not fill this page. Try the VaultPass button in Safari.'));
            }
            // The user name of a sign-in's first step: the password box may follow on this page.
            if (reply.status === 'ok' && reply.step === true) watchStep();
        } finally { working = false; }
    }

    /* A sign-in's next step (background.js keeps the login chosen on the first one): once a
       visible password box for a sign-in appears, background.js fills it. Watched only while a
       step waits, for at most STEP_WATCH; at most one check per STEP_CHECK however busy the page. */
    const STEP_CHECK = 250;
    const STEP_WATCH = 120000;
    let stepWatch = null;
    let stepTries = 0;
    const STEP_TRIES = 3;
    function stepField() {
        for (const input of document.querySelectorAll('input[type=password]')) {
            if (input.disabled || input.readOnly || !input.getClientRects().length) continue;
            // Boxes kept for password managers on a user name step: hidden in other ways.
            const style = getComputedStyle(input);
            if (input.closest('[aria-hidden=true]') || input.tabIndex < 0 || style.visibility !== 'visible' || parseFloat(style.opacity) < 0.1) continue;
            const facts = fieldKind(input);
            if (facts && facts.kind === 'login' && !facts.fresh) return input;
        }
        return null;
    }
    function watchStep() {
        if (stepWatch) return;
        let scheduled = false;
        const stop = () => {
            if (!stepWatch) return;
            stepWatch.observer.disconnect(); clearTimeout(stepWatch.timer);
            for (const type of ['transitionend', 'animationend']) document.removeEventListener(type, stepWatch.settled, true);
            stepWatch = null;
        };
        const check = () => {
            scheduled = false;
            if (!stepWatch || !stepField()) return;
            stop();
            ask('step').then(converse).then(reply => {
                // A box still settling, or VaultPass busy: a few more tries, a second apart.
                if ((reply.status === 'failed' || reply.status === 'busy') && ++stepTries < STEP_TRIES) setTimeout(watchStep, 1000);
                // Loaded in a background tab: once the user shows it.
                if (reply.status === 'inactive') {
                    const shown = () => {
                        if (document.visibilityState !== 'visible') return;
                        document.removeEventListener('visibilitychange', shown);
                        watchStep();
                    };
                    document.addEventListener('visibilitychange', shown);
                    // Shown already while the answer was on its way.
                    shown();
                }
            });
        };
        const soon = () => { if (!scheduled) { scheduled = true; setTimeout(check, STEP_CHECK); } };
        const observer = new MutationObserver(soon);
        observer.observe(document.documentElement, {childList: true, subtree: true, attributes: true, attributeFilter: ['type', 'style', 'class', 'hidden']});
        // A box revealed by a CSS transition or animation changes no attribute: its end is a cue too.
        for (const type of ['transitionend', 'animationend']) document.addEventListener(type, soon, true);
        stepWatch = {observer, settled: soon, timer: setTimeout(stop, STEP_WATCH)};
        check();
    }
    // A new page of a multi-step sign-in: one question, answered from memory unless a step waits.
    // Back or Forward to a page of the sign-in does not resume it.
    const returned = performance.getEntriesByType?.('navigation')?.[0]?.type === 'back_forward';
    ask('pending', returned ? {returned: true} : {}).then(reply => { if (reply.pending === true) watchStep(); });
    window.addEventListener('pageshow', event => { if (event.persisted) ask('pending', {returned: true}); });

    async function focused(event) {
        const el = event.composedPath()[0];
        const facts = fieldKind(el);
        // A new password: Safari itself suggests a strong one on iPhone and iPad.
        if (!facts || facts.fresh || state === 'off') return;
        if (state === 'unknown') {
            state = 'asking';
            // Safari may still be waking the background page: a failed question is asked again
            // (and on the next focus), so it never turns the menu off for the whole page.
            let reply = {status: 'failed'};
            for (let attempt = 0; attempt < STATE_TRIES && reply.status !== 'ok'; attempt++) {
                if (attempt) await new Promise(resolve => setTimeout(resolve, STATE_RETRY));
                reply = await ask('state');
            }
            if (reply.status !== 'ok') { state = 'unknown'; return; }
            state = reply.enabled === true ? 'on' : 'off';
            if (state === 'off') { document.removeEventListener('focusin', focused, true); return; }
        }
        // A field in a shadow root: its root knows it has the focus, the document sees the host.
        if (state === 'on' && el.getRootNode().activeElement === el) { kind = facts.kind; show(el); }
    }

    document.addEventListener('focusin', focused, true);
    document.addEventListener('focusout', event => {
        const to = event.relatedTarget;
        if (field && event.composedPath()[0] === field && to !== host) setTimeout(() => { if (!hasFocus(field)) hide(); }, 150);
    }, true);
    window.addEventListener('pagehide', () => {
        hide(); state = 'unknown';
        if (stepWatch) {
            stepWatch.observer.disconnect(); clearTimeout(stepWatch.timer);
            for (const type of ['transitionend', 'animationend']) document.removeEventListener(type, stepWatch.settled, true);
            stepWatch = null;
        }
    });
})();
