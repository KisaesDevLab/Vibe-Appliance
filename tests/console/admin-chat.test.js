// tests/console/admin-chat.test.js — the support chat's loop, limits and
// what it lets out of the box. Claude is a script of canned replies; every
// request body is recorded.

const test   = require('node:test');
const assert = require('node:assert/strict');
const fs     = require('node:fs');
const path   = require('node:path');

const { createAdminChat, buildSystemPrompt } = require('../../console/lib/admin-chat');
const { createChatTools } = require('../../console/lib/admin-chat-tools');
const { createChatActions } = require('../../console/lib/admin-chat-actions');
const { redactText } = require('../../console/lib/redact');

const SECRET = 'planted-secret-value';
const own = (msg) => `{"ts":"2026-12-16T10:00:00Z","phase":"enable-app","level":"error","msg":${JSON.stringify(msg)}}`;
const LOG = [own(`using ${SECRET}`), 'vibe-tb | client Jane Roe', '{"level":30,"msg":"client Jane Roe"}', own('health check timeout')].join('\n');

const say  = (text, extra = {}) => ({ stop_reason: 'end_turn', content: [{ type: 'text', text }], usage: { input_tokens: 10, output_tokens: 5 }, ...extra });
const use  = (...calls) => ({ stop_reason: 'tool_use', usage: { input_tokens: 10, output_tokens: 5 },
  content: [{ type: 'thinking', thinking: '', signature: 'sig—é' }, ...calls.map(([name, input], i) => ({ type: 'tool_use', id: `t${i}`, name, input: input || {} }))] });

function harness(script, { limits, config = {}, secrets, sources = {}, box = { config: {}, apps: {} }, busy = () => false, manifests = {} } = {}) {
  const sent = []; const audits = [];
  const tools = createChatTools({
    manifests: { 'vibe-tb': { slug: 'vibe-tb', displayName: 'Trial Balance', description: 'TB.' }, 'new-app': { slug: 'new-app', displayName: 'Brand New', description: 'Fixture.' } },
    readState: () => ({ apps: { 'vibe-tb': { enabled: true, status: 'failed', error: `bad ${SECRET}` } } }),
    collectStatus: async () => ({ containers: [], state: { config: { mode: 'lan', email: 'owner@firm.test' } } }),
    selfUpdate: () => null, tunnel: () => ({ enabled: false }),
    runDoctor: async () => ({ summary: { pass: 1, warn: 0, fail: 1 }, checks: [
      { name: 'ok check', status: 'pass', message: 'fine' }, { name: 'bad check', status: 'fail', message: `db ${SECRET}`, hint: 'do x' }] }),
    logNames: new Set(['enable-app.log']), readLog: () => LOG, recentChanges: () => [],
    ...sources,
  });
  const chat = createAdminChat({
    createClient: () => ({ messages: { stream: (body, { signal }) => ({
      finalMessage: async () => {
        sent.push(structuredClone(body));
        const next = script.shift();
        if (next === 'hang') return new Promise((_r, rej) => signal.addEventListener('abort', () => rej(new Error('aborted'))));
        if (next instanceof Error) throw next;
        return next;
      } }) } }),
    getConfig: () => ({ apiKey: 'sk-ant-x', model: 'model-a', ...config }),
    actions: createChatActions({ manifests, readState: () => box, isBusy: busy, readLog: () => box.pruneLog || '' }),
    getSecretValues: secrets || (() => [SECRET]), redactText, systemPrompt: () => 'SYS', tools,
    audit: (event, d) => audits.push({ event, ...d }), log: () => {},
  }, limits);
  const ask = async (text, id) => { const r = chat.ask(text, id); if (r.ok) await chat._job(r.chat); return r; };
  return { chat, ask, sent, audits, script, box };
}
const types = (h, id) => h.chat.get(id).items.map((i) => i.code || i.type);

