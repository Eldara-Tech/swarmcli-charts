// Minimal mock SearXNG for the open-webui chart's backend e2e (ci/e2e-setup.sh deploys it as
// the owui-e2e-mock-searxng service on the owui-e2e-search overlay). It answers /search with
// one result in SearXNG's JSON shape, and logs every request as a greppable line, so
// ci/e2e-check.sh can prove Open WebUI's web search reached it over the overlay. No
// dependencies: Node's built-in http, on a stock node:alpine.
const http = require('http');

http.createServer((req, res) => {
  console.log(`MOCK-SEARXNG ${req.method} ${req.url}`);
  const url = new URL(req.url, 'http://mock');
  res.setHeader('Content-Type', 'application/json');
  if (url.pathname === '/search' && url.searchParams.get('format') === 'json') {
    res.end(JSON.stringify({ query: url.searchParams.get('q'), results: [{
      url: 'https://example.com/owui-e2e', title: 'owui-e2e search result',
      content: 'A result from the mock SearXNG.', score: 1,
    }] }));
  } else {
    res.statusCode = 403;
    res.end('{}');
  }
}).listen(8080, '0.0.0.0');
