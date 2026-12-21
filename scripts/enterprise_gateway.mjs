// Local test fixture only. The synthetic line cannot register with a real PBX.
import { createServer } from 'node:https';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

export function gateway(token) {
  if (!token?.trim()) throw Error('Set MEDUT_TEST_TOKEN to a temporary test token');
  const account = '201@pbx.invalid';
  const contacts = [{name: 'Sara', number: '202', company: 'Example'}];
  const platforms = ['windows', 'linux', 'android', 'ios'];
  let state = 'out';
  return async (request, response) => {
    const reply = (code, data = {}) => {
      response.writeHead(code, {'cache-control': 'no-store', 'content-type': 'application/json'});
      response.end(JSON.stringify(data));
    };
    try {
      const {pathname, searchParams} = new URL(request.url, 'https://localhost');
      if (request.method === 'GET' && platforms.some(os => pathname === '/releases/' + os)) {
        response.writeHead(200, {'content-type': 'text/plain'});
        return response.end('Medut test page. No installer is distributed by this fixture.');
      }
      if (request.headers.authorization !== 'Bearer ' + token) return reply(401);
      request.setEncoding('utf8');
      let json = '';
      for await (const chunk of request) {
        json += chunk;
        if (json.length > 4096) return reply(413);
      }
      const body = json ? JSON.parse(json) : {};
      switch (request.method + ' ' + pathname) {
        case 'GET /accounts':
          return reply(200, {accounts: [{name: 'Demo', uri: 'sip:' + account, password: 'synthetic', transport: 'tls'}]});
        case 'GET /directory':
          return reply(200, {contacts});
        case 'POST /crm/lookup':
          if (body.account !== account) return reply(403);
          return reply(200, {contact: contacts.find(c => c.number === body.number) ?? null});
        case 'POST /queue/status':
        case 'PUT /queue/status':
          if (body.account !== account) return reply(403);
          if (request.method === 'PUT') {
            if (!['out', 'ready', 'paused'].includes(body.state)) return reply(400);
            state = body.state;
          }
          return reply(200, {account, state});
        case 'GET /updates':
          if (!platforms.includes(searchParams.get('platform'))) return reply(400);
          return reply(200, {version: '1.0.0+1'});
        default:
          return reply(404);
      }
    } catch {
      reply(400);
    }
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const {MEDUT_TEST_CERT, MEDUT_TEST_KEY, MEDUT_TEST_TOKEN} = process.env;
  createServer({
    cert: readFileSync(MEDUT_TEST_CERT), key: readFileSync(MEDUT_TEST_KEY),
  }, gateway(MEDUT_TEST_TOKEN)).listen(8443, '127.0.0.1');
}