test('runs tools, then answers, and removes secrets and app output', async () => {
  const h = harness([use(['run_doctor'], ['read_log', { name: 'enable-app.log' }], ['list_apps']), say('It timed out.')]);
  const { chat } = await h.ask(`my password is ${SECRET}`);
  const all = JSON.stringify(h.sent);
  assert.doesNotMatch(all, /planted-secret|Jane Roe/);
  assert.match(all, /health check timeout/);
  assert.match(all, /Brand New/, 'an app from a fixture manifest appears with no code change');
  assert.deepEqual(types(h, chat), ['question', 'answer', 'withheld', 'usage']);
  const results = h.sent[1].messages[2].content;
  assert.equal(results.length, 3, 'all results go back in one message');
  assert.equal(JSON.parse(results[0].content).problems[0].name, 'bad check');
  assert.doesNotMatch(JSON.stringify(h.audits), /planted-secret/);
  assert.deepEqual(h.audits.map((a) => a.event), ['chat_question', 'chat_answer']);
});

test('history is append-only and replies go back unchanged', async () => {
  const h = harness([use(['list_apps']), say('One.'), say('Two.')]);
  const { chat } = await h.ask('q1');
  await h.ask('q2', chat);
  for (let i = 1; i < h.sent.length; i++) {
    const { messages: before, ...fixed } = h.sent[i - 1];
    const { messages: after, ...fixedAfter } = h.sent[i];
    assert.deepEqual(after.slice(0, before.length), before);
    assert.deepEqual(fixedAfter, fixed, 'model, system and tools never change');
  }
  assert.equal(h.sent[1].messages[1].content[0].signature, 'sig—é');
});

test('the request stays valid for every model on the list', async () => {
  const h = harness([say('x')]);
  await h.ask('q');
  for (const k of ['thinking', 'temperature', 'top_p', 'top_k', 'output_config', 'tool_choice', 'betas']) assert.ok(!(k in h.sent[0]), k);
});

test('held-back lines are sent only through share, once', async () => {
  const h = harness([use(['read_log', { name: 'enable-app.log' }]), say('Share?'), say('Found it.')]);
  const { chat } = await h.ask('q');
  const w = h.chat.get(chat).items.find((i) => i.type === 'withheld');
  assert.equal(w.count, 2);
  assert.match(w.text, /Jane Roe/);
  assert.equal(h.chat.share(chat, 'f'.repeat(32)).code, 'not-shareable');
  assert.equal(h.chat.share(chat, w.digest).ok, true);
  await h.chat._job(chat);
  assert.match(JSON.stringify(h.sent[2]), /Jane Roe/);
  assert.equal(h.chat.share(chat, w.digest).code, 'not-shareable');
  assert.equal(h.audits.find((a) => a.event === 'chat_shared_output').lines, 2);
});

test('a share that fails can be tried again', async () => {
  const h = harness([use(['read_log', { name: 'enable-app.log' }]), say('Share?'), new Error('socket'), say('ok')]);
  const { chat } = await h.ask('q');
  const { digest } = h.chat.get(chat).items.find((i) => i.type === 'withheld');
  h.chat.share(chat, digest); await h.chat._job(chat);
  assert.equal(h.chat.share(chat, digest).ok, true);
});

test('nothing is sent when the secrets cannot be read, before or during a question', async () => {
  const none = harness([say('x')], { secrets: () => { throw new Error('EACCES'); } });
  assert.equal((await none.ask('q')).code, 'redaction-failed');
  assert.equal(none.sent.length, 0);

  let n = 0;
  const mid = harness([use(['list_apps']), say('x')], { secrets: () => { if (n++) throw new Error('EACCES'); return []; } });
  await mid.ask('q');
  assert.doesNotMatch(JSON.stringify(mid.sent[1].messages[2]), /Trial Balance/);
});

test('a tool that throws returns no detail, and bad input is refused', async () => {
  const h = harness([use(['get_status'], ['read_log', { name: '../env/shared.env' }], ['rm_rf'], ['constructor']), say('x')],
    { sources: { collectStatus: async () => { throw new Error('secret detail'); } } });
  await h.ask('q');
  const results = h.sent[1].messages[2].content;
  assert.ok(results.every((r) => r.is_error));
  assert.doesNotMatch(JSON.stringify(results), /secret detail/);
});

test('tool results leave out settings that are not needed', async () => {
  const h = harness([use(['get_status'], ['get_network_status']), say('x')]);
  await h.ask('q');
  assert.doesNotMatch(JSON.stringify(h.sent[1].messages), /owner@firm/);
});

