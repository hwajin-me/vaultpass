// Run with node Scripts/test-safari-inline.cjs. The iOS in-field menu's background script, with
// a fake browser and native host: who may ask, the setting, and what a page may learn.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');

function load({enabled = true, tabURL = 'https://example.com/login', items = [], byKind = {}, reply = null} = {}) {
    const sent = [];
    const clock = {now: 1000};
    const tab = {url: tabURL};
    let listener;
    const browser = {
        runtime: {
            id: 'ext',
            onMessage: {addListener(fn) { listener = fn; }},
            sendNativeMessage: async (_host, message) => {
                sent.push(message);
                const custom = reply?.(message);
                if (custom) return custom;
                if (message.action === 'inlineState') return {status: 'ok', enabled};
                if (message.action === 'list') return {status: 'locked'};
                if (message.action === 'unlock') return {status: 'unlocked', items: byKind[message.kind ?? 'login'] ?? items};
                if (message.action === 'fill') return {status: 'refused'};
                return {status: 'refused'};
            }
        },
        // Safari on iPhone may drop a message to the tab while the menu's own question waits, and
        // hand back a script's promise unawaited: the background must not need either.
        scripting: {executeScript: async () => [{result: {}}]},
        tabs: {get: async id => ({id, url: tab.url, active: tab.active ?? true}), sendMessage: async () => undefined,
               onRemoved: {addListener(fn) { browser.removed = fn; }}, onUpdated: {addListener(fn) { browser.updated = fn; }}}
    };
    const context = vm.createContext({browser, URL, setTimeout, clearTimeout, Promise, Error, Array, String, Number, Object, Set, Map,
                                      crypto: globalThis.crypto, Date: {now: () => clock.now}});
    vm.runInContext(fs.readFileSync(path.join(__dirname, '../VaultPassiOS/SafariExtension/Resources/background.js'), 'utf8'), context);
    // The page as inline.js's own page script answers (bridge.js `__vaultpassPage`), and what it was asked.
    const page = {snapshot: {status: 'ok', snapshot: {document: 'd', sequence: 1}}, fill: {status: 'ok'}, asked: []};
    const ask = (message, sender) => listener(message, sender);
    /** As inline.js `converse`: VaultPass's questions to the page answered by the menu's own script. */
    async function converse(reply, sender = top) {
        for (let turn = 0; reply?.status === 'page' && turn < 2; turn++) {
            page.asked.push({name: reply.name, payload: {...reply.payload}});
            const answer = reply.name === 'vaultpass.snapshot' ? page.snapshot : reply.name === 'vaultpass.fill' ? page.fill : null;
            reply = await ask({type: 'vaultpass.inline', op: 'page', ticket: reply.ticket, reply: answer}, sender);
        }
        return reply;
    }
    return {sent, clock, tab, browser, page, ask, converse};
}

const top = {id: 'ext', tab: {id: 7}, frameId: 0};

