'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { decodePairingCode } = require('../../console/lib/sentinel-code');

const make = (o, prefix = 'VSP1-') => prefix + Buffer.from(JSON.stringify(o)).toString('base64url');
const GOOD = { m: 'https://nb.firm.com', k: 'AAAA-BBBB', w: '100.64.0.5', p: 'p+w/1=' };

test('a pairing code gives the four values the form asks for', () => {
  assert.deepEqual(decodePairingCode(make(GOOD)).values,
    { management_url: 'https://nb.firm.com', setup_key: 'AAAA-BBBB', wazuh_manager: '100.64.0.5', wazuh_password: 'p+w/1=' });
});

test('line breaks and spaces from copying do not matter', () => {
  const c = make(GOOD);
  assert.ok(decodePairingCode('  ' + c.slice(0, 40) + '\r\n  ' + c.slice(40) + ' \n').values);
});

test('a bad code says what to do, and never repeats the code', () => {
  const cut = make(GOOD).slice(0, 60);
  for (const [code, says] of [['hello', /not a pairing code/], [undefined, /not a pairing code/], [cut, /incomplete/], ['VSP1-', /incomplete/],
    ['VSP1-' + 'A'.repeat(5000), /incomplete/], [make({ ...GOOD, p: '' }), /incomplete/], [make({ ...GOOD, w: 5 }), /incomplete/],
    [make('text'), /incomplete/], [make(null), /incomplete/], [make(GOOD, 'VSP2-'), /newer Sentinel/]]) {
    const r = decodePairingCode(code);
    assert.match(r.error, says);
    assert.ok(!r.values && !(code && code.length > 10 && r.error.includes(code.slice(5, 30))));
  }
});