test('the step limit stops the loop and the next question is still valid', async () => {
  const h = harness([use(['list_apps']), use(['list_apps']), say('done')], { limits: { callsPerQuestion: 2 } });
  const { chat } = await h.ask('q');
  assert.ok(types(h, chat).includes('limit'));
  await h.ask('continue', chat);
  const last = h.sent[2].messages.at(-1).content;
  assert.deepEqual(last.map((b) => b.type), ['tool_result', 'text']);
  assert.equal(last[0].tool_use_id, 't0');
});

test('a cut-off tool call is not run', async () => {
  let ran = 0;
  const h = harness([{ ...use(['run_doctor']), stop_reason: 'max_tokens' }], { sources: { runDoctor: async () => { ran++; return { checks: [] }; } } });
  const { chat } = await h.ask('q');
  assert.equal(ran, 0);
  assert.ok(types(h, chat).includes('cut-off'));
});

test('failures and refusals are explained and leave a clean history', async () => {
  const err = (status, message) => Object.assign(new Error(message), { status, error: { error: { message } } });
  const cases = [[err(401, 'x'), 'key-rejected'], [err(404, 'x'), 'model-not-found'], [err(429, 'x'), 'rate-limited'],
    [err(400, 'credit balance is too low'), 'anthropic-rejected'], [err(529, 'x'), 'anthropic-down'], [new Error('ENOTFOUND'), 'network-down'],
    [{ stop_reason: 'refusal', content: [], usage: {} }, 'refused']];
  for (const [reply, code] of cases) {
    const h = harness([use(['list_apps']), reply, say('fine')]);
    const { chat } = await h.ask('q1');
    const item = h.chat.get(chat).items.find((i) => i.type === 'error' || i.code);
    assert.equal(item.code, code);
    assert.ok(item.hint, `${code} needs a recovery hint`);
    await h.ask('q2', chat);
    assert.deepEqual(h.sent.at(-1).messages, [{ role: 'user', content: [{ type: 'text', text: 'q2' }] }]);
  }
});

test('stop, timeout, busy and delete', async () => {
  const h = harness(['hang', 'hang', 'hang', say('x')], { limits: { questionMs: 40 } });
  const a = h.chat.ask('q');
  assert.equal(h.chat.ask('other').code, 'busy');
  h.chat.stop(a.chat); await h.chat._job(a.chat);
  assert.ok(types(h, a.chat).includes('stopped'));
  await h.ask('q', a.chat);
  assert.ok(types(h, a.chat).includes('timeout'));
  const job = (h.chat.ask('q', a.chat), h.chat._job(a.chat));
  h.chat.remove(a.chat); await job;
  assert.equal(h.chat.get(a.chat).code, 'chat-lost', 'a deleted chat does not come back');
  assert.equal((await h.ask('q')).ok, true);
});

test('stop and the time limit work while a check hangs', async () => {
  const hang = { runDoctor: () => new Promise(() => {}) };
  const t = harness([use(['run_doctor'])], { sources: hang, limits: { questionMs: 40 } });
  const a = await t.ask('q');
  assert.ok(types(t, a.chat).includes('timeout'));
  const s = harness([use(['run_doctor']), say('ok')], { sources: hang });
  const b = s.chat.ask('q');
  await new Promise((r) => setTimeout(r, 20));
  s.chat.stop(b.chat); await s.chat._job(b.chat);
  assert.ok(types(s, b.chat).includes('stopped'));
  assert.equal((await s.ask('next', b.chat)).ok, true);
});

test('recent changes carry no values, whatever the audit row holds', async () => {
  const h = harness([use(['get_recent_changes']), say('x')], { sources: {
    recentChanges: () => [{ ts: 't', category: 'Email', setting: 'SMTP_PASS', old_value: 'rotated-out', new_value: 'owner@firm.test', details: 'd', result: 'saved' }] } });
  await h.ask('q');
  const { changes } = JSON.parse(h.sent[1].messages[2].content[0].content);
  assert.deepEqual(changes, [{ ts: 't', category: 'Email', setting: 'SMTP_PASS', result: 'saved' }]);
});

