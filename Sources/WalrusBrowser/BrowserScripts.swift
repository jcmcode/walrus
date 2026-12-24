import Foundation
import WalrusCore

/// JavaScript the browser injects. The helper library runs in an isolated content world: the
/// page can't see or tamper with it or its refs, page CSP doesn't apply to it, and setting an
/// input's `value` there reaches the native setter even when a framework (React) has wrapped
/// it in the page world. The DOM and its events are shared, so the page sees our clicks.
enum BrowserScripts {
  /// Prefix for every helper call: defines `window.__walrus` in the isolated world once per document.
  static let library = #"""
    if (!window.__walrus) {
    const W = window.__walrus = { refs: new Map(), next: 0 };
    const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK', 'BASE']);
    const NAME_FROM_CONTENT = new Set(['button', 'link', 'heading', 'tab', 'option', 'menuitem', 'menuitemcheckbox',
      'menuitemradio', 'treeitem', 'cell', 'columnheader', 'rowheader', 'checkbox', 'radio', 'switch', 'tooltip', 'gridcell']);
    const ACTIONABLE = new Set(['button', 'link', 'textbox', 'searchbox', 'checkbox', 'radio', 'combobox', 'listbox',
      'option', 'slider', 'spinbutton', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'treeitem']);
    const LEAF = new Set(['textbox', 'searchbox', 'combobox', 'slider', 'spinbutton', 'img', 'separator', 'progressbar']);
    const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
    const clip = (s, n) => s.length > n ? s.slice(0, n - 1) + '…' : s;
    const quote = (s) => '"' + clip(s, 120).replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';

    // Rendered visibility, ancestors included: an element under a display:none parent has no
    // box even though its own style looks fine. A zero-size box still counts as rendered.
    W.hidden = (el) => {
      const s = getComputedStyle(el);
      if (s.display === 'contents') return false;
      if (s.visibility === 'hidden' || s.visibility === 'collapse') return true;
      if (typeof el.checkVisibility === 'function') return !el.checkVisibility();
      return el.getClientRects().length === 0;
    };
    // The outline also leaves out what assistive tech skips (e.g. the page behind a modal).
    const outlineHidden = (el) => el.hidden || el.getAttribute('aria-hidden') === 'true' || W.hidden(el);

    W.role = (el) => {
      const explicit = el.getAttribute('role');
      if (explicit) return explicit.split(/\s+/)[0];
      const tag = el.tagName.toLowerCase();
      switch (tag) {
        case 'a': case 'area': return el.hasAttribute('href') ? 'link' : null;
        case 'button': case 'summary': return 'button';
        case 'input': {
          const t = (el.getAttribute('type') || 'text').toLowerCase();
          if (t === 'hidden') return null;
          if (['button', 'submit', 'reset', 'image', 'file', 'color'].includes(t)) return 'button';
          if (t === 'checkbox') return el.getAttribute('switch') !== null ? 'switch' : 'checkbox';
          if (t === 'radio') return 'radio';
          if (t === 'range') return 'slider';
          if (t === 'number') return 'spinbutton';
          if (t === 'search') return 'searchbox';
          return el.list ? 'combobox' : 'textbox';
        }
        case 'textarea': return 'textbox';
        case 'select': return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
        case 'option': return 'option';
        case 'img': return el.getAttribute('alt') === '' ? null : 'img';
        case 'svg': return el.getAttribute('aria-label') || el.querySelector(':scope > title') ? 'img' : null;
        case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': return 'heading';
        case 'ul': case 'ol': case 'menu': return 'list';
        case 'li': return 'listitem';
        case 'nav': return 'navigation';
        case 'main': return 'main';
        case 'header': return el.closest('article, section, aside, main, nav') ? null : 'banner';
        case 'footer': return el.closest('article, section, aside, main, nav') ? null : 'contentinfo';
        case 'aside': return 'complementary';
        case 'form': return 'form';
        case 'dialog': return 'dialog';
        case 'table': return 'table';
        case 'tr': return 'row';
        case 'th': return 'columnheader';
        case 'td': return 'cell';
        case 'fieldset': case 'details': return 'group';
        case 'section': return el.hasAttribute('aria-label') || el.hasAttribute('aria-labelledby') ? 'region' : null;
        case 'progress': case 'meter': return 'progressbar';
        case 'hr': return 'separator';
        case 'iframe': return 'iframe';
        case 'video': case 'audio': return tag;
      }
      if (el.isContentEditable && (!el.parentElement || !el.parentElement.isContentEditable)) return 'textbox';
      return null;
    };

    const labelledBy = (el) => {
      const ids = el.getAttribute('aria-labelledby');
      if (!ids) return '';
      // Ids resolve in the element's own tree: a shadow root, else the document.
      const root = el.getRootNode();
      const scope = root && typeof root.getElementById === 'function' ? root : document;
      return clean(ids.split(/\s+/).map(id => { const n = scope.getElementById(id); return n ? n.textContent : ''; }).join(' '));
    };

    W.name = (el, role) => {
      const by = labelledBy(el);
      if (by) return by;
      const aria = clean(el.getAttribute('aria-label'));
      if (aria) return aria;
      const tag = el.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
        const t = (el.type || '').toLowerCase();
        if (['button', 'submit', 'reset'].includes(t)) return clean(el.value) || (t === 'reset' ? 'Reset' : 'Submit');
        if (t === 'image') return clean(el.alt) || 'Submit';
        const labels = el.labels ? Array.from(el.labels).map(l => clean(l.textContent)).filter(Boolean) : [];
        if (labels.length) return labels.join(' ');
        return clean(el.getAttribute('placeholder')) || clean(el.getAttribute('title'));
      }
      if (tag === 'IMG' || tag === 'AREA') return clean(el.getAttribute('alt')) || clean(el.getAttribute('title'));
      if (tag === 'svg' || tag === 'SVG') { const t = el.querySelector(':scope > title'); return t ? clean(t.textContent) : ''; }
      if (tag === 'FIELDSET') { const l = el.querySelector(':scope > legend'); if (l) return clean(l.textContent); }
      if (tag === 'TABLE') { const c = el.querySelector(':scope > caption'); if (c) return clean(c.textContent); }
      if (NAME_FROM_CONTENT.has(role)) {
        const text = clip(clean(el.innerText !== undefined ? el.innerText : el.textContent), 160);
        if (text) return text;
        // An icon-only button or link: its image or icon usually carries the label.
        const inner = el.querySelector('img[alt]:not([alt=""]), [aria-label], svg > title');
        if (inner) return clean(inner.getAttribute('alt') || inner.getAttribute('aria-label') || inner.textContent);
      }
      return clean(el.getAttribute('title'));
    };

