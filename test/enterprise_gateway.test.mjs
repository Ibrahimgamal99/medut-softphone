import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { gateway } from '../scripts/enterprise_gateway.mjs';

test('loopback contract isolates lines, confirms agent changes and requires authentication', async t => {
  const server = createServer(gateway('fixture'));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  const request = async (path, body, method = body ? 'POST' : 'GET', token = 'fixture') => {
    const response = await fetch('http://127.0.0.1:' + server.address().port + path, {
      method, headers: { authorization: 'Bearer ' + token, 'content-type': 'application/json' },
      body: body && JSON.stringify(body),
    });
    assert.equal(response.headers.get('cache-control'), 'no-store');
    return [response.status, await response.json()];
  };
  assert.equal((await request('/accounts', null, 'GET', 'wrong'))[0], 401);
  const [status, { accounts }] = await request('/accounts');
  assert.equal(status, 200);
  assert.equal(accounts[0].transport, 'tls');
  const account = '201@pbx.invalid';
  const [_, { contacts }] = await request('/directory');
  assert.equal(contacts[0].number, '202');
  assert.deepEqual(await request('/crm/lookup', {account, number: '202'}), [200, {contact: contacts[0]}]);
  assert.deepEqual(await request('/crm/lookup', {account, number: '203'}), [200, {contact: null}]);
  assert.equal((await request('/queue/status', {account: 'x@other.invalid'}))[0], 403);
  assert.deepEqual(await request('/queue/status', {account}), [200, {account, state: 'out'}]);
  for (const state of ['ready', 'ready', 'paused']) {
    assert.deepEqual(await request('/queue/status', {account, state}, 'PUT'), [200, {account, state}]);
    assert.deepEqual(await request('/queue/status', {account}), [200, {account, state}]);
  }
  assert.equal((await request('/queue/status', {account, state: 'toggle'}, 'PUT'))[0], 400);
  assert.equal((await request('/updates?platform=windows'))[1].version, '1.0.0+1');
  assert.equal((await request('/updates?platform=anything'))[0], 400);
});
