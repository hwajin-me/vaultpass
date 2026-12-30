// Run with node --test VaultPassiOS/Tests/PopupTests.cjs. No browser or vault required.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const resources = path.join(__dirname, '../SafariExtension/Resources');
const html = fs.readFileSync(path.join(resources, 'popup.html'), 'utf8');
const script = fs.readFileSync(path.join(resources, 'popup.js'), 'utf8');

async function popup(fixtures, listing, overrides = {}, chrome) {
    const node = () => ({
        classList: {
            names: new Set(),
            add(name) { this.names.add(name); },
            toggle(name, enabled) { if (enabled) this.add(name); else this.names.delete(name); },
            contains(name) { return this.names.has(name); }
        },
        value: '', dataset: {}, children: [], setAttribute() {}, focus() { this.focused = true; },
        append(child) { this.children.push(child); },
        replaceChildren(...children) { this.children = children; },
        addEventListener(event, action) { this[event] = action; }
    });
    const ui = Object.fromEntries([...html.matchAll(/id="(.*?)"/g)].map(m => [m[1], node()]));
    const items = fixtures ?? Array.from({length: 51}, (_, i) => ({name: 'Example ' + i, matched: true}));
    const document = {body: node(), getElementById: id => ui[id], querySelectorAll: () => [], createElement: node};
    document.body.dataset.state = 'loading';
    const browser = {
        i18n: {getMessage: key => key},
        tabs: {query: async () => [{id: 1, url: 'https://example.org'}]},
        runtime: {sendNativeMessage: async (_, msg) => msg.action === 'lock' ? {status: 'locked'} : listing ? await listing : {items}}
    };
    Object.assign(browser, overrides);
    vm.runInNewContext(script, {document, browser, chrome, URL, performance, setTimeout, clearTimeout, console});
    await new Promise(resolve => setImmediate(resolve));
    return ui;
}

test('more results are reachable and filtering resets the page', async () => {
    const ui = await popup();
    assert.equal(ui.items.children.length, 50);
    assert.equal(ui.more.hidden, false);
    ui.more.click();
    assert.equal(ui.items.children.length, 51);
    assert.ok(ui.items.children[50].focused);
    assert.equal(ui.more.hidden, true);
    ui.search.value = 'Example 50';
    ui.search.input();
    assert.equal(ui.items.children.length, 1);
    ui.search.value = '';
    ui.search.input();
    assert.equal(ui.items.children.length, 50);
});
test('locking clears the old filter before reopening', async () => {
    const ui = await popup();
    ui.search.value = 'missing';
    ui.search.input();
    await ui.lock.click();
    assert.equal(ui.search.value, '');
    await ui.unlock.click();
    assert.equal(ui.items.children.length, 50);
});

test('a search miss offers a different hint from a site with no logins', async () => {
    const ui = await popup();
    ui.search.value = 'not-found';
    ui.search.input();
    assert.equal(ui.status.textContent, 'noSearchResults');
    assert.ok(ui.status.classList.contains('panel'));
    ui.search.value = '';
    ui.search.input();
    assert.equal(ui.status.textContent, '');
});

test('more results keep existing rows mounted', async () => {
    const ui = await popup();
    const first = ui.items.children[0];
    ui.more.click();
    assert.equal(ui.items.children[0], first);
});

test('paging a 10,000-login search only visits the next page', async () => {
    let reads = 0;
    const items = Array.from({length: 10000}, (_, i) => ({
        name: 'Example ' + i, matched: true,
        get username() { reads++; return 'fixture'; }
    }));
    const ui = await popup(items);
    ui.search.value = 'example';
    ui.search.input();
    reads = 0;
    ui.more.click();
    assert.equal(ui.items.children.length, 100);
    assert.ok(reads <= 50, 'at most one username read per new row');
    assert.equal(ui.items.children[99].children[0].children[1].textContent, 'fixture');
});

