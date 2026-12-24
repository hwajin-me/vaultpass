/* VaultPass's in-field menu on iPhone and iPad (inline.js): the only background work.
   Security: a request counts only from this extension's own content script in a tab's top
   frame. The page's address is read from Safari (tabs.get), never taken from the page, and
   rechecked before each step, so a page that navigates away mid-fill gets nothing. The
   native side (SafariWebVaultSession) unlocks with Face ID, lists names and usernames only,
   and checks the address again before any value leaves the vault; the fill itself goes the
   popup's way (snapshot, native plan, `vaultpass.fill`), with the page's part answered by the
   content script that asked (`answered` below). Cards and ID numbers go to the native
   side only with `confirmed`, set by inline.js after a second tap that names them. Nothing runs while the setting
   "Show VaultPass in form fields" is off. */
'use strict';
const HOST = 'us.myong.vaultpass';
const busy = new Set();
// What a field asks for (inline.js `kindOf`) and the native kinds listed for it, in order.
const LISTS = {
    login: ['login'], email: ['login', 'identity'], card: ['card'], identity: ['identity'],
    'passport-number': ['passport-number'], 'license-number': ['license-number'], ssn: ['ssn'], 'kr-rrn': ['kr-rrn'],
    'jp-my-number': ['jp-my-number'], 'jp-residence-card': ['jp-residence-card'],
};
const ITEMS = 8;
/* Multi-step sign-ins (the user name on one page, the password on the next), as the Mac
   extension does (SafariLoginSteps): after a login filled a page that asked for no password yet,
   its tab keeps that choice for STEP_LIFETIME on the same site. The next page's password box gets
   that login's password: the native side matches the login to the new address again and fills
   only while Face ID's session is still open (no new prompt without a tap); otherwise the login
   leads the list when the user taps the icon. Memory only: a restarted worker forgets it. */
const STEP_LIFETIME = 120000;
// Page loads a step lasts: the password page normally follows at once.
const STEP_PAGES = 2;
const MAX_STEPS = 64;
const steps = new Map();
// Second-level labels under which sites register their names (example.co.kr, example.com.au).
const SHARED_SECOND = new Set(['co', 'com', 'net', 'org', 'or', 'ne', 'go', 'ac', 'gov', 'edu']);

/** The registrable part of a host, roughly: the native side checks the login's own URIs anyway. */
function site(host) {
    const labels = host.toLowerCase().split('.');
    const keep = labels.length > 2 && SHARED_SECOND.has(labels[labels.length - 2]) && labels[labels.length - 1].length === 2 ? 3 : 2;
    return labels.slice(-keep).join('.');
}

function stepFor(at) {
    const step = steps.get(at.tab);
    if (!step) return null;
    if (Date.now() - step.created > STEP_LIFETIME || step.site !== site(new URL(at.url).hostname) || step.pages > STEP_PAGES) {
        steps.delete(at.tab);
        return null;
    }
    return step;
}

/* `carry`: a further user name step of the same sign-in (an automatic fill): it keeps the first
   step's start and page count, so a page that asks again and again cannot extend the limits. */
function remember(at, item, carry = false) {
    const previous = carry ? steps.get(at.tab) : null;
    if (steps.size >= MAX_STEPS && !steps.has(at.tab)) steps.clear();
    steps.set(at.tab, {item, site: site(new URL(at.url).hostname),
                       created: previous ? previous.created : Date.now(), pages: previous ? previous.pages : 0});
}

/* The tab went to another address. Another site ends the step (Safari reports addresses of
   sites the extension may use; elsewhere STEP_PAGES and the lifetime end it). */
function navigated(tabId, url) {
    const step = steps.get(tabId);
    if (!step || typeof url !== 'string') return;
    try { if (site(new URL(url).hostname) !== step.site) steps.delete(tabId); } catch { steps.delete(tabId); }
}
// Rows kept for each later kind of a list (an e-mail box's identities), so many logins cannot hide them.
const RESERVED = 3;
const KINDS = new Set(Object.values(LISTS).flat());
/* A fill's two questions to the page (its snapshot, then the values), one per tab. Each is
   answered by the content script that asked for the fill, which reaches the page script in its
   own isolated world (inline.js `converse`, bridge.js `__vaultpassPage`), with a ticket good for
   one answer within PAGE_LIFETIME. Not a message to the tab: Safari on iPhone answers those with
   nothing while that same script's own question waits, which is exactly when a fill asks, and
   executeScript needs host access and may hand back the page script's promise unawaited. The
   page's snapshot and the plan are checked natively as before (origin, session, one use). */
