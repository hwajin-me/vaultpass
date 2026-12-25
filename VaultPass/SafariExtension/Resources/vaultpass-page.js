/* VaultPass's only page script (Safari App Extension content script, every frame).
   It decides nothing and does nothing until the extension asks, with one exception: the
   inline menu (see "Inline menu"), which asks VaultPass on its own when the user focuses a field
   and adds VaultPass's icon in a closed shadow root. Once a password box has the focus it also
   notes a submitted login in memory (see "Submissions") until the extension takes it. It
   defines no global: it lives in
   Safari's isolated script world, inside this closure. All analysis is Swift
   (SafariPageAnalysis); this file only reports facts and applies a plan to exactly the
   elements a snapshot named, after rechecking them. Contract: SafariPageSnapshot.swift. */
(() => {
    'use strict';
    if (typeof safari === 'undefined' || !safari.self || !safari.extension) return;
    const LIMIT = {fields: 300, controls: 300, frames: 50, options: 300, totalOptions: 3000, text: 512, page: 4000, nodes: 30000, near: 120};
    const isTop = window === window.top;
    // Whether VaultPass answers what this script asks on its own (inline menu, shortcut) and
    // collects submissions. Not on iOS, where the popup only sends commands (bridge.js).
    const asks = !safari.extension.repliesOnly;
    let token = null;
    let sequence = 0;
    // Element references of the latest snapshot only; replaced by every new snapshot.
    let elements = [];

    function documentToken() {
        if (!token) {
            const bytes = new Uint8Array(16);
            crypto.getRandomValues(bytes);
            token = Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
        }
        return token;
    }
    const text = (value, limit) => String(value == null ? '' : value).replace(/\s+/g, ' ').trim().slice(0, limit || LIMIT.text);
    const box = r => ({x: r.left, y: r.top, width: r.width, height: r.height});

    function clipPathOK(value) {
        const path = String(value || 'none').trim().toLowerCase();
        return path === 'none' || /^inset\(\s*0(?:px|%)?(?:\s+0(?:px|%)?){0,3}(?:\s+round\b[^)]*)?\)$/.test(path);
    }

    /* The element's parent, crossing out of an open shadow root to its host. */
    const up = node => node.parentElement || (node.parentNode && node.parentNode.host) || null;

    /* Style facts of an element and everything above it, as seen by a descendant. Within one
       snapshot they are computed once per ancestor (shared by every field below it), so a
       page with thousands of elements costs one style read per node, and the snapshot only
       reads layout, never writes, so the browser lays out once. */
    const ROOT = {hidden: false, opacity: 1, clipped: false, box: {left: -Infinity, top: -Infinity, right: Infinity, bottom: Infinity}};
    let memo = null;

    function own(node, style, above) {
        const opacity = Number(style.opacity);
        return {
            hidden: above.hidden || !!node.hidden || !!node.inert || style.visibility !== 'visible' || style.display === 'none',
            opacity: above.opacity * (Number.isFinite(opacity) ? opacity : 1),
            clipped: above.clipped || !clipPathOK(style.clipPath) || (!!style.clip && style.clip !== 'auto' && /absolute|fixed/.test(style.position || '')),
            box: above.box
        };
    }

    function ancestry(node, depth) {
        if (!node || node.nodeType !== 1 || depth > 256) return ROOT;
        if (memo && memo.has(node)) return memo.get(node);
        const style = getComputedStyle(node);
        const facts = own(node, style, ancestry(up(node), depth + 1));
        if (node !== document.documentElement && node !== document.body && !/^(?:inline|contents)$/.test(style.display || '')) {
            const overflow = style.overflowX + ' ' + style.overflowY;
            if (/hidden|clip|auto|scroll/.test(overflow)) {
                const clip = node.getBoundingClientRect();
                if (clip.width < 4 || clip.height < 4) facts.clipped = true;
                else if (/hidden|clip/.test(overflow)) {
                    const b = facts.box;
                    facts.box = {left: Math.max(b.left, clip.left), top: Math.max(b.top, clip.top),
                                 right: Math.min(b.right, clip.right), bottom: Math.min(b.bottom, clip.bottom)};
                }
            }
        }
        if (memo) memo.set(node, facts);
        return facts;
    }

    const POINTS = [[0.5, 0.5], [0.25, 0.5], [0.75, 0.5], [0.5, 0.3], [0.5, 0.7], [0.25, 0.3], [0.75, 0.3], [0.25, 0.7], [0.75, 0.7]];

    /* Facts only; SafariPageAnalysis.usable decides. */
    function visibility(el) {
        // Hidden the cheap way (menus, closed dialogs): no ancestor styles, no hit tests.
        if (!el.getClientRects().length || (el.checkVisibility && !el.checkVisibility({visibilityProperty: true}))) {
            return {rendered: el.getClientRects().length > 0, hiddenByStyle: true, opacity: 0, clipped: false, sampledPoints: 0, ownPoints: 0,
                    visibleRect: {x: 0, y: 0, width: 0, height: 0}};
        }
        const r = el.getBoundingClientRect();
        const f = own(el, getComputedStyle(el), ancestry(up(el), 0));
        const facts = {rendered: true, hiddenByStyle: f.hidden, opacity: f.opacity, clipped: f.clipped, sampledPoints: 0, ownPoints: 0};
        const left = Math.max(r.left, f.box.left), top = Math.max(r.top, f.box.top);
        const right = Math.min(r.right, f.box.right), bottom = Math.min(r.bottom, f.box.bottom);
        const width = Math.max(0, right - left), height = Math.max(0, bottom - top);
        facts.visibleRect = {x: left, y: top, width, height};
        if (width > 0 && height > 0 && !f.hidden) {
            // Hit-test in the element's own tree so a field inside a shadow root can hit itself.
            const root = el.getRootNode && el.getRootNode().elementFromPoint ? el.getRootNode() : document;
            // Center first. One own point is enough for the verdict (`visible`: some sampled point
            // is the element's), so the other eight are tried only while none was found.
            for (const [fx, fy] of POINTS) {
                const x = left + width * fx, y = top + height * fy;
                if (x < 0 || y < 0 || x >= innerWidth || y >= innerHeight) continue;
                facts.sampledPoints++;
                const hit = root.elementFromPoint(x, y);
                const label = hit && hit.closest ? hit.closest('label') : null;
                if (hit && (hit === el || el.contains(hit) || (label && label.control === el))) { facts.ownPoints++; break; }
            }
        }
        return facts;
    }

    /* The same rule as SafariPageAnalysis.visible (keep the two in step), on live facts. */
    function visibleNow(el) {
        const r = el.getBoundingClientRect(), f = visibility(el), shown = f.visibleRect;
        if (!f.rendered || f.hiddenByStyle || f.opacity < 0.1 || f.clipped) return false;
        if (r.width < 4 || r.height < 4 || r.right <= 0 || r.left >= innerWidth || r.bottom + scrollY <= 0) return false;
        if (shown.width < 4 || shown.height < 4 || shown.width * shown.height < r.width * r.height * 0.25) return false;
        return f.sampledPoints === 0 || f.ownPoints > 0;
    }

    /* Text of an element without the form controls inside it: a <label> around a <select> or
       <textarea> would otherwise report every option, or the text typed as default value. */
    const QUIET = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SELECT', 'TEXTAREA', 'BUTTON', 'svg']);
    function plain(root, limit) {
        let out = '';
        (function each(node) {
            for (let child = node.firstChild; child && out.length < limit * 2; child = child.nextSibling) {
                if (child.nodeType === 3) out += child.data;
                else if (child.nodeType === 1 && !QUIET.has(child.tagName)) { out += ' '; each(child); out += ' '; }
            }
        })(root);
        return text(out, limit);
    }

    /* `labels`: the element's <label>s in document order. */
    const labelText = labels => text(Array.from(labels || []).map(l => plain(l, LIMIT.text)).join(' '));

    /* Text of the elements an ARIA attribute names, in the element's own tree. */
    function referenced(el, attribute) {
        const ids = el.getAttribute(attribute);
        if (!ids) return '';
        const root = el.getRootNode ? el.getRootNode() : document;
        return text(ids.split(/\s+/).slice(0, 4).map(id => {
            const found = id && root.getElementById ? root.getElementById(id) : null;
            return found && found !== el ? plain(found, LIMIT.near) : '';
        }).join(' '), LIMIT.near * 2);
    }

    /* Names that frameworks and payment libraries give a field outside name and id. */
    const DATA = ['data-field', 'data-field-name', 'data-fieldname', 'data-name', 'data-label', 'data-testid', 'data-test', 'data-test-id', 'data-qa',
                  'data-cy', 'data-automation-id', 'data-stripe', 'data-recurly', 'data-braintree-name', 'data-encrypted-name', 'data-checkout',
                  'formcontrolname', 'ng-model', 'v-model', 'data-bind'];
    const dataHint = el => text(DATA.map(name => el.getAttribute(name)).filter(Boolean).join(' '), LIMIT.near * 2);

    /* What the field was when Swift classified it: a node later reused as another field
       (new password, other form, other label) no longer matches. */
    function identity(el, labels) {
        return [el.tagName, el.type, el.getAttribute('autocomplete') || '', el.name || '', el.id || '', labelText(labels || el.labels),
                text(el.getAttribute('aria-label')), text(el.getAttribute('placeholder')), referenced(el, 'aria-labelledby'),
                text(el.getAttribute('title')), dataHint(el)].join('\u0000');
    }

    function formIndex(forms, form) {
        if (!form) return null;
        if (!forms.has(form)) forms.set(form, forms.size);
        return forms.get(form);
    }

    const HEADING = /^H[1-6]$/;

    /* How the page is read: control-first, never by walking every node and text of the page.
       1. Per tree (the document and each open shadow root, depth ≤ 8; closed ones stay private
          to the page by design) one native querySelectorAll finds the elements that matter:
          controls, frames, labels, headings and ARIA roles. Shadow hosts cannot be selected,
          so each element is asked `shadowRoot` once, at the first reading only.
       2. The trees are merged into the one order the old full walk used: a host, then its
          shadow tree, then its own children. Everything the old walk did not enter (controls,
          frames, links, buttons, script, svg …) is not entered here either.
       3. Text is read only around fields: the last three texts before each field (back to the
          previous field) and the first after it, walking the same order locally. Recognition
          therefore sees exactly the facts the full walk produced (checked against it on random
          trees with shadow roots and mutations), and on a page larger than the old walk's
          budget it still finds every field.
       Structure only: no style and no layout is read. Bounded by LIMIT.nodes elements for the
       host check (past it the snapshot says `truncated`) and LIMIT.nodes nodes for the text
       walks (past it a field has less label text; it is still found). */
    const SELECTOR = 'input,select,textarea,iframe,button,a[href],label,h1,h2,h3,h4,h5,h6,legend,[role],[aria-live]';
    // Elements whose children the reading skips: options, default values, "Show"/"Forgot
    // password?" texts, frames and non-text content name no field.
    const CLOSED = 'input,select,textarea,iframe,button,a[href],script,style,noscript,template,svg';
    const reached = el => !(el.parentElement && el.parentElement.closest(CLOSED));
    // Elements whose content no reading uses at all: not walked, and left out of heading and
    // label text (`plain`). A link's or frame's text is not walked but can be part of a heading.
    const SILENT = 'script,style,noscript,template,select,textarea,button,svg';
    const entered = el => {
        const tag = el.tagName;
        return !(tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'IFRAME' || tag === 'BUTTON'
                 || (tag === 'A' && el.hasAttribute('href')) || QUIET.has(tag));
    };
    const FOLLOWING = 4;   // Node.DOCUMENT_POSITION_FOLLOWING
    const inTreeOrder = (a, b) => a === b ? 0 : (a.compareDocumentPosition(b) & FOLLOWING ? -1 : 1);

    /* Per tree, kept between snapshots: its selected elements (`nodes`), the hosts whose shadow
       trees are read, custom elements that may attach a shadow root later (`waiting`), and
       whether it must be selected again. */
    const trees = new Map();
    let composed = new Set();   // The trees of the current order.
    let order = null;           // Selected elements of every tree, in reading order.
    let found = null;           // The last result, valid until the DOM it was read from changes.

    function addHost(tree, el) {
        if (el.shadowRoot) { if (tree.depth < 8 && reached(el)) tree.hosts.push(el); }
        else if (tree.waiting.size < 500 && el.localName.includes('-')) tree.waiting.add(el);
    }

    function discover(root, depth, budget) {
        const tree = {depth, nodes: [], hosts: [], waiting: new Set(), dirty: true, cut: false};
        trees.set(root, tree);
        for (const el of root.querySelectorAll('*')) {
            if (--budget.left < 0) { tree.cut = true; break; }
            addHost(tree, el);
        }
        watch(root);
        return tree;
    }

    function tree(root, depth, budget) {
        let known = trees.get(root);
        // A host moved to another depth: which of its hosts are read depends on the depth.
        if (known && known.depth !== depth) { trees.delete(root); known = null; }
        known = known || discover(root, depth, budget);
        if (known.dirty) {
            known.nodes = Array.from(root.querySelectorAll(SELECTOR)).filter(reached);
            // A Set drops repeats in linear time (indexOf made pages with many components quadratic).
            known.hosts = Array.from(new Set(known.hosts)).filter(h => h.isConnected && h.getRootNode() === root
                                             && h.shadowRoot && reached(h)).sort(inTreeOrder);
            for (const w of known.waiting) if (!w.isConnected || w.getRootNode() !== root || w.shadowRoot) known.waiting.delete(w);
            known.dirty = false;
        }
        return known;
    }

    /* One tree's elements in reading order, each read shadow tree right after its host. */
    function compose(root, depth, out, budget) {
        const current = tree(root, depth, budget);
        composed.add(root);
        const hosts = current.hosts;
        const shadow = host => compose(host.shadowRoot, depth + 1, out, budget);
        let h = 0;
        for (const el of current.nodes) {
            while (h < hosts.length && hosts[h] !== el && (hosts[h].compareDocumentPosition(el) & FOLLOWING)) shadow(hosts[h++]);
            out.push(el);
            if (h < hosts.length && hosts[h] === el) shadow(hosts[h++]);
        }
        while (h < hosts.length) shadow(hosts[h++]);
        return out;
    }

    /* The same decisions, in the same order, as the full walk made on each element. */
    function classify(nodes) {
        const result = {fields: [], controls: [], frames: [], alerts: [], labels: [], buttons: [], truncated: false};
        let heading = '';
        for (const node of nodes) {
            const tag = node.tagName;
            if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA') {
                const type = node.type;
                if (type !== 'hidden') result.fields.push({el: node, near: [], heading, after: ''});
                if (tag === 'INPUT' && (type === 'submit' || type === 'button' || type === 'image')) {
                    result.controls.push(node);
                    if (type === 'submit') result.buttons.push({el: node, fields: result.fields.length});
                }
            } else if (tag === 'IFRAME') {
                result.frames.push(node);
            } else if (tag === 'BUTTON' || (tag === 'A' && node.hasAttribute('href'))) {
                result.controls.push(node);
                if (tag === 'BUTTON' && node.type === 'submit') result.buttons.push({el: node, fields: result.fields.length});
            } else if (!QUIET.has(tag)) {
                if (tag === 'LABEL') result.labels.push(node);
                const role = node.getAttribute('role');
                if (HEADING.test(tag) || tag === 'LEGEND' || role === 'heading') heading = plain(node, LIMIT.near);
                else if (role === 'button' || role === 'link') result.controls.push(node);
                if (result.alerts.length < 10 && (role === 'alert' || node.getAttribute('aria-live') === 'assertive')) result.alerts.push(node);
            }
        }
        return result;
    }

    /* Reading order, one node at a time, for the walks around a field. A host comes before its
       (read) shadow tree, and the shadow tree before the host's own children. */
    const shadowOf = el => { const s = el.shadowRoot; return s && composed.has(s) ? s : null; };
    function lastIn(node) {
        for (;;) {
            if (node.nodeType !== 1) return node;
            if (entered(node) && node.lastChild) { node = node.lastChild; continue; }
            const s = shadowOf(node);
            if (s && s.lastChild) { node = s.lastChild; continue; }
            return node;
        }
    }
    function previous(node) {
        if (node.previousSibling) return lastIn(node.previousSibling);
        const parent = node.parentNode;
        if (!parent || parent.nodeType === 9) return null;
        if (parent.nodeType === 11) return parent.host || null;
        const s = shadowOf(parent);
        return s && s.lastChild ? lastIn(s.lastChild) : parent;
    }
    function next(node) {
        if (node.nodeType === 1) {
            const s = shadowOf(node);
            if (s && s.firstChild) return s.firstChild;
            if (entered(node) && node.firstChild) return node.firstChild;
        }
        for (;;) {
            if (node.nextSibling) return node.nextSibling;
            const parent = node.parentNode;
            if (!parent || parent.nodeType === 9) return null;
            if (parent.nodeType === 11) {
                const host = parent.host;
                if (!host) return null;
                if (entered(host) && host.firstChild) return host.firstChild;
                node = host;
                continue;
            }
            node = parent;
        }
    }
    const nearText = node => text(node.data.slice(-LIMIT.near * 2)).slice(-LIMIT.near);

    /* For every field: the last three texts since the previous field, nearest last, and the
       first text before the next field. Only these nodes are visited. */
    /* Every field is already found when this runs, so running out of budget here only means
       less label text, never a missed field: it does not mark the reading truncated. Each walk
       is also capped per field, so one huge gap between two fields can't starve the rest. */
    function context(result) {
        const budget = {left: LIMIT.nodes};
        const perWalk = 2000;
        const fields = result.fields.slice(0, LIMIT.fields + 1);
        fields.forEach((entry, i) => {
            const stop = i > 0 ? fields[i - 1].el : null;
            const near = [];
            let walk = perWalk;
            for (let node = previous(entry.el); node && node !== stop; node = previous(node)) {
                if (--budget.left < 0 || --walk < 0) break;
                if (node.nodeType === 3 && /\S/.test(node.data)) {
                    near.unshift({parent: node.parentNode, value: nearText(node)});
                    if (near.length === 3) break;
                }
            }
            entry.near = near;
            const end = i + 1 < result.fields.length ? result.fields[i + 1].el : null;
            walk = perWalk;
            for (let node = next(entry.el); node && node !== end; node = next(node)) {
                if (--budget.left < 0 || --walk < 0) break;
                if (node.nodeType === 3 && /\S/.test(node.data)) { entry.after = nearText(node).slice(0, 20); break; }
            }
        });
    }

    /* Changes since the last reading. The observer exists only after the extension asked once
       and only records (no work in its callback); an idle page lets it go, see `idle`. */
    const OBSERVED = {childList: true, characterData: true, subtree: true, attributes: true,
                      attributeFilter: ['for', 'id', 'type', 'role', 'href', 'aria-live']};
    let observer = null;
    let records = [];
    let flooded = false;
    let idleTimer = 0;
    function noted(list) {
        if (flooded) return;
        // A page that keeps changing is simply read again in full; no record is held for it.
        if (records.length + list.length > 500) { flooded = true; records = []; return; }
        for (const record of list) records.push(record);
    }
    function watch(root) { if (observer) observer.observe(root, OBSERVED); }

    // The element names `SELECTOR` selects, for testing one element without a selector match;
    // its attribute parts are tested in `selected`. Keep the two in step.
    const SELECTED = new Set(['input', 'select', 'textarea', 'iframe', 'button', 'label', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'legend']);
    const selected = el => {
        const name = el.localName.toLowerCase();
        return SELECTED.has(name) || (name === 'a' && el.hasAttribute('href')) || el.hasAttribute('role') || el.hasAttribute('aria-live');
    };
    // Elements of added subtrees one reading visits per tree; past it the tree is read afresh,
    // which costs one native pass, not more than following a re-render piece by piece.
    const ADDED = 5000;

    /* Which trees must be selected again, and whether only texts changed. Changes inside
       elements no reading uses (an option list, a button label, a script) change nothing.
       The records of a burst (a framework re-rendering, a list replaced again and again) are
       reduced first and the DOM is asked once about the result:
       - removals: only an element the last reading selected, or a host it read, can be lost
         (or moved out of reach), so each changed tree checks those once, however many records
         removed something;
       - additions: only subtrees still in a read tree count, and of nested ones the top one.
         Each is visited once, for selected elements and shadow hosts together. */
    function settle() {
        if (!observer) return null;
        noted(observer.takeRecords());
        if (flooded) return null;
        let texts = false;
        const dirty = new Set();
        const lost = new Set();     // Trees something was removed from.
        const added = new Set();    // Elements added anywhere, judged where they are now.
        for (const record of records) {
            const target = record.target;
            const element = target.nodeType === 1 ? target : target.parentElement;
            // An attribute counts unless an ancestor is skipped (the element itself may be a field).
            const scope = record.type === 'attributes' ? element && element.parentElement : element;
            if (target.nodeType !== 9 && target.nodeType !== 11 && scope && scope.closest(SILENT)) continue;
            const root = target.getRootNode();
            // Detached since: its removal is a record of its own in the tree it left, and what
            // of it comes back arrives as an addition. Its text may still have mattered.
            if (!trees.has(root)) { texts = true; continue; }
            // VaultPass's own icon host coming or going changes nothing the reading uses.
            if (record.type === 'childList' && inlineHost && Array.from(record.addedNodes).concat(Array.from(record.removedNodes)).every(n => n === inlineHost)) continue;
            if (record.type === 'attributes') { dirty.add(root); continue; }
            texts = true;
            if (record.type === 'characterData') continue;
            if (record.removedNodes.length) lost.add(root);
            for (const node of record.addedNodes) if (node.nodeType === 1) added.add(node);
        }
        records = [];
        // Gone from its tree, or moved where the reading does not enter (into a button, say:
        // that addition is skipped above, so only this check sees the move).
        const gone = root => el => el.getRootNode() !== root || !reached(el);
        for (const root of lost) {
            const known = trees.get(root);
            if (!dirty.has(root) && (known.nodes.some(gone(root)) || known.hosts.some(gone(root)))) dirty.add(root);
        }
        const left = new Map();     // Per tree, what is left of ADDED.
        const afresh = new Set();   // Trees read from scratch: their additions were too large.
        for (const node of added) {
            const root = node.getRootNode();
            const known = trees.get(root);
            if (!known || afresh.has(root)) continue;
            let top = true;
            for (let up = node.parentNode; up && up !== root; up = up.parentNode) if (added.has(up)) { top = false; break; }
            if (!top) continue;
            // New hosts, and custom elements that may become one, join the tree's lists here.
            let budget = left.has(root) ? left.get(root) : ADDED;
            const hosts = known.hosts.length;
            // A removed field already forces a full selection below. Still visit
            // every added element for shadow hosts and the traversal budget.
            let selects = dirty.has(root) || selected(node);
            addHost(known, node);
            const all = node.getElementsByTagName('*');   // Live and lazy: stops with the budget.
            for (let i = 0, el; (el = all[i]); i++) {
                if (--budget < 0) break;
                if (!selects && selected(el)) selects = true;
                addHost(known, el);
            }
            left.set(root, budget);
            if (budget < 0) afresh.add(root);
            else if (selects || known.hosts.length > hosts) dirty.add(root);
        }
        for (const root of afresh) { trees.delete(root); dirty.add(root); }
        // A custom element that attached its shadow root since; attaching is not a mutation.
        for (const [root, known] of trees) {
            let attached = false;
            for (const w of known.waiting) if (w.shadowRoot) { known.waiting.delete(w); addHost(known, w); attached = true; }
            if (attached) dirty.add(root);
        }
        for (const root of dirty) { const known = trees.get(root); if (known) known.dirty = true; }
        return {text: texts, structure: dirty.size > 0};
    }

    function stop() {
        if (observer) observer.disconnect();
        observer = null; records = []; flooded = false;
        trees.clear(); composed = new Set(); order = null; found = null;
    }

    /* The reading for this snapshot: the kept one while nothing it depends on changed, the
       changed trees selected again otherwise; a first reading starts the observer. An empty
       result ("no form here") and a truncated one are kept the same way. */
    function structure() {
        const change = settle();
        clearTimeout(idleTimer);
        // Idle: a page not asked about for a minute keeps no observer and no references.
        idleTimer = setTimeout(stop, 60000);
        if (found && change && !change.text && !change.structure) return found;
        if (!change) {
            stop();
            observer = new MutationObserver(noted);
        }
        if (!order || !change || change.structure) {
            composed = new Set();
            order = compose(document, 0, [], {left: LIMIT.nodes});
            for (const root of trees.keys()) if (!composed.has(root)) trees.delete(root);
        }
        const result = classify(order);
        result.truncated = Array.from(composed).some(root => trees.get(root).cut);
        context(result);
        found = result;
        return result;
    }

    function snapshot(options) {
        memo = new Map();
        try { return collect(options); } finally { memo = null; }
    }

    function collect(options) {
        sequence += 1;
        elements = [];
        const forms = new Map();
        const found = structure();
        let truncated = found.truncated;
        // One lookup per <label>, not a search of the tree for every field.
        const labels = new Map();
        for (const label of found.labels) {
            const control = label.control;
            if (control) { if (labels.has(control)) labels.get(control).push(label); else labels.set(control, [label]); }
        }
        const groups = new Map();
        const fields = [];
        let options_left = LIMIT.totalOptions;
        for (const {el, near, heading, after} of found.fields) {
            if (fields.length >= LIMIT.fields) { truncated = true; break; }
            const element = elements.length;
            const own = labels.get(el) || [];
            elements.push({el, identity: identity(el, own), form: el.form});
            const rect = box(el.getBoundingClientRect());
            const tag = el.tagName.toLowerCase();
            const field = {
                element, tag, type: text(el.type), name: text(el.name), idAttribute: text(el.id),
                autocomplete: text(el.getAttribute('autocomplete')), label: labelText(own),
                ariaLabel: text(el.getAttribute('aria-label')), placeholder: text(el.getAttribute('placeholder')),
                form: formIndex(forms, el.form), maxLength: el.maxLength > 0 ? el.maxLength : null, minLength: el.minLength > 0 ? el.minLength : null,
                pattern: text(el.getAttribute('pattern')), inputMode: text(el.inputMode || el.getAttribute('inputmode')),
                passwordRules: text(el.getAttribute('passwordrules') || (el.form && el.form.getAttribute('passwordrules'))),
                disabled: !!el.disabled, readOnly: !!el.readOnly, ariaInvalid: el.getAttribute('aria-invalid') === 'true', hasValue: tag === 'select' ? el.selectedIndex > 0 : String(el.value || '') !== '',
                labelledBy: referenced(el, 'aria-labelledby'), described: referenced(el, 'aria-describedby'), title: text(el.getAttribute('title')),
                dataHint: dataHint(el), legend: groupName(el, groups), heading, before: '', after,
                rect, visibility: visibility(el)
            };
            field.before = nearby(el, near, field, fields[fields.length - 1]);
            if (tag === 'select') {
                // Disabled options are left out; the selected one is reported by its position in this list.
                const usable = Array.from(el.options).slice(0, Math.min(LIMIT.options, Math.max(0, options_left))).filter(o => !o.disabled);
                options_left -= usable.length;
                if (usable.length < el.options.length) truncated = true;
                field.options = usable.map(o => ({value: String(o.value).slice(0, LIMIT.text), text: text(o.text)}));
                const selected = usable.indexOf(el.options[el.selectedIndex]);
                field.selectedOption = selected >= 0 ? selected : null;
            }
            fields.push(field);
        }
        const controls = [];
        const picked = options.controls ? pickControls(found.controls) : [];
        if (picked.length < (options.controls ? found.controls.length : 0)) truncated = true;
        for (const el of picked) {
            const element = elements.length;
            elements.push({el, identity: identity(el, labels.get(el) || []), form: el.form || null});
            let hrefHost = '', hrefScheme = '', hrefPath = '';
            if (el.tagName === 'A') {
                // The path only: a query string can carry tokens and addresses.
                try { const url = new URL(el.href, location.href); hrefHost = url.host; hrefScheme = url.protocol.replace(':', ''); hrefPath = url.pathname.slice(0, 128); }
                catch (e) { hrefScheme = 'invalid'; }
            }
            const image = el.querySelector ? el.querySelector('img[alt]') : null;
            let formActionHost = '';
            const action = el.getAttribute('formaction') || (el.form && el.form.getAttribute('action'));
            if (action) { try { formActionHost = new URL(action, location.href).host; } catch (e) { formActionHost = ''; } }
            const landmark = el.closest ? el.closest('nav,footer,aside,header,[role=navigation],[role=contentinfo],[role=complementary],[role=banner]') : null;
            const landmarkName = !landmark ? '' : ({navigation: 'nav', contentinfo: 'footer', complementary: 'aside', banner: 'header'})[landmark.getAttribute('role')] || landmark.tagName.toLowerCase();
            controls.push({
                element, tag: el.tagName.toLowerCase(), role: text(el.getAttribute('role')), text: text(el.textContent || el.value),
                ariaLabel: text(el.getAttribute('aria-label')), title: text(el.getAttribute('title')), imageAlt: text(image && image.alt),
                idAttribute: text(el.id), classes: Array.from(el.classList || []).slice(0, 32).map(c => text(c, 128)),
                dataProvider: providerHint(el), iconText: iconText(el), hrefHost, hrefScheme, hrefPath,
                formActionHost, landmark: landmarkName,
                form: formIndex(forms, el.form || null), disabled: !!el.disabled || el.getAttribute('aria-disabled') === 'true',
                rect: box(el.getBoundingClientRect()), visibility: visibility(el)
            });
        }
        const frames = [];
        for (const frame of found.frames) {
            if (frames.length >= LIMIT.frames) { truncated = true; break; }
            let srcOrigin = '';
            try { srcOrigin = new URL(frame.src, location.href).origin; } catch (e) { srcOrigin = ''; }
            // The content box is the embedded document's viewport: Swift matches each frame's
            // own report to exactly one measured iframe by origin and this size.
            const style = getComputedStyle(frame);
            const contentWidth = frame.clientWidth - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0);
            const contentHeight = frame.clientHeight - (parseFloat(style.paddingTop) || 0) - (parseFloat(style.paddingBottom) || 0);
            frames.push({srcOrigin, contentWidth, contentHeight, rect: box(frame.getBoundingClientRect()), visibility: visibility(frame)});
        }
        let active = document.activeElement;
        while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
        const focused = elements.findIndex(entry => entry.el === active);
        const passkey = passkeyAffordance(found, fields.length);
        return {
            document: documentToken(), sequence, scriptOrigin: location.origin, isTop,
            ancestorOrigins: Array.from(location.ancestorOrigins || []),
            viewport: {x: scrollX, y: scrollY, width: innerWidth, height: innerHeight},
            language: text(document.documentElement && document.documentElement.lang, 35),
            conditionalPasskey: found.fields.some(entry => /(?:^|\s)webauthn(?:\s|$)/i.test(entry.el.getAttribute('autocomplete') || '')),
            formCount: forms.size, formHints: formHints(forms, found.buttons), looseHint: buttonTexts(found.buttons.filter(b => !b.el.form && b.fields > 0)), fields, controls, frames, focusedField: focused >= 0 && focused < fields.length ? focused : null,
            pageText: options.pageText ? pageText() : '',
            alerts: (options.controls ? found.alerts : []).filter(el => el.getClientRects().length).map(el => text(el.textContent)).filter(Boolean),
            passkey, truncated
        };
    }

    /* Passkey sign-in on this page. `conditional`: a box whose autocomplete includes
       "webauthn", where Safari offers passkeys itself once it has the focus. `button`: a
       button or same-site link whose own words say "sign in with a passkey" (not "create",
       "add", "manage" or "learn about" one). `ref` is the element's number in this snapshot,
       for `vaultpass.passkey`. Conservative: short texts only, whole phrases only. */
    const PASSKEY_WORDS = new RegExp([
        String.raw`\b(?:sign|log)\s*(?:in|on)\s+(?:with|using)\s+(?:a\s+|your\s+)?passkeys?\b`,
        String.raw`^(?:use|continue\s+with|try)\s+(?:a\s+|your\s+)?passkeys?(?:\s+instead)?$`,
        String.raw`^passkeys?\s*(?:sign[\s-]*in|log[\s-]*in)$`,
        '패스키로\\s*(?:로그인|계속|인증)', '패스키\\s*(?:사용|로그인)',
        'パスキーで(?:サインイン|ログイン|続行)', 'パスキーを使用',
        String.raw`mit\s+(?:einem\s+|ihrem\s+)?passkey\s+(?:anmelden|einloggen|fortfahren)`, String.raw`^passkey\s+verwenden$`,
        String.raw`(?:se\s+connecter|connexion|continuer)\s+avec\s+(?:une\s+)?(?:cl[ée]\s+d['’]acc[eè]s|passkey)`,
        String.raw`(?:iniciar\s+sesi[oó]n|acceder|continuar)\s+con\s+(?:una\s+)?(?:llave|clave)\s+de\s+acceso`
    ].join('|'), 'i');
    const PASSKEY_NOT = /\b(?:create|add|set\s*up|register|manage|remove|delete|learn|what|about|help)\b|만들기|추가|등록|관리|作成|追加|登録|管理|erstellen|hinzuf|cr[ée]er|ajouter|crear|a[nñ]adir/i;

    function passkeyAffordance(found, fieldCount) {
        for (let i = 0; i < fieldCount; i++) {
            const entry = elements[i];
            if (entry && entry.el.tagName === 'INPUT' && /(?:^|\s)webauthn(?:\s|$)/i.test(entry.el.getAttribute('autocomplete') || '')
                && entry.el.getClientRects().length) return {kind: 'conditional', ref: i};
        }
        for (const el of found.controls) {
            if (!passkeyControl(el)) continue;
            let ref = elements.findIndex(entry => entry.el === el);
            if (ref < 0) { ref = elements.length; elements.push({el, identity: identity(el, []), form: el.form || null}); }
            return {kind: 'button', ref};
        }
        return null;
    }

    // A rendered button or same-site link whose words ask for a passkey sign-in.
    function passkeyControl(el) {
        if (el.disabled || !el.getClientRects().length) return false;
        if (el.tagName === 'A') {
            try { if (new URL(el.href, location.href).host !== location.host) return false; } catch (e) { return false; }
        }
        const words = [el.getAttribute('aria-label'), el.tagName === 'INPUT' ? el.value : el.textContent, el.getAttribute('title')]
            .map(value => text(value, 80)).filter(Boolean);
        return words.some(value => value.length <= 48 && PASSKEY_WORDS.test(value) && !PASSKEY_NOT.test(value));
    }

    /* The extension's request only (this listener hears nothing from the page): focus the
       webauthn box, so Safari offers passkeys, or press the passkey button. The element is
       checked again as it was reported. */
    function passkeyAction(message) {
        const entry = Number.isInteger(message.ref) ? elements[message.ref] : null;
        const el = entry && entry.el;
        if (!el || !el.isConnected || !el.getClientRects().length) return {status: 'gone'};
        if (message.kind === 'conditional') {
            if (el.tagName !== 'INPUT' || !/(?:^|\s)webauthn(?:\s|$)/i.test(el.getAttribute('autocomplete') || '')) return {status: 'gone'};
            el.focus();
            return {status: 'ok'};
        }
        if (message.kind === 'button' && passkeyControl(el)) { el.click(); return {status: 'ok'}; }
        return {status: 'gone'};
    }

    /* Attributes sign-in widgets name their provider in. */
    const PROVIDER = ['data-provider', 'data-social', 'data-oauth', 'data-oauth-provider', 'data-auth-provider', 'data-login-provider', 'data-idp',
                      'data-connection', 'data-strategy', 'data-identity-provider', 'data-sso', 'data-service', 'data-network', 'data-platform'];
    const providerHint = el => text(PROVIDER.map(name => el.getAttribute(name)).filter(Boolean).join(' '), 128);

    /* Names of icons inside a control: an SVG <title>, aria-label or title of a child, the
       symbol an SVG <use> draws ("#google-logo"). Logos often are the only label a button has. */
    function iconText(el) {
        if (!el.querySelectorAll) return '';
        const out = [];
        for (const child of Array.from(el.querySelectorAll('svg title,[aria-label],[title],use')).slice(0, 8)) {
            const value = child.tagName.toLowerCase() === 'title' ? child.textContent
                : child.tagName.toLowerCase() === 'use' ? (child.getAttribute('href') || child.getAttribute('xlink:href') || '').replace(/^.*#/, '')
                : child.getAttribute('aria-label') || child.getAttribute('title');
            if (value) out.push(value);
        }
        return text(out.join(' '), 128);
    }

    /* At most LIMIT.controls, in document order. When a page has more, buttons that name a
       sign-in or a provider are kept first, then other buttons, then links. */
    const SIGN_IN = /sign.?in|log.?in|log.?on|continue|passkey|google|apple|microsoft|facebook|github|twitter|kakao|naver|line|yahoo|amazon|linkedin|로그인|ログイン|登录|登入|anmelden|connexion|iniciar|accedi|entrar/i;
    function pickControls(all) {
        if (all.length <= LIMIT.controls) return all;
        const rank = el => {
            const named = SIGN_IN.test([el.textContent, el.value, el.getAttribute('aria-label'), el.getAttribute('title'), providerHint(el)].join(' ').slice(0, 400));
            const button = el.tagName !== 'A' && el.getAttribute('role') !== 'link';
            return named ? (button ? 0 : 1) : button ? 2 : 3;
        };
        const kept = new Set(all.map((el, index) => ({el, index, rank: rank(el)}))
            .sort((a, b) => a.rank - b.rank || a.index - b.index).slice(0, LIMIT.controls).map(entry => entry.el));
        return all.filter(el => kept.has(el));
    }

    /* The name of the fieldset or ARIA group around a field, read once per group. */
    function groupName(el, groups) {
        const group = el.closest('fieldset,[role=group],[role=radiogroup]');
        if (!group) return '';
        if (!groups.has(group)) {
            const legend = group.tagName === 'FIELDSET' ? group.querySelector('legend') : null;
            groups.set(group, text(group.getAttribute('aria-label'), LIMIT.near) || referenced(group, 'aria-labelledby') || (legend ? plain(legend, LIMIT.near) : ''));
        }
        return groups.get(group);
    }

    /* The last visible texts before a field, nearest last, one per line. Text that belongs to
       another field's <label> is left out. Text drawn over the previous field (a floating
       label written after its input) names that field instead. */
    function nearby(el, near, field, previous) {
        const out = [];
        const labelled = field.label || field.ariaLabel || field.labelledBy;
        const previousNamed = !previous || previous.label || previous.ariaLabel || previous.labelledBy;
        if (labelled && previousNamed) return '';
        for (const {parent, value} of near) {
            if (!parent || !parent.closest || (parent.checkVisibility && !parent.checkVisibility())) continue;
            const label = parent.closest('label');
            if (label && label.control && label.control !== el) continue;
            if (!previousNamed) {
                const r = parent.getBoundingClientRect(), b = previous.rect, x = r.left + Math.min(r.width, 40) / 2, y = r.top + r.height / 2;
                if (x > b.x && x < b.x + b.width && y > b.y && y < b.y + b.height) { previous.labelledBy = value; continue; }
            }
            out.push(value);
        }
        return labelled ? '' : out.join('\n').slice(-LIMIT.near * 2);
    }

    const buttonText = el => text(el.textContent || el.value || el.getAttribute('aria-label'), 40);
    const buttonTexts = buttons => text(buttons.slice(0, 3).map(b => buttonText(b.el)).join(' '), LIMIT.near);

    /* What a form calls itself: id, name, the path it posts to (no query) and its submit
       buttons. Tells a sign-up form from a sign-in form. */
    function formHints(forms, buttons) {
        return Array.from(forms.keys()).map(form => {
            let path = '';
            try { path = new URL(form.getAttribute('action') || '', location.href).pathname.slice(-80); } catch (e) { path = ''; }
            if (!form.getAttribute('action')) path = '';
            return text([form.getAttribute('id') || '', form.getAttribute('name') || '', path, buttonTexts(buttons.filter(b => b.el.form === form))].join(' '), LIMIT.near * 2);
        });
    }

    /* Rendered text, what is on screen first, so a short account chip ("Signed in as …", an
       e-mail on a chooser button) survives the length limit on long pages. Accessible names
       (aria-label, title) count as text: chips often show only a name and carry the address
       there. Open shadow roots are read in place. Facts only; Swift decides what it proves. */
    function pageText() {
        if (!document.body) return '';
        const shown = [], rest = [];
        const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE']);
        // Most texts share their parent with others (a paragraph of links, a list): each
        // element's layout and style facts are read once per call. Reads only, no writes, so
        // the browser lays the page out once and the answers cannot change within the call.
        const facts = new Map();
        const factsOf = el => {
            let known = facts.get(el);
            if (!known) { known = {rendered: el.getClientRects().length > 0, inView: null, visible: null}; facts.set(el, known); }
            return known;
        };
        const inView = el => {
            const known = factsOf(el);
            if (known.inView === null) {
                const r = el.getBoundingClientRect();
                known.inView = r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
            }
            return known.inView;
        };
        // Separate budgets: long text below the fold must not use up the room of what is shown.
        let shownRoom = LIMIT.page, restRoom = LIMIT.page, nodes = 0;
        const add = (el, value) => {
            if (shownRoom > 0 && inView(el)) { shown.push(value); shownRoom -= value.length; }
            else if (restRoom > 0) { rest.push(value); restRoom -= value.length; }
        };
        (function each(root, depth) {
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT,
                {acceptNode: node => node.nodeType === 1 && skip.has(node.tagName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT});
            for (let node = walker.nextNode(); node && shownRoom > 0 && nodes < LIMIT.nodes; node = walker.nextNode()) {
                nodes++;
                if (node.nodeType === 1) {
                    const name = text(node.getAttribute('aria-label') || node.getAttribute('title'));
                    if (name && factsOf(node).rendered) add(node, name);
                    if (node.shadowRoot && depth < 8) each(node.shadowRoot, depth + 1);
                    continue;
                }
                const parent = node.parentElement;
                const value = text(node.nodeValue);
                if (!value || !parent || !factsOf(parent).rendered) continue;
                const known = factsOf(parent);
                if (known.visible === null) known.visible = getComputedStyle(parent).visibility === 'visible';
                if (!known.visible) continue;
                add(parent, value);
            }
        })(document.body, 0);
        return text(shown.concat(rest).join(' '), LIMIT.page);
    }

    /* The element of this snapshot, if it is still the same element in the same role and
       passes the complete visibility rule right now. */
    function recheck(index, needsInput) {
        const entry = Number.isInteger(index) ? elements[index] : null;
        if (!entry) return null;
        const el = entry.el;
        if (!el.isConnected || el.ownerDocument !== document || identity(el) !== entry.identity || (el.form || null) !== (entry.form || null)) return null;
        if (el.disabled || (needsInput && el.readOnly)) return null;
        return visibleNow(el) ? el : null;
    }

    function setValue(el, value) {
        const proto = el.tagName === 'SELECT' ? HTMLSelectElement.prototype : el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        // The native setter reaches frameworks that wrap the value property (React, Vue).
        Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
        // composed: the browser's own input events cross shadow roots, and apps that listen
        // outside the component (on its host or the document) miss a value set without it.
        el.dispatchEvent(new Event('input', {bubbles: true, composed: true}));
        el.dispatchEvent(new Event('change', {bubbles: true, composed: true}));
    }

    function writable(a) {
        const el = a && typeof a.value === 'string' ? recheck(a.element, true) : null;
        if (!el) return null;
        if (el.tagName === 'SELECT' && !Array.from(el.options).some(o => o.value === a.value)) return null;
        return el;
    }

    function fill(message) {
        // A frame without an origin of its own (srcdoc, data:, sandboxed) matches no item:
        // nothing is ever written there.
        if (!isTop && location.origin === 'null') return {status: 'invalid'};
        const list = Array.isArray(message.assignments) ? message.assignments : [];
        // Nothing is written unless every target passes now.
        for (const a of list) if (!writable(a)) return {status: 'gone'};
        // Passwords last: events fired by earlier writes cannot redirect a password. Each
        // target is checked again right before its write; on any change the fill stops.
        const ordered = list.filter(a => elements[a.element].el.type !== 'password')
            .concat(list.filter(a => elements[a.element].el.type === 'password'));
        const applied = [];
        // One form, or none: what `vaultpass.submit` may press afterwards.
        const forms = new Set(list.map(a => elements[a.element].el.form || null));
        lastFill = {sequence, complete: false, form: forms.size === 1 ? Array.from(forms)[0] : null};
        if (list.some(a => elements[a.element].el.type === 'password')) armSubmissions();
        for (const a of ordered) {
            // The first write follows the check above with no page code in between; every later
            // one follows events the page handled, so it is checked again.
            const el = applied.length ? writable(a) : elements[a.element].el;
            if (!el) return {status: 'changed', applied};
            setValue(el, a.value);
            applied.push(a.element);
        }
        lastFill.complete = list.length > 0;
        return {status: 'ok', applied};
    }

    function press(message) {
        const el = recheck(message.element, false);
        if (!el) return {status: 'gone'};
        el.click();
        return {status: 'ok', applied: [message.element]};
    }

    function readLogin(message) {
        const list = Array.isArray(message.elements) ? message.elements : [];
        const values = [];
        for (const index of list) {
            const el = recheck(index, false);
            if (!el || el.tagName !== 'INPUT') return {status: 'gone'};
            values.push(String(el.value || ''));
        }
        return {status: 'ok', values};
    }

    /* Submissions: what the user sent from a sign-in, sign-up or change-password form, so
       VaultPass can offer to save or update the login. Kept in this closure only (never in page
       storage), for SUBMIT.keep at most, and handed over once, to `vaultpass.takeSubmission`:
       the script never sends it on its own. Every frame keeps its own, with its own origin.
       Listening starts only when a password box gets the focus or VaultPass fills one. Events
       dispatched by the page's scripts are not the user's (`userAction`) and keep nothing. A
       page can still send its form by script (`requestSubmit`), as many real sign-ins do: the
       browser itself reports that one, it names this page's origin only, and nothing is saved
       before the user confirms it in VaultPass. */
    // `credential`: the longest user name or password kept. Longer ones are never cut short
    // (a shortened password saved over a working one would lock the user out): such a
    // submission is not kept at all.
    // SUBMIT.keep applies per document; pagehide clears page-owned secrets.
    const SUBMIT = {keep: 30000, watch: 5000, every: 500, credential: 4096};
    const SUBMIT_WORDS = /\b(?:log\s*in|sign\s*in|sign\s*on|continue|next|submit|save|change|update|create|register|join|sign\s*up)\b|로그인|가입|확인|다음|저장|변경|ログイン|サインイン|登録|次へ|保存|変更|anmelden|weiter|speichern|registrieren|connexion|continuer|enregistrer|s'inscrire|iniciar|entrar|continuar|guardar|registrarse/i;
    let submission = null;      // {origin, trigger, confirmed, at, username, passwords: [{value, autocomplete}]}
    let submissionTimer = 0;
    window.addEventListener('pagehide', () => {
        submission = null;
        clearTimeout(submissionTimer);
        submissionTimer = 0;
    });
    let submitArmed = false;
    let lastFill = null;        // {sequence, complete, form}: what `vaultpass.submit` may press.

    function armSubmissions() {
        if (submitArmed || !asks) return;
        submitArmed = true;
        document.addEventListener('submit', event => { if (userAction(event)) captureFrom(event.target, 'submit', true); }, true);
        document.addEventListener('click', event => {
            if (!userAction(event)) return;
            const control = event.composedPath().find(node => node.nodeType === 1 && submitLike(node));
            if (control) captureFrom(control.form || control, 'click', false);
        }, true);
        document.addEventListener('keydown', event => {
            if (!userAction(event)) return;
            const el = event.composedPath()[0];
            if (event.key === 'Enter' && el && el.tagName === 'INPUT' && el.type === 'password') captureFrom(el.form || el, 'enter', false);
        }, true);
    }

    // Armed by the first password focus in this frame; nothing else is listened to before.
    document.addEventListener('focusin', event => {
        const el = event.composedPath()[0];
        if (el && el.tagName === 'INPUT' && el.type === 'password') armSubmissions();
    }, true);

    function submitLike(el) {
        if (el.tagName === 'INPUT') return el.type === 'submit' || el.type === 'image';
        // Single-page sign-ins often use type=button and send by script: their words count.
        if (el.tagName === 'BUTTON') return el.type === 'submit' || SUBMIT_WORDS.test(text(el.textContent || el.getAttribute('aria-label'), 60));
        if (el.getAttribute && el.getAttribute('role') === 'button') return SUBMIT_WORDS.test(text(el.textContent || el.getAttribute('aria-label'), 60));
        return false;
    }

    // The boxes of one form (or, formless, of the root the element is in).
    function boxesOf(scope) {
        const root = scope.tagName === 'FORM' ? scope : (scope.form || scope.getRootNode());
        return Array.from(root.querySelectorAll('input')).filter(el => !el.disabled && el.type !== 'hidden' && el.getClientRects().length);
    }

    /* Reads the user name and passwords right away: pages often clear them as they send.
       `confirmed`: a submit event; a click or Enter is confirmed once the password box goes
       away within SUBMIT.watch (a single-page sign-in), or by the navigation that follows. */
    function captureFrom(scope, trigger, confirmed) {
        if (!scope) return;
        const boxes = boxesOf(scope);
        const passwords = boxes.filter(el => el.type === 'password' && el.value);
        if (!passwords.length) return;
        const before = boxes.slice(0, boxes.indexOf(passwords[0])).filter(el => ['text', 'email', 'tel', ''].includes(el.type));
        const named = boxes.find(el => /(?:^|\s)(?:username|email)(?:\s|$)/i.test(el.getAttribute('autocomplete') || '') && el.type !== 'password');
        const user = named || before[before.length - 1] || null;
        const username = user ? String(user.value || '').trim() : '';
        const kept = passwords.slice(0, 3).map(el => String(el.value));
        if (username.length > SUBMIT.credential || kept.some(value => value.length > SUBMIT.credential)) {
            // Too long to keep whole: no capture (an earlier one from this page goes too).
            submission = null;
            return;
        }
        submission = {
            origin: location.origin, trigger, confirmed, at: Date.now(), username,
            passwords: kept.map((value, i) => ({value, autocomplete: text(passwords[i].getAttribute('autocomplete'), 64)}))
        };
        clearTimeout(submissionTimer);
        submissionTimer = setTimeout(() => { submission = null; submissionTimer = 0; }, SUBMIT.keep);
        if (!confirmed) watchGone(passwords[0], submission);
    }

    // Checks twice a second, five seconds long, whether the password box left the page.
    function watchGone(box, captured) {
        let waited = 0;
        const check = () => {
            if (submission !== captured) return;
            if (!box.isConnected || !box.getClientRects().length) { captured.confirmed = true; captured.trigger = 'spa'; return; }
            waited += SUBMIT.every;
            if (waited < SUBMIT.watch) setTimeout(check, SUBMIT.every);
        };
        setTimeout(check, SUBMIT.every);
    }

    // Once: the extension's request (never the page's) takes it, and it is gone here.
    function takeSubmission() {
        const taken = submission && Date.now() - submission.at <= SUBMIT.keep ? submission : null;
        submission = null;
        clearTimeout(submissionTimer);
        submissionTimer = 0;
        if (!taken) return {status: 'none'};
        const {origin, trigger, confirmed, username, passwords} = taken;
        return {status: 'ok', submission: {origin, trigger, confirmed, age: Date.now() - taken.at, username, passwords}};
    }

    /* Auto-submit after a complete fill: the filled form's own submit control, pressed once.
       Refused when the fill was partial or not this snapshot's, when the boxes were formless,
       when another form on the page also asks for a password, or when no submit control is
       visible. */
    function submitFilled(message) {
        if (!lastFill || lastFill.sequence !== message.sequence) return {status: 'refused', reason: 'noFill'};
        if (!lastFill.complete) return {status: 'refused', reason: 'partial'};
        const form = lastFill.form;
        if (!form || !form.isConnected) return {status: 'refused', reason: 'noForm'};
        const asking = Array.from(document.querySelectorAll('form')).filter(other =>
            Array.from(other.querySelectorAll('input[type=password]')).some(el => el.getClientRects().length));
        if (asking.length > 1 || (asking.length === 1 && asking[0] !== form)) return {status: 'refused', reason: 'multiForm'};
        const control = Array.from(form.querySelectorAll('button,input[type=submit],input[type=image]'))
            .find(el => !el.disabled && el.getClientRects().length && (el.tagName === 'INPUT' || el.type === 'submit'));
        if (!control) return {status: 'refused', reason: 'noSubmit'};
        lastFill = null;
        control.click();
        return {status: 'ok'};
    }

    /* Inline menu: VaultPass's icon inside a focused sign-in, card, address or ID field, and the
       short list it opens. Top frame only: in frames VaultPass fills nothing but card fields, and
       only after the popover asked which frame.
       Privacy: the list shows item names and user names, never a password or any other
       secret, and lives in a closed shadow root that the page's scripts cannot reach and its
       style sheets cannot restyle. Only the user opens it (a trusted click on the icon, or
       ⌥↓ in the field): a page that focuses a field by script gets the icon at most, and
       never a list. Filling goes the usual way: VaultPass checks the page and sends `vaultpass.fill`.
       Clickjacking: the host sits in the top layer, its inline style is re-set at every
       showing, changes to it are watched, and a choice counts only when nothing hides or
       covers the list and it stood still for INLINE_SETTLE (`inlineSafe`). Cards and ID numbers
       (passport, licence, resident registration) fill only after a second choice in the menu that
       names what goes to which site, held to the same checks; a card form in a frame goes to the popover.
       Cost: one focusin listener until a field is focused; then the first eligible focus
       asks VaultPass once whether the user turned the icon off. While the icon shows, scrolling
       or resizing costs one layout read and one style write per animation frame. pagehide
       removes everything. */
    const INLINE = {request: 'vaultpass.inline', answer: 'vaultpass.inlineAnswer', items: 8, text: 120};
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

    /* The look of a macOS menu: a translucent material (blur and saturation, a hairline edge)
       in the scheme the user chose in VaultPass, or the system's; solid where the system asks for
       less transparency or more contrast. Everything lives in the closed shadow root, behind
       a host whose inline style is `all: initial !important`, so the page cannot restyle it. */
    const STYLE = `
        :host { all: initial; }
        .icon, .menu { --text: #1d1d1f; --sub: rgba(50, 50, 57, .9); --lit: rgba(255, 255, 255, .8); --material: rgba(246, 246, 248, .66); --solid: #f6f6f8;
                       --edge: rgba(0, 0, 0, .14); --tint: AccentColor; --tint-soft: rgba(107, 79, 216, .14); color-scheme: light; }
        .theme-dark { --text: #f5f5f7; --sub: rgba(235, 235, 245, .84); --lit: rgba(255, 255, 255, .22); --material: rgba(38, 38, 42, .72); --solid: #26262a;
                      --edge: rgba(255, 255, 255, .16); --tint: AccentColor; --tint-soft: rgba(167, 139, 250, .2); color-scheme: dark; }
        @media (prefers-color-scheme: dark) {
            .theme-system { --text: #f5f5f7; --sub: rgba(235, 235, 245, .84); --lit: rgba(255, 255, 255, .22); --material: rgba(38, 38, 42, .72); --solid: #26262a;
                            --edge: rgba(255, 255, 255, .16); --tint: AccentColor; --tint-soft: rgba(167, 139, 250, .2); color-scheme: dark; }
        }
        .icon { position: fixed; display: none; box-sizing: border-box; padding: 2px; margin: 0; border: 0; border-radius: 4px;
                background: transparent; cursor: pointer; color: var(--tint); }
        .icon:hover, .icon:focus-visible { background: var(--tint-soft); outline: none; }
        .icon svg { display: block; width: 100%; height: 100%; }
        .menu { position: fixed; display: none; box-sizing: border-box; max-width: 288px; max-height: min(224px, calc(100vh - 8px)); overflow-y: auto;
                padding: 6px; color: var(--text); background: var(--material);
                -webkit-backdrop-filter: blur(28px) saturate(190%); backdrop-filter: blur(28px) saturate(190%);
                border: .5px solid var(--edge); border-radius: 16px; box-shadow: inset 0 1px 0 var(--lit), 0 10px 32px rgba(0, 0, 0, .22), 0 0 0 .5px rgba(0, 0, 0, .06);
                font: 13px/1.3 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", system-ui, sans-serif; }
        .size-small { font-size: 12px; } .size-large { font-size: 15px; } .size-extraLarge { font-size: 17px; }
        @media (prefers-reduced-transparency: reduce) {
            .menu { background: var(--solid); -webkit-backdrop-filter: none; backdrop-filter: none; }
        }
        @media (prefers-contrast: more) {
            .menu { background: var(--solid); -webkit-backdrop-filter: none; backdrop-filter: none; border: 1px solid var(--text); }
            .sub, .note { opacity: 1; }
        }
        .row { display: block; box-sizing: border-box; width: 100%; margin: 0; padding: .45em .6em; border: 0; border-radius: 10px;
               background: transparent; color: inherit; font: inherit; text-align: left; cursor: default; }
        .row[aria-selected="true"] { background: AccentColor; color: AccentColorText; }
        .row:focus, .menu:focus { outline: none; }
        .title, .sub { display: block; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
        .row.with-icon { display: grid; grid-template-columns: 1.75em 1fr; column-gap: .55em; align-items: center; }
        .row.with-icon .sub { grid-column: 2; }
        .glyph, .tile { grid-row: span 2; }
        .glyph { width: 1.25em; height: 1.25em; justify-self: center; }
        .glyph svg, .tile svg { display: block; width: 100%; height: 100%; }
        .tile { box-sizing: border-box; width: 1.75em; height: 1.75em; border-radius: .42em; overflow: hidden; display: grid; place-items: center;
                font-weight: 600; font-size: .9em; color: #fff; background: var(--tint); }
        .tile.type { background: var(--tint-soft); color: var(--tint); padding: .3em; }
        .tile img { display: block; width: 100%; height: 100%; object-fit: cover; }
        .title { font-weight: 600; }
        .sub { opacity: .9; font-size: .9em; color: var(--sub); }
        .row[aria-selected="true"] .sub { color: inherit; }
        .note { padding: .45em .6em; opacity: .75; }`;
    // A key, for the passkey row.
    const PASSKEY_GLYPH = '<svg viewBox="0 0 16 16"><circle cx="5" cy="8" r="3" fill="none" stroke="currentColor" stroke-width="1.5"/>'
        + '<path d="M8 8h7M12 8v3M14 8v2" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>';
    // The kind of item, for "type" icons: a login.
    const LOGIN_GLYPH = '<svg viewBox="0 0 16 16"><rect x="3" y="7" width="10" height="7" rx="1.5" fill="none" stroke="currentColor" stroke-width="1.4"/>'
        + '<path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2" fill="none" stroke="currentColor" stroke-width="1.4"/></svg>';
    const ICON = '<svg viewBox="112 110 800 800" aria-hidden="true" fill="currentColor">'
        + '<path fill-rule="evenodd" opacity="0.55" d="M 585 516 A 178 178 0 1 1 689 516 V 566 H 731 Q 746 566 746 581 V 643 Q 746 658 731 658 H 689 V 802 A 52 52 0 0 1 585 802 Z M 584 287 a 53 53 0 1 0 106 0 a 53 53 0 1 0 -106 0 Z"/><path fill-rule="evenodd" opacity="1" d="M 335 516 A 178 178 0 1 1 439 516 V 566 H 481 Q 496 566 496 581 V 643 Q 496 658 481 658 H 439 V 742 A 52 52 0 0 1 335 742 Z M 334 287 a 53 53 0 1 0 106 0 a 53 53 0 1 0 -106 0 Z"/></svg>';

    let inlineState = 'unknown';   // 'unknown' | 'asking' | 'on' | 'off': the user's setting, asked once.
    // How the icon and list look, from VaultPass's settings in the `state` answer.
    const THEME_DEFAULT = {colorScheme: 'system', textSize: 'default', showIcons: true, iconSource: 'favicon'};
    let inlineTheme = THEME_DEFAULT;
    let inlineAskedAt = 0;
    let inlineHost = null;         // The closed shadow host, in the top layer while shown.
    let inlineUI = null;           // {root, icon, menu}
    let inlineGuard = null;        // Watches the host and <html> while shown.
    let inlineField = null;        // The focused eligible field and what it takes.
    let inlineFacts = null;
    let inlineFrame = 0;
    let inlineToast = 0;
    let inlineChoices = [];        // The menu's rows: {el, act}.
    let inlineIndex = -1;
    let inlineListing = null;      // The listing the menu's items belong to.
    let inlineOpening = 0;       // Ignore replies from an earlier opening of the same field.
    let iconStableSince = 0;
    let inlineStableSince = 0;     // When the open menu last appeared, moved or changed.
    let inlineDistrust = false;    // The page touched the host: the next click is ignored.
    const inlineAsked = new Map(); // Request id → what to do with the answer.
    // A choice counts only after the menu stood still this long: a page cannot slide it under
    // a click the user meant for something else.
    const INLINE_SETTLE = 500;
    // Re-set at every showing; `all: initial` first, so no property is left for a style sheet
    // (inline important declarations win over the page's important ones).
    const HOST_STYLE = 'all: initial !important; display: block !important; position: fixed !important; inset: auto !important;'
        + ' top: 0 !important; left: 0 !important; width: 0 !important; height: 0 !important; margin: 0 !important;'
        + ' padding: 0 !important; border: 0 !important; overflow: visible !important; opacity: 1 !important;'
        + ' visibility: visible !important; z-index: 2147483647 !important; background: transparent !important;';

    /* A user's own action. VaultPass's test harness, alone, defines `__vaultpassInlineTest` in this
       isolated world; with `trusted: true` it stands in for real clicks and keys (and with
       false, tests their refusal). The page's world cannot define it here. Every other check
       of `inlineSafe` applies to the harness too. */
    const userAction = event => event.isTrusted
        || (typeof globalThis.__vaultpassInlineTest === 'object' && globalThis.__vaultpassInlineTest.trusted === true);

    function inlineAsk(body, then) {
        const bytes = new Uint8Array(8);
        crypto.getRandomValues(bytes);
        const id = 'i' + Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
        const ttl = ['fill', 'passkey', 'unlock', 'code', 'generate'].includes(body.action) ? 60000
            : body.action === 'list' ? 20000 : 10000;
        const entry = {at: Date.now(), ttl, then};
        entry.timer = setTimeout(() => {
            if (inlineAsked.get(id) !== entry) return;
            inlineAsked.delete(id);
            // Use the callback's existing supersession guard before changing the menu.
            entry.then({id, status: 'unavailable'});
        }, ttl);
        inlineAsked.set(id, entry);
        safari.extension.dispatchMessage(INLINE.request, Object.assign({id}, body));
    }

    function inlineAnswer(message) {
        const entry = inlineAsked.get(message.id);
        if (!entry) return;
        inlineAsked.delete(message.id);
        clearTimeout(entry.timer);
        entry.then(Date.now() - entry.at <= entry.ttl ? message : {id: message.id, status: 'unavailable'});
    }

    // Only known values count; anything else (or nothing) is the default.
    function readTheme(answer) {
        const pick = (value, allowed, fallback) => allowed.includes(value) ? value : fallback;
        return {
            colorScheme: pick(answer.colorScheme, ['system', 'light', 'dark'], THEME_DEFAULT.colorScheme),
            textSize: pick(answer.textSize, ['small', 'default', 'large', 'extraLarge'], THEME_DEFAULT.textSize),
            showIcons: typeof answer.showIcons === 'boolean' ? answer.showIcons : THEME_DEFAULT.showIcons,
            iconSource: pick(answer.iconSource, ['favicon', 'type', 'monogram'], THEME_DEFAULT.iconSource)
        };
    }

    function inlineApplyTheme() {
        if (!inlineUI) return;
        inlineUI.icon.className = 'icon theme-' + inlineTheme.colorScheme;
        inlineUI.menu.className = 'menu theme-' + inlineTheme.colorScheme + ' size-' + inlineTheme.textSize;
    }

    /* An item's tile. Icons are only ever what the extension sent: a small inline raster
       image (a data: URL, so nothing is fetched by or for the page), else a monogram drawn
       here. "type" shows what kind of item it is. */
    const DATA_IMAGE = /^data:image\/(?:png|jpeg|gif|webp);base64,[A-Za-z0-9+/]+=*$/;
    function inlineTile(item, label) {
        const tile = document.createElement('span');
        tile.className = 'tile';
        tile.setAttribute('aria-hidden', 'true');
        if (inlineTheme.iconSource === 'type') {
            tile.classList.add('type');
            tile.innerHTML = LOGIN_GLYPH;   // A constant of this file.
            return tile;
        }
        const image = inlineTheme.iconSource === 'favicon' && typeof item.icon === 'string' && item.icon.length <= 16384
            && DATA_IMAGE.test(item.icon) ? item.icon : null;
        if (image) {
            const img = document.createElement('img');
            img.alt = '';
            // A page whose policy blocks data: images gets the monogram instead.
            img.addEventListener('error', () => inlineMonogram(tile, item, label));
            img.src = image;
            tile.append(img);
        } else {
            inlineMonogram(tile, item, label);
        }
        return tile;
    }

    function inlineMonogram(tile, item, label) {
        const given = typeof item.monogram === 'string' ? item.monogram.trim() : '';
        const letter = (Array.from(given || String(label || '').trim())[0] || '?').toUpperCase();
        let hue = 0;
        for (const ch of String(label || letter)) hue = (hue * 31 + ch.codePointAt(0)) % 360;
        tile.replaceChildren();
        tile.textContent = letter;
        tile.style.background = typeof item.color === 'string' && /^#[0-9a-f]{3,8}$/i.test(item.color) ? item.color : 'hsl(' + hue + ' 42% 46%)';
    }

    function inlineBuild() {
        inlineHost = document.createElement('div');
        // The top layer: no page element can be stacked above it, however high its z-index.
        inlineHost.setAttribute('popover', 'manual');
        const root = inlineHost.attachShadow({mode: 'closed'});
        const style = document.createElement('style');
        style.textContent = STYLE;
        const icon = document.createElement('button');
        icon.type = 'button';
        icon.className = 'icon';
        icon.tabIndex = -1;
        icon.setAttribute('aria-label', 'VaultPass AutoFill');
        icon.title = 'VaultPass AutoFill (⌥↓)';
        icon.innerHTML = ICON;   // A constant of this file, no page or vault text.
        const menu = document.createElement('div');
        menu.className = 'menu';
        menu.setAttribute('role', 'listbox');
        menu.setAttribute('aria-label', 'VaultPass');
        menu.tabIndex = -1;
        root.append(style, icon, menu);
        // A pointer press must not take the focus from the field.
        root.addEventListener('mousedown', event => event.preventDefault(), true);
        icon.addEventListener('click', event => {
            if (!userAction(event)) return;
            if (inlineDistrust) { inlineDistrust = false; return; }
            inlinePlace();
            const point = {x: event.clientX, y: event.clientY};
            const quick = inlineFacts?.kind === 'login' && !inlineFacts.fresh && menu.style.display !== 'block'
                && !inlineRefusal(event, point, false, true);
            inlineOpen(false, false, quick ? {event, point, since: iconStableSince} : null);
        });
        menu.addEventListener('click', event => {
            const index = inlineChoices.findIndex(choice => choice.el.contains(event.target));
            if (index < 0) return;
            if (!inlineSafe(event, {x: event.clientX, y: event.clientY}, false)) { inlineRefuse(); return; }
            inlineChoose(index);
        });
        menu.addEventListener('keydown', inlineMenuKey);
        inlineUI = {root, icon, menu};
        inlineApplyTheme();
        if (typeof globalThis.__vaultpassInlineTest === 'object') globalThis.__vaultpassInlineTest.root = root;
    }

    function inlineShow() {
        iconStableSince = performance.now();
        if (!inlineHost) inlineBuild();
        if (!inlineHost.isConnected) document.documentElement.appendChild(inlineHost);
        inlineHost.setAttribute('style', HOST_STYLE);
        inlineApplyTheme();
        inlineToTop();
        inlineWatch();
        window.addEventListener('scroll', inlineSchedule, {capture: true, passive: true});
        window.addEventListener('resize', inlineSchedule, {passive: true});
        inlinePlace();
    }

    // Shown again, so it is the last (topmost) entry of the top layer.
    function inlineToTop() {
        try {
            if (inlineHost.matches(':popover-open')) inlineHost.hidePopover();
            inlineHost.showPopover();
        } catch (e) {
            // No Popover API, or the page refused the toggle: `inlineSafe` still finds out
            // whether anything covers the menu before a choice counts.
        }
    }

    /* Changes the page makes to the host (any attribute) or to where it is (removed, moved):
       the menu goes away and the next click is ignored. Changes to <html> are routine on
       single-page apps (theme, scroll-lock and route classes; nodes appended by scripts), so
       they only restart the wait before a choice counts; a fade or cover made through <html>
       is still refused by the checks at click time (`inlineSafe`). Started after VaultPass's own
       writes, so only the page's show up. */
    function inlineWatch() {
        if (!inlineGuard) inlineGuard = new MutationObserver(inlineTampered);
        inlineGuard.disconnect();
        inlineGuard.observe(inlineHost, {attributes: true});
        inlineGuard.observe(document.documentElement, {attributes: true, childList: true});
    }

    function inlineTampered(list) {
        if (!inlineHost) return;
        const touched = list.some(record => record.target === inlineHost || Array.from(record.removedNodes).includes(inlineHost));
        if (!touched) {
            // One restart per delivery: the observer hands over a burst of changes at once,
            // and the wait runs from the last of them.
            iconStableSince = inlineStableSince = performance.now();
            return;
        }
        inlineDistrust = true;
        inlineHide();
        // Built afresh next time: the page may keep this element and its changes.
        if (inlineHost) inlineHost.remove();
        inlineHost = null; inlineUI = null;
    }

    function inlineHide() {
        pendingUnlock = null;
        inlineClose(false);
        if (inlineUI) inlineUI.icon.style.display = 'none';
        if (inlineGuard) inlineGuard.disconnect();
        if (inlineHost) { try { inlineHost.hidePopover(); } catch (e) { /* Not shown or no Popover API: nothing to hide. */ } }
        window.removeEventListener('scroll', inlineSchedule, {capture: true});
        window.removeEventListener('resize', inlineSchedule);
        if (inlineFrame) { cancelAnimationFrame(inlineFrame); inlineFrame = 0; }
        if (inlineToast) { clearTimeout(inlineToast); inlineToast = 0; }
        inlineField = null;
        inlineFacts = null;
    }

    function inlineSchedule() {
        if (!inlineFrame) inlineFrame = requestAnimationFrame(() => { inlineFrame = 0; inlinePlace(); });
    }

    // Sets only what differs; true when something did.
    function inlineAssign(el, values) {
        let changed = false;
        for (const key in values) if (el.style[key] !== values[key]) { el.style[key] = values[key]; changed = true; }
        return changed;
    }

    // One layout read, then style writes only.
    function inlinePlace() {
        if (!inlineField || !inlineUI) return;
        if (!inlineField.isConnected) { inlineHide(); return; }
        const r = inlineField.getBoundingClientRect();
        const {icon, menu} = inlineUI;
        // Too small for an icon, or out of view: none.
        if (r.width < 60 || r.height < 14 || r.bottom < 0 || r.top > innerHeight) { icon.style.display = 'none'; inlineClose(false); return; }
        const size = Math.min(20, r.height - 4);
        if (inlineAssign(icon, {display: 'block', width: size + 'px', height: size + 'px',
                            left: (r.right - size - 6) + 'px', top: (r.top + (r.height - size) / 2) + 'px'})) iconStableSince = performance.now();
        if (menu.style.display === 'block') {
            const width = Math.max(0, Math.min(288, innerWidth - 8, Math.max(200, r.width)));
            const below = innerHeight - r.bottom >= 232 || innerHeight - r.bottom >= r.top;
            const room = Math.max(0, (below ? innerHeight - r.bottom : r.top) - 8);
            const moved = inlineAssign(menu, {maxHeight: Math.min(224, room) + 'px', width: width + 'px', left: Math.max(4, Math.min(r.left, innerWidth - width - 4)) + 'px',
                                              top: below ? (r.bottom + 4) + 'px' : '', bottom: below ? '' : (innerHeight - r.top + 4) + 'px'});
            if (moved) inlineStableSince = performance.now();
        }
    }

    /* `glyph`: a constant of this file (markup), shown before the row's text. `item`: the
       item the row fills, for its icon when the user shows icons. */
    function inlineRow(label, sub, act, glyph, item) {
        const row = document.createElement('div');
        row.className = 'row';
        row.setAttribute('role', 'option');
        row.tabIndex = -1;
        if (glyph) {
            const mark = document.createElement('span');
            mark.className = 'glyph';
            mark.setAttribute('aria-hidden', 'true');
            mark.innerHTML = glyph;
            row.append(mark);
            row.classList.add('with-icon');
            if (act.action === 'passkey') row.setAttribute('aria-description', 'Passkey');
        } else if (item && inlineTheme.showIcons) {
            row.append(inlineTile(item, label));
            row.classList.add('with-icon');
        }
        const title = document.createElement('span');
        title.className = 'title';
        // Text only, never markup: names come from the vault, but are still just text here.
        title.textContent = text(label, INLINE.text);
        row.append(title);
        if (sub) {
            const line = document.createElement('span');
            line.className = 'sub';
            line.textContent = text(sub, INLINE.text);
            row.append(line);
        }
        inlineChoices.push({el: row, act});
        inlineUI.menu.append(row);
        inlineStableSince = performance.now();
    }

    // `status`: announced by VoiceOver, for news that is gone a moment later.
    function inlineNote(words, status) {
        const note = document.createElement('div');
        note.className = 'note';
        if (status) note.setAttribute('role', 'status');
        note.textContent = text(words, INLINE.text);
        inlineUI.menu.append(note);
        inlineStableSince = performance.now();
    }

    function inlineReset() {
        // A focused row is about to go: the list itself keeps the focus, so it stays ours.
        if (inlineUI.root.activeElement && inlineUI.root.activeElement !== inlineUI.menu) inlineUI.menu.focus({preventScroll: true});
        inlineChoices = [];
        inlineIndex = -1;
        inlineUI.menu.replaceChildren();
        inlineStableSince = performance.now();
    }

    const INLINE_EMPTY = {login: 'No saved items for this website', email: 'No saved logins or identities', card: 'No saved cards',
                          identity: 'No saved identities'};

    /* `keyboard`: opened with ⌥↓, so the list takes the focus (its choices then need it). */
    function inlineOpen(keyboard, unlocking = false, quick = null) {
        if (!unlocking) pendingUnlock = null;
        if (!inlineField || !inlineUI) return;
        const field = inlineField, facts = inlineFacts;
        const opening = ++inlineOpening;
        clearTimeout(inlineToast);
        inlineToast = 0;
        inlineReset();
        inlineUI.menu.style.display = 'block';
        // Above anything the page put in the top layer since the icon appeared.
        inlineToTop();
        inlinePlace();
        inlineStableSince = performance.now();
        inlineNote('Loading…');
        inlineAsk({action: 'list', kind: facts.kind, newPassword: facts.fresh}, answer => {
            if (opening !== inlineOpening || field !== inlineField || !inlineUI || inlineUI.menu.style.display !== 'block') return;
            // Turned off in VaultPass's settings since this page asked.
            if (answer.status === 'off') { inlineState = 'off'; inlineHide(); return; }
            inlineReset();
            inlineListing = typeof answer.listing === 'number' ? answer.listing : null;
            // A change notification may precede the app's first usable listing.
            // Retry only the same focused field. Never repeat an unlock or a fill.
            if (unlocking && pendingUnlock) {
                pendingUnlock.listing = false;
                if (answer.status === 'locked' && retryUnlockList(pendingUnlock)) {
                    inlineNote('Waiting for VaultPass…');
                    return;
                }
                pendingUnlock = null;
            }
            if (answer.status === 'locked') {
                inlineRow('Unlock VaultPass', 'Use Touch ID or open VaultPass', {action: 'unlock'});
            } else {
                // A passkey VaultPass holds for this page, when the page offers passkey sign-in: first.
                const passkey = answer.status === 'ok' && answer.passkey && typeof answer.passkey === 'object' ? answer.passkey : null;
                if (passkey) inlineRow(passkey.title, passkey.subtitle, {action: 'passkey'}, PASSKEY_GLYPH);
                if (facts.fresh && answer.status === 'ok') inlineRow('Suggest strong password', 'VaultPass fills it here and offers to save it', {action: 'generate'});
                const items = answer.status === 'ok' && Array.isArray(answer.items) ? answer.items.slice(0, INLINE.items) : [];
                if (quick && answer.single === true && !passkey && items.length === 1 && items[0]?.ref === 0
                    && inlineListing !== null && focusedNow() === field && quick.since === iconStableSince
                    && !inlineRefusal(quick.event, quick.point, false, true)) {
                    inlinePerform({action: 'fill', ref: 0});
                    return;
                }
                // Only a name and a user name per item are read from the answer, whatever else it holds.
                for (const item of items) if (item && typeof item.ref === 'number') inlineRow(item.title, item.subtitle, {action: 'fill', ref: item.ref}, null, item);
                if (!inlineChoices.length) {
                    inlineNote(answer.status === 'ok' ? (INLINE_EMPTY[facts.kind] || 'No saved IDs')
                               : typeof answer.text === 'string' ? answer.text : 'VaultPass is not available right now');
                    inlineRow('Open VaultPass', null, {action: 'unlock', openApp: true});
                }
            }
            // Opened from the keyboard, the list kept the focus while loading: the first row takes it.
            inlineSelect(0, inlineUI.root.activeElement !== null);
        });
        if (keyboard) inlineMenuFocus();
    }

    // The list takes the focus (keyboard use): the field gets it back when the list closes.
    function inlineMenuFocus() {
        const choice = inlineChoices[inlineIndex];
        (choice ? choice.el : inlineUI.menu).focus({preventScroll: true});
    }

    /* `refocus`: the list had the focus; give it back to the field. */
    function inlineClose(refocus = true) {
        inlineOpening++;
        pendingUnlock = null;
        if (!inlineUI || inlineUI.menu.style.display !== 'block') return;
        // The field first: a hidden list must not leave the focus nowhere.
        if (refocus && inlineUI.root.activeElement !== null && inlineField) inlineField.focus({preventScroll: true});
        inlineUI.menu.style.display = 'none';
        inlineReset();
    }

    function inlineSelect(index, focus) {
        if (!inlineChoices.length) return;
        inlineIndex = (index + inlineChoices.length) % inlineChoices.length;
        inlineChoices.forEach((choice, i) => choice.el.setAttribute('aria-selected', String(i === inlineIndex)));
        if (focus) inlineMenuFocus();
    }

    /* Whether a click or key on the open list is the user's informed choice. Clickjacking
       defence: the page cannot read the list, but it could hide it (transparency, filters,
       transforms, clipping on the host or <html>), cover it, or move it under the pointer
       just before a click. Each of those is refused here, as is a choice made within
       INLINE_SETTLE of the list appearing or changing. `point`: where the choice happened. */
    function inlineSafe(event, point, keyboard) {
        const refused = inlineRefusal(event, point, keyboard);
        // VaultPass's test harness reads why; nothing is recorded on a real page.
        if (typeof globalThis.__vaultpassInlineTest === 'object') globalThis.__vaultpassInlineTest.refused = refused;
        return refused === null;
    }

    // Why a choice does not count, or null.
    function inlineRefusal(event, point, keyboard, icon = false) {
        if (!userAction(event)) return 'untrusted';
        if (inlineDistrust) { inlineDistrust = false; return 'distrust'; }
        if (!inlineHost || !inlineHost.isConnected || !inlineUI || (icon ? inlineUI.icon : inlineUI.menu).style.display !== 'block') return 'closed';
        // VaultPass's test harness alone may stand in for the page being visible (`visible: true`
        // in its isolated world): a test window behind other apps' windows counts as hidden.
        // The page's world cannot set it; every other check still applies.
        const test = globalThis.__vaultpassInlineTest;
        if (!(typeof test === 'object' && test.visible === true) && document.visibilityState !== 'visible') return 'hidden';
        if (performance.now() - (icon ? iconStableSince : inlineStableSince) < INLINE_SETTLE) return 'unsettled';
        if (keyboard && inlineUI.root.activeElement === null) return 'unfocused';
        for (let el = inlineHost; el; el = el.parentElement) {
            const s = getComputedStyle(el);
            const masked = [s.maskImage, s.webkitMaskImage].some(v => v && v !== 'none');
            const moved = [s.scale, s.rotate, s.translate].some(v => v && v !== 'none');
            if (parseFloat(s.opacity) < 1 || s.visibility !== 'visible' || s.display === 'none' || s.filter !== 'none'
                || s.transform !== 'none' || moved || s.clipPath !== 'none' || masked) return 'style ' + el.localName;
        }
        const hit = document.elementsFromPoint(point.x, point.y);
        return hit.length > 0 && hit[0] === inlineHost ? null : 'covered ' + (hit[0] ? hit[0].localName : 'nothing') + ' ' + Math.round(point.x) + ',' + Math.round(point.y);
    }

    function inlineRefuse() {
        inlineClose();
    }

    // A Touch ID sheet may never take window focus. A vault signal and a return
    // from the app both recheck the original field, never a newly focused one.
    let pendingUnlock = null;
    function retryUnlockList(request) {
        if (request !== pendingUnlock || Date.now() >= request.until || request.attempts >= 12) return false;
        clearTimeout(request.timer);
        const delay = Math.min(3000, 400 * 2 ** request.attempts++);
        request.timer = setTimeout(() => refreshAfterUnlock(request), delay);
        return true;
    }
    function refreshAfterUnlock(request) {
        if (request !== pendingUnlock || !request || Date.now() >= request.until) return;
        if (request.field !== inlineField || !inlineField.isConnected || focusedNow() !== inlineField) return;
        clearTimeout(request.timer);
        if (request.listing) return;
        request.listing = true;
        inlineOpen(false, true);
    }
    window.addEventListener('focus', () => refreshAfterUnlock(pendingUnlock));

    function inlineChoose(index) {
        const choice = inlineChoices[index];
        if (!choice) return;
        inlinePerform(choice.act);
    }

    function inlinePerform(act) {
        if (act.action === 'cancel') { inlineClose(); return; }
        if (act.action === 'unlock' || act.action === 'popover') {
            inlineClose();
            if (act.action === 'popover') { inlineAsk(act, () => {}); return; }
            const request = pendingUnlock = {field: inlineField, until: Date.now() + 60000, attempts: 0};
            // No focus change is guaranteed when Touch ID finishes.
            request.timer = setTimeout(() => refreshAfterUnlock(request), 1200);
            inlineAsk(act, answer => {
                if (pendingUnlock !== request) return;
                if (!['ok', 'changed'].includes(answer.status)) { pendingUnlock = null; return; }
                refreshAfterUnlock(request);
            });
            return;
        }
        const field = inlineField, opening = inlineOpening;
        const request = act.action === 'fill' ? {action: 'fill', ref: act.ref, listing: inlineListing}
            : act.action === 'confirm' ? {action: 'fill', ref: act.ref, listing: inlineListing, confirmed: true}
            : act.action === 'passkey' ? {action: 'passkey', listing: inlineListing} : {action: 'generate'};
        inlineReset();
        inlineNote({fill: 'Filling…', confirm: 'Filling…', passkey: 'Signing in with a passkey…'}[act.action] || 'Making a password…');
        inlineAsk(request, answer => {
            if (opening !== inlineOpening || field !== inlineField || !inlineUI) return;
            if (answer.status === 'confirm') {
                // A card or ID number: what goes where, and a second choice. The new rows wait out
                // INLINE_SETTLE again, so the click that chose the item cannot also confirm it.
                inlineReset();
                inlineNote(typeof answer.text === 'string' ? answer.text : 'Fill this item?', true);
                inlineRow(typeof answer.button === 'string' ? answer.button : 'Fill', null, {action: 'confirm', ref: act.ref});
                inlineRow('Cancel', null, {action: 'cancel'});
                // Cancel is preselected: a repeated Return cannot send the number.
                inlineSelect(1, inlineUI.root.activeElement !== null);
                return;
            }
            if (answer.status === 'ok' && answer.codeCopied === true) {
                // VaultPass copied the login's verification code: say so briefly (no code is shown).
                inlineReset();
                inlineNote('Verification code copied', true);
                clearTimeout(inlineToast);
                inlineToast = setTimeout(() => { inlineToast = 0; if (field === inlineField) inlineClose(); }, 1200);
                return;
            }
            if (answer.status === 'ok') { inlineClose(); return; }
            inlineReset();
            if (answer.status === 'locked') {
                inlineRow('Unlock VaultPass', 'Your vault locked before filling', {action: 'unlock'});
                inlineSelect(0, inlineUI.root.activeElement !== null);
                return;
            }
            inlineNote(typeof answer.text === 'string' ? answer.text : 'VaultPass could not fill this page.');
        });
    }

    // Keys in the field: ⌥↓ opens the list and moves into it; Escape closes it.
    function inlineKey(event) {
        if (!inlineField || event.composedPath()[0] !== inlineField || !userAction(event)) return;
        const open = inlineUI && inlineUI.menu.style.display === 'block';
        let handled = true;
        if (event.key === 'ArrowDown' && (event.altKey || open)) { if (open) inlineSelect(inlineIndex < 0 ? 0 : inlineIndex, true); else inlineOpen(true); }
        else if (event.key === 'Escape' && open) inlineClose();
        else handled = false;
        if (handled) { event.preventDefault(); event.stopPropagation(); }
    }

    // Keys in the list, which has the focus: arrows, Enter to choose, Escape or Tab to leave.
    function inlineMenuKey(event) {
        if (!userAction(event)) return;
        let handled = true;
        if (event.key === 'ArrowDown') inlineSelect(inlineIndex + 1, true);
        else if (event.key === 'ArrowUp') inlineSelect(inlineIndex - 1, true);
        else if (event.key === 'Enter') {
            const choice = inlineChoices[inlineIndex];
            const focused = choice && inlineUI.root.activeElement === choice.el;
            const r = choice ? choice.el.getBoundingClientRect() : null;
            if (!focused || !inlineSafe(event, {x: r.left + r.width / 2, y: r.top + r.height / 2}, true)) inlineRefuse();
            else inlineChoose(inlineIndex);
        }
        else if (event.key === 'Escape' || event.key === 'Tab') inlineClose();
        else handled = false;
        if (handled) { event.preventDefault(); event.stopPropagation(); }
    }

    function inlineFocus(event) {
        const el = event.composedPath()[0];
        if (inlineHost && el === inlineHost) return;
        if (el === inlineField) return;
        inlineHide();
        const facts = fieldKind(el);
        if (!facts || inlineState === 'off') return;
        // Unanswered for a while (VaultPass was busy, or this tab was not the active one): ask again.
        const unanswered = inlineState === 'asking' && Date.now() - inlineAskedAt > 5000;
        if (inlineState === 'unknown' || unanswered) {
            if (inlineState === 'unknown') {
                // Everything else is added only now, at the first field that could take an icon.
                document.addEventListener('focusout', inlineBlur, true);
                document.addEventListener('keydown', inlineKey, true);
                window.addEventListener('pagehide', inlineTeardown);
            }
            inlineState = 'asking';
            inlineAskedAt = Date.now();
            inlineAsk({action: 'state'}, answer => {
                // No setting in the answer (VaultPass did not answer): asked again at the next
                // field, never turned off for the whole page. The listeners above are not added
                // twice: the same function and phase register once.
                if (typeof answer?.enabled !== 'boolean') { inlineState = 'unknown'; return; }
                inlineState = answer.enabled ? 'on' : 'off';
                inlineTheme = readTheme(answer);
                // Still in the field that asked: it gets its icon now.
                if (inlineState === 'on' && focusedNow() === el) { inlineField = el; inlineFacts = facts; inlineShow(); }
            });
            return;
        }
        if (inlineState !== 'on') return;
        inlineField = el;
        inlineFacts = facts;
        inlineShow();
    }

    // The focused element, inside open shadow roots too.
    function focusedNow() {
        let el = document.activeElement;
        while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        return el;
    }

    // Leaving the field or the list for anything but the other one hides the icon and list.
    function inlineBlur(event) {
        if (!inlineField) return;
        const from = event.composedPath()[0], to = event.relatedTarget;
        if (from !== inlineField && !(inlineHost && from === inlineHost)) return;
        if (to === inlineField || (inlineHost && to === inlineHost)) return;
        inlineHide();
    }

    // The focusin listener stays: a page restored from the back-forward cache gets its icon again.
    function inlineTeardown() {
        inlineHide();
        document.removeEventListener('focusout', inlineBlur, true);
        document.removeEventListener('keydown', inlineKey, true);
        window.removeEventListener('pagehide', inlineTeardown);
        if (inlineHost) inlineHost.remove();
        inlineHost = null; inlineUI = null; inlineGuard = null;
        inlineAsked.clear();
        inlineState = 'unknown';
        inlineDistrust = false;
    }

    if (isTop && asks) document.addEventListener('focusin', inlineFocus, true);

    /* ⌘\ (as in 1Password): fill the best login for this page, or open VaultPass's popover; the
       extension decides. A real key press only (`userAction`). One keydown listener, top
       frame only, added at load because the shortcut works without a focused field; its
       cost is a few comparisons per key. */
    function shortcutKey(event) {
        if (event.key !== '\\' && event.code !== 'Backslash') return;
        if (!event.metaKey || event.ctrlKey || event.altKey || event.shiftKey || event.repeat) return;
        if (!userAction(event)) return;
        event.preventDefault();
        event.stopPropagation();
        inlineAsk({action: 'shortcut'}, () => {});
    }
    if (isTop && asks) document.addEventListener('keydown', shortcutKey, true);

    safari.self.addEventListener('message', event => {
        const message = event.message || {};
        const id = typeof message.id === 'string' && message.id.length <= 64 ? message.id : null;
        if (!id) return;
        if (event.name === INLINE.answer) { inlineAnswer(message); return; }
        const answer = body => safari.extension.dispatchMessage('vaultpass.reply', Object.assign({id, isTop}, body));
        try {
            if (event.name === 'vaultpass.snapshot') {
                answer({status: 'ok', snapshot: snapshot({controls: message.controls === true && isTop, pageText: message.pageText === true && isTop})});
                return;
            }
            if (event.name === 'vaultpass.ping') { if (isTop) answer({status: 'ok'}); return; }
            // Asked on navigation and page hide; a frame without one stays silent.
            if (event.name === 'vaultpass.takeSubmission') {
                if (submission || isTop) answer(takeSubmission());
                return;
            }
            if (!['vaultpass.fill', 'vaultpass.press', 'vaultpass.readLogin', 'vaultpass.passkey', 'vaultpass.submit'].includes(event.name)) return;
            // Commands name a document; every other frame stays silent.
            if (!token || message.document !== token) return;
            if (message.sequence !== sequence) { answer({status: 'stale'}); return; }
            if (event.name === 'vaultpass.fill') { answer(fill(message)); return; }
            // The filled form's own frame presses its submit control.
            if (event.name === 'vaultpass.submit') { answer(submitFilled(message)); return; }
            // Pressing and reading are top-frame only.
            if (!isTop) { answer({status: 'invalid'}); return; }
            answer(event.name === 'vaultpass.press' ? press(message) : event.name === 'vaultpass.passkey' ? passkeyAction(message) : readLogin(message));
        } catch (e) {
            answer({status: 'invalid'});
        }
    });
})();
