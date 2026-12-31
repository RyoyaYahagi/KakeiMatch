/* global navigator, document */
/*
 * Run against the local static server, with a clean Chromium profile and synthetic data.
 * PLAYWRIGHT_MODULE=/absolute/path/to/playwright/index.mjs CHROMIUM_EXECUTABLE=/path/to/chrome \
 * WEB_EVIDENCE_DIR=/path/to/empty/folder node web-app/tools/browser-smoke.mjs
 */
import assert from 'node:assert/strict';
import { mkdir,readFile,writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const playwright = process.env.PLAYWRIGHT_MODULE ? pathToFileURL(process.env.PLAYWRIGHT_MODULE).href : 'playwright';
const { chromium }=await import(playwright);
const evidence=process.env.WEB_EVIDENCE_DIR||await (await import('node:fs/promises')).mkdtemp(join(tmpdir(),'kakeimatch-web-smoke-'));
await mkdir(evidence,{recursive:true,mode:0o700});
const url=new URL('http://127.0.0.1:'+(process.env.PORT||4175)+'/');
const exe=process.env.CHROMIUM_EXECUTABLE;
const browser=await chromium.launch(exe?{executablePath:exe}:undefined);
const steps=[], errors=[], requests=[], failed=[];
const report={chromium:browser.version(),url:url.href,steps,errors,requests};
const end=(name)=>{steps.push(name);console.log('PASS',name);};
const image=await readFile(new URL('../icon-192.png',import.meta.url));
const syntheticFile={name:'synthetic-receipt.png',mimeType:'image/png',buffer:image};
const csvText=(date)=>[
  '利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日',
  [date,'木の実食堂','本人','PayPayクレジット','1回','1100','0','1100','1100','0','0',date].join(','),
  [date,'照合候補なしの店','本人','PayPayクレジット','1回','510','0','510','510','0','0',date].join(','),
].join('\r\n')+'\r\n';
const waitHeading=(p,name)=>p.getByRole('heading',{name,exact:true}).waitFor();
const pageLabel=(p,k)=>p.locator('#main').getByLabel(k,{exact:true});
const click=(p,name)=>p.locator('#main').getByRole('button',{name,exact:true}).click();
const dialogClick=(p,name)=>p.getByRole('dialog').getByRole('button',{name,exact:true}).click();
const tab=(p,id)=>p.locator('#navigation [data-id='+id+']').click();
const backend=(p)=>p.evaluate(async()=>{
  const l=await import('/lib/ledger.mjs');
  const store=await l.openLedger();
  try{const s=await store.read();return {...s,receiptDrafts:s.receiptDrafts.map(r=>({...r,image:r.image?{size:r.image.size,type:r.image.type}:null}))};}finally{store.close();}
});
async function appendViaUI(p,{kind='支出を手で入力',title='木の実食堂',value='1100',account,repeat}={}) {
  await tab(p,'add');await dialogClick(p,kind);
  await pageLabel(p,'金額（円）').fill(value);
  await pageLabel(p,kind==='収入'?'内容':'店名').fill(title);
  if(account)await pageLabel(p,'支払元').selectOption(account);
  await pageLabel(p,'カテゴリ').selectOption({label:kind==='収入'?'給与':'食費'});
  if(repeat)await pageLabel(p,'くり返し').selectOption(repeat);
  await click(p,'登録する');await waitHeading(p,'記録');
}
try {
  const ctx=await browser.newContext({viewport:{width:390,height:844},acceptDownloads:true,locale:'ja-JP',timezoneId:'Asia/Tokyo'});
  await ctx.route('**/*',route=>{
    const req=route.request(),u=new URL(req.url());
    if(u.origin!==url.origin||req.method()!=='GET') {
      failed.push({url:u.origin,method:req.method()});
      return route.abort();
    }
    requests.push(u.pathname);
    return route.continue();
  });
  const p=await ctx.newPage();p.on('pageerror',err=>errors.push(err.message));
  p.setDefaultTimeout(8000);
  await p.goto(url.href);await waitHeading(p,'ホーム');
  await p.waitForFunction(()=>!!navigator.serviceWorker.controller,{},{timeout:15000});
  assert.equal((await backend(p)).transactions.length,0);
  end('空の新規プロファイル・SW制御');
  await tab(p,'add');await dialogClick(p,'支出を手で入力');
  await click(p,'＋追加');
  const dialog=p.getByRole('dialog');
  await dialog.getByLabel('支払元の名前',{exact:true}).fill('検証用カード');
  await dialog.getByLabel('種類',{exact:true}).selectOption('credit_card');
  await dialogClick(p,'追加する');await dialog.waitFor({state:'hidden'});
  const card=(await backend(p)).accounts[0].id;
  await pageLabel(p,'金額（円）').fill('1100');await pageLabel(p,'店名').fill('木の実食堂');await pageLabel(p,'カテゴリ').selectOption({label:'食費'});
  await click(p,'登録する');await waitHeading(p,'記録');
  assert.match(await p.locator('.row-new').innerText(),/木の実食堂/);
  end('その場で支払元追加・支出登録・新規行強調');
  await appendViaUI(p,{kind:'収入',title:'検証用の収入',value:'20000',account:card,repeat:'monthly'});
  const beforeReceipt=await backend(p);
  assert.equal(beforeReceipt.transactions.length,2);assert.equal(beforeReceipt.schedules.length,1);
  assert.equal(beforeReceipt.schedules[0].postsTransaction,true);
  end('収入と自動登録のくり返し設定（当日二重計上なし）');
  await tab(p,'home');
  await p.locator('[data-action=income-toggle]').click();
  const incomeCat=p.locator('.cat-rows').getByRole('button',{name:/給与/});
  await incomeCat.click();
  assert.match(await p.locator('.nested').first().innerText(),/検証用の収入/);
  const expenseCat=p.locator('.cat-rows').getByRole('button',{name:/食費/});
  await expenseCat.click();
  assert.match(await p.locator('.nested').last().innerText(),/木の実食堂/);
  end('ホームの支出・収入カテゴリを画面内展開');
  await tab(p,'add');await dialogClick(p,'写真から');
  await p.getByLabel('レシート写真を選ぶ',{exact:true}).setInputFiles(syntheticFile);
  await p.getByAltText('選んだレシート写真').waitFor();
  assert.equal(await p.getByRole('button',{name:'AIで読み取る',exact:true}).isDisabled(),true);
  assert.equal((await backend(p)).receiptDrafts[0].image?.size,image.length);
  await pageLabel(p,'金額（円）').fill('628');await pageLabel(p,'店名').fill('小さな日用品店');await pageLabel(p,'カテゴリ').selectOption({label:'日用品'});
  await click(p,'登録する');await waitHeading(p,'記録');
  const afterReceipt=await backend(p);
  assert.equal(afterReceipt.receiptDrafts[0].image,null);assert.equal(afterReceipt.receiptDrafts[0].status,'registered');
  assert.equal(afterReceipt.transactions.length,3);
  end('レシート写真を端末保存→手入力→画像だけ削除');
  await p.locator('.row-new').click();await waitHeading(p,'記録の詳細');
  await click(p,'編集');await waitHeading(p,'記録を編集');
  await pageLabel(p,'メモ').fill('検証用メモ');
  await click(p,'変更を保存する');await waitHeading(p,'記録の詳細');
  await p.getByLabel('支出計算に含めない',{exact:true}).click();
  await p.waitForFunction(()=>document.querySelector('[data-input=exclude]').checked);
  const t=(await backend(p)).transactions.find(t=>t.payee==='小さな日用品店');
  assert.equal(t.excluded,true);assert.equal(t.note,'検証用メモ');
  await click(p,'記録を削除');await dialogClick(p,'削除する');await waitHeading(p,'記録');
  assert.equal((await backend(p)).transactions.length,2);
  await p.getByRole('button',{name:'元に戻す',exact:true}).click();
  await waitHeading(p,'記録の詳細');
  const restored=await backend(p);
  assert.equal(restored.transactions.find(r=>r.id===t.id).note,'検証用メモ');
  assert.equal(restored.receiptDrafts[0].image,null);
  end('明細詳細・編集・集計除外・削除Undoで写真は復活しない');
  const sourceDate=restored.transactions.find(r=>r.payee==='木の実食堂').date;
  // Use the format produced by the official card parser; this is an entirely synthetic file.
  const csv={name:'synthetic-paypay.csv',mimeType:'text/csv',buffer:Buffer.from(csvText(sourceDate.replaceAll('-','/')))};
  async function importCSV(){
    await tab(p,'check');await click(p,'カード明細を取り込む');
    await pageLabel(p,'明細サービス').selectOption('paypay');
    await pageLabel(p,'支払元').selectOption(card);
    await p.locator('#statement-file').setInputFiles(csv);
    await click(p,'取り込んで照合');await waitHeading(p,'確認');
  }
  await importCSV();
  let st=await backend(p);
  assert.equal(st.statements.length,2);
  assert.equal(st.matches.filter(m=>m.status==='matched').length,1);
  assert.equal(st.matches.filter(m=>m.status==='missing').length,1);
  await importCSV();st=await backend(p);assert.equal(st.statements.length,2);assert.equal(st.imports.length,1);
  await p.locator('#main').getByRole('button',{name:/照合候補なしの店/}).click();
  await click(p,'その場で登録');await click(p,'登録する');await waitHeading(p,'記録');
  st=await backend(p);assert.equal(st.matches.filter(m=>m.status==='matched').length,2);
  end('実CSV取り込み・自動照合・重複を追加せず・記録なしから登録');
  await tab(p,'settings');await click(p,'バックアップと復元');
  const dl=p.waitForEvent('download');
  await click(p,'バックアップを書き出す');
  const archive=join(evidence,'synthetic-browser-roundtrip.kmib');
  await (await dl).saveAs(archive);
  await p.getByText('バックアップファイルを作成しました。保存先をご確認ください。').waitFor();
  const bytes=await readFile(archive);assert.equal(bytes.subarray(0,4).toString('hex'),'504b0304');
  await appendViaUI(p,{title:'復元後に消える合成入力',value:'17',account:card});
  await tab(p,'settings');await click(p,'バックアップと復元');
  const rev=(await backend(p)).revision;
  await p.locator('#backup-file').setInputFiles({name:'invalid.kmib',mimeType:'application/octet-stream',buffer:Buffer.from('not a backup')});
  await p.getByText('バックアップを処理できませんでした。').waitFor();
  assert.equal((await backend(p)).revision,rev);
  await p.locator('#backup-file').setInputFiles(archive);
  await waitHeading(p,'復元する前に比較');
  assert.match(await p.locator('.compare').innerText(),/最後の記録/);
  await click(p,'バックアップを復元する');await dialogClick(p,'復元する');
  await p.getByText('バックアップの家計簿に切り替えました。').waitFor();
  const reloaded=await backend(p);
  assert.equal(reloaded.transactions.length,4);
  assert.deepEqual(reloaded.transactions.map(t=>t.amount).sort((a,b)=>a-b),[510,628,1100,20000]);
  await click(p,'変更前のデータに戻す');await dialogClick(p,'切り替える');
  await p.getByText('変更前の家計簿に切り替えました。').waitFor();
  assert.equal((await backend(p)).transactions.length,5);
  end('ZIP v3実ダウンロード→破損拒否・現状態保全→比較・復元→前世代へ戻す');
  await ctx.setOffline(true);await p.reload();await waitHeading(p,'ホーム');
  await appendViaUI(p,{title:'オフライン入力',value:'91',account:card});
  assert.equal((await backend(p)).transactions.some(t=>t.payee==='オフライン入力'),true);
  await p.reload();await waitHeading(p,'ホーム');
  assert.equal((await backend(p)).transactions.length,6);
  end('オフライン起動、支出登録、再読込後も保持');
  assert.deepEqual(failed,[]);assert.deepEqual(errors,[]);
  end('外部・POSTリクエストなし');
}finally{
  report.blockedRequests=failed;
  report.staticPaths=[...new Set(requests)];
  delete report.requests;
  await writeFile(join(evidence,'evidence.json'),JSON.stringify(report,null,2)+'\n');
  await browser.close();
  console.log('EVIDENCE',evidence);
}