const PAGE_LIFETIME = 10000;
const questions = new Map();

function sendNative(message) {
    const runtime = globalThis.chrome?.runtime;
    if (typeof runtime?.sendNativeMessage === 'function') {
        return new Promise((resolve, reject) => {
            const pending = runtime.sendNativeMessage(HOST, message, response => {
                if (runtime.lastError) reject(Error('nativeConnection'));
                else resolve(response);
            });
            pending?.then(resolve, reject);
        });
    }
    return browser.runtime.sendNativeMessage(HOST, message);
}

async function bounded(promise, ms) {
    let timer;
    try {
        return await Promise.race([promise, new Promise((_, reject) => { timer = setTimeout(() => reject(Error('expired')), ms); })]);
    } finally { clearTimeout(timer); }
}

async function native(message, ms = 25000) {
    const reply = await bounded(sendNative(message), ms);
    if (!reply || typeof reply !== 'object' || Array.isArray(reply)) throw Error('nativeInvalidReply');
    return reply;
}

/** The tab as Safari reports it now: HTTPS, no credentials in the address. */
async function page(tabId) {
    const tab = await bounded(browser.tabs.get(tabId), 5000);
    const url = new URL(tab.url);
    if (url.protocol !== 'https:' || url.username || url.password) throw Error('invalid');
    return {tab: tab.id, url: tab.url, origin: url.origin, active: tab.active === true};
}

async function same(original) {
    const now = await page(original.tab);
    if (now.origin !== original.origin) throw Error('expired');
    return now;
}

async function enabled() {
    const reply = await native({action: 'inlineState'}, 10000);
    return reply.enabled === true;
}

/** Logins keep the popup's message shape (no `kind`); other kinds name theirs. */
function request(action, at, kind, extra = {}) {
    return Object.assign({action, tab: at.tab, url: at.url}, kind === 'login' ? {} : {kind}, extra);
}

async function list(at, kind, extra = {}) {
    let reply = await native(request('list', at, kind, extra));
    // A list needs an unlock no older than a minute; otherwise Face ID, as in the popup.
    if (reply.status === 'locked') reply = await native(request('unlock', at, kind, extra), 75000);
    if (reply.status !== 'unlocked' || !Array.isArray(reply.items)) return {status: reply.status === 'empty' ? 'empty' : 'failed'};
    // Only items for this site (cards and identities: all), never a refused one; names and usernames only.
    const items = reply.items
        .filter(row => row && row.matched === true && !row.refused && typeof row.id === 'string' && row.id.length <= 128)
        .map(row => ({id: row.id, kind, name: String(row.name ?? '').slice(0, 120), username: String(row.username ?? '').slice(0, 120)}));
    // Count before filtering and truncation: a second, protected match still needs a choice.
    const matches = kind === 'login' ? reply.items.filter(row => row?.matched === true) : [];
    return {status: 'ok', items, single: matches.length === 1 && matches[0].autoSelectable === true && items.length === 1};
}

async function open(at, wanted) {
    const lists = [];
    let single = false;
    let failure = null;
    for (const kind of LISTS[wanted]) {
        const emailOnly = wanted === 'email' && kind === 'identity';
        const listed = await list(at, kind, emailOnly ? {field: 'email'} : {});
        // A vault with no logins answers "empty" for logins; an e-mail box still lists identities.
        if (listed.status === 'empty') continue;
        if (listed.status !== 'ok') { failure = failure || listed; continue; }
        // An identity chosen in an e-mail box fills its e-mail address only.
        if (wanted === 'login') single = listed.single;
        lists.push(emailOnly ? listed.items.map(item => ({...item, field: 'email'})) : listed.items);
    }
    if (!lists.some(items => items.length) && failure) return failure;
    const later = lists.slice(1).reduce((sum, items) => sum + Math.min(items.length, RESERVED), 0);
    const items = (lists[0] || []).slice(0, ITEMS - later);
    for (const rest of lists.slice(1)) items.push(...rest.slice(0, ITEMS - items.length));
    // The login chosen on this sign-in's first step leads.
    const step = LISTS[wanted].includes('login') ? stepFor(at) : null;
    const chosen = step ? items.findIndex(item => item.kind === 'login' && item.id === step.item) : -1;
    if (chosen > 0) items.unshift(...items.splice(chosen, 1));
    return {status: items.length ? 'ok' : 'empty', items, single: single && (!step || chosen === 0)};
}

