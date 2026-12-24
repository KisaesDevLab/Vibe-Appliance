// admin-chat.js — the support chat drawer on the admin page.
//
// Server text, Claude's included, is placed with textContent or
// SafeMarkdown, never innerHTML. The server owns the conversation; this
// page keeps only its id, so a reload picks the chat up again.
(function () {
  'use strict';

  const { renderMarkdownSafe } = window.SafeMarkdown;
  const API = '/api/v1/admin/chat';
  const STORE = 'vibe-admin-chat';

  function el(tag, props, children) {
    const n = document.createElement(tag);
    for (const [k, v] of Object.entries(props || {})) {
      if (k === 'onclick') n.addEventListener('click', v);
      else if (k in n) n[k] = v;
      else n.setAttribute(k, v);
    }
    for (const c of children || []) n.append(c);
    return n;
  }

  let chatId = null;
  let busy = false;
  let timer = null;
  let shown = 0;      // items already on screen
  let sharedSeen = '';
  try { chatId = sessionStorage.getItem(STORE); } catch { /* private mode */ }

  const $items  = el('div', { className: 'chat__items', role: 'log', 'aria-live': 'polite' });
  const $status = el('p', { className: 'chat__status', role: 'status' });
  const $input  = el('textarea', { placeholder: 'e.g. Why won’t MyBooks start?', maxLength: 8000, 'aria-label': 'Your question' });
  const $send   = el('button', { className: 'btn', type: 'submit', textContent: 'Ask' });
  const $stop   = el('button', { className: 'btn btn--ghost', type: 'button', textContent: 'Stop', hidden: true, onclick: stop });
  const $form   = el('form', { className: 'chat__form' }, [
    $input,
    el('div', { className: 'cta-row' }, [$send, $stop]),
    el('p', { className: 'chat__note', textContent: 'The chat can look at this appliance but cannot change it. Its answers can be wrong: read a command before you run it. Don’t paste passwords.' }),
  ]);
  const $drawer = el('aside', { className: 'chat', hidden: true, 'aria-label': 'Support chat' }, [
    el('div', { className: 'chat__head' }, [
      el('h2', { textContent: 'Support chat' }),
      el('button', { className: 'btn btn--ghost', type: 'button', textContent: 'New chat', onclick: newChat }),
      el('button', { className: 'btn btn--ghost', type: 'button', textContent: 'Close', onclick: close }),
    ]),
    $items, $status, $form,
  ]);
  const $open = el('button', { className: 'btn chat-open', type: 'button', textContent: 'Support chat', onclick: open });
  document.body.append($open, $drawer);

  async function call(method, path, body) {
    try {
      const r = await fetch(API + path, {
        method, credentials: 'same-origin',
        headers: body ? { 'content-type': 'application/json' } : {},
        body: body ? JSON.stringify(body) : undefined,
      });
      if (r.status === 401) return { ok: false, code: 'session', message: 'Your sign-in has expired.', hint: 'Refresh the page to sign in again.' };
      if (r.status === 429) return { ok: false, code: 'busy', message: 'Too many questions in one minute.', hint: 'Wait a minute, then try again.' };
      return await r.json();
    } catch {
      return { ok: false, code: 'console-down', message: 'The console is not answering.', hint: 'It may be restarting. Wait a minute, then refresh. If it stays down, from a terminal: sudo docker logs vibe-console --tail 40' };
    }
  }

  function setChat(id) {
    chatId = id;
    try { if (id) sessionStorage.setItem(STORE, id); else sessionStorage.removeItem(STORE); } catch { /* private mode */ }
  }
  function setBusy(v, step) {
    busy = v;
    $send.disabled = v;
    $stop.hidden = !v;
    $status.replaceChildren();
    if (v) $status.append(el('span', { className: 'claude-spinner' }), step || 'Thinking…');
  }

  function errorCard(e) {
    const card = el('div', { className: 'chat__card chat__card--error' }, [el('p', { textContent: e.message || 'Something went wrong.' })]);
    if (e.hint) card.append(el('p', { className: 'muted', textContent: e.hint }));
    if (e.code === 'no-api-key' || e.code === 'key-rejected' || e.code === 'model-not-found') {
      card.append(el('a', { className: 'btn btn--ghost', href: '/admin/settings', textContent: 'Open Configuration' }));
    }
    return card;
  }

  function withheldCard(i) {
    const lines = `${i.count} line${i.count === 1 ? '' : 's'} of command or app output in ${i.log}`;
    if (i.shared) return el('div', { className: 'chat__card' }, [`You sent ${lines}.`]);
    const panel = el('div', { hidden: true }, [
      el('pre', { textContent: i.text }),
      el('p', { textContent: 'This is exactly what would be sent. Passwords and keys have been removed. Check it for client names or figures first.' }),
      el('button', { className: 'btn', type: 'button', textContent: 'Send these lines to Claude', onclick: () => submit(`/${chatId}/share`, { digest: i.digest }) }),
    ]);
    const toggle = el('button', { className: 'btn btn--ghost', type: 'button', textContent: 'Review held-back lines', onclick: () => {
      panel.hidden = !panel.hidden;
      toggle.textContent = panel.hidden ? 'Review held-back lines' : 'Hide held-back lines';
    } });
    return el('div', { className: 'chat__card' }, [
      el('p', { textContent: `${lines} were not sent, because they may contain client data.` }), toggle, panel,
    ]);
  }

  function itemNode(i) {
    if (i.type === 'question') return el('div', { className: 'chat__question', textContent: i.text });
    if (i.type === 'answer') {
      const n = el('div', { className: 'claude-result' });
      renderMarkdownSafe(i.text, n);
      return n;
    }
    if (i.type === 'withheld') return withheldCard(i);
    if (i.type === 'usage') return el('p', { className: 'chat__usage', textContent: `${i.model} · ${i.input} tokens in (${i.cached} cached) · ${i.output} out` });
    return errorCard(i);
  }

  function welcome() {
    $items.replaceChildren(el('p', { className: 'muted', textContent:
      'Ask what is wrong or how to do something. The chat checks this appliance’s status and logs before it answers. Chats are not saved: they are lost when the console restarts.' }));
    shown = 0;
    sharedSeen = '';
  }

  function render(items) {
    // Only a withheld card ever changes after it is drawn.
    const sharedNow = items.filter((i) => i.shared).map((i) => i.digest).join();
    if (sharedNow !== sharedSeen || shown > items.length) { shown = 0; sharedSeen = sharedNow; }
    if (shown === items.length) return;
    if (shown === 0) $items.replaceChildren();
    for (const i of items.slice(shown)) $items.append(itemNode(i));
    shown = items.length;
    $items.scrollTop = $items.scrollHeight;
  }

  async function refresh() {
    clearTimeout(timer);
    if (!chatId) return;
    const id = chatId;
    const d = await call('GET', `/${id}`);
    if (id !== chatId) return; // a new chat was started meanwhile
    if (!d.ok) {
      if (d.code === 'chat-lost') { setChat(null); setBusy(false); $items.append(errorCard(d)); shown = 0; return; }
      // The console may be restarting; keep asking while an answer is due.
      if (busy) { setBusy(true, d.message); timer = setTimeout(refresh, 5000); } else $items.append(errorCard(d));
      return;
    }
    render(d.items);
    setBusy(d.busy, d.step);
    if (d.busy) timer = setTimeout(refresh, 1000);
  }

  async function submit(path, body) {
    if (busy) return false;
    setBusy(true);
    const d = await call('POST', path, body);
    if (!d.ok) {
      setBusy(false);
      if (d.code === 'chat-lost') setChat(null);
      $items.append(errorCard(d));
      $items.scrollTop = $items.scrollHeight;
      return false;
    }
    setChat(d.chat);
    await refresh();
    return true;
  }

  $form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const message = $input.value.trim();
    if (!message) return;
    if (await submit('', { message, chat: chatId })) $input.value = '';
  });
  $input.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); $form.requestSubmit(); }
  });

  async function stop() { if (chatId) { await call('POST', `/${chatId}/stop`); refresh(); } }

  function newChat() {
    clearTimeout(timer);
    if (chatId) call('DELETE', `/${chatId}`);
    setChat(null);
    setBusy(false);
    open();
  }
  function close() { $drawer.hidden = true; $open.hidden = false; $open.focus(); }

  async function open() {
    $drawer.hidden = false;
    $open.hidden = true;
    welcome();
    $form.hidden = true;
    const s = await call('GET', '');
    if (!s.ok) { $items.append(errorCard(s)); return; }
    if (!s.configured) {
      $items.append(errorCard({ code: 'no-api-key', message: 'The chat needs an Anthropic API key.', hint: 'Open Configuration → AI, paste a key, press Save, then Test connection. Without one, use Run doctor on this page.' }));
      return;
    }
    if (!s.notice_accepted) { $items.append(notice()); return; }
    $form.hidden = false;
    $input.focus();
    if (chatId) refresh();
  }

  function notice() {
    return el('div', { className: 'chat__card' }, [
      el('p', { textContent: 'Before you start: the chat sends your questions, this appliance’s status and its log entries to Anthropic, using your firm’s API key. Your firm pays for that use.' }),
      el('p', { textContent: 'That can include host names, IP addresses, app names and error messages. Passwords and keys are removed first. Output from your apps, which may contain client data, is sent only if you review it and choose to.' }),
      el('button', { className: 'btn', type: 'button', textContent: 'I understand, start', onclick: async () => {
        const d = await call('POST', '/accept-notice');
        if (d.ok) open(); else $items.append(errorCard(d));
      } }),
    ]);
  }

  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$drawer.hidden) close(); });
})();