test('a search entered before the initial listing arrives is preserved', async () => {
    let resolveListing;
    const listing = new Promise(resolve => { resolveListing = resolve; });
    const ui = await popup(undefined, listing);
    ui.search.value = 'Example 50';
    ui.search.input();
    assert.equal(ui.search.value, 'Example 50');
    resolveListing({items: Array.from({length: 51}, (_, i) => ({name: 'Example ' + i, matched: true}))});
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(ui.search.value, 'Example 50');
    assert.equal(ui.items.children.length, 1);
    assert.equal(ui.items.children[0].children[0].children[0].textContent, 'Example 50');
});

test('a locked response clears a query entered during loading', async () => {
    let resolveListing;
    const ui = await popup(undefined, new Promise(resolve => { resolveListing = resolve; }));
    ui.search.value = 'pending query';
    ui.search.input();
    resolveListing({status: 'locked'});
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(ui.search.value, '');
    assert.equal(ui.items.children.length, 0);
    assert.equal(ui.more.hidden, true);
});

test('searching for undefined does not match an absent username', async () => {
    const ui = await popup([{name: 'Example', matched: true}]);
    ui.search.value = 'undefined';
    ui.search.input();
    assert.equal(ui.items.children.length, 0);
});

test('cold native disconnect retries the listing once and never repeats unlock', async () => {
    const calls = [];
    const ui = await popup([], null, {runtime: {sendNativeMessage: async (_, {action}) => {
        calls.push(action);
        if (calls.length === 2) return {status: 'locked'};
        throw Error('disconnected');
    }}});
    await new Promise(resolve => setTimeout(resolve, 350));
    assert.deepEqual(calls, ['list', 'list']);
    await ui.unlock.click();
    assert.deepEqual(calls, ['list', 'list', 'unlock']);
    assert.equal(ui.status.textContent, 'nativeConnection');
});

test('a lock cancels the delayed listing retry', async () => {
    const calls = [];
    const ui = await popup([], null, {runtime: {sendNativeMessage: async (_, {action}) => {
        calls.push(action);
        return action === 'lock' ? {status: 'locked'} : undefined;
    }}});
    await ui.lock.click();
    await new Promise(resolve => setTimeout(resolve, 350));
    assert.deepEqual(calls, ['list', 'lock']);
});

test('unavailable tab is not reported as native failure', async () => {
    const ui = await popup([], null, {tabs: {query: async () => { throw Error('no access'); }}});
    assert.equal(ui.status.textContent, 'invalid');
    assert.equal(ui.unlock.disabled, true);
});

test('unlock after locking does not wait for a superseded fill', async () => {
    let finish;
    const pending = new Promise(resolve => { finish = resolve; });
    const calls = [];
    const ui = await popup([], null, {runtime: {sendNativeMessage: async (_, {action}) => {
        calls.push(action);
        if (action === 'fill') return pending;
        if (action === 'lock') return {status: 'locked'};
        return {items: [{id: '1', name: action, matched: true}]};
    }}});
    const fill = ui.items.children[0].children[0].click();
    await new Promise(resolve => setImmediate(resolve));
    await ui.lock.click();
    await ui.unlock.click();
    finish({status: 'locked'});
    await fill;
    assert.deepEqual(calls, ['list', 'fill', 'lock', 'unlock']);
    assert.equal(ui.items.children[0].children[0].children[0].textContent, 'unlock');
});

async function waitForScan(ui) {
    for (let i = 0; !ui.scan.hidden && i < 500; i++) {
        await new Promise(resolve => setTimeout(resolve, 2));
    }
    assert.equal(ui.scan.hidden, true);
}

