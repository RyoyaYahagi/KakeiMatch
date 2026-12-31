import { createServer } from 'node:http';
import { readFile, stat } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { extname, resolve, sep } from 'node:path';

const root = fileURLToPath(new URL('../', import.meta.url)).replace(/[/\\]$/, '');
const port = Number(process.env.PORT || 4175);
if (!Number.isInteger(port) || port < 1 || port > 65535) throw Error('Invalid port');
const types = {
  '.html':'text/html; charset=utf-8', '.css':'text/css; charset=utf-8',
  '.mjs':'text/javascript; charset=utf-8', '.js':'text/javascript; charset=utf-8',
  '.webmanifest':'application/manifest+json; charset=utf-8', '.png':'image/png',
  '.svg':'image/svg+xml', '.wasm':'application/wasm', '.json':'application/json',
};
const headers = {
  'Cache-Control': 'no-store',
  'X-Content-Type-Options':'nosniff',
  'Referrer-Policy':'no-referrer',
  'X-Frame-Options':'DENY',
  'Cross-Origin-Resource-Policy':'same-origin',
  'Cross-Origin-Opener-Policy':'same-origin',
  'X-DNS-Prefetch-Control':'off',
  'Permissions-Policy':'geolocation=(), microphone=(), payment=(), usb=()',
};
createServer(async (req, res) => {
  if (req.headers.host!=='127.0.0.1:'+port&&req.headers.host!=='localhost:'+port) {
    res.writeHead(403, headers).end();
    return;
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, {...headers, Allow:'GET, HEAD'}).end();
    return;
  }
  try {
    const path = decodeURIComponent(new URL(req.url, 'http://localhost').pathname);
    const file = resolve(root, '.' + (path === '/' ? '/index.html' : path));
    const rel = file.slice(root.length + 1);
    const publicFile = /^(?:index\.html|app\.mjs|presentation\.mjs|style\.css|sw\.js|manifest\.webmanifest|icon(?:-192|-512)?\.(?:svg|png))$/.test(rel)
      || /^(?:lib|vendor|features)\/[A-Za-z0-9_./-]+\.(?:mjs|js|wasm|json|css)$/.test(rel);
    const type = types[extname(file)];
    if (!file.startsWith(root + sep) || !publicFile || !type || !(await stat(file)).isFile()) {
      res.writeHead(404, headers).end();
      return;
    }
    const bytes = await readFile(file);
    res.writeHead(200, {...headers, 'Content-Type':type, 'Content-Length':bytes.length}).end(req.method === 'HEAD' ? undefined : bytes);
  } catch {
    res.writeHead(404, headers).end();
  }
}).listen(port, '127.0.0.1', () => {
  console.log('KakeiMatch Web http://127.0.0.1:' + port + '/');
});
