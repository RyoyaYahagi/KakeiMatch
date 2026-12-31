import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const code = await readFile(new URL('../sw.js', import.meta.url), 'utf8');

// Exercise the real worker's install/activate/fetch handlers. The fake network
// models Cloudflare's canonical HTML redirect and CacheStorage retains the
// redirected flag. The HTTP/browser integration is exercised separately.
function harness(scope = 'https://example.test/', {redirectRoot = false} = {}) {
  const handlers = new Map(), stores = new Map(), fetches = [];
  let online = true, skips = 0, claims = 0;
  const root = new URL('./', scope).href, index = new URL('./index.html', scope).href;
  const old = 'kakeimatch-web-shell-v7';
  const shell = 'kakeimatch-web-shell-v8';
  const href = input => input.url ?? String(input);
  async function network(req) {
    if (!online) throw Error('offline');
    const url = href(req);
    fetches.push({url, redirect:req.redirect, cache:req.cache});
    const destination = url === index ? root : redirectRoot && url === root ? new URL('other.html', scope).href : url;
    const redirected = destination !== url;
    if (redirected && req.redirect === 'error') throw Error('unexpected redirect');
    return {ok:true, redirected, url:destination, body:destination};
  }
  function cache(name) {
    if (!stores.has(name)) stores.set(name, new Map());
    const entries = stores.get(name);
    return {
      async addAll(requests) {
        const responses = await Promise.all(requests.map(network));
        for (const [i, req] of requests.entries()) entries.set(href(req), responses[i]);
      },
      async match(request) { return entries.get(href(request)); },
    };
  }
  const caches = {
    async open(name) { return cache(name); },
    async keys() { return [...stores.keys()]; },
    async delete(name) { return stores.delete(name); },
  };
  const self = {
    registration:{scope},
    addEventListener(name, handler) { handlers.set(name, handler); },
    async skipWaiting() { skips++; },
    clients:{async claim() { claims++; }},
  };
  vm.runInNewContext(code, {self, caches, URL, Request, Set, Promise, fetch:network}, {filename:'sw.js'});
  function lifecycle(name) {
    let result;
    handlers.get(name)({waitUntil(p) { result = p; }});
    return result;
  }
  function request(path, {method='GET', mode='navigate'} = {}) {
    let result;
    handlers.get('fetch')({
      request:{url:new URL(path, scope).href, method, mode},
      respondWith(p) { result = p; },
    });
    return result;
  }
  return {root,index,old,shell,fetches,stores,request,install:()=>lifecycle('install'),
    activate:()=>lifecycle('activate'),offline(){online=false;},skips:()=>skips,claims:()=>claims};
}
test('canonical root and index alias navigate from a direct root response, even offline', async()=>{
  for (const scope of ['https://example.test/', 'https://example.test/preview/']) {
    const h = harness(scope);
    await h.install(); await h.activate();
    const before = h.fetches.length;
    for (const path of ['./','./index.html']) {
      const response=await h.request(path);
      assert.equal(response.redirected,false,'navigation must never receive a redirect-followed cached response');
      assert.equal(response.url,h.root);
    }
    const request = h.fetches.find(f=>f.url===h.root);
    assert.equal(request.redirect,'error','a redirected canonical root must not be precached');
    assert.equal(request.cache,'reload');
    assert.ok(!h.fetches.some(f=>f.url===h.index),'the redirect alias must not be fetched into the shell cache');
    const list=h.stores.get(h.shell);
    assert.equal(list.get(h.root).redirected,false);
    assert.ok(!list.has(h.index));
    h.offline();
    for (const path of ['./','./index.html','./?from=home']) {
      const response=await h.request(path);
      assert.equal(response.redirected,false);
      assert.equal(response.url,h.root);
    }
    assert.equal((await h.request('app.mjs',{mode:'cors'})).url,new URL('app.mjs',scope).href);
    assert.equal(h.fetches.length,before);
  }
});
test('install a new shell before pruning an old broken shell; leave unrelated caches alone', async()=>{
  const h=harness();
  const oldPayload={ok:true,redirected:true,url:h.root};
  h.stores.set(h.old,new Map([[h.index,oldPayload]]));
  h.stores.set('other-app-data',new Map([['data',{retained:true}]]));
  await h.install();
  assert.equal(h.skips(),1);
  assert.ok(h.stores.get(h.old).has(h.index),'old active cache remains during install');
  await h.activate();
  assert.equal(h.claims(),1);
  assert.ok(!h.stores.has(h.old));
  assert.equal(h.stores.get('other-app-data').get('data').retained,true);
  h.offline();
  assert.equal((await h.request('./')).redirected,false);
});
test('do not activate a new shell if the canonical root itself starts redirecting',async()=>{
  const h=harness(undefined,{redirectRoot:true});
  h.stores.set(h.old,new Map([[h.index,{redirected:true}]]));
  await assert.rejects(h.install(), /unexpected redirect/);
  assert.equal(h.skips(),0);
  assert.equal(h.claims(),0);
  assert.ok(h.stores.get(h.old).has(h.index));
});
test('do not return a redirected cached shell; fall back to normal navigation',async()=>{
  const h=harness(); await h.install();
  const entries=h.stores.values().next().value;
  const corrupt={ok:true,redirected:true,url:h.root};
  entries.set(h.root,corrupt);
  // Legacy workers look under the redirect alias instead of the canonical URL.
  if (entries.has(h.index)) entries.set(h.index,corrupt);
  const n=h.fetches.length;
  const response=await h.request('./');
  assert.equal(response.redirected,false);
  assert.equal(response.url,h.root);
  assert.equal(h.fetches.length,n+1);
});
test('non-static and non-GET requests remain outside the service worker cache',async()=>{
  const h=harness(); await h.install(); await h.activate();
  const entries=h.stores.values().next().value;
  const count=entries.size, n=h.fetches.length;
  assert.equal(h.request('api/data',{mode:'cors'}),undefined);
  assert.equal(h.request('app.mjs?data=synthetic',{mode:'cors'}),undefined);
  assert.equal(h.request('https://different.test/app.mjs',{mode:'cors'}),undefined);
  assert.equal(h.request('./',{method:'POST'}),undefined);
  assert.equal(entries.size,count);
  assert.equal(h.fetches.length,n);
});