/** iOS multi-step sign-ins: the user name on one page, the password on the next. */
async function signInSteps() {
    let locked = false;
    const native = message => {
        if (message.action === 'fill') return locked ? {status: 'locked'} : {status: 'step', session: 's1', name: 'vaultpass.snapshot', payload: {}};
        if (message.action === 'step') return native.failStep ? {status: 'empty'} : {status: 'deliver', payload: {assignments: []}, identifierStep: message.item === undefined && !native.passwordPage};
        // Face ID opens the session again.
        if (message.action === 'unlock') { locked = false; return {status: 'unlocked', items: [
            {id: 'a', name: 'A', username: 'ann', matched: true, refused: ''},
            {id: 'b', name: 'B', username: 'bob', matched: true, refused: ''}]}; }
        if (message.action === 'list' && native.hold) return native.hold.then(() => ({status: 'locked'}));
        return null;
    };
    const ask = async (bg, op, extra = {}) => bg.converse(await bg.ask(Object.assign({type: 'vaultpass.inline', op}, extra), top));
    let bg = load({reply: native});
    assert.equal((await ask(bg, 'pending')).pending, false, 'nothing waits on an ordinary page');
    assert.ok(!bg.sent.some(m => m.action === 'inlineState'), 'and the native side is not asked');

    // A tapped fill on a sign-in with both boxes (a passkey button first, as news sites have it):
    // Safari drops messages to the tab while the menu's question waits, so the page's snapshot and
    // the fill go through the menu's own script, never by a message to the tab.
    native.passwordPage = true;
    const asked = await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, top);
    assert.equal(asked.status, 'page');
    assert.equal(asked.name, 'vaultpass.snapshot', 'first the page’s snapshot');
    const tapped = await bg.converse(asked);
    assert.equal(tapped.status, 'ok', 'filled although Safari dropped every message to the tab');
    assert.equal(tapped.step, false);
    assert.deepEqual(bg.page.asked.map(q => q.name), ['vaultpass.snapshot', 'vaultpass.fill']);
    const step = bg.sent.filter(m => m.action === 'step').at(-1);
    assert.equal(step.reply.status, 'ok', 'the page’s answer goes to VaultPass');
    assert.equal(step.session, 's1');
    assert.equal(step.url, 'https://example.com/login', 'with Safari’s address of the tab');
    // One answer per question: a ticket used or never given gets nothing.
    const steps = bg.sent.filter(m => m.action === 'step').length;
    for (const ticket of [asked.ticket, 'forged', 7]) {
        assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'page', ticket, reply: bg.page.snapshot}, top)).status,
                     ticket === 7 ? 'invalid' : 'failed');
    }
    assert.equal(bg.sent.filter(m => m.action === 'step').length, steps, 'and VaultPass is not asked');
    // The tab went to another site between VaultPass's question and the page's answer: nothing goes on.
    const moved = await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, top);
    bg.tab.url = 'https://evil.test/login';
    assert.equal((await bg.converse(moved)).status, 'failed');
    assert.equal(bg.sent.filter(m => m.action === 'step').length, steps, 'no step for another site');
    bg.tab.url = 'https://example.com/login';
    // No snapshot (the page script is missing): VaultPass is not asked to plan.
    const none = await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, top);
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'page', ticket: none.ticket, reply: null}, top)).status, 'failed');
    assert.equal(bg.sent.filter(m => m.action === 'step').length, steps);
    // An icon tap in the same tab waiting on Face ID does not turn away the page's answers.
    {
        let release;
        native.hold = new Promise(resolve => { release = resolve; });
        const filling = await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, top);
        const opening = bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'login'}, top);
        assert.equal((await bg.converse(filling)).status, 'ok', 'the fill finishes while the list waits');
        native.hold = null; release(); await opening;
    }
    // The tab loaded a new document mid-fill: its next fill is not kept waiting by the old question.
    {
        const left = await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, top);
        assert.equal(left.status, 'page');
        bg.browser.updated(7, {status: 'loading'});
        const next = await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, top);
        assert.equal(next.status, 'page', 'a new document asks afresh');
        assert.equal((await bg.converse(next)).status, 'ok');
    }
    // The page refused the values (a box replaced meanwhile): not filled.
    bg.page.fill = {status: 'stale'};
    assert.equal((await ask(bg, 'fill', {item: 'a', kind: 'login'})).status, 'failed');
    bg.page.fill = {status: 'ok'};
    // A tap after Face ID's session closed (the list stayed open a while): Face ID, then the fill.
    locked = true;
    assert.equal((await ask(bg, 'fill', {item: 'a', kind: 'login'})).status, 'ok', 'unlocked on the tap, then filled');
    assert.deepEqual(bg.sent.filter(m => m.action !== 'inlineState').slice(-4).map(m => m.action), ['fill', 'unlock', 'fill', 'step']);
    native.passwordPage = false;
    bg = load({reply: native});

    // The first step: a user name only. The choice is kept for the tab.
    const first = await ask(bg, 'fill', {item: 'b', kind: 'login'});
    assert.equal(first.step, true);
    bg.tab.url = 'https://accounts.example.com/password';
    assert.equal((await ask(bg, 'pending')).pending, true, 'the next page of the same site');
    // The password page lists the chosen login first.
    const listed = await ask(bg, 'open', {kind: 'login'});
    assert.deepEqual([...listed.items.map(i => i.id)], ['b', 'a']);

    // Face ID's session is closed: nothing is filled and no prompt is shown; the step waits.
    locked = true;
    assert.equal((await ask(bg, 'step')).status, 'locked');
    assert.ok(!bg.sent.slice(-2).some(m => m.action === 'unlock'), 'no unlock without a tap');
    assert.equal((await ask(bg, 'pending')).pending, true);
    locked = false;
    native.passwordPage = true;
    const filled = await ask(bg, 'step');
    assert.equal(filled.status, 'ok');
    assert.equal(bg.sent.filter(m => m.action === 'fill').pop().item, 'b', 'the login chosen on the first step');
    assert.equal((await ask(bg, 'pending')).pending, false, 'once');

    // A failed try keeps the step; a further user name step keeps it too.
    bg = load({reply: native});
    native.passwordPage = false;
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    native.failStep = true;
    assert.equal((await ask(bg, 'step')).status, 'failed');
    assert.equal((await ask(bg, 'pending')).pending, true, 'kept after a failed try');
    native.failStep = false;
    assert.equal((await ask(bg, 'step')).status, 'ok');
    assert.equal((await ask(bg, 'pending')).pending, true, 'still a user name step: kept for the next');
    // A further user name step does not restart the two minutes.
    bg.clock.now += 100000;
    await ask(bg, 'step');
    bg.clock.now += 30000;
    assert.equal((await ask(bg, 'pending')).pending, false, 'the first step’s two minutes still count');
    // Turned off while a step waits: it is gone when turned on again.
    let on = true;
    bg = load({reply: m => m.action === 'inlineState' ? {status: 'ok', enabled: on} : native(m)});
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    on = false;
    assert.equal((await ask(bg, 'step')).status, 'off');
    on = true;
    assert.equal((await ask(bg, 'pending')).pending, false);
    // A login the native side refuses to fill without a tap (a sibling subdomain's) ends the step.
    bg = load({reply: m => m.action === 'fill' && m.automatic ? {status: 'refused'} : native(m)});
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    assert.equal((await ask(bg, 'step')).status, 'none');
    assert.equal((await ask(bg, 'pending')).pending, false);
    // A failed delivery into the page (the box was replaced) keeps the step too.
    bg = load({reply: native});
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.page.fill = {status: 'stale'};
    assert.equal((await ask(bg, 'step')).status, 'failed');
    assert.equal((await ask(bg, 'pending')).pending, true);

    // Without a tap, only into the tab in front, and only as an automatic fill (no sibling subdomain natively).
    bg = load({reply: native});
    native.passwordPage = false;
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.tab.active = false;
    assert.equal((await ask(bg, 'step')).status, 'inactive', 'a background tab');
    bg.tab.active = true;
    await ask(bg, 'step');
    assert.equal(bg.sent.filter(m => m.action === 'fill').pop().automatic, true);
    assert.ok(!('automatic' in bg.sent.filter(m => m.action === 'fill')[0]), 'a tapped fill is not automatic');
    // Navigating to another site ends the step; so do more page loads than a sign-in takes.
    native.passwordPage = false;
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.browser.updated(7, {url: 'https://elsewhere.test/'});
    assert.equal((await ask(bg, 'pending')).pending, false, 'navigated away');
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    for (let i = 0; i < 2; i++) assert.equal((await ask(bg, 'pending')).pending, true);
    assert.equal((await ask(bg, 'pending')).pending, false, 'a third page');
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    assert.equal((await ask(bg, 'pending', {returned: true})).pending, false, 'Back to the sign-in');
    assert.equal((await ask(bg, 'pending')).pending, false, 'and it stays ended');

    // Another site, an expired step, a closed tab or a password filled at once: nothing waits.
    native.passwordPage = false;
    bg = load({reply: native});
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.tab.url = 'https://evil.test/login';
    assert.equal((await ask(bg, 'pending')).pending, false, 'another site');
    bg.tab.url = 'https://example.com/login';
    assert.equal((await ask(bg, 'pending')).pending, false, 'and the step is gone');
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.clock.now += 121000;
    assert.equal((await ask(bg, 'pending')).pending, false, 'expired');
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.browser.removed(7);
    assert.equal((await ask(bg, 'pending')).pending, false, 'tab closed');
    native.passwordPage = true;
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    assert.equal((await ask(bg, 'pending')).pending, false, 'the password went in with the user name');
    // A step for example.co.kr is not one for other.co.kr.
    native.passwordPage = false;
    bg = load({reply: native, tabURL: 'https://login.example.co.kr/'});
    await ask(bg, 'fill', {item: 'a', kind: 'login'});
    bg.tab.url = 'https://other.co.kr/';
    assert.equal((await ask(bg, 'pending')).pending, false, 'public suffixes like co.kr');
    console.log('PASS multi-step sign-in (same tab and site, 2 minutes, no prompt without a tap)');
}