    // The focused element itself: document.activeElement stops at a shadow host.
    W.active = () => {
      let a = document.activeElement;
      while (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
      return a;
    };

    const focusable = (el) => el.tabIndex >= 0 && !el.disabled && el.getAttribute('tabindex') !== null;

    // Clickable elements without a role: a frameworks' onClick usually lives on a div with
    // cursor:pointer. Only the outermost one gets a ref, not each child that inherits the cursor.
    const clickable = (el) => {
      if (el.hasAttribute('onclick') || focusable(el)) return true;
      if (getComputedStyle(el).cursor !== 'pointer') return false;
      const parent = el.parentElement;
      return !parent || getComputedStyle(parent).cursor !== 'pointer';
    };

    // Elements that only react to the pointer (a `:hover` menu or card, a `title` tooltip) have
    // no role and often no pointer cursor, yet browser_hover needs a ref for them. The `:hover`
    // rules name them: `.menu > li:hover ul` makes every `.menu > li` a target. Built once per
    // snapshot. Cross-origin sheets can't be read, and selectors matching hundreds of elements
    // are styling, not targets.
    const hoverTargets = () => {
      const found = new Set();
      const add = (selector) => {
        let els;
        try { els = document.querySelectorAll(selector); } catch (e) { return; }
        if (els.length > 200) return;
        for (const el of els) found.add(el);
      };
      const bases = new Set();
      const visit = (rules, depth) => {
        if (!rules || depth > 4) return;
        for (const rule of rules) {
          if (bases.size >= 300) return;
          if (rule.cssRules && !rule.selectorText) { visit(rule.cssRules, depth + 1); continue; }  // @media, @supports
          const text = rule.selectorText;
          if (!text || !text.includes(':hover')) continue;
          for (const part of text.split(',')) {
            const at = part.indexOf(':hover');
            if (at < 0) continue;
            const base = part.slice(0, at).trim();
            // `:hover` on its own, `*:hover`, or inside `:not(` / `:is(` names nothing usable.
            if (!base || base === '*' || /[\s>+~(]$/.test(base)) continue;
            bases.add(base);
          }
        }
      };
      for (const sheet of document.styleSheets) {
        let rules;
        try { rules = sheet.cssRules; } catch (e) { continue; }
        visit(rules, 0);
      }
      for (const base of bases) add(base);
      add('[title]:not([title=""])');
      return found;
    };

    const states = (el, role) => {
      const out = [];
      const attr = (n) => el.getAttribute(n);
      if (role === 'heading') { const m = /^H(\d)$/.exec(el.tagName); out.push('level=' + (attr('aria-level') || (m ? m[1] : '2'))); }
      if (el.matches(':disabled') || attr('aria-disabled') === 'true') out.push('disabled');
      if (role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'menuitemcheckbox' || role === 'menuitemradio') {
        const c = el.indeterminate ? 'mixed' : (attr('aria-checked') || (el.checked ? 'true' : 'false'));
        out.push(c === 'true' ? 'checked' : c === 'mixed' ? 'checked=mixed' : 'unchecked');
      }
      if (attr('aria-pressed')) out.push('pressed=' + attr('aria-pressed'));
      if (attr('aria-expanded')) out.push(attr('aria-expanded') === 'true' ? 'expanded' : 'collapsed');
      if (attr('aria-selected') === 'true' || (el.tagName === 'OPTION' && el.selected)) out.push('selected');
      if (attr('aria-current') && attr('aria-current') !== 'false') out.push('current');
      if (el.required || attr('aria-required') === 'true') out.push('required');
      if (attr('aria-invalid') === 'true') out.push('invalid');
      if (el.readOnly) out.push('readonly');
      if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') out.push('password');
      if (W.active() === el) out.push('focused');
      return out;
    };

    const valueOf = (el, role) => {
      if (el.tagName === 'SELECT') {
        const picked = Array.from(el.selectedOptions || []).map(o => clean(o.label || o.textContent));
        return picked.length ? picked.join(', ') : null;
      }
      if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
        const t = (el.type || '').toLowerCase();
        if (['checkbox', 'radio', 'button', 'submit', 'reset', 'image'].includes(t)) return null;
        if (t === 'password') return el.value ? '•'.repeat(Math.min(el.value.length, 12)) : null;
        if (t === 'file') return el.files && el.files.length ? Array.from(el.files).map(f => f.name).join(', ') : null;
        return el.value === '' ? null : clip(el.value, 200);
      }
      if (role === 'textbox' && el.isContentEditable) { const v = clean(el.innerText); return v ? clip(v, 200) : null; }
      if (role === 'progressbar' && el.value !== undefined) return String(el.value);
      return null;
    };

    const hrefOf = (el) => {
      const raw = el.getAttribute('href');
      // Browsers accept the scheme in any case and after leading spaces (`JavaScript:void 0`).
      if (!raw || /^\s*javascript:/i.test(raw)) return null;
      try {
        const u = new URL(raw, location.href);
        return u.origin === location.origin ? u.pathname + u.search + u.hash : u.href;
      } catch (e) { return raw; }
    };

    const childrenOf = (node) => {
      if (node.shadowRoot) return Array.from(node.shadowRoot.childNodes);
      if (node.tagName === 'SLOT') {
        const assigned = node.assignedNodes({ flatten: true });
        return assigned.length ? assigned : Array.from(node.childNodes);
      }
      // Frames are listed but not entered: the helpers' coordinates, events and editing all work
      // on the top document, so a ref inside a frame would promise actions that can't work.
      if (node.tagName === 'IFRAME') return [];
      return Array.from(node.childNodes);
    };

    // `start` comes from the page, which keeps counting across snapshots and documents, so
    // no ref is ever reused: an old one fails instead of landing on a different element.
    // `target` scopes the outline to one subtree. It is resolved before the refs are replaced
    // (a ref names an element of the previous snapshot), and the snapshot then replaces every
    // ref like any other, so refs never outlive the snapshot that made them.
    W.snapshot = (maxChars, start, target) => {
      const root = target ? W.find(target) : document.body;
      if (target && outlineHidden(root)) throw new Error((target.ref || target.selector) + ' is hidden, so it has nothing to outline.');
      W.refs = new Map();
      W.next = start;
      const lines = [];
      let size = 0, truncated = 0;
      const emit = (depth, text) => {
        if (size > maxChars) { truncated++; return; }
        const line = '  '.repeat(depth) + '- ' + text;
        lines.push(line);
        size += line.length + 1;
      };
      const ref = (el) => { const id = 'e' + (++W.next); W.refs.set(id, el); return id; };
      const hoverable = hoverTargets();
      const targetable = (el) => clickable(el) || hoverable.has(el);

      // `<label><input type=checkbox> Agree</label>` names the control "Agree"; repeating the
      // label's own text as a text line beside it is noise. Only text the control's name
      // already contains is dropped, so anything else the label says still shows.
      const labelName = (node) => {
        if (node.tagName !== 'LABEL' || !node.control || !node.contains(node.control)) return '';
        return W.name(node.control, W.role(node.control));
      };

      const walk = (node, depth) => {
        let pending = '';
        const named = labelName(node);
        const flush = () => {
          const t = clean(pending);
          if (t && !(named && named.includes(t))) emit(depth, 'text: ' + quote(t));
          pending = '';
        };
        for (const child of childrenOf(node)) {
          if (child.nodeType === Node.TEXT_NODE) { pending += ' ' + child.textContent; continue; }
          if (child.nodeType !== Node.ELEMENT_NODE || SKIP.has(child.tagName)) continue;
          if (outlineHidden(child)) continue;
          const display = getComputedStyle(child).display;
          const inline = display.startsWith('inline') && !child.shadowRoot;
          const role = W.role(child);
          // Plain inline wrappers (<b>, <span>) read as part of the surrounding text.
          if (!role && inline && !targetable(child) && !child.querySelector('a, button, input, select, textarea, [role], [tabindex], [contenteditable]')) {
            pending += ' ' + (child.innerText !== undefined ? child.innerText : child.textContent);
            continue;
          }
          flush();
          element(child, role, depth);
        }
        flush();
      };

      const element = (el, role, depth) => {
        const tag = el.tagName;
        if (!role) {
          if (targetable(el)) {
            // A hover target says what it offers: its tooltip, or that it reacts to hovering.
            const kind = clickable(el) ? 'clickable' : 'hoverable';
            const tip = el.getAttribute('title');
            const hint = tip ? ' [title=' + quote(clean(tip).slice(0, 80)) + ']' : '';
            const text = clean(el.innerText);
            const simple = text.length <= 80 && !el.querySelector('a, button, input, select, textarea, [role], [tabindex]');
            if (simple) { emit(depth, kind + (text ? ' ' + quote(text) : '') + hint + ' [ref=' + ref(el) + ']'); return; }
            emit(depth, kind + hint + ' [ref=' + ref(el) + ']:');
            walk(el, depth + 1);
            return;
          }
          if (tag === 'BR') return;
          walk(el, depth);  // a generic container: its children stand in for it
          return;
        }
        if (role === 'presentation' || role === 'none') { walk(el, depth); return; }
        const name = W.name(el, role);
        let line = role + (name ? ' ' + quote(name) : '');
        const value = valueOf(el, role);
        if (value !== null && value !== name) line += ' value=' + quote(value);
        if (role === 'link') { const h = hrefOf(el); if (h) line += ' -> ' + h; }
        const st = states(el, role);
        // A form field nobody labelled (`<td>username:</td><td><input name=acct>`) is still
        // told apart by its name attribute. It is a hint, not an accessible name, so it sits with
        // the states, and reads as the CSS selector that finds the field.
        const field = el.getAttribute('name');
        if (!name && field && (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT')) st.push('name=' + clip(field, 60));
        if (st.length) line += ' [' + st.join('] [') + ']';
        if (ACTIONABLE.has(role) || targetable(el) || role === 'iframe') line += ' [ref=' + ref(el) + ']';
        if (tag === 'SELECT') {
          emit(depth, line + ':');
          const opts = Array.from(el.options);
          for (const o of opts.slice(0, 25)) {
            emit(depth + 1, 'option ' + quote(clean(o.label || o.textContent)) + (o.selected ? ' [selected]' : '') + (o.matches(':disabled') ? ' [disabled]' : ''));
          }
          if (opts.length > 25) emit(depth + 1, 'text: "… ' + (opts.length - 25) + ' more options"');
          return;
        }
        // Name-from-content roles already said their text; leaves have no children worth listing.
        const hasInteractive = !!el.querySelector('a, button, input, select, textarea, [role], [tabindex], [contenteditable]');
        if (LEAF.has(role) || (NAME_FROM_CONTENT.has(role) && !hasInteractive) || tag === 'svg' || tag === 'IMG') { emit(depth, line); return; }
        const before = lines.length;
        emit(depth, line + ':');
        const at = lines.length;
        walk(el, depth + 1);
        if (lines.length === at && at > before) lines[at - 1] = lines[at - 1].slice(0, -1);  // no children after all
      };

      // A scoped root is outlined as itself (role, name, ref) so the agent sees what it picked.
      if (target) element(root, W.role(root), 0);
      else if (root) walk(root, 0);
      const se = document.scrollingElement || document.documentElement;
      const header = [
        'Viewport: ' + innerWidth + '×' + innerHeight + ', scrolled to ' + Math.round(scrollY) + ' of ' + Math.max(0, se.scrollHeight - innerHeight),
      ];
      const focused = W.active();
      if (focused && focused !== document.body) {
        for (const [id, el] of W.refs) if (el === focused) { header.push('Focused: ' + id); break; }
      }
      let out = header.join('\n') + '\n\n' + (lines.length ? lines.join('\n') : target ? '(the element has no visible content)' : '(the page has no visible content)');
      return { text: out, next: W.next, truncated: truncated };
    };

    W.find = (target) => {
      if (target.ref) {
        const el = W.refs.get(target.ref);
        if (!el) throw new Error('Unknown ref ' + target.ref + '. Refs only last until the next snapshot or page load; take a new browser_snapshot.');
        if (!el.isConnected) throw new Error('Ref ' + target.ref + ' is no longer on the page. Take a new browser_snapshot.');
        return el;
      }
      // The first *visible* match, else the first: responsive pages often keep a hidden copy of a
      // control (a collapsed mobile header's search box) ahead of the one on screen, and an agent
      // writing a selector means the one it can see. With none visible, the action says so.
      let all;
      try { all = document.querySelectorAll(target.selector); } catch (e) { throw new Error('Invalid CSS selector: ' + target.selector); }
      if (!all.length) throw new Error('No element matches ' + target.selector + '.');
      if (all.length > 1) for (const el of all) if (!W.hidden(el)) return el;
      return all[0];
    };

    // Whether keyboard input would reach el: it is the focused element, or (for a node inside a
    // contenteditable region) its editing host is.
    const holdsFocus = (el) => {
      const a = W.active();
      return !!a && (a === el || (el.isContentEditable && a.isContentEditable && a.contains(el)));
    };

    // The same wording as click's, plus why: hidden controls usually sit in a closed menu or panel.
    const notVisible = (el, target) => new Error(W.describe(el) + ' is not visible'
      + (target && target.selector ? ' (nor is any other match for ' + target.selector + ')' : '')
      + '. It may be inside a collapsed menu or panel: open it first, or take a browser_snapshot to find a visible one.');

    W.describe = (el) => {
      const role = W.role(el);
      const name = role ? W.name(el, role) : clip(clean(el.innerText || el.textContent), 60);
      return (role || el.tagName.toLowerCase()) + (name ? ' ' + quote(name) : '');
    };

    const center = (el) => {
      el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      const r = el.getBoundingClientRect();
      return { x: r.left + r.width / 2, y: r.top + r.height / 2, r };
    };

    const viewportRect = (el) => {
      const r = el.getBoundingClientRect();
      return { x: r.left, y: r.top, width: r.width, height: r.height };
    };

    W.rect = (target, scroll) => {
      const el = W.find(target);
      if (scroll) el.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'instant' });
      return viewportRect(el);
    };

    // What a real pointer would hit at (x, y), looking into open shadow roots.
    const hitAt = (x, y) => {
      let hit = document.elementFromPoint(x, y);
      while (hit && hit.shadowRoot) {
        const inner = hit.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === hit) break;
        hit = inner;
      }
      return hit;
    };
    // Whether a pointer at `hit` is on `el` itself: on it, a descendant, or its shadow tree.
    const inside = (el, hit) => {
      if (!hit) return false;
      if (hit === el || el.contains(hit)) return true;
      const host = hit.getRootNode() && hit.getRootNode().host;
      return !!(host && (host === el || el.contains(host)));
    };
    // Or on an ancestor, which is what a pointer reaches through an element with pointer-events: none.
    const onElement = (el, hit) => !hit || inside(el, hit) || hit.contains(el);

