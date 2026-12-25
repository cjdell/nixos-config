'use strict';

// Browser-side, local-only Stremio history integration. This file is loaded
// before Stremio's core worker so it can select the current Kanidm user's
// library storage without changing profile.auth or contacting Stremio's API.
(function (root, factory) {
  const api = factory();
  if (typeof module === 'object' && module.exports) module.exports = api;
  if (root && root.document && root.localStorage) {
    try {
      api.install(root);
    } catch (error) {
      console.warn('Stremio local Kanidm history could not start:', error);
    }
  }
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  const PREFIX = 'kanidm-local-history.v1';
  const OWNER_KEY = `${PREFIX}.owner`;
  const RECENT_KEY = 'library_recent';
  const LIBRARY_KEY = 'library';
  const PROFILE_KEY = 'profile';

  function parseJson(raw) {
    if (raw === null || raw === undefined) return null;
    try {
      return JSON.parse(raw);
    } catch {
      return null;
    }
  }

  function validUser(user) {
    return user && typeof user.id === 'string' && user.id.length > 0;
  }

  function stateKey(userId) {
    return `${PREFIX}.${encodeURIComponent(userId)}`;
  }

  function readState(storage, userId) {
    const state = parseJson(storage.getItem(stateKey(userId)));
    if (!state || state.version !== 1 || state.owner !== userId) return null;
    if (state.recent !== null && typeof state.recent !== 'string') return null;
    if (state.library !== null && typeof state.library !== 'string') return null;
    return state;
  }

  function writeState(storage, userId, recent, library) {
    storage.setItem(stateKey(userId), JSON.stringify({
      version: 1,
      owner: userId,
      recent: recent === undefined ? null : recent,
      library: library === undefined ? null : library,
    }));
  }

  function capture(storage) {
    return {
      recent: storage.getItem(RECENT_KEY),
      library: storage.getItem(LIBRARY_KEY),
    };
  }

  function clearStandard(storage) {
    storage.removeItem(RECENT_KEY);
    storage.removeItem(LIBRARY_KEY);
  }

  function restore(storage, state) {
    for (const [key, value] of [
      [RECENT_KEY, state.recent],
      [LIBRARY_KEY, state.library],
    ]) {
      if (value === null || value === undefined) storage.removeItem(key);
      else storage.setItem(key, value);
    }
  }

  // Select storage before Stremio's worker reads it. Existing guest data is
  // adopted by the first Kanidm user; subsequent users get independent buckets.
  function initialize(storage, user) {
    if (!validUser(user)) throw new Error('A Kanidm user id is required');
    const userId = user.id;
    const currentOwner = storage.getItem(OWNER_KEY);
    const current = capture(storage);
    const saved = readState(storage, userId);

    if (!currentOwner) {
      if (saved) {
        restore(storage, saved);
      } else if (current.recent !== null || current.library !== null) {
        writeState(storage, userId, current.recent, current.library);
      } else {
        writeState(storage, userId, null, null);
      }
      storage.setItem(OWNER_KEY, userId);
      return;
    }

    if (currentOwner !== userId) {
      // The standard keys still belong to the previous owner. Preserve them
      // before restoring the new user's bucket.
      writeState(storage, currentOwner, current.recent, current.library);
      if (saved) restore(storage, saved);
      else clearStandard(storage);
      storage.setItem(OWNER_KEY, userId);
      const selected = capture(storage);
      writeState(storage, userId, selected.recent, selected.library);
      return;
    }

    // Normal reload with the same owner: Stremio's current keys are newest.
    writeState(storage, userId, current.recent, current.library);
  }

  function createManager(storage, user) {
    initialize(storage, user);
    let last = capture(storage);
    let active = true;

    return {
      sync() {
        if (!active || storage.getItem(OWNER_KEY) !== user.id) return;
        const current = capture(storage);
        if (current.recent !== last.recent || current.library !== last.library) {
          writeState(storage, user.id, current.recent, current.library);
          last = current;
        }
      },
      stop() {
        active = false;
      },
    };
  }

  function readProfile(storage) {
    return parseJson(storage.getItem(PROFILE_KEY));
  }

  function hasNativeAuth(storage) {
    const profile = readProfile(storage);
    return Boolean(profile && profile.auth);
  }

  function bucketItems(raw) {
    const bucket = parseJson(raw);
    if (!bucket || !bucket.items || typeof bucket.items !== 'object') return [];
    return Object.values(bucket.items).filter((item) => item && typeof item._id === 'string');
  }

  function readHistory(storage, user) {
    const state = readState(storage, user.id);
    if (!state) return [];
    const items = new Map();
    for (const raw of [state.library, state.recent]) {
      for (const item of bucketItems(raw)) {
        const previous = items.get(item._id);
        const itemTime = Date.parse(item._mtime) || 0;
        const previousTime = previous ? Date.parse(previous._mtime) || 0 : -1;
        if (!previous || itemTime >= previousTime) items.set(item._id, item);
      }
    }
    return Array.from(items.values()).sort((a, b) => {
      return (Date.parse(b._mtime) || 0) - (Date.parse(a._mtime) || 0);
    });
  }

  function progress(item) {
    const state = item.state || {};
    const offset = Number(state.timeOffset) || 0;
    const duration = Number(state.duration) || 0;
    if (offset <= 0 || duration <= 0) return 0;
    return Math.min(100, Math.round((offset / duration) * 100));
  }

  function isContinueWatching(item) {
    const state = item.state || {};
    return (!item.removed || item.temp) && (Number(state.timeOffset) || 0) > 0;
  }

  function isWatched(item) {
    const state = item.state || {};
    return (Number(state.timesWatched) || 0) > 0 || (Number(state.flaggedWatched) || 0) > 0;
  }

  function updateIdentity(window, user) {
    if (hasNativeAuth(window.localStorage)) return;
    const document = window.document;
    const root = document.body || document.documentElement;
    if (!root) return;
    const walker = document.createTreeWalker(root, window.NodeFilter.SHOW_TEXT);
    const textNodes = [];
    while (walker.nextNode()) textNodes.push(walker.currentNode);
    for (const node of textNodes) {
      if (node.nodeValue && /anonymous user/i.test(node.nodeValue)) {
        node.nodeValue = node.nodeValue.replace(/anonymous user/gi, user.name || user.id);
      }
    }
    for (const image of root.querySelectorAll('img[src*="anonymous.png"]')) {
      image.setAttribute('src', 'images/default_avatar.png');
      image.setAttribute('alt', user.name || user.id);
    }
  }

  function installIdentityObserver(window, user) {
    const document = window.document;
    let updating = false;
    const update = () => {
      if (updating) return;
      updating = true;
      try {
        updateIdentity(window, user);
      } finally {
        updating = false;
      }
    };
    const observer = new window.MutationObserver(update);
    observer.observe(document.documentElement, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ['src'],
    });
    update();
  }

  function installHistoryUI(window, user, manager) {
    const document = window.document;
    let button = null;
    let overlay = null;

    function render() {
      if (!overlay || overlay.style.display !== 'flex') return;
      // Pick up Stremio's latest localStorage writes before rendering. The
      // closed overlay is not rebuilt on every timer tick.
      manager.sync();
      const list = overlay.querySelector('.kh-list');
      list.replaceChildren();
      const items = readHistory(window.localStorage, user);
      if (items.length === 0) {
        const empty = document.createElement('p');
        empty.className = 'kh-empty';
        empty.textContent = 'No local watch history for this Kanidm user yet.';
        list.appendChild(empty);
        return;
      }
      for (const item of items) {
        const row = document.createElement('a');
        row.className = 'kh-item';
        const type = item.type || 'movie';
        row.href = `#/metadetails/${encodeURIComponent(type)}/${encodeURIComponent(item._id)}`;
        const title = document.createElement('span');
        title.className = 'kh-title';
        title.textContent = item.name || item._id;
        const meta = document.createElement('span');
        meta.className = 'kh-meta';
        const labels = [];
        if (isContinueWatching(item)) labels.push(`continue · ${progress(item)}%`);
        if (isWatched(item)) labels.push('watched');
        if (item.removed && !item.temp) labels.push('removed');
        const date = item._mtime ? new Date(item._mtime).toLocaleString() : '';
        meta.textContent = [type, ...labels, date].filter(Boolean).join(' · ');
        row.append(title, meta);
        list.appendChild(row);
      }
    }

    function close() {
      if (overlay) overlay.style.display = 'none';
    }

    function open() {
      ensure();
      if (!overlay) return;
      overlay.style.display = 'flex';
      render();
      const closeButton = overlay.querySelector('.kh-close');
      if (closeButton) closeButton.focus();
    }

    function ensure() {
      if (!document.body) return;
      if (!document.getElementById('kanidm-local-history-style')) {
        const style = document.createElement('style');
        style.id = 'kanidm-local-history-style';
        style.textContent = `
          #kanidm-local-history-button{position:fixed;right:16px;bottom:16px;z-index:2147483000;
            border:1px solid #777; border-radius:8px; padding:8px 12px; cursor:pointer;
            background:#292643; color:#fff; font:13px sans-serif; box-shadow:0 2px 12px #0008}
          #kanidm-local-history-overlay{position:fixed;inset:0;z-index:2147483001;display:none;
            align-items:center;justify-content:center;background:#000a;padding:16px}
          #kanidm-local-history-overlay .kh-panel{width:min(720px,100%);max-height:80vh;overflow:auto;
            background:#292643;color:#fff;border:1px solid #777;border-radius:12px;padding:16px;
            font:14px sans-serif;box-shadow:0 8px 40px #000}
          #kanidm-local-history-overlay .kh-header{display:flex;align-items:center;justify-content:space-between;gap:12px}
          #kanidm-local-history-overlay .kh-close{border:1px solid #777;border-radius:6px;background:#383454;color:#fff;padding:6px 10px;cursor:pointer}
          #kanidm-local-history-overlay .kh-note{color:#bbb}
          #kanidm-local-history-overlay .kh-list{display:grid;gap:8px;margin-top:12px}
          #kanidm-local-history-overlay .kh-item{display:grid;gap:3px;color:#fff;text-decoration:none;
            background:#383454;border-radius:8px;padding:10px}
          #kanidm-local-history-overlay .kh-title{font-weight:600}
          #kanidm-local-history-overlay .kh-meta{color:#bbb;font-size:12px}
          #kanidm-local-history-overlay .kh-empty{color:#bbb}
        `;
        document.head.appendChild(style);
      }
      if (!button) {
        button = document.createElement('button');
        button.id = 'kanidm-local-history-button';
        button.type = 'button';
        button.textContent = `Local history · ${user.name || user.id}`;
        button.addEventListener('click', open);
        document.body.appendChild(button);
      }
      if (!overlay) {
        overlay = document.createElement('div');
        overlay.id = 'kanidm-local-history-overlay';
        overlay.innerHTML = `
          <div class="kh-panel" role="dialog" aria-modal="true" aria-label="Local watch history">
            <div class="kh-header"><strong></strong><button class="kh-close" type="button">Close</button></div>
            <p class="kh-note">Local only for this Kanidm user. No Stremio cloud account is used.</p>
            <div class="kh-list"></div>
          </div>`;
        overlay.querySelector('strong').textContent = `Local history · ${user.name || user.id}`;
        overlay.querySelector('.kh-close').addEventListener('click', close);
        overlay.addEventListener('click', (event) => {
          if (event.target === overlay) close();
        });
        overlay.addEventListener('keydown', (event) => {
          if (event.key === 'Escape') close();
        });
        document.body.appendChild(overlay);
      }
    }

    const observer = new window.MutationObserver(ensure);
    observer.observe(document.documentElement, { childList: true, subtree: true });
    ensure();
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', ensure, { once: true });
    }
    return { render, open, close, ensure };
  }

  function install(window) {
    const user = window.__kanidmUser;
    if (!validUser(user) || hasNativeAuth(window.localStorage)) return;
    const storage = window.localStorage;
    const manager = createManager(storage, user);
    installIdentityObserver(window, user);
    const ui = installHistoryUI(window, user, manager);

    const tick = () => {
      if (hasNativeAuth(storage)) {
        manager.stop();
        if (ui && ui.ensure) {
          const button = window.document.getElementById('kanidm-local-history-button');
          if (button) button.style.display = 'none';
        }
        return;
      }
      manager.sync();
      ui.render();
    };

    const interval = window.setInterval(tick, 1000);
    const shutdown = () => {
      manager.sync();
      window.clearInterval(interval);
    };
    window.addEventListener('pagehide', shutdown);
    window.addEventListener('beforeunload', shutdown);
    window.addEventListener('DOMContentLoaded', tick, { once: true });
    window.__kanidmLocalHistory = {
      user,
      open: ui.open,
      refresh: ui.render,
      read: () => readHistory(storage, user),
    };
    tick();
  }

  return {
    initialize,
    createManager,
    readHistory,
    readState,
    writeState,
    progress,
    isContinueWatching,
    isWatched,
    hasNativeAuth,
    install,
    constants: { OWNER_KEY, RECENT_KEY, LIBRARY_KEY, PROFILE_KEY, PREFIX },
  };
});
