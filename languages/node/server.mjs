import { createServer } from 'node:http';

const version = process.env.APP_VERSION ?? 'unknown';
createServer((req, res) => {
  if (req.method !== 'GET') { res.writeHead(405); return res.end(); }
  if (req.url === '/healthz') { res.writeHead(200); return res.end('ok'); }
  if (req.url === '/version') { res.writeHead(200); return res.end(`node:${version}`); }
  res.writeHead(404); res.end();
}).listen(8080, '0.0.0.0');