    // Where the pointer is, so moving it fires out/leave on what it leaves, like a real one.
    // Real moves count too: the native move the app sends after `aim`, or the user's own mouse.
    W.pointer = { over: null, x: -1, y: -1, moves: 0 };
    window.addEventListener('mousemove', (e) => {
      if (!e.isTrusted) return;
      const path = e.composedPath();
      W.pointer.over = path.length && path[0].nodeType === Node.ELEMENT_NODE ? path[0] : e.target;
      W.pointer.x = e.clientX; W.pointer.y = e.clientY;
      W.pointer.moves++;
    }, true);

    // First step of a pointer action: find the element, scroll it to the middle of the viewport
    // and check that a pointer at its center would reach it. It is described here, before any
    // handler runs, so a button that relabels itself when clicked is reported as what was clicked.
    // The app then sends a native mouse move to the returned point, `arrive` checks where it
    // landed, and `click` or `hover` finishes.
    W.aim = (target, action) => {
      W.aimed = null;
      const el = W.find(target);
      const description = W.describe(el);
      if (W.hidden(el)) throw notVisible(el, target);
      if (action === 'click' && el.matches(':disabled')) throw new Error(description + ' is disabled.');
      const { x, y, r } = center(el);
      if (r.width === 0 && r.height === 0) {
        throw new Error(description + ' has no size, so it can\'t be ' + (action === 'click' ? 'clicked' : 'hovered') + '.');
      }
      // Deliver to whatever a real pointer would hit, unless something unrelated covers the element.
      const hit = hitAt(x, y);
      if (!onElement(el, hit)) {
        throw new Error(description + ' is covered by ' + W.describe(hit) + ' at its center. Close or scroll past it first.');
      }
      W.aimed = { el, x, y, description, moves: W.pointer.moves, direct: inside(el, hit) };
      return { x, y };
    };

    // The flat tree: a shadow root's parent is its host.
    const parentOf = (n) => n.parentElement || (n.parentNode && n.parentNode.host) || null;
    const ancestry = (n) => { const out = []; for (; n; n = parentOf(n)) out.push(n); return out; };  // innermost first

    // Synthetic boundary events for a pointer moving onto `to`, in the order WebKit fires real
    // ones: out on what it leaves, leave on each element left (innermost first), over on `to`,
    // enter on each element entered (outermost first), then the moves; pointer before mouse at
    // every step. Enter and leave don't bubble, so every element entered or left gets its own;
    // menus built on mouseenter never open from over/move alone.
    const moveTo = (to, x, y) => {
      const from = W.pointer.over && W.pointer.over.isConnected ? W.pointer.over : null;
      const base = { view: window, clientX: x, clientY: y, screenX: x, screenY: y, button: 0, buttons: 0 };
      const ptr = { pointerId: 1, pointerType: 'mouse', isPrimary: true };
      const send = (node, type, bubbles, relatedTarget) => {
        const init = Object.assign({ bubbles, cancelable: bubbles, composed: bubbles, relatedTarget }, base,
          type.startsWith('pointer') ? ptr : {});
        node.dispatchEvent(type.startsWith('pointer') ? new PointerEvent(type, init) : new MouseEvent(type, init));
      };
      if (from !== to) {
        const left = from ? ancestry(from) : [], entered = ancestry(to);
        const leftSet = new Set(left), enteredSet = new Set(entered);
        const leaving = left.filter(n => !enteredSet.has(n));
        const entering = entered.filter(n => !leftSet.has(n)).reverse();
        const both = (node, type, bubbles, related) => {
          send(node, 'pointer' + type, bubbles, related);
          send(node, 'mouse' + type, bubbles, related);
        };
        if (from) {
          both(from, 'out', true, to);
          for (const n of leaving) both(n, 'leave', false, to);
        }
        both(to, 'over', true, from);
        for (const n of entering) both(n, 'enter', false, from);
      }
      send(to, 'pointermove', true, null);
      send(to, 'mousemove', true, null);
      W.pointer.over = to; W.pointer.x = x; W.pointer.y = y;
    };

    // Second step, after the app's native move: make sure the pointer is over the aimed element.
    // The native move has normally fired real events already (and applied CSS :hover); without
    // it they are synthesized. Leaving the previous element can change the layout (its hover menu
    // closes and the page below moves up), so a pointer that no longer lands on the element is
    // aimed once more: the reply's `again` is where the app sends a second move.
    W.arrive = async (final) => {
      const a = W.aimed;
      W.aimed = W.arrived = null;
      if (!a) throw new Error('The page changed before the pointer reached the element. Try again.');
      if (!a.el.isConnected) throw new Error(a.description + ' left the page before the pointer reached it.');
      for (let i = 0; i < 10 && W.pointer.moves === a.moves; i++) await new Promise(r => setTimeout(r, 15));
      const native = W.pointer.moves !== a.moves && Math.abs(W.pointer.x - a.x) <= 2 && Math.abs(W.pointer.y - a.y) <= 2;
      const hit = hitAt(a.x, a.y);
      const reached = a.direct ? inside(a.el, hit) : onElement(a.el, hit);
      if (native && !final && !reached && !W.hidden(a.el)) {
        const { x, y } = center(a.el);
        const now = hitAt(x, y);
        if (!onElement(a.el, now)) {
          throw new Error(a.description + ' is covered by ' + W.describe(now) + ' once the pointer moves. Close or scroll past it first.');
        }
        W.aimed = Object.assign({}, a, { x, y, moves: W.pointer.moves, direct: inside(a.el, now) });
        return { again: { x, y } };
      }
      // A hover handler may have changed what is under the pointer: follow it while it is still the element.
      const at = hit && reached ? hit : a.el;
      if (!native) moveTo(at, a.x, a.y);
      W.arrived = Object.assign({}, a, { at, native });
      return { native };
    };

    const arrived = () => {
      const a = W.arrived;
      W.arrived = null;
      if (!a || !a.el.isConnected) throw new Error('The page changed before the pointer reached the element. Try again.');
      return a;
    };

    W.hover = () => {
      const { el, description, native } = arrived();
      return { description, rect: viewportRect(el), native };
    };