test('refining a large search reuses normalized names until lock', async () => {
    let reads = 0;
    const items = Array.from({length: 10000}, (_, i) => ({
        name: 'Example ' + i, matched: true,
        get username() { reads++; return 'fixture'; }
    }));
    const ui = await popup(items);
    ui.search.value = 'example';
    ui.search.input();
    reads = 0;
    ui.search.value = 'example 9876';
    ui.search.input();
    await waitForScan(ui);
    assert.equal(ui.items.children.length, 1);
    // Broad queries only normalize a page plus one. The first sparse query
    // must read the unseen suffix, but subsequent searches reuse the cache.
    assert.equal(reads, items.length - 51);
    reads = 0;
    ui.search.value = 'example 9875';
    ui.search.input();
    await waitForScan(ui);
    assert.equal(ui.items.children[0].children[0].children[0].textContent, 'Example 9875');
    assert.equal(reads, 0);
    await ui.lock.click();
    items[9876].name = 'Renamed';
    await ui.unlock.click();
    ui.search.value = 'renamed';
    ui.search.input();
    await waitForScan(ui);
    assert.equal(ui.items.children[0].children[0].children[0].textContent, 'Renamed');
});

test('a busy reply keeps the current page and action buttons mounted', async () => {
    const items = Array.from({length: 75}, (_, id) => ({id: String(id), name: 'Row ' + id, matched: true}));
    const ui = await popup([], null, {runtime: {sendNativeMessage: async (_, {action}) =>
        action === 'list' ? {items} : {status: 'busy'}}});
    ui.more.click();
    const row = ui.items.children[50];
    await row.children[0].click();
    assert.equal(ui.status.textContent, 'busy');
    assert.equal(ui.items.children.length, 75);
    assert.equal(ui.items.children[50], row);
});

test('callback transport waits for Safari and reads lastError only during the callback', async () => {
    const calls = [];
    const runtime = {sendNativeMessage(host, message, done) {
        calls.push([host, message.action]);
        setImmediate(() => {
            if (message.action === 'unlock') runtime.lastError = {message: 'private diagnostic'};
            done({status: 'locked'});
            delete runtime.lastError;
        });
    }};
    const ui = await popup([], null, {}, {runtime});
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(ui.status.textContent, '');
    await ui.unlock.click();
    assert.equal(ui.status.textContent, 'nativeConnection');
    assert.deepEqual(calls, [['us.myong.vaultpass', 'list'], ['us.myong.vaultpass', 'unlock']]);
});

test('missing API and malformed replies are distinct from transport failures', async () => {
    const missing = await popup([], null, {runtime: {}});
    assert.equal(missing.status.textContent, 'nativeUnavailable');
    let calls = 0;
    const ui = await popup([], null, {runtime: {sendNativeMessage: async () => {
        calls++;
        return {status: 'unlocked', items: {}};
    }}});
    assert.equal(ui.status.textContent, 'nativeInvalidReply');
    assert.equal(calls, 1);
});

/** Loads bridge.js as Safari injects it. */
function bridge() {
    const world = {browser: {runtime: {onMessage: {addListener() {}}}}};
    vm.runInNewContext(fs.readFileSync(path.join(resources, 'bridge.js'), 'utf8'), world);
    return world;
}

test('the bridge tells the page script that nothing answers its own requests', () => {
    assert.equal(bridge().safari.extension.repliesOnly, true);
});

test('locking during the retry tab check stops the pending page request', async () => {
    let queries = 0, sends = 0, ui;
    ui = await popup([], null, {
        tabs: {
            query: async () => {
                if (++queries === 4) await ui.lock.click();
                return [{id: 1, url: 'https://example.org'}];
            },
            sendMessage: async () => { sends++; return sends === 1 ? undefined : {}; }
        },
        scripting: {executeScript: async () => [{result: true}]},
        runtime: {sendNativeMessage: async (_, {action}) => {
            if (action === 'list') return {items: [{id: '1', name: 'One', matched: true}]};
            if (action === 'lock') return {status: 'locked'};
            return {status: 'step', name: 'check'};
        }}
    });
    await ui.items.children[0].children[0].click();
    assert.equal(queries, 4);
    assert.equal(sends, 1);
    assert.equal(ui.items.children.length, 0);
});

test('a locked reply takes precedence over a stale listing', async () => {
    const ui = await popup([], null, {runtime: {sendNativeMessage: async () => ({status: 'locked', items: [{name: 'Old', matched: true}]})}});
    assert.equal(ui.items.children.length, 0);
    assert.equal(ui.status.textContent, '');
});
