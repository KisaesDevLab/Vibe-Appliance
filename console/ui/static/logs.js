// console/ui/static/logs.js
//
// Admin → Logs page. Three jobs:
//   1. List the appliance's whitelisted log files (GET /api/v1/logs).
//   2. Tail the chosen one (GET /api/v1/logs/:name?lines=N).
//   3. Optionally send the tail + a tiny operator context to Claude
//      via POST /api/v1/admin/analyze-log and render the response.
//
// Claude's response is rendered through a hand-rolled SAFE markdown
// renderer that handles ONLY paragraphs, bold, inline code, and
// fenced code blocks. We never set .innerHTML from Claude output —
// every node is built via createElement + textContent. Any other
// markdown construct degrades to plaintext on purpose.

'use strict';

(() => {
  // -------- DOM refs ---------------------------------------------------
  const $error      = document.getElementById('error');
  const $picker     = document.getElementById('log-picker');
  const $lines      = document.getElementById('log-lines');
  const $refresh    = document.getElementById('log-refresh');
  const $copy       = document.getElementById('log-copy');
  const $tail       = document.getElementById('log-tail');
  const $askBtn     = document.getElementById('claude-ask');
  const $askStatus  = document.getElementById('claude-status');
  const $result     = document.getElementById('claude-result');
  const $disclaimer = document.getElementById('claude-disclaimer');
  const $what       = document.getElementById('claude-what');
  const $slug       = document.getElementById('claude-slug');

  // Current loaded tail (string). Used by Copy and by Ask Claude.
  let currentTail = '';

  // -------- Error banner -----------------------------------------------
  function showError(msg) {
    if (!msg) {
      $error.hidden = true;
      $error.textContent = '';
      return;
    }
    $error.hidden = false;
    $error.textContent = msg;
  }

  // Build a user-friendly Error from a non-OK fetch response. 401 means
  // the basic-auth credentials cached by the browser are no longer valid
  // — show the actionable next step ("refresh"), since fetch() can't
  // re-trigger the browser's WWW-Authenticate prompt by itself.
  function _httpError(r) {
    if (r.status === 401) {
      return new Error('Session expired — refresh the page to sign in again.');
    }
    return new Error('HTTP ' + r.status);
  }

  // -------- Log list + tail -------------------------------------------
  async function loadLogList() {
    showError('');
    try {
      const r = await fetch('/api/v1/logs', { credentials: 'same-origin' });
      if (!r.ok) throw _httpError(r);
      const data = await r.json();
      const items = (data && data.logs) || [];
      $picker.innerHTML = '';
      $picker.removeAttribute('aria-busy');
      if (items.length === 0) {
        const opt = document.createElement('option');
        opt.value = '';
        opt.textContent = '(no logs yet)';
        $picker.appendChild(opt);
        return;
      }
      const placeholder = document.createElement('option');
      placeholder.value = '';
      placeholder.textContent = 'Pick a log…';
      $picker.appendChild(placeholder);
      for (const it of items) {
        const opt = document.createElement('option');
        opt.value = it.name;
        const kb = it.size_bytes ? Math.max(1, Math.round(it.size_bytes / 1024)) : 0;
        opt.textContent = `${it.name} (${kb} KB)`;
        $picker.appendChild(opt);
      }
    } catch (err) {
      showError('Could not list logs: ' + (err.message || err));
    }
  }

  // Populate the "Related app" picker from the live manifest registry
  // rather than a hardcoded <option> list. The markup used to carry the
  // list inline, which drifted the moment the app roster changed — it
  // still offered vibe-glm-ocr after that app was removed and never
  // gained vibe-1099. /api/v1/apps is admin-authenticated (same session
  // as this page) and returns one entry per loaded manifest.
  //
  // Failure is non-fatal: the picker just stays at "(none)", which is
  // already an accepted value — the app slug is optional context for
  // the analyze-log call, not a required field.
  async function loadAppSlugs() {
    try {
      const r = await fetch('/api/v1/apps', { credentials: 'same-origin' });
      if (!r.ok) return;
      const data = await r.json();
      const apps = (data && data.apps) || [];
      for (const a of apps) {
        if (!a || !a.slug) continue;
        const opt = document.createElement('option');
        opt.value = a.slug;
        // Show the human name alongside the slug — the operator picked
        // this page from an error message that names one or the other.
        opt.textContent = a.displayName ? `${a.slug} — ${a.displayName}` : a.slug;
        $slug.appendChild(opt);
      }
    } catch { /* leave the picker at "(none)" */ }
  }

  async function loadTail() {
    const name = $picker.value;
    if (!name) {
      currentTail = '';
      $tail.textContent = 'Pick a log to view its tail.';
      $tail.classList.add('logs-tail--empty');
      $copy.disabled = true;
      $askBtn.disabled = true;
      return;
    }
    showError('');
    $tail.textContent = 'loading…';
    $tail.classList.remove('logs-tail--empty');
    try {
      const lines = $lines.value || '300';
      // No ".log" in the URL: filters in front of the site often block it.
      const r = await fetch(`/api/v1/logs/${encodeURIComponent(name.replace('.log', ''))}?lines=${encodeURIComponent(lines)}`,
                            { credentials: 'same-origin' });
      if (r.status === 403) {
        throw new Error('HTTP 403 — the request was refused before it reached the console. '
          + 'Likely cause: a security rule in front of this site (Cloudflare or another proxy). '
          + `Read the log on the server: sudo tail -n ${lines} /opt/vibe/logs/${name}. `
          + 'To fix it: in Cloudflare, open Security → Events, find the blocked request, and add an exception for that rule.');
      }
      if (!r.ok) throw _httpError(r);
      const text = await r.text();
      currentTail = text;
      if (!text.trim()) {
        $tail.textContent = '(this log is empty)';
        $tail.classList.add('logs-tail--empty');
        $copy.disabled = true;
        $askBtn.disabled = true;
      } else {
        $tail.textContent = text;
        $copy.disabled = false;
        $askBtn.disabled = false;
      }
    } catch (err) {
      $tail.textContent = '';
      $tail.classList.add('logs-tail--empty');
      currentTail = '';
      $copy.disabled = true;
      $askBtn.disabled = true;
      showError('Could not load tail: ' + (err.message || err));
    }
  }

  const { copyText, renderMarkdownSafe } = window.SafeMarkdown;

  // -------- Ask Claude -------------------------------------------------
  // shareDigest: set only by the "Send these lines too" button. It names the
  // exact held-back text the admin just read (see console/lib/redact.js).
  async function askClaude(shareDigest) {
    if (!currentTail) return;
    showError('');
    $askBtn.disabled = true;
    $askStatus.innerHTML = '';
    const spinner = document.createElement('span');
    spinner.className = 'claude-spinner';
    $askStatus.appendChild(spinner);
    $askStatus.appendChild(document.createTextNode('Analyzing… (up to ~30s)'));
    $result.replaceChildren();
    $disclaimer.hidden = true;

    const body = {
      log:   $picker.value,
      lines: parseInt($lines.value, 10) || 300,
    };
    const ctx = {};
    const what = ($what.value || '').trim();
    if (what)         ctx.what_i_was_doing = what;
    if ($slug.value)  ctx.slug = $slug.value;
    if (Object.keys(ctx).length > 0) body.context = ctx;
    if (shareDigest) body.share_withheld = shareDigest;

    let data = null;
    try {
      const r = await fetch('/api/v1/admin/analyze-log', {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(body),
      });
      data = await r.json().catch(() => ({
        ok: false,
        message: `The appliance gave no usable answer (HTTP ${r.status}).`,
        hint: 'A proxy in front of the admin page may have stopped waiting. Try again with fewer lines.',
      }));
    } catch (err) {
      data = { ok: false, code: 'network-down',
               message: 'Network error contacting the appliance: ' + (err.message || err),
               hint: 'Check that the console container is healthy.' };
    }

    $askBtn.disabled = false;
    $askStatus.replaceChildren();

    if (!data || !data.ok) {
      renderClaudeError(data || {});
      return;
    }
    renderClaudeSuccess(data);
  }

  function renderClaudeError(data) {
    const wrap = document.createElement('div');
    wrap.className = 'error-banner';
    const msg = document.createElement('p');
    msg.style.margin = '0 0 0.5rem';
    msg.textContent = data.message || 'Something went wrong.';
    wrap.appendChild(msg);
    if (data.hint) {
      const hint = document.createElement('p');
      hint.style.margin = '0';
      hint.style.fontSize = '0.9em';
      hint.textContent = data.hint;
      wrap.appendChild(hint);
    }
    $result.replaceChildren(wrap);
    appendWithheld(data.withheld);
  }

  // Lines that were not sent because the appliance did not write them
  // itself. Shown with secrets already removed; nothing goes out until the
  // admin has opened the text and pressed the button under it.
  function appendWithheld(withheld) {
    if (!withheld || !withheld.count) return;
    const wrap = document.createElement('div');
    wrap.className = 'claude-withheld';

    const note = document.createElement('p');
    note.textContent = `${withheld.count} line${withheld.count === 1 ? '' : 's'} of command or app output ` +
      'were not sent, because they may contain client data.';
    wrap.appendChild(note);

    const review = document.createElement('button');
    review.className = 'btn btn--ghost';
    review.textContent = 'Review held-back lines';
    wrap.appendChild(review);

    const panel = document.createElement('div');
    panel.hidden = true;
    const pre = document.createElement('pre');
    pre.className = 'logs-tail';
    pre.textContent = withheld.text;
    panel.appendChild(pre);
    const warn = document.createElement('p');
    warn.textContent = 'This is exactly what would be sent. Passwords and keys have been removed. ' +
      'Check it for client names or figures first.';
    panel.appendChild(warn);
    const send = document.createElement('button');
    send.className = 'btn';
    send.textContent = 'Send these lines too';
    send.addEventListener('click', () => askClaude(withheld.digest));
    panel.appendChild(send);
    wrap.appendChild(panel);

    review.addEventListener('click', () => {
      panel.hidden = !panel.hidden;
      review.textContent = panel.hidden ? 'Review held-back lines' : 'Hide held-back lines';
    });
    $result.appendChild(wrap);
  }

  function renderClaudeSuccess(data) {
    const wrap = document.createElement('div');
    wrap.className = 'claude-result';

    const heading = document.createElement('h3');
    heading.textContent = `Claude's suggestion`;
    wrap.appendChild(heading);

    renderMarkdownSafe(data.analysis || '', wrap);

    if (data.truncated) {
      const cut = document.createElement('p');
      cut.className = 'claude-meta';
      cut.textContent = 'This answer was cut off because it ran out of room. Try again with fewer lines.';
      wrap.appendChild(cut);
    }

    const meta = document.createElement('p');
    meta.className = 'claude-meta';
    const usage = data.usage || {};
    const cached = usage.cache_read_input_tokens || 0;
    const inTok  = usage.input_tokens || 0;
    const outTok = usage.output_tokens || 0;
    meta.textContent = `model=${data.model || '?'} · ${data.lines_sent} lines · ${data.duration_ms}ms · in=${inTok} (cached=${cached}) out=${outTok}`;
    wrap.appendChild(meta);

    $result.replaceChildren(wrap);
    appendWithheld(data.withheld);
    $disclaimer.hidden = false;
  }

  // -------- Wire up ----------------------------------------------------
  $picker.addEventListener('change', loadTail);
  $lines.addEventListener('change', () => { if ($picker.value) loadTail(); });
  $refresh.addEventListener('click', () => {
    if ($picker.value) {
      loadTail();
    } else {
      loadLogList();
    }
  });
  $copy.addEventListener('click', async () => {
    const ok = await copyText(currentTail);
    $copy.textContent = ok ? 'Copied' : 'Copy failed';
    setTimeout(() => { $copy.textContent = 'Copy'; }, 1500);
  });
  $askBtn.addEventListener('click', () => askClaude());

  loadLogList();
  loadAppSlugs();
})();
