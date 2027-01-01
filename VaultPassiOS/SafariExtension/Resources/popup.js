'use strict';
const $ = id => document.getElementById(id);
const text = key => browser.i18n.getMessage(key) || key;
let rows = [];
let matches = [];
let previousQuery = "";
let scanned = 0;
// Cache only queried rows. Replacing the native listing or locking drops the index.
let searchIndex = new WeakMap();
function searchableText(row) {
    let text = searchIndex.get(row);
    if (text === undefined) {
        const username = row.username;
        text = { username, value: `${row.name ?? ''} ${username ?? ''}`.toLocaleLowerCase() };
        searchIndex.set(row, text);
    }
    return text.value;
}
const pageSize = 50;
let limit = pageSize;
let working = false;
let lockEpoch = 0;
let pendingLocks = 0;
// With nothing listed, the message stands as a panel of its own instead of a small line.
const status = key => {
    $('status').textContent = key ? text(key) : '';
    updatePanel();
};
// Rechecked after rendering too: a message set before the rows arrived must not stay a panel.
function updatePanel() {
    $('status').classList.toggle('panel', Boolean($('status').textContent) && !$('items').children.length);
}
async function current() {
    let tab;
    try { [tab] = await bounded(browser.tabs.query({active: true, currentWindow: true})); }
    catch { throw Error('invalid'); }
    if (!Number.isInteger(tab?.id) || tab.id < 0) throw Error('invalid');
    // No tab, no URL (an internal Safari page) or an unparsable one: the page is unusable, not the connection.
    let url;
    try { url = new URL(tab?.url); } catch { throw Error('invalid'); }
    if (url.protocol !== 'https:' || url.username || url.password) throw Error('invalid');
    return {tab: tab.id, url: tab.url, origin: url.origin};
}
/** Page-side calls get a deadline too: a bridge that never answers must not keep `working` set. */
/** A message to the page's top frame, asked again when Safari answers at once with nothing (as
    background.js `toPage`): the page's script is loaded, yet the answer sometimes goes missing. */
async function toPage(tab, message) {
    const epoch = lockEpoch;
    for (let attempt = 0; ; attempt++) {
        const reply = await bounded(browser.tabs.sendMessage(tab.tab, message, {frameId: 0}));
        if (reply !== undefined && reply !== null || attempt >= 2) return reply;
        await new Promise(resolve => setTimeout(resolve, 150));
        // Locked or cancelled meanwhile, or another page now: nothing is sent again.
        if (epoch !== lockEpoch) return undefined;
        if ((await unchanged(tab)).url !== tab.url) throw Error('expired');
        if (epoch !== lockEpoch) return undefined;
    }
}

