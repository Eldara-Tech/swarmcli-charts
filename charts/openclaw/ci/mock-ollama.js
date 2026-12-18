// Minimal mock Ollama API for the openclaw chart's backend and sandbox e2e (ci/e2e-setup.sh
// deploys it as the `mock-ollama` service on the ai-internal overlay). It implements just enough
// of the Ollama HTTP API for OpenClaw's model discovery (/api/tags, /api/show) and a
// canned chat/generate, and logs EVERY request as a greppable line to stdout — the smoke
// check (ci/e2e-check.sh) reads `docker service logs mock-ollama` to prove the gateway,
// once pointed at this backend via OpenClaw config, actually dialed it over the overlay.
// For the sandbox fixture a chat that says "RUN: <command>" gets an exec tool call for that
// command, and the next reply echoes the tool's result as TOOL-RESULT<<…>>.
// No dependencies — Node's built-in http only (runs on a stock node:alpine image).
const http = require('http');

const text = (m) => (typeof m.content === 'string' ? m.content
  : Array.isArray(m.content) ? m.content.map((p) => p.text || '').join('') : '');

// The user's prompt can sit in any user message (OpenClaw adds its own context ones), so search
// them all. Once a tool result follows the last user message, report it instead of calling again.
function chatReply(body) {
  let req = {};
  try { req = JSON.parse(body); } catch { /* not JSON: answer the canned reply */ }
  const msgs = req.messages || [];
  const lastUser = msgs.map((m) => m.role).lastIndexOf('user');
  const results = msgs.slice(lastUser + 1).filter((m) => m.role === 'tool');
  if (results.length) {
    return { role: 'assistant', content: `TOOL-RESULT<<${text(results[results.length - 1])}>>` };
  }
  const run = msgs.filter((m) => m.role === 'user').map(text).join('\n').match(/RUN: ([^\n]*)/);
  const names = (req.tools || []).map((t) => t.function && t.function.name).filter(Boolean);
  const exec = names.find((n) => /(^|_)exec$/.test(n));
  if (run && exec) {
    console.log(`MOCK-OLLAMA tool call ${exec}: ${run[1].trim()}`);
    // awaitResults: wait for the command to exit, however long its probes time out, instead of
    // exec's default 10 s and a "still running" handle.
    const args = { command: run[1].trim(), awaitResults: true };
    return { role: 'assistant', content: '', tool_calls: [{ function: { name: exec, arguments: args } }] };
  }
  if (run) console.log(`MOCK-OLLAMA no exec tool offered, only: ${names.join(',')}`);
  return { role: 'assistant', content: 'ok' };
}

const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => { body += chunk; });
  req.on('end', () => {
    // One line per request; the smoke check greps for "MOCK-OLLAMA <METHOD> <path>", and the
    // backend-secret fixture for the bearer token after "auth=".
    console.log(`MOCK-OLLAMA ${req.method} ${req.url} auth=${req.headers.authorization || 'none'}`);
    const path = req.url.split('?')[0];
    res.setHeader('Content-Type', 'application/json');
    if (path === '/api/tags') {
      res.end(JSON.stringify({ models: [{
        name: 'mockllama:latest', model: 'mockllama:latest', size: 1,
        details: { family: 'llama', parameter_size: '1B', quantization_level: 'Q4_0' },
      }] }));
    } else if (path === '/api/show') {
      res.end(JSON.stringify({
        details: { family: 'llama' },
        // OpenClaw's system prompt and tool definitions alone overflow 4096, and a chat turn
        // then fails its precheck before reaching this mock.
        model_info: { 'general.context_length': 32768 },
        capabilities: ['completion', 'tools'],
      }));
    } else if (path === '/api/chat') {
      res.end(`${JSON.stringify({
        model: 'mockllama:latest', created_at: new Date().toISOString(), message: chatReply(body),
        done: true, done_reason: 'stop', prompt_eval_count: 1, eval_count: 1,
      })}\n`);
    } else if (path === '/api/generate') {
      res.end(JSON.stringify({ model: 'mockllama:latest', done: true, response: 'ok' }));
    } else {
      res.end(JSON.stringify({ ok: true }));
    }
  });
});

server.listen(11434, '0.0.0.0', () => console.log('MOCK-OLLAMA listening on 11434'));
