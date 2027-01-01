// Run with node Scripts/test-safari-popup.cjs. Pure popup UI, no browser or native data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
function element() {
    const classes = new Set();
    return {
        classList: {
            add(name) { classes.add(name); },
            toggle(name, enabled) { if (enabled) classes.add(name); else classes.delete(name); },
            contains(name) { return classes.has(name); }
        },
        children: [], value: '', dataset: {}, events: {},
        append(node) { this.children.push(node); },
        replaceChildren() { this.children = []; },
        addEventListener(name, fn) { this.events[name] = fn; },
        setAttribute(key, value) { this[key] = value; }, focus() { this.focusCount = (this.focusCount ?? 0) + 1; }
    };
}
const nodes = {};
const document = { body: element(), querySelectorAll: () => [], createElement: element,
    getElementById: id => nodes[id] ??= element() };
let timer, tick = 0;
function drain() {
    for (let i = 0; timer && i < 500; i++) {
        const work = timer;
        timer = undefined;
        work();
    }
    assert.equal(timer, undefined);
}
const context = vm.createContext({ document,
    performance: { now: () => tick += 6 },
    setTimeout(fn) { timer = fn; return fn; },
    clearTimeout(fn) { if (timer === fn) timer = undefined; }, browser: { i18n: {getMessage: s => s} } });
const source = fs.readFileSync(path.join(__dirname, '../VaultPassiOS/SafariExtension/Resources/popup.js'), 'utf8');
vm.runInContext(source.replace(/run\('list'\);\s*$/, ''), context);
const rows = Array.from({length: 100000}, (_, i) => ({
    id: String(i), name: 'Demo ' + i, username: 'member' + i, matched: i % 2 === 0
}));
function input(text, wait = true) {
    nodes.search.value = text;
    nodes.search.events.input();
    if (wait) drain();
}
function names() { return nodes.items.children.map(item => item.children[0].children[0].textContent); }
context.show({status: 'unlocked', items: [
    {name: 'Shop', username: 'work', matched: true, code: true},
    {name: 'Shop', username: 'home', matched: true, code: true}
]});
const [work, home] = nodes.items.children;
assert.match(work.children[0]['aria-label'], /work/);
assert.match(home.children[0]['aria-label'], /home/);
assert.match(home.children[1]['aria-label'], /home/);
context.show({status: 'unlocked', items: rows});
assert.equal(names().length, 50);
assert.equal(names().at(-1), 'Demo 98');
nodes.more.events.click();
drain();
assert.equal(names().at(-1), 'Demo 198');
const start = performance.now();
input('demo');
console.log('100k broad first page ms', (performance.now() - start).toFixed(2));
assert.equal(vm.runInContext('scanned', context), 51);
input('demo 9');
nodes.more.events.click();
drain();
assert.deepEqual(names(), rows.filter(r => r.name.startsWith('Demo 9')).slice(0, 100).map(r => r.name));
input('absent', false);
assert.equal(nodes.scan.hidden, false);
assert.ok(vm.runInContext('scanned', context) < rows.length);
input('demo 99999');
assert.equal(nodes.scan.hidden, true);
assert.deepEqual(names(), ['Demo 99999']);
assert.equal(nodes.more.hidden, true);
input('demo 1');
assert.equal(names()[0], 'Demo 1');
input('member99999');
assert.deepEqual(names(), ['Demo 99999']);
const otherSite = nodes.items.children[0];
assert.ok(otherSite.classList.contains('inert'));
assert.equal(otherSite.children.length, 1);
assert.equal(otherSite.children[0].events.click, undefined);
assert.match(otherSite.children[0].children[1].textContent, /otherSite/);
input('no match');
assert.equal(nodes.status.textContent, 'noSearchResults');
input('demo 99999', false);
context.show({status: 'unlocked', items: [rows[0]]});
drain();
assert.equal(names().length, 0);
input('');
assert.deepEqual(names(), ['Demo 0']);
context.show({status: 'unlocked', items: rows});
input('member99999', false);
assert.ok(timer);
context.show({status: 'locked'});
drain();
assert.equal(nodes.scan.hidden, true);
assert.deepEqual(names(), []);
assert.equal(nodes.search.value, '');
assert.equal(vm.runInContext('scanned', context), 0);
console.log('PASS pagination, prefix, replacement, off-site search and lock');

// A sparse next page must focus its first row only once across scan slices.
input('');
context.show({status: 'unlocked', items: rows.map((row, i) => ({...row, matched: i <= 50}))});
nodes.more.events.click();
drain();
assert.equal(nodes.items.children[50].focusCount, 1);

(async () => {
    context.current = async () => ({tab: 1, url: 'https://example.com/'});
    const actions = [];
    context.native = async action => {
        actions.push(action);
        return action === 'list' ? {status: 'locked'} : {status: 'unlocked', items: [rows[0]]};
    };
    await context.run('list');
    assert.deepEqual(actions, ['list', 'unlock']);
    assert.equal(document.body.dataset.state, 'unlocked');
    context.show({status: 'locked'});
    const opening = nodes.unlock.events.click();
    assert.equal(document.body.dataset.state, 'loading', 'hide the biometric button during verification');
    await opening;
    assert.equal(document.body.dataset.state, 'unlocked');
    assert.deepEqual(names(), ['Demo 0']);
    context.show({status: 'locked'});
    context.native = async () => ({status: 'locked'});
    await nodes.unlock.events.click();
    assert.equal(document.body.dataset.state, 'locked');
    actions.length = 0;
    context.native = async action => {
        actions.push(action);
        return {status: 'locked', reason: 'session-expired'};
    };
    await context.run('list');
    assert.deepEqual(actions, ['list']);
    actions.length = 0;
    context.native = async action => {
        actions.push(action);
        return action === 'list' ? {status: 'locked'} : {status: 'locked', reason: 'biometrics-cancelled'};
    };
    await context.run('list');
    assert.deepEqual(actions, ['list', 'unlock']);
    assert.equal(document.body.dataset.state, 'locked');
    let finish, started;
    const ready = new Promise(resolve => { started = resolve; });
    context.native = async action => {
        if (action !== 'unlock') return {status: 'locked'};
        started();
        return new Promise(resolve => { finish = resolve; });
    };
    const pending = context.run('list');
    await ready;
    await context.run('lock');
    finish({status: 'unlocked', items: [rows[0]]});
    await pending;
    assert.equal(document.body.dataset.state, 'locked');
    assert.deepEqual(names(), []);
    console.log('PASS Safari biometric progress, success and cancellation');
})().catch(error => { console.error(error); process.exitCode = 1; });
