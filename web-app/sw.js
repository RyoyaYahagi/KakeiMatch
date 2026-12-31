/* global self, caches */
const cacheName = 'kakeimatch-web-shell-v8';
const prefix = 'kakeimatch-web-shell-';
const appRoot = new URL(self.registration.scope);
const shellURL = new URL('./', appRoot);
const indexURL = new URL('./index.html', appRoot);
const files = [
  './','./app.mjs','./presentation.mjs','./style.css',
  './manifest.webmanifest','./icon.svg','./icon-192.png','./icon-512.png',
  './lib/ledger.mjs','./lib/backup.mjs','./lib/native-archive.mjs',
  './lib/statements.mjs','./lib/extras.mjs','./lib/recurring.mjs','./lib/moneyforward.mjs','./lib/category-rules.mjs','./lib/reconciliation-engine-ios-port.mjs',
  './features/payroll.mjs','./features/payroll.css','./lib/payroll.mjs',
  './lib/vendor/sql-wasm.mjs','./lib/vendor/sql-wasm.wasm',
];
const allowed = new Set(files.map(path => new URL(path, appRoot).href));
self.addEventListener('install', event => {
  event.waitUntil((async () => {
    const cache = await caches.open(cacheName);
    // Cloudflare Static Assets redirects /index.html to /. In a navigation request
    // a redirect-followed cached Response is invalid when returned by respondWith.
    // Precache only the canonical, directly served HTML, and fail installation if
    // that URL redirects. The previous worker stays active until installation succeeds.
    await cache.addAll(files.map(path => new Request(new URL(path, appRoot), {
      cache:'reload', ...(path === './' ? {redirect:'error'} : {}),
    })));
    await self.skipWaiting();
  })());
});
self.addEventListener('activate', event => {
  event.waitUntil((async () => {
    await Promise.all((await caches.keys()).filter(key=>key.startsWith(prefix)&&key!==cacheName).map(key=>caches.delete(key)));
    await self.clients.claim();
  })());
});
self.addEventListener('fetch', event => {
  const req=event.request;
  const url=new URL(req.url);
  if(req.method!=='GET'||url.origin!==appRoot.origin||!url.pathname.startsWith(appRoot.pathname))return;
  // Only the compiled-in static shell may enter the cache; no financial payloads or arbitrary GETs.
  if(req.mode==='navigate'&&(url.pathname===shellURL.pathname||url.pathname===indexURL.pathname)){
    event.respondWith((async ()=>{
      const cache=await caches.open(cacheName);
      const shell = await cache.match(shellURL);
      return shell?.ok && !shell.redirected ? shell : fetch(req);
    })());
  }else if(allowed.has(url.href)){
    event.respondWith((async ()=>{
      const cache=await caches.open(cacheName);
      return (await cache.match(req))||fetch(req);
    })());
  }
});