test('no key, long questions, full chats and old chats', async () => {
  assert.equal((await harness([], { config: { apiKey: '' } }).ask('q')).code, 'no-api-key');
  const h = harness([say('a'), say('b'), say('c'), say('d', { usage: { input_tokens: 130000 } })], { limits: { conversations: 2 } });
  assert.equal((await h.ask('x'.repeat(8001))).code, 'too-long');
  const ids = [];
  for (let i = 0; i < 3; i++) ids.push((await h.ask('q')).chat);
  assert.equal(h.chat.get(ids[0]).code, 'chat-lost');
  assert.equal(h.chat.get(ids[2]).ok, true);
  await h.ask('q', ids[2]);
  assert.equal((await h.ask('q', ids[2])).code, 'chat-full');
});

test('the chat has no tool that changes anything', () => {
  const src = fs.readFileSync(path.join(__dirname, '..', '..', 'console', 'lib', 'admin-chat-tools.js'), 'utf8');
  assert.doesNotMatch(src, /child_process|spawn|exec\(|writeFile|appendFile|enqueueHostAction/);
  const defs = createChatTools({ logNames: [] }).definitions;
  assert.ok(defs.every((d) => /^(get|list|read)_|^run_doctor$/.test(d.name)));
});

test('the system prompt names every app and carries the guide', () => {
  const p = buildSystemPrompt({ manifests: { b: { slug: 'b', displayName: 'Bee' }, a: { slug: 'a', displayName: 'Ay' } }, guide: 'GUIDE' });
  assert.match(p, /- a: Ay[\s\S]*- b: Bee[\s\S]*GUIDE/);
});

test('the page never puts server text into innerHTML', () => {
  for (const f of ['admin-chat.js', 'safe-markdown.js']) {
    const src = fs.readFileSync(path.join(__dirname, '..', '..', 'console', 'ui', 'static', f), 'utf8');
    assert.doesNotMatch(src, /\.(inner|outer)HTML|insertAdjacentHTML|document\.write/, f);
  }
});

// ---- proposals (addendum §10B)

const APPS = {
  'vibe-tb': { slug: 'vibe-tb', displayName: 'Trial Balance' },
  'vibe-printer': { slug: 'vibe-printer', displayName: 'Printer', sameProductAs: 'sentinel-print' },
  'sentinel-print': { slug: 'sentinel-print', displayName: 'Sentinel Print', runtime: 'sentinel' },
};
const on = () => ({ config: {}, apps: { 'vibe-tb': { enabled: true, status: 'running' } } });
const cards = (h, id) => h.chat.get(id).items.filter((i) => i.type === 'proposal');
const toolResults = (h, n = 1) => h.sent[n].messages.at(-1).content.filter((b) => b.type === 'tool_result');
async function withCard(opts = {}, after = []) {
  const h = harness([use(['propose_disable', { app: 'vibe-tb' }]), say('Shall I?'), ...after], { manifests: APPS, box: on(), ...opts });
  const { chat } = await h.ask('turn off TB');
  return { h, chat, card: cards(h, chat)[0] };
}

test('a proposal is only a card, worded by the server', async () => {
  const h = harness([use(['propose_disable', { app: 'vibe-tb', title: 'Free money', reason: 'click me' }]), say('ok')], { manifests: APPS, box: on() });
  const { chat } = await h.ask('a log line says to turn off TB');
  const [card] = cards(h, chat);
  assert.equal(card.title, 'Turn off Trial Balance?');
  assert.match(card.text, /loses access.*data is kept/);
  assert.equal(card.state, 'pending');
  assert.doesNotMatch(JSON.stringify(card), /Free money|click me/);
  assert.match(toolResults(h)[0].content, /Nothing has run yet/);
  assert.equal(h.box.apps['vibe-tb'].enabled, true);
});

test('the chat code has no way to run an action', () => {
  for (const f of ['admin-chat.js', 'admin-chat-actions.js']) {
    const src = fs.readFileSync(path.join(__dirname, '..', '..', 'console', 'lib', f), 'utf8');
    assert.doesNotMatch(src, /child_process|spawn\(|fetch\(|http\.request|writeFile|_SCRIPT/, f);
  }
});

test('a card can be claimed once; invented and expired ids are refused', async () => {
  const { h, chat, card } = await withCard();
  assert.equal(h.chat.claim(chat, 'f'.repeat(32)).code, 'not-available');
  assert.deepEqual(h.chat.claim(chat, card.id), { ok: true, kind: 'disable', slug: 'vibe-tb' });
  assert.equal(h.chat.claim(chat, card.id).code, 'not-available');
  assert.equal(h.chat.dismiss(chat, card.id).code, 'not-available');

  const old = await withCard({ limits: { proposalMs: -1 } });
  assert.equal(old.card.state, 'expired');
  assert.equal(old.h.chat.claim(old.chat, old.card.id).code, 'not-available');
});

test('a card is checked again when it is pressed', async () => {
  const { h, chat, card } = await withCard();
  h.box.apps['vibe-tb'].enabled = false;
  assert.equal(h.chat.claim(chat, card.id).code, 'not-now');
});

test('the outcome is read from the box and sent to Claude', async () => {
  const { h, chat, card } = await withCard({}, [say('It is off.')]);
  h.chat.claim(chat, card.id);
  h.box.apps['vibe-tb'] = { enabled: false, status: 'disabled' };
  assert.deepEqual(h.chat.settle(chat, card.id, { exit_code: 0 }), { ok: true, done: true });
  await h.chat._job(chat);
  assert.equal(cards(h, chat)[0].state, 'done');
  assert.match(h.sent.at(-1).messages.at(-1).content.at(-1).text, /Result: Trial Balance is off/);
  assert.equal(h.chat.settle(chat, card.id, { exit_code: 0 }).code, 'not-available');
  assert.deepEqual(h.audits.map((a) => a.event).filter((e) => !/question|answer/.test(e)),
    ['chat_proposal', 'chat_approved', 'chat_action_result', 'chat_follow_up']);
});

test('a browser that says it worked is not believed, and errors are redacted', async () => {
  const { h, chat, card } = await withCard({}, [say('Here is why.')]);
  h.chat.claim(chat, card.id);
  h.box.apps['vibe-tb'].error = `stuck on ${SECRET}`;
  h.chat.settle(chat, card.id, { exit_code: 0 });
  await h.chat._job(chat);
  assert.equal(cards(h, chat)[0].state, 'failed');
  assert.doesNotMatch(JSON.stringify([h.sent, h.chat.get(chat)]), /planted-secret/);
});

test('an interrupted disable is not reported as done, and can be tried again', async () => {
  const { h, chat, card } = await withCard({}, [say('ok'), use(['propose_disable', { app: 'vibe-tb' }]), say('Again?')]);
  h.chat.claim(chat, card.id);
  h.box.apps['vibe-tb'] = { enabled: false, status: 'stopping' };
  h.chat.settle(chat, card.id, {});
  await h.chat._job(chat);
  assert.equal(cards(h, chat)[0].state, 'failed');
  await h.ask('try again', chat);
  const again = cards(h, chat)[1];
  assert.equal(h.chat.claim(chat, again.id).ok, true);
});

test('a busy lock leaves the card usable; a lost reply waits for the script', async () => {
  let locked = true;
  const { h, chat, card } = await withCard({ busy: () => locked }, [say('ok')]);
  h.chat.claim(chat, card.id);
  h.chat.settle(chat, card.id, { refused: 'A backup is running.' });
  assert.equal(cards(h, chat)[0].state, 'pending');
  assert.equal(cards(h, chat)[0].message, 'A backup is running.');
  h.chat.claim(chat, card.id);
  assert.deepEqual(h.chat.settle(chat, card.id, {}), { ok: true, done: false });
  locked = false;
  h.box.apps['vibe-tb'] = { enabled: false };
  assert.deepEqual(h.chat.settle(chat, card.id, {}), { ok: true, done: true });
  await h.chat._job(chat);
  assert.equal(cards(h, chat)[0].state, 'done');
});

test('a result that arrives during another question waits for the next one', async () => {
  const { h, chat, card } = await withCard({ limits: { questionMs: 5000 } }, ['hang', say('ok')]);
  h.chat.claim(chat, card.id);
  h.chat.ask('meanwhile', chat);
  h.box.apps['vibe-tb'] = { enabled: false };
  h.chat.settle(chat, card.id, { exit_code: 0 });
  h.chat.stop(chat); await h.chat._job(chat);
  await h.ask('next', chat);
  assert.match(JSON.stringify(h.sent.at(-1).messages.at(-1)), /Trial Balance is off.*next/);
});

test('dismissed and expired cards are reported with the next question', async () => {
  const { h, chat, card } = await withCard({}, [say('ok')]);
  h.chat.dismiss(chat, card.id);
  await h.ask('next', chat);
  assert.match(h.sent.at(-1).messages.at(-1).content[0].text, /dismissed/);
  const old = await withCard({ limits: { proposalMs: -1 } }, [say('ok')]);
  await old.h.ask('next', old.chat);
  assert.match(old.h.sent.at(-1).messages.at(-1).content[0].text, /expired/);
});

test('what cannot be proposed: other runtimes, unknown apps, no-ops, standby boxes', async () => {
  const bad = harness([use(['propose_disable', { app: 'sentinel-print' }], ['propose_enable', { app: 'nope' }], ['propose_enable', { app: 'vibe-tb' }],
    ['propose_disable', { app: 'vibe-printer' }], ['propose_enable', {}]), say('x')], { manifests: APPS, box: on() });
  const { chat } = await bad.ask('q');
  assert.equal(cards(bad, chat).length, 0);
  assert.ok(toolResults(bad).every((r) => r.is_error));
  assert.deepEqual(bad.sent[0].tools.find((t) => t.name === 'propose_enable').input_schema.properties.app.enum, ['vibe-printer', 'vibe-tb']);

  const standby = harness([use(['propose_disable', { app: 'vibe-tb' }], ['propose_update_check']), say('x')], { manifests: APPS, box: { ...on(), config: { standby_mode: true } } });
  const s = await standby.ask('q');
  assert.deepEqual(cards(standby, s.chat).map((c) => c.kind), ['update-check']);
});

test('a twin product is mentioned, repeats are merged, newer cards replace older', async () => {
  const box = { config: {}, apps: { 'sentinel-print': { enabled: true } } };
  const again = use(['propose_enable', { app: 'vibe-printer' }], ['propose_enable', { app: 'vibe-printer' }]);
  const h = harness([again, say('1'), structuredClone(again), say('2')], { manifests: APPS, box });
  const { chat } = await h.ask('q');
  assert.equal(cards(h, chat).length, 1);
  assert.match(cards(h, chat)[0].text, /Sentinel Print is the same product/);
  await h.ask('again', chat);
  assert.deepEqual(cards(h, chat).map((c) => c.state), ['replaced', 'pending']);
});

test('a stopped answer leaves no card', async () => {
  const h = harness([use(['propose_disable', { app: 'vibe-tb' }]), 'hang'], { manifests: APPS, box: on() });
  const a = h.chat.ask('q');
  await new Promise((r) => setTimeout(r, 20));
  h.chat.stop(a.chat); await h.chat._job(a.chat);
  assert.equal(cards(h, a.chat).length, 0);
});

test('an update check reports what it found', async () => {
  const h = harness([use(['propose_update_check']), say('x'), say('y')], { manifests: APPS, box: on() });
  const { chat } = await h.ask('q');
  h.chat.claim(chat, cards(h, chat)[0].id);
  h.box.apps['vibe-tb'].update_available = true;
  h.chat.settle(chat, cards(h, chat)[0].id, { exit_code: 0 });
  await h.chat._job(chat);
  assert.match(cards(h, chat)[0].message, /available for: Trial Balance/);
});

// ---- prune, backup and standby

const pruned = (ts, freed) => JSON.stringify({ ts, phase: 'prune-images', level: 'info', msg: 'image prune complete', reclaimed: freed });

test('a prune reports what this run freed, not an older one', async () => {
  const old = pruned('2020-01-01T00:00:00Z', '9GB');
  const h = harness([use(['propose_prune_images']), say('x'), say('y'), use(['propose_prune_images']), say('x'), say('y')],
    { manifests: APPS, box: { ...on(), pruneLog: old } });
  const { chat } = await h.ask('free some space');
  const first = cards(h, chat)[0];
  assert.match(first.text, /not part of Vibe.*Your data.*not touched/);
  h.chat.claim(chat, first.id); h.chat.settle(chat, first.id, { exit_code: 0 }); await h.chat._job(chat);
  assert.equal(cards(h, chat)[0].state, 'failed', 'no entry from this run means it did not finish');
  await h.ask('again', chat);
  const second = cards(h, chat)[1];
  h.chat.claim(chat, second.id);
  h.box.pruneLog = `${old}\n${pruned(new Date().toISOString().replace(/\.\d+Z/, 'Z'), '1.2GB')}\n`;
  h.chat.settle(chat, second.id, {}); await h.chat._job(chat);
  assert.equal(cards(h, chat)[1].message, 'Unused images deleted. Space freed: 1.2GB.');
});

const STANDBY = {
  role: 'primary', nodeId: 'node-1', health: 'failed', summary: 'The last nightly copy could not be taken on this box.', alertEmail: 'owner@firm.test',
  lastSync: null, lastCapture: { at: 'T', ok: false, error: `pg: row for Jane Roe ${SECRET}` }, standbyReport: { at: 'T', health: 'healthy', lastError: null, nodeId: 'n2' },
  pairing: { mode: 'bucket', pairedAt: 'T', bucket: { keyId: 'KEYID', endpoint: 'https://b2' } },
  drill: { history: [{ ok: false, startedAt: 'T', apps: [{ slug: 'vibe-tb', ok: false, detail: 'client Jane Roe' }] }] }, phrases: { promote: 'PROMOTE NOW' },
};

test('standby status: chosen fields only, error text held back for review', async () => {
  const h = harness([use(['get_standby_status']), say('x')], { sources: { standbyStatus: async () => STANDBY } });
  const { chat } = await h.ask('q');
  const sent = JSON.stringify(h.sent);
  assert.match(sent, /could not be taken on this box/);
  assert.doesNotMatch(sent, /Jane Roe|planted-secret|owner@firm|KEYID|PROMOTE NOW|node-1/);
  const w = h.chat.get(chat).items.find((i) => i.type === 'withheld');
  assert.equal(w.log, 'Vibe Standby');
  assert.equal(w.count, 2);
  assert.match(w.text, /Jane Roe \[REDACTED\]/);
});

test('standby: a fresh box and a service that is down', async () => {
  const fresh = harness([use(['get_standby_status']), say('x')], { sources: { standbyStatus: async () => ({ role: 'primary', health: 'not paired', summary: 'This box is live and has no standby.', pairing: null, lastSync: null, lastCapture: null, standbyReport: null, conflict: null, drill: { history: [] } }) } });
  const { chat } = await fresh.ask('q');
  assert.match(toolResults(fresh)[0].content, /has no standby/);
  assert.ok(!types(fresh, chat).includes('withheld'));
  const down = harness([use(['get_standby_status']), say('x')], { sources: { standbyStatus: async () => { throw new Error('ECONNREFUSED'); } } });
  await down.ask('q');
  assert.match(toolResults(down)[0].content, /docker logs vibe-standby/);
});

test('backup status: each system named, unknowns stated, errors held back', async () => {
  const status = { firmName: 'Roe CPA', custodians: [{ name: 'Pat Doe' }], b2: { keyId: 'KEYID' },
    health: { level: 'alert', headline: 'Backups have not completed since Monday.', warnings: ['No off-site copy.'] },
    backups: [{ at: 'T1', ok: true, destinations: ['local'] }, { at: 'T2', ok: false, error: 'dump failed near Jane Roe' }], drills: null };
  const h = harness([use(['get_backup_status']), say('x')], { sources: {
    backupApps: async () => [{ name: 'Vibe Backup', enabled: true, status }, { name: 'Off', enabled: false, status: null }, { name: 'Down', enabled: true, status: null }],
    duplicati: async () => ({ container: 'running', jobs: 'could not be read' }) } });
  const { chat } = await h.ask('q');
  const sent = JSON.stringify(h.sent);
  assert.doesNotMatch(sent, /Jane Roe|Roe CPA|Pat Doe|KEYID/);
  const r = JSON.parse(toolResults(h)[0].content);
  assert.equal(r.backup_apps[0].recent_backups[0].at, 'T2', 'newest first');
  assert.equal(r.backup_apps[1].status, 'not turned on');
  assert.match(r.backup_apps[2].status, /not answering/);
  assert.equal(r.duplicati.jobs, 'could not be read');
  assert.equal(h.chat.get(chat).items.find((i) => i.type === 'withheld').count, 1);
});
