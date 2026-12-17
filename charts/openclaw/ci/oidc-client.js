// Sign-in client for the openclaw chart's `oidc` e2e. ci/e2e-check.sh runs it in a throwaway
// container on traefik-public, the network Traefik would reach oauth2-proxy on, with
//   PROXY   = <release>_oauth2-proxy:4180   GATEWAY = <release>_gateway:18789
//   HOST    = the fixture's ingress.host
// It plays the browser through the real authorization-code flow against ci/mock-oidc.js and
// prints one line per proven claim; any failure exits non-zero. The identity OpenClaw recorded
// is checked by ci/e2e-check.sh afterwards, inside the gateway container.
//
// No dependencies: Node's built-in http only (runs on a stock node:alpine image).
const http = require('http');
const crypto = require('crypto');

const { PROXY, GATEWAY, HOST } = process.env;

function request(url, { headers = {}, timeout = 10000, upgrade = false } = {}) {
  return new Promise((resolve, reject) => {
    const u = new URL(url);
    const req = http.request({
      host: u.hostname, port: u.port || 80, path: u.pathname + u.search, headers, timeout,
    }, (res) => {
      let body = '';
      res.on('data', (c) => { body += c; });
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
    });
    if (upgrade) {
      req.on('upgrade', (res, socket) => { socket.destroy(); resolve({ status: res.statusCode, headers: res.headers, body: '' }); });
    }
    req.on('timeout', () => req.destroy(new Error('timeout')));
    req.on('error', reject);
    req.end();
  });
}

const cookies = (res) => (res.headers['set-cookie'] || []).map((c) => c.split(';')[0]);
// What Traefik would send: the public host and scheme.
const browser = (extra = {}) => ({ Host: HOST, 'X-Forwarded-Proto': 'https', ...extra });
const ok = (msg) => console.log(`oidc: ${msg}`);
function fail(msg) { throw new Error(msg); }

// One sign-in: the anonymous request, the provider's code for `user`, then oauth2-proxy's callback.
// With `poll`, another request starts a login of its own before the callback, as the open tab of
// an expired session does; the cookies are kept as a browser keeps them, by name.
async function signIn(user, { poll = false } = {}) {
  const jar = new Map();
  const keep = (res) => cookies(res).forEach((c) => jar.set(c.slice(0, c.indexOf('=')), c));
  const sent = () => browser({ Cookie: [...jar.values()].join('; ') });
  const start = await request(`http://${PROXY}/`, { headers: browser() });
  if (start.status !== 302) fail(`an anonymous request was not sent to the provider: HTTP ${start.status} ${start.body.slice(0, 200)}`);
  keep(start);
  if (poll) keep(await request(`http://${PROXY}/healthz`, { headers: sent() }));
  const auth = new URL(start.headers.location);
  auth.searchParams.set('user', user);
  const back = await request(auth.toString());
  if (back.status !== 302) fail(`the provider did not hand back a code for ${user}: HTTP ${back.status} ${back.body}`);
  const callback = new URL(back.headers.location);
  const done = await request(`http://${PROXY}${callback.pathname}${callback.search}`, { headers: sent() });
  // The session cookie (or its numbered chunks) with a value; a refused sign-in only clears the
  // CSRF cookie.
  const session = cookies(done).filter((c) => /^_oauth2_proxy_openclaw(_\d+)?=./.test(c)).join('; ');
  return { status: done.status, session };
}

async function main() {
  // oauth2-proxy may still be starting right after the release converged.
  let start;
  for (let i = 0; i < 30; i++) {
    try { start = await request(`http://${PROXY}/`, { headers: browser() }); break; } catch (e) {
      if (i === 29) throw e;
      await new Promise((r) => setTimeout(r, 2000));
    }
  }
  if (start.status !== 302 || !String(start.headers.location).includes('/protocol/openid-connect/auth')) {
    fail(`an anonymous request was not redirected to the provider: HTTP ${start.status} -> ${start.headers.location}`);
  }
  ok('an anonymous request is redirected to the provider');

  const alice = await signIn('alice');
  if (alice.status !== 302 || !alice.session) fail(`alice (openclaw-team) could not sign in: HTTP ${alice.status}`);
  const ui = await request(`http://${PROXY}/`, { headers: browser({ Cookie: alice.session }) });
  if (ui.status !== 200 || !String(ui.headers['content-type']).includes('text/html')) {
    fail(`alice's session does not reach the Control UI: HTTP ${ui.status} ${ui.body.slice(0, 300)}`);
  }
  ok('alice (openclaw-team) signs in and reaches the Control UI');

  const again = await signIn('alice', { poll: true });
  if (again.status !== 302 || !again.session) fail(`a login started by another request broke alice's sign-in: HTTP ${again.status}`);
  ok('a login another request starts meanwhile does not break her sign-in');

  const ws = await request(`http://${PROXY}/`, {
    upgrade: true,
    headers: browser({
      Cookie: alice.session, Connection: 'Upgrade', Upgrade: 'websocket',
      'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': crypto.randomBytes(16).toString('base64'),
      Origin: `https://${HOST}`,
    }),
  });
  if (ws.status !== 101) fail(`a WebSocket upgrade with alice's session was not accepted: HTTP ${ws.status} ${ws.body.slice(0, 300)}`);
  ok('a WebSocket upgrade with her session reaches the gateway');

  // A forged identity header must not change who OpenClaw sees; e2e-check.sh checks the result.
  const forged = await request(`http://${PROXY}/`, {
    headers: browser({ Cookie: alice.session, 'X-Forwarded-Email': 'admin@example.com', 'X-Forwarded-User': 'admin' }),
  });
  if (forged.status !== 200) fail(`alice's request with forged identity headers failed: HTTP ${forged.status}`);

  const bob = await signIn('bob');
  if (bob.status !== 403 || bob.session) fail(`bob (not in openclaw-team) was let in: HTTP ${bob.status}, session ${bob.session ? 'set' : 'none'}`);
  ok('bob (other-team) is refused at sign-in');

  let direct;
  try {
    direct = await request(`http://${GATEWAY}/healthz`, { timeout: 5000 });
  } catch (e) {
    ok(`the gateway is unreachable from traefik-public (${e.code || e.message})`);
    return;
  }
  fail(`the gateway answers on traefik-public, bypassing oauth2-proxy: HTTP ${direct.status}`);
}

main().catch((e) => { console.error(`oidc: FAIL ${e.message}`); process.exit(1); });