/** One question to the page for the content script that asked: kept for its single answer. */
function question(at, job, name, payload) {
    const ticket = crypto.randomUUID();
    questions.set(at.tab, Object.assign(job, {ticket, at, asked: Date.now()}));
    return {status: 'page', ticket, name, payload};
}

async function fill(at, item, kind, confirmed, field, automatic = false) {
    const extra = Object.assign({item, confirmed}, field ? {field} : {}, automatic ? {automatic} : {});
    let reply = await native(request('fill', at, kind, extra));
    // A tap after Face ID's session closed (the list stayed open past a minute): Face ID again, as
    // the list asks for it. A fill without a tap (`automatic`) never shows a prompt.
    if (reply.status === 'locked' && !automatic) {
        const unlocked = await native(request('unlock', at, kind, field ? {field} : {}), 75000);
        if (unlocked.status === 'unlocked') {
            await same(at);
            reply = await native(request('fill', at, kind, extra));
        }
    }
    // A card or ID number: the menu shows what goes where; the native side remembers it asked.
    if (reply.status === 'confirm') return {status: 'confirm'};
    if (reply.status !== 'step' || typeof reply.session !== 'string') {
        return {status: reply.status === 'locked' ? 'locked' : reply.status === 'refused' ? 'refused' : 'failed'};
    }
    await same(at);
    return question(at, {stage: 'snapshot', session: reply.session, item, kind, field, automatic}, reply.name, reply.payload);
}

/** The page's answer to a fill's question (`question`): the snapshot goes to the native plan, whose
    values the page is then asked to fill; the fill's own answer ends it. */
/** Largest page answer passed to VaultPass (characters of JSON). */
const MAX_PAGE_REPLY = 256 * 1024;

/** A question this tab has not answered yet, and still may. */
function waiting(tab) {
    const job = questions.get(tab);
    return !!job && Date.now() - job.asked <= PAGE_LIFETIME;
}

async function answered(at, message) {
    const job = questions.get(at.tab);
    // One answer per ticket, in time, from the site VaultPass asked (Safari's address of the tab now).
    if (!job || job.ticket !== message.ticket) return {status: 'failed'};
    questions.delete(at.tab);
    if (Date.now() - job.asked > PAGE_LIFETIME || at.origin !== job.at.origin) return {status: 'failed'};
    let reply = message.reply && typeof message.reply === 'object' && !Array.isArray(message.reply) ? message.reply : null;
    // The page builds the snapshot from its own DOM: a bloated one is refused, not forwarded.
    try { if (reply && JSON.stringify(reply).length > MAX_PAGE_REPLY) reply = null; } catch { reply = null; }
    if (job.stage === 'snapshot') {
        if (!reply) return {status: 'failed'};
        const field = job.field ? {field: job.field} : {};
        const planned = await native(request('step', at, job.kind, Object.assign({session: job.session, reply}, field)));
        if (planned.status !== 'deliver' || !planned.payload || typeof planned.payload !== 'object') return {status: 'failed'};
        await same(at);
        return question(at, {stage: 'fill', item: job.item, kind: job.kind, automatic: job.automatic, identifierStep: planned.identifierStep === true},
                        'vaultpass.fill', planned.payload);
    }
    const ok = reply?.status === 'ok';
    if (job.kind === 'login') {
        if (ok && job.identifierStep) remember(at, job.item, job.automatic);
        // A failed automatic try keeps the step for another (nextStep); a tapped fill replaces it.
        else if (ok || !job.automatic) steps.delete(at.tab);
    }
    return {status: ok ? 'ok' : 'failed', step: ok && job.identifierStep};
}

