// Minimal mock Ollama API for the open-webui chart's backend e2e (ci/e2e-setup.sh deploys it as
// the owui-e2e-mock-ollama service on the owui-e2e-backend overlay). It answers just what Open
// WebUI asks an Ollama connection for when it lists models — /api/tags and /api/version — with
// one model, and logs every request as a greppable line, so ci/e2e-check.sh can prove Open WebUI
// reached it over the overlay. No dependencies: Node's built-in http, on a stock node:alpine.
const http = require('http');

http.createServer((req, res) => {
  console.log(`MOCK-OLLAMA ${req.method} ${req.url}`);
  const path = req.url.split('?')[0];
  res.setHeader('Content-Type', 'application/json');
  if (path === '/api/tags') {
    res.end(JSON.stringify({ models: [{
      name: 'owui-e2e-model:latest', model: 'owui-e2e-model:latest', size: 1,
      modified_at: '2026-01-01T00:00:00Z', digest: 'e2e',
      details: { family: 'llama', parameter_size: '1B', quantization_level: 'Q4_0' },
    }] }));
  } else if (path === '/api/version') {
    res.end(JSON.stringify({ version: '0.0.0-e2e' }));
  } else {
    res.end('{}');
  }
}).listen(11434, '0.0.0.0');