/** The field classifier (`fieldKind`) of both platforms: one text, and the kinds it gives. */
function fieldKinds() {
    const block = file => {
        const text = fs.readFileSync(path.join(__dirname, '..', file), 'utf8');
        const start = text.indexOf('    /* field-kind:start'), end = text.indexOf('/* field-kind:end */');
        assert.ok(start >= 0 && end > start, file + ' has the field-kind block');
        return text.slice(start, end);
    };
    const mac = block('VaultPass/SafariExtension/Resources/vaultpass-page.js');
    assert.equal(block('VaultPassiOS/SafariExtension/Resources/inline.js'), mac, 'the Mac and iOS classifiers are the same text');
    const fieldKind = vm.runInNewContext(mac + '\nfieldKind', {Array, Set});

    // A form of fake inputs: [{type, name, placeholder, autocomplete, label, ...}]; returns the inputs.
    function form(specs, {formless = false, buttons = [], attributes = {}} = {}) {
        // A real form's elements also hold buttons and fieldsets.
        // 'text' or ['text', 'button'] for a type=button control beside the submit button.
        const controls = buttons.map(spec => [].concat(spec)).map(([text, type = 'submit']) => ({tagName: 'BUTTON', type, textContent: text, getAttribute: () => null}));
        const scope = {
            id: attributes.id || '', getAttribute: key => attributes[key] ?? null,
            get elements() { return [...inputs, ...controls, {tagName: 'FIELDSET'}]; },
            querySelectorAll: selector => selector.includes('button') ? controls : inputs,
        };
        const inputs = specs.map(spec => {
            const attrs = {type: spec.type, name: spec.name, id: spec.id, placeholder: spec.placeholder, autocomplete: spec.autocomplete, 'aria-label': spec.aria};
            return {
                tagName: 'INPUT', type: spec.type || 'text', name: spec.name || '', id: spec.id || '', disabled: false, readOnly: false,
                inputMode: spec.inputMode || '', pattern: '', maxLength: spec.maxLength ?? -1, form: formless ? null : scope,
                labels: spec.label ? [{textContent: spec.label}] : [],
                getAttribute: key => attrs[key] ?? null, closest: () => null, getRootNode: () => scope,
                getClientRects: () => spec.hidden ? [] : [{}],
            };
        });
        return inputs;
    }
    const kind = (specs, index = 0, options) => fieldKind(form(specs, options)[index])?.kind ?? null;
    const facts = (specs, index, options) => fieldKind(form(specs, options)[index]);
    assert.equal(fieldKind(form([{name: 'nick'}, {type: 'password'}], {formless: true})[0])?.kind, 'login', 'inputs without a form');
    const password = {type: 'password', name: 'pw'};
    const cases = [
        [[{name: 'q', placeholder: 'Search'}], null],
        [[{name: 'coupon'}, password], null],
        [[{name: 'promo_code'}], null],
        [[{name: 'qty', type: 'number'}, password], null],
        [[{name: 'card_pin'}], null],
        [[{name: 'gift_card'}], null],
        [[{name: 'username'}, password], 'login'],
        [[{name: 'mb_id'}, password], 'login', 'the box before the password, however named'],
        [[{name: 'j_xyz'}, password], 'login'],
        [[{name: 'username'}], 'login', 'a user name alone is a sign-in first step'],
        [[{name: 'email'}, password], 'login'],
        [[{type: 'email', name: 'newsletter'}], 'email'],
        [[{placeholder: 'メールアドレス'}], 'email'],
        [[{name: 'captcha'}, password, {name: 'captcha2'}], null],
        [[{name: 'user'}, password, {name: 'company'}], 'identity', 'company after the password', 2],
        [[{placeholder: '이름'}, {name: 'user'}, password], 'identity', 'a sign-up name is not the user name'],
        [[{autocomplete: 'shipping street-address'}], 'identity'],
        [[{autocomplete: 'section-pay cc-number'}], 'card'],
        [[{type: 'date', name: 'birthday'}], 'identity'],
        [[{type: 'date', name: 'checkin'}], null],
        [[{type: 'tel', name: 'phone'}], 'identity'],
        [[{placeholder: '휴대폰 번호'}], 'identity'],
        [[{placeholder: '우편번호'}], 'identity'],
        [[{placeholder: '生年月日'}], 'identity'],
        [[{label: '주소'}], 'identity', 'a label is read'],
        [[{name: 'licenseKey'}], null],
        [[{name: 'license_no'}], 'license-number'],
        [[{placeholder: '주민등록번호'}], 'kr-rrn'],
        [[{label: '본인인증을 위한 주민등록번호'}], 'kr-rrn'],
        [[{placeholder: '인증번호'}], null],
        [[{name: 'passportNumber'}], 'passport-number'],
        [[{name: 'ssn'}], 'ssn'],
        [[{name: 'credit_card'}], 'card'],
        [[{name: 'code', type: 'number', autocomplete: 'off', maxLength: 6}], null],
        [[{autocomplete: 'one-time-code'}], null],
        [[{name: 'email', autocomplete: 'off'}], 'email', 'autocomplete=off does not hide an e-mail box'],
        [[{name: 'name', id: 'name'}], 'identity'],
        [[{type: 'password', autocomplete: 'cc-csc'}], 'card', 'a CVC box typed as a password'],
        [[{type: 'password', name: 'ssn'}], 'login', 'a password box without a token stays a password'],
        [[{name: 'capacity'}], null],
        [[{name: 'headphone_model'}], null],
        [[{name: 'ip_address'}], null],
        [[{name: 'acc_num'}], null],
        [[{name: 'user_ssn'}], 'ssn'],
        [[{placeholder: 'マイナンバー'}], 'jp-my-number'],
        [[{placeholder: '외국인등록번호'}], 'kr-rrn'],
        [[{name: 'Vorname'}], 'identity'],
        [[{name: 'postcard_message'}], null],
        [[{name: 'phone_number'}, password], 'login', 'a phone number before the only password signs in'],
        [[{name: 'first_name'}, {name: 'last_name'}, password], 'identity'],
        [[{name: 'nickname'}, password], 'login'],
        [[{name: 'driver_license_state'}], null],
        [[{name: 'passport_expiry'}], null],
        [[{name: 'account_number'}], null],
        [[{name: 'birth_yyyymmdd', type: 'number', autocomplete: 'off', maxLength: 8}], 'identity'],
        [[{name: 'email'}, password, {name: 'email_confirm'}], null, 'a repeat box', 2],
        [[{name: 'tel_verify_code'}], null],
        [[{name: 'userid'}, password, password], null, 'two password boxes: a sign-up, a new user name'],
        [[{name: 'fullname'}, {name: 'mail', type: 'email'}, {name: 'fullname2'}, password], 'identity', 'a sign-up name box is not the user name', 2],
        [[{label: 'Name'}, password], 'login', 'the only text box of a sign-in'],
        [[{autocomplete: 'tel'}, password], 'login', 'a phone-number sign-in'],
        [[{autocomplete: 'tel'}], 'identity'],
        [[{name: 'login_email_confirm'}, password], 'login'],
        [[{name: 're_email'}], null],
        [[{name: 'resume_title'}], null],
        [[{name: 'accountName'}, password], 'login'],
        [[{name: 'accounting_code'}], null],
        [[{name: 'nick'}, password, {type: 'password', name: 'pw2', hidden: true}], 'login', 'a hidden second password box'],
        [[{name: 'passport_exp_date'}], null],
        [[{name: 'email'}, {name: 'confirm_email'}, password], null, 'a sign-up repeat box before the password', 1],
        [[{name: 'x'}, {name: 'passport_place_of_issue'}, password], null, 'a document box before the password', 1],
        [[{name: 'first_name'}, password], 'identity'],
        [[{name: 'card_number'}, password], 'card'],
        [[{name: 'first_name'}, {name: 'last_name'}, {name: 'phone'}, password], 'identity', 'a sign-up phone box', 2],
        [[{name: 'name'}, {autocomplete: 'tel'}, password], 'identity', 'a sign-up phone box', 1],
        [[{name: 'zip'}, {type: 'tel', name: 'phone'}, password], 'identity', 'a sign-up phone box', 1],
        [[{type: 'tel', name: 'phone'}, password], 'login', 'a phone-number sign-in'],
        [[{name: 'passport_place_of_issue'}], null],
        [[{name: 'license_note'}], null],
        [[{name: 'license_number'}], 'license-number'],
        [[{label: 'License portal user'}, password], 'login'],
        [[{name: 'other'}, {label: '연락처'}, password], 'identity', 'a sign-up contact number', 1],
        [[{label: '연락처'}, password], 'login', 'a contact number that signs in'],
        [[{name: 'exp_year'}], 'card'],
        [[{name: 'export_type'}], null],
        [[{name: 'email', autocomplete: 'email'}, {name: 'confirm_email', autocomplete: 'email'}], null, 'a repeat box', 1],
        [[{name: 'x1'}, {name: 'trap', hidden: true}, password], 'login', 'a hidden honeypot does not take the user name'],
    ];
    for (const [specs, expected, why = '', index = 0] of cases) {
        assert.equal(kind(specs, index), expected, JSON.stringify(specs[index]) + (why ? ' — ' + why : ''));
    }

    // Sign-up or sign-in: [fields, form options, index, kind, new password offered?]
    const email = {name: 'email', type: 'email'};
    const intents = [
        [[email, password], {buttons: ['Log in']}, 0, 'login', false, 'a sign-in e-mail'],
        [[email, password], {buttons: ['Log in']}, 1, 'login', false, 'a sign-in password'],
        [[email, password], {buttons: ['Create account']}, 0, 'identity', false, 'a sign-up e-mail is the user’s own'],
        [[email, password], {buttons: ['Create account']}, 1, 'login', true, 'a sign-up password gets a new one'],
        [[email, password], {buttons: ['회원가입']}, 1, 'login', true, 'Korean sign-up'],
        [[email, password], {buttons: ['로그인']}, 1, 'login', false, 'Korean sign-in'],
        [[email, password], {buttons: ['Continue'], attributes: {action: '/users/register'}}, 1, 'login', true, 'the form’s action'],
        [[email, password], {buttons: ['Continue'], attributes: {id: 'login-form'}}, 0, 'login', false, 'the form’s id'],
        [[{name: 'username'}, password], {buttons: ['Sign up']}, 0, null, false, 'a new user name gets no saved login'],
        [[{name: 'user', autocomplete: 'username'}, password], {buttons: ['Join now']}, 0, null, false, 'nor with the token'],
        [[{name: 'first_name'}, {name: 'phone'}, email, password], {}, 3, 'login', true, 'several personal details: a sign-up'],
        [[{name: 'first_name'}, {name: 'phone'}, email, password], {}, 2, 'identity', false, 'its e-mail'],
        [[email, password, {type: 'password', name: 'confirm'}], {}, 1, 'login', true, 'two password boxes'],
        [[email, {type: 'password', autocomplete: 'current-password'}], {buttons: ['Sign up']}, 1, 'login', false, 'the token wins over words'],
        [[email], {buttons: ['Next']}, 0, 'email', false, 'the first step of a sign-in'],
        [[email], {buttons: ['Sign up']}, 0, 'identity', false, 'the first step of a sign-up'],
        [[email, password], {buttons: ['Sign in', 'Sign up']}, 1, 'login', false, 'a sign-in form that also links to sign-up'],
        [[email, password], {}, 1, 'login', false, 'no words: a sign-in'],
        [[email, password], {buttons: ['Join the conversation']}, 0, 'login', false, 'a forum sign-in'],
        [[email, password], {buttons: ['Continue', ['Create account', 'button']]}, 1, 'login', false, 'a sign-up button beside the submit'],
        [[email, password], {buttons: ['Continue'], attributes: {class: 'registered-users'}}, 1, 'login', false, '“registered” is not a sign-up'],
        [[email, password], {buttons: [['Sign in', 'button'], 'Create my account']}, 1, 'login', true, 'the submit button speaks first'],
        [[email, password], {buttons: ['Create account · Sign in with Google'], attributes: {id: 'signup'}}, 1, 'login', true, 'both words: the form decides'],
        [[email, password], {buttons: ['Start designing']}, 0, 'login', false, '“designing” is not “sign in”'],
        [[email, password], {buttons: ['Sign up', 'Sign in with Google']}, 1, 'login', true, 'a social sign-in button says nothing'],
        [[email, password], {buttons: ['가입하기', '카카오로 로그인']}, 0, 'identity', false, 'nor in Korean'],
        [[{type: 'password', autocomplete: 'current-password'}, {type: 'password', autocomplete: 'new-password'}, {type: 'password', name: 'confirm'}], {}, 2, 'login', true, 'a change-password confirm box'],
        [[{type: 'password', autocomplete: 'current-password'}, {type: 'password', autocomplete: 'new-password'}], {}, 0, 'login', false, 'its current password'],
    ];
    for (const [specs, options, index, expected, fresh, why] of intents) {
        const result = facts(specs, index, options);
        assert.equal(result?.kind ?? null, expected, why);
        if (result) assert.equal(result.fresh, fresh, why + ' (new password)');
    }
    console.log('PASS field kinds (' + (cases.length + intents.length) + ' fields, sign-up and sign-in, Mac and iOS share one classifier)');
}