/** The next step's password box is on the page (inline.js saw it): fill it while Face ID's session is open. */
async function nextStep(at) {
    const step = stepFor(at);
    if (!step) return {status: 'none'};
    // The tab the user is looking at only, as the Mac's sign-in steps (inline.js asks again when it is shown).
    if (!at.active) return {status: 'inactive'};
    const result = await fill(at, step.item, 'login', false, undefined, true);
    // Locked: no Face ID prompt the user did not ask for; the login leads the list instead.
    if (result.status === 'locked') return {status: 'locked'};
    // Not this page's login (another subdomain's, or one that asks for the master password): ended.
    if (result.status === 'refused') { steps.delete(at.tab); return {status: 'none'}; }
    // Failed (busy, a box still appearing): kept for another try within the step's limits.
    // Otherwise the page's questions follow; `answered` ends the step or keeps it for a further
    // user name step.
    return result.status === 'page' ? result : {status: 'failed'};
}

async function handle(message, sender) {
    if (message.op === 'state') {
        // Only VaultPass's answer turns the menu off for a page; no answer is a failure to ask again.
        const reply = await native({action: 'inlineState'}, 10000);
        return reply.status === 'ok' ? {status: 'ok', enabled: reply.enabled === true} : {status: 'failed'};
    }
    const at = await page(sender.tab.id);
    // The document that asked must be the one Safari shows: during a navigation an old page's
    // script can still ask, and must never receive the new site's values.
    if (['fill', 'step', 'page', 'open'].includes(message.op) && typeof sender.url === 'string') {
        let origin = null;
        try { origin = new URL(sender.url).origin; } catch { origin = null; }
        if (origin !== at.origin) return {status: 'failed'};
    }
    // Asked by every page load: answered from memory, without the native side, unless a step waits.
    if (message.op === 'pending') {
        const step = stepFor(at);
        if (!step) return {pending: false};
        // Back or Forward to a page of the sign-in ends it; so does turning the setting off.
        if (message.returned === true || !(await enabled())) { steps.delete(at.tab); return {pending: false}; }
        step.pages += 1;
        return {pending: !!stepFor(at)};
    }
    // A page's answer is serialised by its single-use ticket, not by `busy`: an icon tap waiting
    // on Face ID in this tab must not turn away the answer a running fill depends on.
    if (message.op === 'page') {
        if (typeof message.ticket !== 'string' || message.ticket.length > 64) return {status: 'invalid'};
        // Turning the setting off takes effect at once, mid-fill too.
        if (!(await enabled())) { questions.delete(at.tab); steps.delete(at.tab); return {status: 'off'}; }
        return await answered(at, message);
    }
    if (busy.has(at.tab)) return {status: 'busy'};
    busy.add(at.tab);
    try {
        // Rechecked for every action: turning the setting off takes effect at once.
        if (!(await enabled())) { steps.delete(at.tab); return {status: 'off'}; }
        if (message.op === 'open' && Object.hasOwn(LISTS, message.kind)) return await open(at, message.kind);
        // One fill at a time per tab: a second would replace the first one's question.
        if ((message.op === 'step' || message.op === 'fill') && waiting(at.tab)) return {status: 'busy'};
        if (message.op === 'step') return await nextStep(at);
        if (message.op === 'fill' && typeof message.item === 'string' && message.item.length <= 128 && KINDS.has(message.kind)) {
            const field = message.field === 'email' && message.kind === 'identity' ? 'email' : undefined;
            return await fill(at, message.item, message.kind, message.confirmed === true, field,
                              message.kind === 'login' && message.automatic === true);
        }
        return {status: 'invalid'};
    } finally { busy.delete(at.tab); }
}

browser.runtime.onMessage.addListener((message, sender) => {
    if (!message || message.type !== 'vaultpass.inline' || !['state', 'open', 'fill', 'pending', 'step', 'page'].includes(message.op)) return;
    if (sender.id !== browser.runtime.id || !sender.tab || !Number.isInteger(sender.tab.id) || sender.frameId !== 0) return;
    return handle(message, sender).catch(() => ({status: 'failed'}));
});
browser.tabs.onRemoved?.addListener(tab => { steps.delete(tab); questions.delete(tab); });
browser.tabs.onUpdated?.addListener((tabId, change) => {
    // A new document cannot answer the old one's question: without this the next fill in the
    // tab is turned away as busy until the question expires.
    if (change?.status === 'loading') questions.delete(tabId);
    navigated(tabId, change?.url);
});