async function bounded(promise, ms = 10000) {
    let timer;
    try {
        return await Promise.race([promise, new Promise((_, reject) => { timer = setTimeout(() => reject(Error('expired')), ms); })]);
    } finally { clearTimeout(timer); }
}
// Dispatch exactly once. A callback API returns undefined before the native host replies.
function sendNative(message) {
    const host = 'us.myong.vaultpass';
    const runtime = globalThis.chrome?.runtime;
    if (typeof runtime?.sendNativeMessage === 'function') {
        return new Promise((resolve, reject) => {
            const pending = runtime.sendNativeMessage(host, message, response => {
                // lastError is only available during this callback. Never expose its contents.
                if (runtime.lastError) reject(Error('nativeConnection'));
                else resolve(response);
            });
            pending?.then(resolve, reject);
        });
    }
    return browser.runtime.sendNativeMessage(host, message);
}
async function native(action, tab, extra = {}) {
    if (typeof globalThis.chrome?.runtime?.sendNativeMessage !== 'function' &&
        typeof browser.runtime?.sendNativeMessage !== 'function') throw Error('nativeUnavailable');
    const message = action === 'lock' ? {action} : {action, tab: tab.tab, url: tab.url, ...extra};
    let timer;
    let response;
    const timeout = Error('nativeTimeout');
    try {
        response = await Promise.race([
            sendNative(message),
            new Promise((_, reject) => { timer = setTimeout(() => reject(timeout), action === 'unlock' ? 75000 : 25000); })
        ]);
    } catch (error) {
        throw error === timeout ? timeout : Error('nativeConnection');
    } finally { clearTimeout(timer); }
    if (response == null) throw Error('nativeConnection');
    if (typeof response !== 'object' || Array.isArray(response) ||
        (response.status !== undefined && typeof response.status !== 'string') ||
        (!response.status && !Array.isArray(response.items)) ||
        (response.status === 'unlocked' && !Array.isArray(response.items)) ||
        ('items' in response && (!Array.isArray(response.items) ||
            response.items.some(row => !row || typeof row !== 'object' || Array.isArray(row)))) ||
        (response.reason !== undefined && typeof response.reason !== 'string')) throw Error('nativeInvalidReply');
    return response;
}
async function unchanged(original) {
    const now = await current();
    if (now.tab !== original.tab || now.origin !== original.origin) throw Error('expired');
    return now;
}
const element = (tag, className, value) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (value) node.textContent = value;
    return node;
};
/** Logins for this site first; the rest appear only while searching and cannot be filled here. */
let scanTimer;
function render(appendPage = false) {
    clearTimeout(scanTimer);
    if (document.body.dataset.state === 'locked') {
        searchIndex = new WeakMap();
        previousQuery = '';
        $('search').value = '';
        limit = pageSize;
    }
    const query = $('search').value.trim().toLocaleLowerCase();
    const list = $('items');
    // A longer substring cannot match a row excluded by its nonempty prefix.
    // Empty-query results are site-only and must never limit a new search.
    if (!appendPage) {
        if (previousQuery && query.startsWith(previousQuery)) {
            matches = matches.filter(row => searchableText(row).includes(query));
        } else {
            matches = [];
            scanned = 0;
        }
        previousQuery = query;
        list.replaceChildren();
    }
    scanPage(query, appendPage ? list.children.length : -1);
}
function scanPage(query, focusIndex) {
    const list = $('items');
    const deadline = performance.now() + 5;
    // Stop after one lookahead row. More resumes the scan without revisiting skipped rows.
    while (scanned < rows.length && matches.length <= limit) {
        const row = rows[scanned++];
        if (query ? searchableText(row).includes(query) : row.matched) matches.push(row);
        if (scanned % 256 === 0 && performance.now() >= deadline) break;
    }
    const pending = scanned < rows.length && matches.length <= limit;
    list.setAttribute('aria-busy', String(pending));
    $('scan').hidden = !pending;
    if (pending) {
        $('scan').value = scanned / rows.length;
        scanTimer = setTimeout(() => scanPage(query, focusIndex), 0);
    }
    $('more').hidden = matches.length <= limit;
    for (const row of matches.slice(list.children.length, limit)) {
        // One compact row per login: the row itself fills; a small trailing button fills the
        // one-time code when the login has one. Refused and other-site rows are not buttons.
        const item = element('li');
        list.append(item);
        const username = query ? searchIndex.get(row).username : row.username;
        const fillable = !row.refused && row.matched;
        const main = element(fillable ? 'button' : 'div', 'row');
        main.append(element('span', 'name', row.name));
        const detail = fillable ? username : [username, text(row.refused || 'otherSite')].filter(Boolean).join(' · ');
        if (detail) main.append(element('span', 'detail', detail));
        item.append(main);
        if (!fillable) { item.classList.add('inert'); continue; }
        const account = [row.name, username].filter(Boolean).join(', ');
        main.setAttribute('aria-label', `${text('fill')}: ${account}`);
        main.addEventListener('click', () => run('fill', row.id));
        if (row.code !== false) {
            // A 44-point target around the small capsule (`.code span`).
            const code = element('button', 'code');
            code.append(element('span', '', text('codeShort')));
            code.setAttribute('aria-label', `${text('code')}: ${account}`);
            code.addEventListener('click', () => run('code', row.id));
            item.append(code);
        }
    }
    if (focusIndex >= 0 && list.children[focusIndex]) {
        const next = list.children[focusIndex];
        next.tabIndex = -1;
        next.focus();
        focusIndex = -1;
    }
    if (!pending && document.body.dataset.state === 'unlocked' && !matches.length) {
        status(query ? 'noSearchResults' : 'empty');
    }
    updatePanel();
}
/** Only a listing or a lost session changes the rows on screen. */
function show(reply) {
    const lostSession = ['locked', 'openApp'].includes(reply.status);
    if (lostSession || (!reply.items && document.body.dataset.state === 'loading')) {
        rows = [];
        document.body.dataset.state = 'locked';
    } else if (reply.items) {
        limit = pageSize;
        previousQuery = '';
        searchIndex = new WeakMap();
        rows = reply.items;
        document.body.dataset.state = 'unlocked';
    }
    status(reply.reason?.replaceAll('-', '_') || (reply.status === 'locked' ? '' : reply.status));
    // A status-only reply must not discard keyboard focus or rebuild paginated rows.
    if (reply.items || document.body.dataset.state === 'locked') render();
}
async function run(action, item) {
    if (pendingLocks && ['unlock', 'list'].includes(action)) { status('busy'); return; }
    if (working && action !== 'lock') return;
    if (action === 'lock') {
        pendingLocks++;
        lockEpoch++;
        rows = [];
        document.body.dataset.state = 'locked';
        render();
    }
    const epoch = lockEpoch;
    // Lock supersedes the previous operation, even if its native reply is still pending.
    working = true;
    if (action === 'unlock') {
        // The native prompt can close before the extension finishes listing.
        // Keep the unlock action hidden until this request resolves.
        document.body.dataset.state = 'loading';
        status('');
    }
    try {
        if (action === 'lock') {
            // Lock never depends on the page: send it without a tab so it works on any page.
            const reply = await native('lock', {}, {});
            if (epoch === lockEpoch) show(reply);
            return;
        }
        const tab = await current();
        $('unlock').disabled = false;
        if (epoch !== lockEpoch) return;
        let reply;
        try {
            reply = await native(action, tab, item ? {item} : {});
        } catch (error) {
            // A cold extension can disconnect before its first reply. Only retry the read.
            if (action !== 'list' || error.message !== 'nativeConnection' || epoch !== lockEpoch) throw error;
            await new Promise(resolve => setTimeout(resolve, 250));
            if (epoch !== lockEpoch) return;
            const checked = await unchanged(tab);
            if (epoch !== lockEpoch) return;
            reply = await native('list', checked);
        }
        if (epoch !== lockEpoch) return;
        // Only the initial, user-opened popup lists. Never repeat a cancelled prompt.
        if (action === 'list' && reply.status === 'locked' && !reply.reason) {
            const checked = await unchanged(tab);
            if (epoch !== lockEpoch) return;
            action = 'unlock';
            reply = await native(action, checked, {});
            if (epoch !== lockEpoch) return;
            await unchanged(tab);
            if (epoch !== lockEpoch) return;
        }
        if (reply.status === 'step') {
            // Top frame only: no cross-origin iframe access or arbitrary page-provided frame IDs.
            await unchanged(tab);
            if (epoch !== lockEpoch) return;
            const installed = await bounded(browser.scripting.executeScript({target: {tabId: tab.tab, frameIds: [0]}, func: () => globalThis.__vaultpassBridge === true}));
            if (epoch !== lockEpoch) return;
            if (!installed[0]?.result) {
                await bounded(browser.scripting.executeScript({target: {tabId: tab.tab, frameIds: [0]}, files: ['bridge.js', 'vaultpass-page.js']}));
                if (epoch !== lockEpoch) return;
            }
            const page = await toPage(tab, {name: reply.name, payload: reply.payload});
            if (epoch !== lockEpoch) return;
            const checkedTab = await unchanged(tab);
            if (epoch !== lockEpoch) return;
            reply = await native('step', checkedTab, {session: reply.session, reply: page});
            if (epoch !== lockEpoch) return;
            if (reply.status === 'deliver') {
                await unchanged(tab);
                if (epoch !== lockEpoch) return;
                const payload = reply.payload;
                reply = null;
                try {
                    const result = await toPage(tab, {name: 'vaultpass.fill', payload});
                    if (epoch !== lockEpoch) return;
                    status(result?.status === 'ok' ? 'ok' : 'expired');
                    if (result?.status === 'ok') window.close();
                } finally { for (const key of Object.keys(payload)) delete payload[key]; }
                return;
            }
        }
        if (epoch !== lockEpoch) return;
        // Unlock that answers "locked" without a reason would look as if nothing happened.
        if (action === 'unlock' && reply.status === 'locked' && !reply.reason) reply = {status: 'openApp', reason: 'unlock-failed'};
        show(reply);
    } catch (error) {
        if (epoch !== lockEpoch) return;
        const reason = ['invalid', 'expired', 'nativeTimeout', 'nativeConnection', 'nativeUnavailable', 'nativeInvalidReply'].includes(error?.message) ? error.message : 'expired';
        // Without a usable page there is nothing to unlock for.
        if (reason === 'invalid') {
            rows = [];
            document.body.dataset.state = 'locked';
            $('unlock').disabled = true;
            render();
        } else if (document.body.dataset.state === 'loading') {
            document.body.dataset.state = 'locked';
            render();
        }
        console.warn('VaultPass request failed:', reason);
        status(reason);
    }
    finally {
        if (action === 'lock') pendingLocks--;
        if (epoch === lockEpoch) working = false;
    }
}
$('scan').setAttribute('aria-label', text('search'));
for (const el of document.querySelectorAll('[data-text]')) el.textContent = text(el.dataset.text);
$('search').placeholder = text('search'); $('search').setAttribute('aria-label', text('search'));
$('search').addEventListener('input', () => { limit = pageSize; status(''); render(); });
$('more').addEventListener('click', () => {
    if ($('more').hidden) return;
    limit += pageSize;
    render(true);
});
$('unlock').addEventListener('click', () => run('unlock'));
$('lock').addEventListener('click', () => run('lock'));
run('list');