    W.click = (double) => {
      const { el, at, x, y, description } = arrived();
      const base = { bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, screenX: x, screenY: y, button: 0 };
      const pointer = Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, base);
      const fire = (type, init) => at.dispatchEvent(type.startsWith('pointer') ? new PointerEvent(type, init) : new MouseEvent(type, init));
      const press = (detail) => {
        fire('pointerdown', Object.assign({ buttons: 1 }, pointer));
        const down = fire('mousedown', Object.assign({ buttons: 1, detail }, base));
        if (down) {
          const f = el.closest('a[href], button, input, select, textarea, summary, [tabindex], [contenteditable]');
          if (f && W.active() !== f) f.focus({ preventScroll: true });
        }
        fire('pointerup', pointer);
        fire('mouseup', Object.assign({ detail }, base));
        fire('click', Object.assign({ detail }, base));
      };
      press(1);
      if (double) { press(2); fire('dblclick', Object.assign({ detail: 2 }, base)); }
      return { description, point: { x, y } };
    };

    // Bring `target` into view, or with an amount scroll the area it is in (the page without a target).
    W.scroll = (target, dx, dy) => {
      const el = target ? W.find(target) : null;
      if (el && W.hidden(el)) throw notVisible(el, target);
      if (dx === null && dy === null) {
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        return { description: W.describe(el), rect: viewportRect(el) };
      }
      const page = document.scrollingElement || document.documentElement;
      // Whether a user could scroll it along an axis we were asked to move.
      const scrolls = (n) => {
        const s = getComputedStyle(n);
        const can = (overflow, room) => room > 1 && (n === page ? overflow !== 'hidden' && overflow !== 'clip' : overflow === 'auto' || overflow === 'scroll');
        return (!!dy && can(s.overflowY, n.scrollHeight - n.clientHeight)) || (!!dx && can(s.overflowX, n.scrollWidth - n.clientWidth));
      };
      let area = el;
      while (area && !scrolls(area)) area = parentOf(area);
      // App shells often keep the page still and scroll a panel: with no target, take the
      // biggest one, which is where a user's wheel would be.
      if (!el && scrolls(page)) area = page;
      if (!el && !area) {
        let most = 0;
        for (const n of document.querySelectorAll('body *')) {
          if (n.scrollHeight <= n.clientHeight && n.scrollWidth <= n.clientWidth) continue;
          const size = n.clientWidth * n.clientHeight;
          if (size > most && scrolls(n) && !W.hidden(n)) { most = size; area = n; }
        }
      }
      area = area || page;
      const x = area.scrollLeft, y = area.scrollTop;
      area.scrollBy({ left: dx || 0, top: dy || 0, behavior: 'instant' });
      return {
        description: area === page ? 'the page' : W.describe(area),
        moved: { x: area.scrollLeft - x, y: area.scrollTop - y }, at: { x: area.scrollLeft, y: area.scrollTop },
        end: { x: Math.max(0, area.scrollWidth - area.clientWidth), y: Math.max(0, area.scrollHeight - area.clientHeight) },
      };
    };

    // The user's element picker. The pane takes the mouse itself and asks what is under it, so
    // the page gets no click and nothing is installed in it.
    W.pickAt = (x, y) => {
      const el = hitAt(x, y);
      return el ? { rect: viewportRect(el), description: W.describe(el) } : null;
    };

    const inputType = (el) => el.tagName === 'INPUT' ? (el.type || 'text').toLowerCase() : '';
    // A button's `value` is its label; every other field's is what someone entered.
    const labelled = (el) => ['button', 'submit', 'reset', 'image'].includes(inputType(el));
    const ENTRY_ROLES = new Set(['textbox', 'searchbox', 'combobox', 'spinbutton']);
    const isEntry = (el) => el.tagName === 'TEXTAREA' || el.tagName === 'SELECT' || (el.tagName === 'INPUT' && !labelled(el))
      || (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable))
      || ENTRY_ROLES.has(el.getAttribute('role'));
    // Every element the page lets us see, open shadow roots included.
    const everything = (root, out = []) => {
      for (const el of root.querySelectorAll('*')) {
        out.push(el);
        if (el.shadowRoot) everything(el.shadowRoot, out);
      }
      return out;
    };
    const entered = (el) => {
      const type = inputType(el);
      if (type === 'checkbox' || type === 'radio') return [];  // chosen, not typed: the value is the page's
      if (el.tagName === 'SELECT') return Array.from(el.selectedOptions).flatMap(o => [o.value, o.label, o.textContent]);
      if (type === 'file') return Array.from(el.files || []).map(f => f.name);
      return [el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' ? el.value : el.innerText || ''];
    };

    // Takes entered values out of any text the page repeats them in: whole or line by line, with any
    // whitespace, any case, as a slug, or URL-encoded. One under 4 characters is only taken out
    // where it is the whole text, or it would eat half the markup.
    //
    // One pattern with every value in it is precise, but its cost is its size times the page's
    // text, so it has a limit. Past it (`heavy`: a pasted log or document) there is no picture, and
    // the few strings of the message are each compared the plain way and dropped whole. Past a
    // second limit (`blind`) nothing is compared and no text of the page is kept.
    const MAX_FORMS = 400, MAX_PATTERN = 20000, MAX_LINES = 20000, MAX_ENTERED = 500000, MAX_WORK = 5e7;
    const scrubber = (all) => {
      const none = Object.assign(() => '…', { heavy: true, blind: true, reach: 0, cost: 0 });
      let size = 0;
      for (const value of all) if ((size += value.length) > MAX_ENTERED) return none;
      const long = new Set(), short = new Set();
      for (const value of all) {
        for (const part of [value, ...value.split(/\r?\n/)]) {
          const v = clean(part);
          if (v) (v.length >= 4 ? long : short).add(v.toLowerCase());
        }
        if (long.size > MAX_LINES) return none;
      }
      const isShort = (s) => short.has(clean(s).toLowerCase());
      let reach = 0;
      for (const v of long) reach = Math.max(reach, v.length * 3);
      const literal = (s) => s.replace(/[.*+?^${}()|[\]\\\/-]/g, '\\$&');
      const encoded = (s) => { try { return encodeURIComponent(s); } catch (e) { return s; } };
      const forms = new Set();
      let length = 0;
      for (const v of long) {
        const words = v.split(' ');
        for (const form of [words.map(literal).join('[\\s_-]+'), words.map(w => literal(encoded(w))).join('(?:%20|%0D|%0A|%09|\\+)+')]) {
          if (!forms.has(form)) { forms.add(form); length += form.length; }
        }
        if (forms.size > MAX_FORMS || length > MAX_PATTERN) {
          const flat = (s) => { try { s = decodeURIComponent(s); } catch (e) {} return s.toLowerCase().replace(/[\s_+-]+/g, ' ').trim(); };
          const values = Array.from(long, flat).filter(Boolean);
          return Object.assign((s) => {
            const text = flat(s);
            return isShort(s) || values.some(v => text.includes(v)) ? '…' : s;
          }, { heavy: true, blind: false, reach, cost: 0 });
        }
      }
      const pattern = forms.size ? new RegExp(Array.from(forms).sort((a, b) => b.length - a.length).join('|'), 'gi') : null;
      return Object.assign((s) => {
        const text = pattern ? s.replace(pattern, '…') : s;
        return isShort(text) ? '…' : text;
      }, { heavy: false, blind: false, reach, cost: forms.size });
    };
    // As much of `s` as can matter once it is cut to `n`: a value reaching past the cut still matches.
    const head = (s, n, scrub) => s.slice(0, n * 4 + scrub.reach);
    // Every query value on its own, so a short one is caught too.
    const scrubURL = (url, scrub, blind) => scrub(url.replace(/([?&#;][^=&#;]*=)([^&#;]*)/g, (all, key, value) => {
      let plain = value;
      try { plain = decodeURIComponent(value.replace(/\+/g, ' ')); } catch (e) {}
      return value && (blind || scrub(plain) !== plain) ? key + '…' : all;
    }));

    // Places whose contents can't be read, so nobody can tell whether something was entered there.
    const FRAMES = new Set(['IFRAME', 'FRAME', 'OBJECT', 'EMBED', 'FENCEDFRAME']);
    const component = (el) => el.localName.includes('-');
    const HOSTS = new Set(['ARTICLE', 'ASIDE', 'BLOCKQUOTE', 'DIV', 'FOOTER', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'HEADER',
      'MAIN', 'NAV', 'P', 'SECTION', 'SPAN']);
    // `closedHook` answers this event for a host whose closed root it saw being attached.
    const closed = (el) => !el.dispatchEvent(new Event(W.closedQuery, { cancelable: true, composed: true }));
    // A closed root written in the HTML is seen by nobody, and from outside it looks like an empty
    // box with a size. A component that looks like that may well have one. A plain empty box is
    // nearly always just that (an avatar, a spacer, a scrim), so it is left alone.
    const blank = (el) => {
      const r = el.getBoundingClientRect();
      if (r.width < 12 || r.height < 12) return false;
      const range = document.createRange();
      range.selectNodeContents(el);
      return !Array.from(range.getClientRects()).some(b => b.width > 0 && b.height > 0);
    };
    // The visible ones among `nodes`, worked out once for each measurement.
    const unreadable = (nodes) => new Set(nodes.filter(el => (FRAMES.has(el.tagName)
      || (!el.shadowRoot && (component(el) || HOSTS.has(el.tagName)) && (closed(el) || (component(el) && blank(el))))) && !W.hidden(el)));

    // A form's fields stand in for its own properties of the same name (`<input name="id">`), so
    // these are read the way no field can get in front of.
    const reader = (proto, name) => { const get = Object.getOwnPropertyDescriptor(proto, name).get; return (n) => get.call(n); };
    const attributesOf = reader(Element.prototype, 'attributes'), childNodesOf = reader(Node.prototype, 'childNodes');
    const parentNodeOf = reader(Node.prototype, 'parentNode'), idOf = (n) => n.getAttribute('id') || '';

    const selectorOf = (el, scrub) => {
      const root = el.getRootNode();
      const unique = (s) => { try { const m = root.querySelectorAll(s); return m.length === 1 && m[0] === el; } catch (e) { return false; } };
      const plain = (v) => scrub(v) === v;  // pages build ids and labels from what was entered
      const only = (n) => {
        const s = idOf(n) && plain(idOf(n)) ? '#' + CSS.escape(idOf(n)) : '';
        return s && root.querySelectorAll(s).length === 1 ? s : '';
      };
      if (only(el)) return only(el);
      const tag = (n) => CSS.escape(n.localName);
      for (const a of ['data-testid', 'data-test', 'data-cy', 'name', 'aria-label']) {
        const v = el.getAttribute(a);
        const s = v && v.length <= 80 && plain(v) ? tag(el) + '[' + a + '="' + CSS.escape(v) + '"]' : '';
        if (s && unique(s)) return s;
      }
      const path = [];
      for (let n = el; n && n.nodeType === Node.ELEMENT_NODE; n = parentNodeOf(n)) {
        if (n !== el && only(n)) { path.unshift(only(n)); break; }
        const parent = parentNodeOf(n);
        const twins = parent ? Array.from(childNodesOf(parent)).filter(c => c.nodeType === Node.ELEMENT_NODE && c.localName === n.localName) : [n];
        path.unshift(tag(n) + (twins.length > 1 ? ':nth-of-type(' + (twins.indexOf(n) + 1) + ')' : ''));
        if (unique(path.join(' > '))) break;
      }
      return path.join(' > ');
    };

    const VOID = new Set(['AREA', 'BR', 'COL', 'EMBED', 'HR', 'IMG', 'INPUT', 'SOURCE', 'TRACK', 'WBR']);
    const PRIVATE = new Set(['checked', 'selected', 'nonce', 'srcdoc', 'aria-valuenow', 'aria-valuetext', 'aria-checked', 'aria-selected']);
    const escapeHTML = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');
    // Written from the live tree rather than cloned: a clone would run custom elements' code and
    // load images again, and would carry the values that `scrub` and this leave out.
    const trimmedHTML = (root, limit, scrub, hiddenNodes) => {
      let out = '', full = false;
      const add = (s) => { if (out.length + s.length > limit) full = true; else out += s; return !full; };
      const write = (n) => {
        if (full) return;
        if (n.nodeType === Node.TEXT_NODE) {
          const text = head(n.data, 200, scrub).replace(/\s+/g, ' ');
          if (text.trim()) add(escapeHTML(clip(scrub(text), 200)));
          return;
        }
        if (n.nodeType !== Node.ELEMENT_NODE || SKIP.has(n.tagName)) return;
        const tag = n.localName, hidden = hiddenNodes.has(n);
        let open = '<' + tag;
        for (const a of attributesOf(n)) {
          if (a.name === 'value' && !labelled(n) && !['BUTTON', 'LI', 'PARAM'].includes(n.tagName)) continue;
          if (PRIVATE.has(a.name)) continue;
          // What a component holds can't be compared with its attributes, so only naming ones stay.
          if (hidden && !['id', 'class', 'style', 'name', 'type', 'role', 'slot', 'title'].includes(a.name)) continue;
          const raw = head(a.value, 120, scrub);
          const value = /^(href|src|action|formaction|poster|cite|data)$/.test(a.name) ? scrubURL(raw, scrub, false) : scrub(raw);
          open += ' ' + a.name + (value === '' ? '' : '="' + escapeHTML(clip(value, 120)).replace(/"/g, '&quot;') + '"');
        }
        if (!add(open + '>')) return;
        if (VOID.has(n.tagName)) return;
        if (n.tagName === 'TEXTAREA') { /* its content is the value */ }
        else if (hidden) add('<!-- contents not readable -->');
        else if (n.tagName === 'SELECT' || n.isContentEditable || ENTRY_ROLES.has(n.getAttribute('role')) || tag === 'svg') {
          if (childNodesOf(n).length) add('…');
        } else for (const child of childNodesOf(n)) write(child);
        out += '</' + tag + '>';
      };
      write(root);
      return out + (full ? '\n<!-- cut -->' : '');
    };

    // What the picture of `area` must not show, as rectangles to paint over, or why there can be no
    // picture. Passwords are dots already, but their length is still theirs.
    const covers = (area, nodes, fields, scrub, hiddenNodes) => {
      const tooMuch = { rects: [], reason: 'too much is typed into the page to check it all' };
      if (scrub.heavy) return tooMuch;
      let work = 0;
      const out = [];
      const meets = (b) => b.width > 0 && b.height > 0 && b.left < area.right && b.right > area.left && b.top < area.bottom && b.bottom > area.top;
      const cover = (b) => { if (meets(b)) out.push([Math.floor(b.left) - 1, Math.floor(b.top) - 1, Math.ceil(b.right) + 1, Math.ceil(b.bottom) + 1]); };
      // Content that spills out of its box is drawn there all the same.
      const coverAll = (el) => {
        const r = el.getBoundingClientRect();
        cover({ left: r.left, top: r.top, right: Math.max(r.right, r.left + el.scrollWidth), bottom: Math.max(r.bottom, r.top + el.scrollHeight),
          width: Math.max(r.width, el.scrollWidth), height: Math.max(r.height, el.scrollHeight) });
      };
      for (const f of fields) if (f.values.some(v => v) && !['checkbox', 'radio', 'range', 'color', 'hidden'].includes(inputType(f.el))) coverAll(f.el);
      let reason = '';
      const show = (n) => { const range = document.createRange(); range.selectNodeContents(n); for (const b of range.getClientRects()) cover(b); };
      for (const el of nodes) {
        if (hiddenNodes.has(el)) {
          const r = el.getBoundingClientRect();
          if (r.width === 0 || r.height === 0) { if (!FRAMES.has(el.tagName)) reason = 'part of the page can\'t be checked for typed values'; }
          coverAll(el);
          continue;
        }
        if (W.hidden(el) || isEntry(el)) continue;
        for (const n of childNodesOf(el)) {
          if (n.nodeType !== Node.TEXT_NODE || !n.data.trim()) continue;
          if ((work += scrub.cost * n.data.length) > MAX_WORK) return tooMuch;
          if (scrub(n.data) !== n.data) show(n);
        }
        for (const pseudo of ['::before', '::after']) {
          const { content, position, display, visibility } = getComputedStyle(el, pseudo);
          if (!content || content === 'none' || content === 'normal' || !/attr\(|["']/.test(content)) continue;
          if (display === 'none' || visibility === 'hidden') continue;
          const texts = [content, ...Array.from(attributesOf(el), a => a.value)];
          for (const text of texts) if ((work += scrub.cost * text.length) > MAX_WORK) return tooMuch;
          if (!texts.some(text => scrub(text) !== text)) continue;
          // Placed on its own, it can be drawn anywhere, and nothing says where.
          if (position === 'absolute' || position === 'fixed') reason = 'a typed value is repeated where it can\'t be painted over';
          coverAll(el);
        }
      }
      if (out.some(([l, t, r, b]) => l <= area.left && t <= area.top && r >= area.right && b >= area.bottom)) {
        reason = 'its contents can\'t be checked for typed values';
      }
      return { rects: out.map(([l, t, r, b]) => ({ x: l, y: t, width: r - l, height: b - t })), reason };
    };

    // The picked element, what to paint over in its picture, and the scrubber for its text.
    const examine = (el) => {
      const nodes = everything(document), hiddenNodes = unreadable(nodes);
      const fields = nodes.filter(isEntry).map(f => ({ el: f, values: entered(f) }));
      const scrub = scrubber(fields.flatMap(f => f.values.map(v => String(v || ''))));
      const b = el.getBoundingClientRect();
      const area = { left: Math.max(0, b.left), top: Math.max(0, b.top), right: Math.min(innerWidth, b.right), bottom: Math.min(innerHeight, b.bottom) };
      const covered = covers(area, nodes, fields, scrub, hiddenNodes);
      return { hiddenNodes, scrub, covered, print: JSON.stringify([b.x, b.y, b.width, b.height, scrollX, scrollY, covered]) };
    };

    // A reference with nothing in it that the page could have filled in: for a page the full
    // description fails on, so that a click always gives the user something.
    const bareDetails = (el) => {
      const r = Element.prototype.getBoundingClientRect.call(el), tagOf = reader(Element.prototype, 'localName'), path = [];
      for (let n = el; n && n.nodeType === Node.ELEMENT_NODE; n = parentNodeOf(n)) {
        const parent = parentNodeOf(n);
        const at = parent ? Array.from(childNodesOf(parent)).filter(c => c.nodeType === Node.ELEMENT_NODE).indexOf(n) + 1 : 1;
        path.unshift(CSS.escape(tagOf(n)) + (parent && parent !== document ? ':nth-child(' + at + ')' : ''));
      }
      return {
        x: r.x, y: r.y, width: r.width, height: r.height, viewWidth: innerWidth, viewHeight: innerHeight,
        url: location.origin + '/…', selector: path.join(' > '), hosts: [], role: '', name: '', styles: [],
        html: '<' + tagOf(el) + '>…</' + tagOf(el) + '>', covered: [], print: '',
        noPicture: 'the page couldn\'t be checked for typed values',
      };
    };

    W.pickDetails = (x, y, closedQuery) => {
      W.closedQuery = closedQuery;
      const el = hitAt(x, y);
      if (!el) return null;
      try { return describePick(el); } catch (e) { return bareDetails(el); }
    };

    const describePick = (el) => {
      W.picked = el;
      const r = viewportRect(el);
      const { hiddenNodes, scrub, covered, print } = examine(el);
      const role = W.role(el) || '';
      const style = getComputedStyle(el);
      const wanted = ['display', 'position', 'z-index', 'overflow', 'margin', 'padding', 'font-size', 'font-weight', 'line-height'];
      if (/flex|grid/.test(style.display)) wanted.splice(1, 0, 'flex-direction', 'align-items', 'justify-content', 'gap', 'grid-template-columns');
      const dull = new Set(['', 'normal', 'none', 'auto', 'static', 'visible', '0px', 'row']);
      // Every shadow host from the document down, since a selector only works inside its own root.
      const hosts = [];
      for (let root = el.getRootNode(); root.host; root = root.host.getRootNode()) hosts.unshift(selectorOf(root.host, scrub));
      const entry = el.isContentEditable || ENTRY_ROLES.has(el.getAttribute('role'));
      const name = !role || hiddenNodes.has(el) ? clean(el.getAttribute('aria-label')) : entry ? labelledBy(el) || clean(el.getAttribute('aria-label')) : W.name(el, role);
      return {
        x: r.x, y: r.y, width: r.width, height: r.height, viewWidth: innerWidth, viewHeight: innerHeight,
        // Something typed where we can't look may be in the address, so then no query value is kept.
        url: scrub.blind ? location.origin + '/…' : scrubURL(location.href, scrub, hiddenNodes.size > 0),
        selector: selectorOf(el, scrub), hosts, role: /^[a-z]+$/.test(role) ? role : '', name: scrub(head(name, 160, scrub)),
        styles: wanted.map(p => [p, style.getPropertyValue(p)]).filter(([, v]) => !dull.has(v)).map(([p, v]) => p + ': ' + v),
        html: trimmedHTML(el, 1500, scrub, hiddenNodes), covered: covered.rects, noPicture: covered.reason, print,
      };
    };

    // Whether what was measured still holds once the picture is taken: the page may have moved, or
    // someone may have typed, in between.
    W.pickUnchanged = (print) => !!W.picked && W.picked.isConnected && examine(W.picked).print === print;

    const setNative = (el, value) => {
      const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype
        : el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
    };

    W.type = (target, text, clear) => {
      const el = target ? W.find(target) : W.active();
      if (!el || el === document.body) throw new Error('Nothing is focused. Pass a ref or selector to type into.');
      // :disabled also covers controls inside a disabled fieldset, whose own .disabled is false.
      if (el.matches(':disabled')) throw new Error(W.describe(el) + ' is disabled.');
      // Focusing a hidden field silently fails, so the text and any Enter after it would go elsewhere.
      if (W.hidden(el)) throw notVisible(el, target);
      W.typed = null;
      el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      const rect = viewportRect(el);
      // focus() reports nothing when it fails (inert, or a page handler moving focus away), and
      // editing commands then go to whatever does have focus: refuse rather than report success.
      const focusOrThrow = () => {
        if (!holdsFocus(el)) el.focus();
        if (!holdsFocus(el)) {
          const a = W.active();
          throw new Error('Couldn\'t focus ' + W.describe(el) + (a && a !== document.body ? '; focus is on ' + W.describe(a) : '')
            + ', so nothing was typed. Click it first, or check that nothing covers or disables it.');
        }
      };
      if (el.tagName === 'SELECT') {
        const want = clean(text).toLowerCase();
        const opt = Array.from(el.options).find(o => clean(o.label || o.textContent).toLowerCase() === want || o.value.toLowerCase() === want)
          || Array.from(el.options).find(o => clean(o.label || o.textContent).toLowerCase().includes(want));
        if (!opt) throw new Error('No option matching ' + quote(text) + ' in ' + W.describe(el) + '. Options: ' + Array.from(el.options).slice(0, 20).map(o => quote(clean(o.label || o.textContent))).join(', '));
        // A disabled option (or one in a disabled optgroup) can't be picked by a user either.
        if (opt.matches(':disabled')) throw new Error('Option ' + quote(clean(opt.label || opt.textContent)) + ' is disabled.');
        focusOrThrow();
        el.selectedIndex = opt.index;  // by index: another option may share its value
        el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        W.typed = el;
        return { description: W.describe(el) + ' → ' + quote(clean(opt.label || opt.textContent)), rect };
      }
      const isField = el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' &&
        !['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file', 'range', 'color'].includes((el.type || '').toLowerCase()));
      if (isField) {
        if (el.readOnly) throw new Error(W.describe(el) + ' is read-only.');
        focusOrThrow();
        // A field with maxlength clips what a user types, so the fallback below must write only
        // what fits after the kept text (the whole value when clearing, as the selection is replaced).
        const kept = clear ? '' : el.value;
        // Number, date and time inputs ignore maxlength in browsers, so only clip types that honour it.
        const honoursMax = el.tagName === 'TEXTAREA' || ['text', 'search', 'url', 'tel', 'email', 'password'].includes((el.type || '').toLowerCase());
        const limit = honoursMax && el.maxLength >= 0 ? Math.max(0, el.maxLength - kept.length) : Infinity;
        const fits = text.slice(0, limit);
        const expected = kept + fits;
        if (clear) el.select(); else { try { el.setSelectionRange(el.value.length, el.value.length); } catch (e) {} }
        // execCommand goes through the editing pipeline (beforeinput/input), which frameworks expect.
        let ok = text === '' ? (el.value === '' || document.execCommand('delete')) : document.execCommand('insertText', false, text);
        if (!ok || el.value !== expected) {
          setNative(el, expected);
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: fits }));
        }
        el.dispatchEvent(new Event('change', { bubbles: true }));
        W.typed = el;
        return { description: W.describe(el), rect };
      }
      if (el.isContentEditable) {
        // A node inside an editable region isn't focusable itself; its editing host takes focus.
        let host = el;
        while (host.parentElement && host.parentElement.isContentEditable) host = host.parentElement;
        if (!holdsFocus(el)) host.focus();
        focusOrThrow();
        const sel = getSelection();
        const range = document.createRange();
        range.selectNodeContents(el);
        if (!clear) range.collapse(false);
        sel.removeAllRanges(); sel.addRange(range);
        if (text === '') document.execCommand('delete'); else document.execCommand('insertText', false, text);
        W.typed = el;
        return { description: W.describe(el), rect };
      }
      throw new Error(W.describe(el) + ' is not a text field, select or editable element. Use browser_click for checkboxes and buttons.');
    };

    const KEYS = {
      enter: ['Enter', 'Enter', 13], escape: ['Escape', 'Escape', 27], esc: ['Escape', 'Escape', 27], tab: ['Tab', 'Tab', 9],
      backspace: ['Backspace', 'Backspace', 8], delete: ['Delete', 'Delete', 46], space: [' ', 'Space', 32],
      arrowup: ['ArrowUp', 'ArrowUp', 38], arrowdown: ['ArrowDown', 'ArrowDown', 40], arrowleft: ['ArrowLeft', 'ArrowLeft', 37],
      arrowright: ['ArrowRight', 'ArrowRight', 39], up: ['ArrowUp', 'ArrowUp', 38], down: ['ArrowDown', 'ArrowDown', 40],
      left: ['ArrowLeft', 'ArrowLeft', 37], right: ['ArrowRight', 'ArrowRight', 39], home: ['Home', 'Home', 36], end: ['End', 'End', 35],
      pageup: ['PageUp', 'PageUp', 33], pagedown: ['PageDown', 'PageDown', 34],
    };

    // Tab order by focus scope, as browsers do: within a scope, positive tabindex first and then
    // document order; an open shadow root is its own scope, placed where its host sits.
    const TABBABLE = 'a[href], button, input, select, textarea, summary, [tabindex], [contenteditable]:not([contenteditable="false"])';
    const tabbable = (el) => el.matches(TABBABLE) && el.tabIndex >= 0 && !el.matches(':disabled') && !W.hidden(el);
    const tabOrder = (e) => e.tabIndex > 0 ? e.tabIndex : 1e9;
    // A shadow root and a slot each form their own scope, placed where the host or slot sits.
    const scopeOrder = (nodes) => {
      const entries = [];
      const visit = (kids) => {
        for (const child of kids) {
          if (child.nodeType !== Node.ELEMENT_NODE || SKIP.has(child.tagName)) continue;
          if (child.tagName === 'SLOT') {
            const assigned = child.assignedNodes({ flatten: true });
            const items = scopeOrder(assigned.length ? assigned : Array.from(child.childNodes));
            if (items.length) entries.push({ key: child, items });
          } else if (child.shadowRoot) {
            const inner = scopeOrder(Array.from(child.shadowRoot.childNodes));
            const items = tabbable(child) ? [child].concat(inner) : inner;
            if (items.length) entries.push({ key: child, items });
          } else {
            if (tabbable(child)) entries.push({ key: child, items: [child] });
            if (child.tagName !== 'IFRAME') visit(Array.from(child.childNodes));
          }
        }
      };
      visit(nodes);
      return entries.map((e, i) => [e, i])
        .sort((a, b) => (tabOrder(a[0].key) - tabOrder(b[0].key)) || (a[1] - b[1]))
        .flatMap(p => p[0].items);
    };
    const tabbables = () => document.body ? scopeOrder(Array.from(document.body.childNodes)) : [];

    // `typed`: this is browser_type's submit, which must reach the field just typed into. If the
    // page moved focus in between, pressing Enter wherever focus went could click or submit
    // something else, so it fails instead.
    W.press = (combo, typed) => {
      const parts = combo.split('+').map(p => p.trim()).filter(Boolean);
      if (!parts.length) throw new Error('Empty key.');
      const keyName = parts.pop();
      const mods = parts.map(p => p.toLowerCase());
      const known = { shift: 'shiftKey', control: 'ctrlKey', ctrl: 'ctrlKey', alt: 'altKey', option: 'altKey', meta: 'metaKey', cmd: 'metaKey', command: 'metaKey' };
      const init = { bubbles: true, cancelable: true, composed: true, view: window };
      for (const m of mods) { if (!known[m]) throw new Error('Unknown modifier ' + m + '. Use Shift, Control, Alt or Meta.'); init[known[m]] = true; }
      const spec = KEYS[keyName.toLowerCase()];
      let key, code, keyCode;
      if (spec) { [key, code, keyCode] = spec; }
      else if (keyName.length === 1) {
        key = init.shiftKey ? keyName.toUpperCase() : keyName;
        const up = keyName.toUpperCase();
        code = /[A-Z]/.test(up) ? 'Key' + up : /[0-9]/.test(up) ? 'Digit' + up : '';
        keyCode = up.charCodeAt(0);
      } else throw new Error('Unknown key ' + keyName + '.');
      Object.assign(init, { key, code });
      if (typed) {
        const t = W.typed;
        if (!t || !t.isConnected) throw new Error('the field is no longer on the page.');
        if (!holdsFocus(t)) {
          const a = W.active();
          throw new Error('focus moved to ' + (a && a !== document.body ? W.describe(a) : 'the page')
            + ' after typing. Check the page, then use browser_press_key if Enter should still be pressed.');
        }
      }
      const el = W.active() || document.body;
      const rect = el === document.body || el === document.documentElement ? null : viewportRect(el);
      // The legacy codes go in the init dict, which WebKit honors: a property defined on the
      // event here would live only in this isolated world, so page listeners would read 0.
      // keypress carries the character code in all three, as browsers do.
      const charCode = key.length === 1 ? key.charCodeAt(0) : key === 'Enter' ? 13 : 0;
      const make = (type) => {
        const legacy = type === 'keypress' ? charCode : keyCode;
        return new KeyboardEvent(type, Object.assign({ keyCode: legacy, which: legacy, charCode: type === 'keypress' ? charCode : 0 }, init));
      };
      const proceed = el.dispatchEvent(make('keydown'));
      const plain = !init.ctrlKey && !init.metaKey && !init.altKey;
      const inputType = el.tagName === 'INPUT' ? (el.type || 'text').toLowerCase() : '';
      // A button-like input takes no text: Space and Enter press it, as they do a <button>,
      // and Enter on a submit button submits with it as the submitter.
      const pressable = ['button', 'submit', 'reset', 'image'].includes(inputType);
      const editable = el.isContentEditable || el.tagName === 'TEXTAREA'
        || (el.tagName === 'INPUT' && !pressable && inputType !== 'checkbox' && inputType !== 'radio');
      if (proceed && plain) {
        if (key.length === 1) {
          el.dispatchEvent(make('keypress'));
          if (editable) document.execCommand('insertText', false, key);
          else if (key === ' ' && (el.tagName === 'BUTTON' || pressable || inputType === 'checkbox' || inputType === 'radio' || el.getAttribute('role') === 'button')) el.click();
          else if (key === ' ') scrollBy(0, innerHeight * 0.8);
        } else if (key === 'Enter') {
          el.dispatchEvent(make('keypress'));
          if (el.tagName === 'TEXTAREA' || el.isContentEditable) document.execCommand('insertParagraph');
          else if (pressable) el.click();
          else if (el.tagName === 'INPUT' && el.form) el.form.requestSubmit();
          else if (el.matches && el.matches('a[href], button, summary, [role="button"], [role="link"]')) el.click();
        } else if (key === 'Tab') {
          const list = tabbables();
          if (list.length) {
            const i = list.indexOf(el);
            const next = init.shiftKey ? list[(i <= 0 ? list.length : i) - 1] : list[(i + 1) % list.length];
            next.focus();
          }
        } else if ((key === 'Backspace' || key === 'Delete') && editable) {
          document.execCommand(key === 'Backspace' ? 'delete' : 'forwardDelete');
        } else if (!editable && ['ArrowDown', 'ArrowUp', 'PageDown', 'PageUp', 'Home', 'End'].includes(key)) {
          const step = { ArrowDown: 40, ArrowUp: -40, PageDown: innerHeight * 0.8, PageUp: -innerHeight * 0.8 }[key];
          if (step !== undefined) scrollBy(0, step); else scrollTo(0, key === 'Home' ? 0 : document.documentElement.scrollHeight);
        }
      } else if (proceed && (init.metaKey || init.ctrlKey) && keyName.toLowerCase() === 'a' && editable) {
        if (el.select) el.select(); else document.execCommand('selectAll');
      }
      (W.active() || el).dispatchEvent(make('keyup'));
      const now = W.active();
      return { description: now && now !== document.body ? W.describe(now) : 'the page', rect };
    };

    // 'expression', 'statements' or 'invalid:<message>' for browser_evaluate, by compiling without running.
    W.evaluationForm = (source) => {
      const AsyncFunction = (async function () {}).constructor;
      try { new AsyncFunction('return (\n' + source + '\n);'); return 'expression'; } catch (e) {
        if (!(e instanceof SyntaxError)) throw e;
      }
      try { new AsyncFunction(source); return 'statements'; } catch (e) {
        if (!(e instanceof SyntaxError)) throw e;
        return 'invalid:' + e.message;  // reported as is, never run in the page
      }
    };
    W.visibleText = () => clean(document.body ? document.body.innerText : '');
    W.matches = (selector) => {
      let all;
      try { all = document.querySelectorAll(selector); } catch (e) { throw new Error('Invalid CSS selector: ' + selector); }
      for (const el of all) if (!W.hidden(el)) return true;
      return false;
    };
    }
    """#

  /// Installed in the page world at document start of every main-frame document: forwards
  /// console output, uncaught errors and failed resource loads to the `walrusConsole` handler.
  ///
  /// `key` is a secret of this page's hooks: the page can reach the message handler too, and
  /// without it could write whatever it liked into Walrus's own records. What it logs through
  /// `console` is still its own word.
  static func consoleHook(key: String) -> String { "(() => {\n'use strict';\nconst key = \"\(key)\";\n" + limiter + consoleBody }

  /// `allow(kind)` is false once more than `perSecond[kind]` were let through in the current
  /// second, and reports the first one it turns away. Counted in the page, so a loop that logs
  /// a hundred thousand lines doesn't send each one to the app's main thread. Errors have an
  /// allowance of their own, so noise can't use it up, and so do the ones nobody caught.
  private static let limiter = #"""
      const clock = performance.now.bind(performance);
      const limiter = (perSecond, excess) => {
        const used = {}; let since = -Infinity;
        return (kind) => {
          if (clock() - since >= 1000) { since = clock(); for (const k in perSecond) used[k] = 0; }
          if (++used[kind] === perSecond[kind] + 1) excess();
          return used[kind] <= perSecond[kind];
        };
      };

    """#

  private static let consoleBody = #"""
      if (window.__walrusConsoleHooked) return;
      window.__walrusConsoleHooked = true;
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.walrusConsole;
      if (!handler) return;
      const send = handler.postMessage, { apply } = Reflect;
      const allow = limiter({ error: 50, load: 50, uncaught: 50, other: 300 }, () => apply(send, handler, [{ key, excess: true }]));
      // An error thrown by a page handler that one of our actions triggered (browser_click
      // dispatching a click) carries the helper's frames at the bottom of its stack: location-less
      // `name@` lines right under the native `dispatchEvent`. They are Walrus's, not the page's, so
      // they're dropped. Only that exact shape is trimmed, as the page's own eval'd code also
      // has no location.
      const trim = (stack) => {
        const lines = String(stack).split('\n');
        let end = lines.length;
        while (end > 0 && /^[\w$]*@$/.test(lines[end - 1])) end--;
        if (end === lines.length || end === 0 || !/^dispatchEvent@\[native code\]$/.test(lines[end - 1])) return stack;
        return lines.slice(0, end).join('\n');
      };
      const fmt = (a) => {
        if (a instanceof Error) return a.stack ? a.message + '\n' + trim(a.stack) : String(a);
        if (typeof a === 'string') return a;
        if (a && typeof a === 'object') {
          if (a instanceof Node) return '<' + (a.nodeName || 'node').toLowerCase() + '>';
          try { return JSON.stringify(a); } catch (e) { try { return String(a); } catch (e2) { return '[object]'; } }
        }
        try { return String(a); } catch (e) { return '[value]'; }
      };
      const post = (level, text) => { try { apply(send, handler, [{ key, level, text: String(text).slice(0, 4000) }]); } catch (e) {} };
      const kind = (level) => level === 'error' ? 'error' : 'other';
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level];
        console[level] = function (...args) {
          // Formatting must never break the page's own logging.
          try { if (allow(kind(level))) post(level, args.map(fmt).join(' ')); } catch (e) {}
          return original.apply(this, args);
        };
      }
      addEventListener('error', (e) => {
        const t = e.target;
        if (t && t !== window && (t.src || t.href)) {
          if (!allow('load')) return;
          post('error', 'Failed to load ' + (t.src || t.href));
          return;
        }
        if (!allow('uncaught')) return;
        post('error', 'Uncaught ' + (e.error ? fmt(e.error) : e.message) + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : ''));
      }, true);
      addEventListener('unhandledrejection', (e) => allow('uncaught') && post('error', 'Unhandled promise rejection: ' + fmt(e.reason)));
    })();
    """#

  /// Installed at document start: remembers which elements were given a closed shadow root, whose
  /// contents nothing outside can read, so the element picker can cover them. It answers one
  /// event, whose name the page doesn't know, and changes nothing else about `attachShadow`.
  static func closedHook(query: String) -> String {
    #"""
      (() => {
        'use strict';
        const { apply, getOwnPropertyDescriptor } = Reflect;
        const attach = Element.prototype.attachShadow;
        if (typeof attach !== 'function') return;
        const mode = getOwnPropertyDescriptor(ShadowRoot.prototype, 'mode').get;
        const { composedPath, preventDefault } = Event.prototype;
        const { add, has } = WeakSet.prototype;
        const closed = new WeakSet();
        Element.prototype.attachShadow = new Proxy(attach, {
          apply(target, self, args) {
            const root = apply(target, self, args);
            try { if (apply(mode, root, []) === 'closed') apply(add, closed, [self]); } catch (e) {}
            return root;
          },
        });
        addEventListener("\#(query)", (e) => {
          if (apply(has, closed, [apply(composedPath, e, [])[0]])) apply(preventDefault, e, []);
        }, true);
      })();
      """#
  }

  /// Installed beside `consoleHook`: reports each finished `fetch` and `XMLHttpRequest` (method,
  /// origin and path, outcome, duration) to the `walrusNetwork` handler. Workers and frames
  /// aren't covered.
  ///
  /// The page must not be able to tell. Each function is replaced by a `Proxy` with only an
  /// `apply` trap, so its name, length, properties, receiver checks and `[native code]` text
  /// are the original's. Arguments go through untouched, and are only looked at without running
  /// page code (no getters, no `toString`). `fetch` returns a promise derived from the native
  /// one with the same response or error, rather than a side branch: a branch would mark a
  /// rejection as handled and hide it from `unhandledrejection`. The response is never read or
  /// cloned, so it still streams.
  static func networkHook(key: String) -> String { "(() => {\n'use strict';\nconst key = \"\(key)\";\n" + limiter + networkBody }

  private static let networkBody = #"""
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.walrusNetwork;
      if (!handler) return;
      const { apply, getOwnPropertyDescriptor, getPrototypeOf } = Reflect;
      const now = clock, send = handler.postMessage;
      const allow = limiter({ failed: 50, other: 100 }, () => apply(send, handler, [{ key, excess: true }]));
      const NativeURL = URL, NativeRequest = Request, then = Promise.prototype.then;
      const getter = (proto, name) => getOwnPropertyDescriptor(proto, name).get;
      const requestURL = getter(Request.prototype, 'url'), requestMethod = getter(Request.prototype, 'method');
      const requestSignal = getter(Request.prototype, 'signal'), aborted = getter(AbortSignal.prototype, 'aborted');
      const status = getter(Response.prototype, 'status'), type = getter(Response.prototype, 'type');
      const responseURL = getter(Response.prototype, 'url');
      const report = (seen, outcome, code, finalURL) => {
        try {
          // An address we could only learn by running the page's own `toString` is left unknown.
          if (!(seen.url || finalURL)) return;
          if (!allow(outcome === 'error' || outcome === 'timeout' || code >= 400 ? 'failed' : 'other')) return;
          const u = new NativeURL(seen.url || finalURL, document.baseURI);
          const web = u.protocol === 'http:' || u.protocol === 'https:';
          apply(send, handler, [{
            key, method: seen.method, url: web ? u.origin + u.pathname : u.protocol, outcome, status: code || 0,
            ms: Math.round(now() - seen.start),
          }]);
        } catch (e) {}
      };
      // An option's value if it is plain data: reading a getter would run page code a second time.
      const option = (init, name) => {
        for (let o = init, i = 0; o && typeof o === 'object' && i < 8; o = getPrototypeOf(o), i++) {
          const d = getOwnPropertyDescriptor(o, name);
          if (d) return d.value;
        }
      };
      const address = (input) => typeof input === 'string' ? input : input instanceof NativeURL ? input.href : '';

      if (typeof window.fetch === 'function') {
        window.fetch = new Proxy(window.fetch, {
          apply(target, self, args) {
            const seen = { start: now(), method: 'GET', url: '' };
            let signal;
            try {
              const [input, init] = args;
              if (input instanceof NativeRequest) {
                seen.url = apply(requestURL, input, []);
                seen.method = apply(requestMethod, input, []);
                signal = apply(requestSignal, input, []);
              } else seen.url = address(input);
              const method = option(init, 'method');
              if (typeof method === 'string') seen.method = method;
              signal = option(init, 'signal') || signal;
            } catch (e) {}
            return apply(then, apply(target, self, args), [
              (response) => {
                try {
                  const code = apply(status, response, []);
                  report(seen, code ? 'status' : 'opaque', code, apply(responseURL, response, []));
                } catch (e) {}
                return response;
              },
              (error) => {
                let kind = 'error';
                try {
                  if (signal && apply(aborted, signal, [])) kind = error && error.name === 'TimeoutError' ? 'timeout' : 'abort';
                } catch (e) {}
                report(seen, kind);
                throw error;
              },
            ]);
          },
        });
      }

      const xhr = XMLHttpRequest.prototype;
      const listen = EventTarget.prototype.addEventListener, unlisten = EventTarget.prototype.removeEventListener;
      const xhrStatus = getter(xhr, 'status'), xhrURL = getter(xhr, 'responseURL');
      // Reached without the page's versions of anything, and never in the way of the call itself:
      // whatever goes wrong here, the page's request is made as it asked.
      const requests = new WeakMap(), { get, set } = WeakMap.prototype;
      xhr.open = new Proxy(xhr.open, {
        apply(target, self, args) {
          const result = apply(target, self, args);  // throws for a bad method or URL: nothing was opened
          try {
            const before = apply(get, requests, [self]);
            if (before && before.stop) before.stop();  // opening it again drops that request without an event
            apply(set, requests, [self, {
              method: typeof args[0] === 'string' ? args[0] : '?', url: address(args[1]),
              sync: args.length > 2 && args[2] !== undefined && !args[2], sent: false, start: 0,
            }]);
          } catch (e) {}
          return result;
        },
      });
      xhr.send = new Proxy(xhr.send, {
        apply(target, self, args) {
          let seen;
          try { seen = apply(get, requests, [self]); } catch (e) {}
          if (!seen || seen.sent) return apply(target, self, args);
          seen.sent = true;
          seen.start = now();
          const done = (kind) => {
            if (!seen.stop) return;
            seen.stop();
            const code = kind === 'load' ? apply(xhrStatus, self, []) : 0;
            report(seen, kind === 'load' ? (code ? 'status' : 'opaque') : kind, code, apply(xhrURL, self, []));
          };
          const end = (kind) => [kind, () => { try { done(kind); } catch (e) {} }];
          const ends = [end('load'), end('error'), end('timeout'), end('abort')];
          seen.stop = () => { seen.stop = null; for (let i = 0; i < 4; i++) apply(unlisten, self, ends[i]); };
          try { for (let i = 0; i < 4; i++) apply(listen, self, ends[i]); } catch (e) {}
          try {
            return apply(target, self, args);
          } catch (error) {
            // A synchronous request reports its network error by throwing, with no event.
            if (seen.sync) try { done('error'); } catch (e) {}
            else if (seen.stop) seen.stop();  // nothing was sent
            throw error;
          }
        },
      });
    })();
    """#

  /// `browser_evaluate`'s function body, run with `callAsyncJavaScript` in the page world. The
  /// agent's script is part of the body rather than passed to eval or `new Function`, which a
  /// page's CSP can forbid. As an expression it may `await` and may be a function (called); as
  /// statements it must `return` its result. Runtime errors are returned as `__walrusError` so
  /// that only a parse failure (nothing ran) makes the caller retry the other form.
  static func evaluate(_ script: String, asStatements: Bool) -> String {
    let run = asStatements
      ? "__walrusValue = await (async () => {\n" + script + "\n})();"
      : "__walrusValue = (\n" + script + "\n);"
    return "let __walrusValue;\nconst __walrusLimit = \(BrowserLimits.maxEvaluateChars);\ntry {\n" + run + "\n" + evaluateTail
  }

  private static let evaluateTail = #"""
    if (typeof __walrusValue === 'function') __walrusValue = __walrusValue();
    __walrusValue = await __walrusValue;
    } catch (e) {
      return { __walrusError: (e && e.stack ? String(e) + '\n' + e.stack : String(e)).slice(0, __walrusLimit) };
    }
    const __walrusFormat = (value) => {
      if (value === undefined) return 'undefined';
      if (typeof value === 'string') return JSON.stringify(value);
      const seen = new WeakSet();
      const describeNode = (n) => n.outerHTML ? (n.outerHTML.length > 2000 ? n.outerHTML.slice(0, 2000) + '…' : n.outerHTML) : String(n.nodeName);
      if (value instanceof Node) return describeNode(value);
      if (value instanceof Error) return value.stack || String(value);
      try {
        const out = JSON.stringify(value, (k, v) => {
          if (v instanceof Node) return describeNode(v);
          if (typeof v === 'bigint') return v.toString() + 'n';
          if (typeof v === 'function') return '[function ' + (v.name || 'anonymous') + ']';
          if (v instanceof Map) return Object.fromEntries(v);
          if (v instanceof Set) return Array.from(v);
          if (v && typeof v === 'object') { if (seen.has(v)) return '[circular]'; seen.add(v); }
          return v;
        }, 2);
        return out === undefined ? String(value) : out;
      } catch (e) {
        return String(value);
      }
    };
    // Cut here, not only in the app: a huge result would otherwise be copied out of WebKit and
    // JSON-encoded through the session host whole, just to be truncated at the end.
    const __walrusText = __walrusFormat(__walrusValue);
    return __walrusText.length > __walrusLimit
      ? __walrusText.slice(0, __walrusLimit) + '\n… (truncated; the result is ' + __walrusText.length + ' characters)'
      : __walrusText;
    """#
}
