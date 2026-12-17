// safe-markdown.js — renders Claude's replies without ever touching innerHTML.
// Shared by the Logs page (logs.js) and the support chat (admin-chat.js).
(function () {
  'use strict';

  // -------- Copy-to-clipboard ------------------------------------------
  // Falls through to a hidden textarea + execCommand for older browsers
  // and for plain-HTTP LAN-mode contexts where navigator.clipboard is
  // gated. Mirrors admin.html's copyLog logic.
  async function copyText(text) {
    try {
      if (navigator.clipboard && window.isSecureContext) {
        await navigator.clipboard.writeText(text);
        return true;
      }
    } catch { /* fall through */ }
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.left = '-9999px';
      document.body.appendChild(ta);
      ta.focus();
      ta.select();
      const ok = document.execCommand('copy');
      ta.remove();
      return !!ok;
    } catch { return false; }
  }

  // -------- Safe markdown renderer -------------------------------------
  // Handles ONLY: paragraphs (blank-line separated), fenced code blocks
  // (```lang ... ```), inline code (`x`), and **bold**. Everything else
  // is left as plaintext. Output is built via createElement +
  // textContent — never innerHTML — so model output cannot inject HTML.
  function renderMarkdownSafe(md, container) {
    container.replaceChildren(); // clear

    // Split into fenced-code-block boundaries. We do this with a state
    // machine over lines so we don't have to regex-balance ``` on a
    // single line.
    const lines = String(md).split('\n');
    let i = 0;
    let paraBuf = [];

    function flushParagraph() {
      if (paraBuf.length === 0) return;
      const text = paraBuf.join('\n').trim();
      paraBuf = [];
      if (!text) return;
      // Split into <p> per blank-line block. We've already split the
      // outer document on fences, so within paraBuf any \n\n is a
      // paragraph break.
      for (const block of text.split(/\n\s*\n/)) {
        const p = document.createElement('p');
        appendInline(block, p);
        container.appendChild(p);
      }
    }

    while (i < lines.length) {
      const line = lines[i];
      // Detect fence start: ``` optionally followed by a language tag.
      const fenceMatch = /^```([\w+-]*)\s*$/.exec(line);
      if (fenceMatch) {
        flushParagraph();
        const lang = fenceMatch[1] || '';
        i += 1;
        const codeLines = [];
        while (i < lines.length) {
          if (/^```\s*$/.test(lines[i])) { i += 1; break; }
          codeLines.push(lines[i]);
          i += 1;
        }
        appendCodeBlock(codeLines.join('\n'), lang, container);
        continue;
      }
      paraBuf.push(line);
      i += 1;
    }
    flushParagraph();
  }

  // Inline pass: handle **bold** and `code` inside a paragraph block.
  // Tokenize linearly so we never feed model text to innerHTML.
  function appendInline(text, parent) {
    // Walk the string and emit text nodes / <strong> / <code> as we go.
    let pos = 0;
    while (pos < text.length) {
      // Find the nearest of: **, `
      const boldStart = text.indexOf('**', pos);
      const codeStart = text.indexOf('`',  pos);
      let next = -1;
      let kind = null;
      if (boldStart >= 0 && (codeStart < 0 || boldStart < codeStart)) {
        next = boldStart; kind = 'bold';
      } else if (codeStart >= 0) {
        next = codeStart; kind = 'code';
      }
      if (next < 0) {
        parent.appendChild(document.createTextNode(text.slice(pos)));
        return;
      }
      // Plaintext up to the marker.
      if (next > pos) {
        parent.appendChild(document.createTextNode(text.slice(pos, next)));
      }
      if (kind === 'bold') {
        const closeAt = text.indexOf('**', next + 2);
        if (closeAt < 0) {
          // Unmatched **. Emit literally.
          parent.appendChild(document.createTextNode(text.slice(next)));
          return;
        }
        const strong = document.createElement('strong');
        strong.textContent = text.slice(next + 2, closeAt);
        parent.appendChild(strong);
        pos = closeAt + 2;
      } else {
        const closeAt = text.indexOf('`', next + 1);
        if (closeAt < 0) {
          parent.appendChild(document.createTextNode(text.slice(next)));
          return;
        }
        const code = document.createElement('code');
        code.textContent = text.slice(next + 1, closeAt);
        parent.appendChild(code);
        pos = closeAt + 1;
      }
    }
  }

  function appendCodeBlock(code, lang, parent) {
    const pre = document.createElement('pre');
    pre.className = 'code-block';
    if (lang) pre.dataset.lang = lang;

    const copyBtn = document.createElement('button');
    copyBtn.type = 'button';
    copyBtn.className = 'copy-btn';
    copyBtn.textContent = 'Copy';
    copyBtn.addEventListener('click', async () => {
      const ok = await copyText(code);
      copyBtn.textContent = ok ? 'Copied' : 'Copy failed';
      setTimeout(() => { copyBtn.textContent = 'Copy'; }, 1500);
    });
    pre.appendChild(copyBtn);

    const codeEl = document.createElement('code');
    codeEl.textContent = code;
    pre.appendChild(codeEl);

    parent.appendChild(pre);
  }

  window.SafeMarkdown = { copyText, renderMarkdownSafe };
})();