(async () => {
    // Only this extension's own top-frame content script.
    let bg = load();
    assert.equal(bg.ask({type: 'vaultpass.inline', op: 'open'}, {...top, id: 'other'}), undefined);
    assert.equal(bg.ask({type: 'vaultpass.inline', op: 'open'}, {...top, frameId: 3}), undefined);
    assert.equal(bg.ask({type: 'vaultpass.inline', op: 'open'}, {id: 'ext', frameId: 0}), undefined);
    assert.equal(bg.ask({type: 'other', op: 'open'}, top), undefined);
    assert.equal(bg.sent.length, 0);

    // A document Safari no longer shows (mid-navigation) cannot ask for the new site's values.
    bg = load({items: [{id: 'a', name: 'A'}]});
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'login'}, {...top, url: 'https://old.test/login'})).status, 'failed');
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'a', kind: 'login'}, {...top, url: 'https://old.test/login'})).status, 'failed');
    assert.notEqual((await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'login'}, {...top, url: 'https://example.com/other'})).status, 'failed');

    // The setting: VaultPass's own answer only; no answer is a failure the page asks again.
    bg = load({enabled: false});
    assert.deepEqual({...await bg.ask({type: 'vaultpass.inline', op: 'state'}, top)}, {status: 'ok', enabled: false});
    bg = load({reply: m => m.action === 'inlineState' ? {status: 'failed'} : {}});
    assert.deepEqual({...await bg.ask({type: 'vaultpass.inline', op: 'state'}, top)}, {status: 'failed'});

    // Off: nothing beyond asking for the setting.
    bg = load({enabled: false});
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'open'}, top)).status, 'off');
    assert.deepEqual([...bg.sent.map(m => m.action)], ['inlineState']);

    // On: Face ID unlock for Safari's own address of the tab; this site's logins only, names only.
    bg = load({items: [
        {id: 'a', name: 'Example', username: 'alice', matched: true, refused: ''},
        {id: 'b', name: 'Elsewhere', username: 'bob', matched: false, refused: ''},
        {id: 'c', name: 'Guarded', username: 'carol', matched: true, refused: 'reprompt'}
    ]});
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'open'}, top)).status, 'invalid', 'a field kind is required');
    const opened = await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'login', url: 'https://evil.test'}, top);
    assert.equal(opened.status, 'ok');
    assert.deepEqual(JSON.parse(JSON.stringify(opened.items)), [{id: 'a', kind: 'login', name: 'Example', username: 'alice'}]);
    assert.ok(!bg.sent.some(m => 'kind' in m && m.action !== 'inlineState'), 'logins keep the popup’s message shape');
    assert.equal(bg.sent.find(m => m.action === 'unlock').url, 'https://example.com/login', 'the address is Safari’s, not the page’s');

    assert.equal(opened.single, false, 'a protected match still counts');
    const one = {id: 'a', name: 'Shop', matched: true, autoSelectable: true};
    for (const [items, single] of [[[one], true], [[{...one, autoSelectable: false}], false],
                                  [[one, {...one, id: 'b'}], false], [[one, {...one, id: 'b', refused: 'reprompt'}], false]]) {
        bg = load({items});
        const reply = await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'login'}, top);
        assert.equal(reply.single, single);
        assert.ok(!bg.sent.some(m => m.action === 'fill'), 'listing alone cannot fill');
    }

    // An e-mail box alone: logins, then identities, each asked by its own kind; a fill names its kind.
    bg = load({byKind: {
        login: [{id: 'a', name: 'Example', username: 'alice', matched: true, refused: ''}],
        identity: [{id: 'h', name: 'Home', username: 'Alice Lee', matched: true, refused: ''}]
    }});
    const both = await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'email'}, top);
    assert.deepEqual([...both.items.map(i => i.kind + ':' + i.id)], ['login:a', 'identity:h']);
    assert.equal(both.items[1].field, 'email', 'an identity from an e-mail box fills its address only');
    await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'h', kind: 'identity', field: 'email'}, top);
    assert.equal(bg.sent.filter(m => m.action === 'fill').pop().field, 'email');
    await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'v', kind: 'card', field: 'email'}, top);
    assert.ok(!('field' in bg.sent.filter(m => m.action === 'fill').pop()), 'e-mail only is for identities');

    // Many logins leave room for identities.
    bg = load({byKind: {
        login: Array.from({length: 10}, (_, i) => ({id: 'l' + i, name: 'L', username: '', matched: true, refused: ''})),
        identity: Array.from({length: 4}, (_, i) => ({id: 'i' + i, name: 'I', username: '', matched: true, refused: ''}))
    }});
    const shared = await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'email'}, top);
    assert.deepEqual([...shared.items.map(i => i.id)], ['l0', 'l1', 'l2', 'l3', 'l4', 'i0', 'i1', 'i2']);
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'secrets'}, top)).status, 'invalid');
    await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'v', kind: 'card', confirmed: true}, top);
    const fill = bg.sent.filter(m => m.action === 'fill').pop();
    assert.equal(fill.kind, 'card');
    assert.equal(fill.confirmed, true);
    await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'v', kind: 'card', confirmed: 'yes'}, top);
    assert.equal(bg.sent.filter(m => m.action === 'fill').pop().confirmed, false, 'only a real true confirms');
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'fill', item: 'v', kind: 'otp'}, top)).status, 'invalid');

    // Never on plain HTTP.
    bg = load({tabURL: 'http://example.com/'});
    assert.equal((await bg.ask({type: 'vaultpass.inline', op: 'open', kind: 'login'}, top)).status, 'failed');
    assert.ok(!bg.sent.some(m => m.action === 'unlock'));

    console.log('PASS sender, setting, HTTPS, kinds and listing limits');
    await signInSteps();
    fieldKinds();
})().catch(error => { console.error(error); process.exit(1); });
