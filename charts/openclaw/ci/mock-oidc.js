// OIDC provider mock for the openclaw chart's `oidc` e2e. ci/e2e-setup.sh runs it as the
// `openclaw-e2e-oidc` service on traefik-public, where both oauth2-proxy and the sign-in client
// of ci/e2e-check.sh (ci/oidc-client.js) reach it.
//
// Unlike a discovery-only mock it completes a real authorization-code sign-in: /auth answers
// with a code for the user the client names in `user` (there is no login page), and /token
// trades it for RS256-signed tokens that oauth2-proxy verifies against /certs. Like Keycloak, it
// checks the PKCE verifier against the challenge and spends the code either way. ISSUER must
// equal the fixture's oidc.issuerUrl exactly.
//
// No dependencies: Node's built-in http and crypto only (runs on a stock node:alpine image).
const http = require('http');
const crypto = require('crypto');

const issuer = process.env.ISSUER;
const base = new URL(issuer).pathname;
const users = {
  alice: { email: 'alice@example.com', groups: ['openclaw-team'] },
  bob: { email: 'bob@example.com', groups: ['other-team'] },
};

const { privateKey, publicKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: 'jwk' }), kid: 'e2e', alg: 'RS256', use: 'sig' };

const b64 = (v) => Buffer.from(typeof v === 'string' ? v : JSON.stringify(v)).toString('base64url');
function sign(claims) {
  const input = `${b64({ alg: 'RS256', typ: 'JWT', kid: 'e2e' })}.${b64(claims)}`;
  return `${input}.${crypto.sign('RSA-SHA256', Buffer.from(input), privateKey).toString('base64url')}`;
}

const codes = new Map();  // code -> { name, nonce, clientId, challenge }
function tokens(name, clientId, nonce) {
  const u = users[name];
  const now = Math.floor(Date.now() / 1000);
  const claims = {
    iss: issuer, sub: `sub-${name}`, aud: clientId, azp: clientId, iat: now, exp: now + 600,
    email: u.email, email_verified: true, preferred_username: name, groups: u.groups,
  };
  return {
    access_token: sign({ ...claims, typ: 'Bearer' }),
    id_token: sign({ ...claims, nonce, typ: 'ID' }),
    refresh_token: `refresh-${name}-${clientId}`,
    token_type: 'Bearer',
    expires_in: 600,
  };
}

const discovery = {
  issuer,
  authorization_endpoint: `${issuer}/protocol/openid-connect/auth`,
  token_endpoint: `${issuer}/protocol/openid-connect/token`,
  userinfo_endpoint: `${issuer}/protocol/openid-connect/userinfo`,
  jwks_uri: `${issuer}/protocol/openid-connect/certs`,
  response_types_supported: ['code'],
  subject_types_supported: ['public'],
  id_token_signing_alg_values_supported: ['RS256'],
  code_challenge_methods_supported: ['S256'],
  scopes_supported: ['openid', 'email', 'profile'],
};

function send(res, status, body, headers = {}) {
  res.writeHead(status, { 'Content-Type': 'application/json', ...headers });
  res.end(body === undefined ? '' : JSON.stringify(body));
}

http.createServer((req, res) => {
  const url = new URL(req.url, 'http://mock');
  const path = url.pathname.startsWith(base) ? url.pathname.slice(base.length) : url.pathname;
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    console.log(`${req.method} ${path}`);
    if (path === '/.well-known/openid-configuration') return send(res, 200, discovery);
    if (path === '/protocol/openid-connect/certs') return send(res, 200, { keys: [jwk] });
    if (path === '/protocol/openid-connect/auth') {
      const name = url.searchParams.get('user');
      if (!users[name]) return send(res, 400, { error: `unknown user ${name}` });
      const code = crypto.randomBytes(12).toString('hex');
      codes.set(code, {
        name, nonce: url.searchParams.get('nonce'), clientId: url.searchParams.get('client_id'),
        challenge: url.searchParams.get('code_challenge'),
      });
      const back = new URL(url.searchParams.get('redirect_uri'));
      back.searchParams.set('code', code);
      back.searchParams.set('state', url.searchParams.get('state'));
      return send(res, 302, undefined, { Location: back.toString() });
    }
    if (path === '/protocol/openid-connect/token') {
      const form = new URLSearchParams(body);
      if (form.get('grant_type') === 'refresh_token') {
        const [, name, clientId] = (form.get('refresh_token') || '').split('-');
        if (!users[name]) return send(res, 400, { error: 'invalid_grant' });
        return send(res, 200, tokens(name, clientId));
      }
      const grant = codes.get(form.get('code'));
      codes.delete(form.get('code'));
      if (!grant) return send(res, 400, { error: 'invalid_grant' });
      const verifier = crypto.createHash('sha256').update(form.get('code_verifier') || '').digest('base64url');
      if (grant.challenge && verifier !== grant.challenge) {
        return send(res, 400, { error: 'invalid_grant', error_description: 'PKCE verification failed: Code mismatch' });
      }
      return send(res, 200, tokens(grant.name, grant.clientId, grant.nonce));
    }
    if (path === '/protocol/openid-connect/userinfo') {
      const token = (req.headers.authorization || '').replace(/^Bearer /, '');
      try {
        const claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString());
        return send(res, 200, claims);
      } catch {
        return send(res, 401, { error: 'invalid_token' });
      }
    }
    return send(res, 404, {});
  });
}).listen(8080);
