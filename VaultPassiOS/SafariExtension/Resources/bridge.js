/* Isolated-world compatibility adapter. Never accepts window.postMessage. */
(() => {
    if (globalThis.__vaultpassBridge) return;
    globalThis.__vaultpassBridge = true;
    const listeners = [];
    const waiting = new Map();
    globalThis.safari = {
        self: {addEventListener: (name, fn) => { if (name === 'message') listeners.push(fn); }},
        // Nothing here answers the page script's own requests or collects a submitted login, so
        // it must not start either (vaultpass-page.js `asks`).
        extension: {repliesOnly: true, dispatchMessage: (name, message) => {
            if (name !== 'vaultpass.reply') return;
            const done = waiting.get(message.id);
            if (done) { waiting.delete(message.id); done(message); }
        }}
    };
    const page = message => {
        if (!message || !['vaultpass.snapshot', 'vaultpass.fill'].includes(message.name)) return;
        return new Promise(resolve => {
            const id = crypto.randomUUID();
            const timer = setTimeout(() => { waiting.delete(id); resolve({status: 'timeout'}); }, 3000);
            waiting.set(id, result => { clearTimeout(timer); resolve(result); });
            for (const listener of listeners) listener({name: message.name, message: {...message.payload, id}});
        });
    };
    browser.runtime.onMessage.addListener(page);
    // The same, for `browser.scripting.executeScript` (background.js `toPage`), which runs in this
    // isolated world: never reachable from the page's own scripts.
    Object.defineProperty(globalThis, '__vaultpassPage', {value: page});
})();
