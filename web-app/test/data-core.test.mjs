import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {emptyState,seedDemo,makeTransaction,monthlyOverview,accountBalance,pruneReceiptImages,registerReceipt,
        deleteReceiptImages,validateReceiptImage} from '../lib/ledger.mjs';
import {exportBackup,readBackup,backupCounts} from '../lib/backup.mjs';
import {createNativeArchive,readNativeArchive,sha256,utf8} from '../lib/native-archive.mjs';
import {parseStatementCSV,importStatement,runMatching,resolveMatch,statementDigest} from '../lib/statements.mjs';
import initSqlJs from '../lib/vendor/sql-wasm.mjs';
const now='2026-12-31T10:00:00.000Z', date='2026-12-18';
const enc=new TextEncoder(), mockPhoto=()=>new Blob([new Uint8Array([137,80,78,71,13,10,26,10,0,1])],{type:'image/png'});
const cat={id:'food',name:'食費',kind:'expense'};
const month='2026-12';
const blank=()=>{
  const s=emptyState();
  s.accounts.push({id:'bank',name:'銀行',type:'bank',initialBalance:10000},
    {id:'card1',name:'楽天A',type:'credit_card',initialBalance:0,statementProvider:'rakuten_card'},
    {id:'card2',name:'楽天B',type:'credit_card',initialBalance:0,statementProvider:'rakuten_card'},
    {id:'vpass',name:'Vpass',type:'credit_card',initialBalance:0},
    {id:'paypay',name:'PayPay',type:'credit_card',initialBalance:0});
  s.categories.push(cat,{id:'salary',name:'給与',kind:'income'});return s;
};
const tx=(args={})=>makeTransaction({id:'tx',kind:'expense',date,amount:1250,accountId:'card1',categoryId:'food',payee:'合成店',note:'',...args});
const photoRow=(args={})=>({id:'photo',image:mockPhoto(),status:'pending',createdAt:now,updatedAt:now,
  fields:{payee:'合成店',date,amount:'1250',accountId:'card1',categoryId:'food'},...args});
const rakHeader=['利用日','利用店名・商品名','利用者','支払方法','利用金額','手数料/利息','支払総額','12月支払金額','当月請求額','12月繰越残高','新規サイン'].join(',');
const rakRow='2026/12/18,合成店,本人,1回払い,1250,0,1250,1250,1250,0,';
const smbc=['名義人,カード,12月','2026/12/18,合成店,1250,１,１,1250,',',,,,,1250,'].join('\r\n');
const payHeader=['利用日/キャンセル日','利用店名・商品名','利用者','決済方法','支払区分','利用金額','手数料','支払総額','当月支払金額','翌月以降繰越金額','調整額','当月お支払日'].join(',');
const payRow='2026/12/18,合成店,本人,PayPayクレジット,1回,1250,0,1250,1250,0,0,2027/1/27';
const rakText=(...r)=>[rakHeader,...r].join('\r\n');
const nativeV1=async(database,artifacts)=>{
  const files=[['household.sqlite',database],...Array.from(artifacts,([id,b])=>['artifacts/'+Buffer.from(id).toString('hex'),b])];
  const entries=await Promise.all(files.map(async([path,bytes])=>({path,size:bytes.length,sha256:await sha256(bytes)})));
  const m=utf8(JSON.stringify({format:'kakeimatch-ios-native-backup',formatVersion:1,schemaVersion:1,exportedAt:now,entries}));
  const head=Buffer.alloc(12);head.write('KMIOB001');head.writeUInt32BE(m.length,8);
  return new Blob([head,m,...files.map(x=>x[1])]);
};
const engine=()=>initSqlJs({locateFile:x=>new URL('../lib/vendor/'+x,import.meta.url).href});
test('integer money, signed balances and no contribution from adjustments or ignored spending',()=>{
  const s=blank();
  s.transactions.push(tx({amount:1250,splits:[{id:'split-a',amount:750,categoryId:'food'},{id:'split-b',amount:500,categoryId:null}]}),
    tx({id:'ex',amount:120,excluded:true}),tx({id:'fee',kind:'adjustment',amount:100,delta:-100,accountId:'bank',categoryId:null}),
    tx({id:'move',kind:'transfer',amount:500,accountId:'bank',toAccountId:'card1',categoryId:null}),
    tx({id:'salary-tx',kind:'income',accountId:'bank',categoryId:'salary',amount:2000}));
  s.budgets.push({id:'budget',categoryId:'food',month:'default',amount:5000});
  const v=monthlyOverview(s,month);
  assert.equal(v.income,2000);assert.equal(v.expense,1250);assert.equal(v.net,750);
  assert.equal(v.budget.items[0].remaining,4250);
  assert.equal(accountBalance(s,'bank'),11400);assert.equal(accountBalance(s,'card1'),-870);
  assert.throws(()=>tx({amount:1.2}),/整数/);
  assert.throws(()=>tx({date:'2026-02-30'}),/日付/);
  assert.throws(()=>tx({kind:'transfer',toAccountId:'card1'}),/異なる/);
});
test('receipt registration removes only in-app photo; TTL follows latest activity and excludes active draft',async()=>{
  const s=blank();
  const old='2026-12-01T10:00:00.000Z',younger='2026-12-01T10:00:00.001Z';
  s.receiptDrafts.push(photoRow({id:'cut',createdAt:old,updatedAt:old}),photoRow({id:'young',createdAt:old,updatedAt:younger}),
    photoRow({id:'today',createdAt:old,updatedAt:old,draftUpdatedAt:now}),photoRow({id:'active',createdAt:old,updatedAt:old}),
    photoRow({id:'processing',status:'processing',createdAt:old,updatedAt:old}),photoRow({id:'legacy',status:'registered',transactionId:'prior',createdAt:old,updatedAt:old}));
  const original=s.receiptDrafts[0].fields;
  assert.equal(pruneReceiptImages(s,new Date(now),{activeDraftId:'active'}),1);
  assert.equal(s.receiptDrafts[0].fields,original);
  assert.equal(s.receiptDrafts[0].image,null);
  assert.ok(s.receiptDrafts[1].image&&s.receiptDrafts[2].image&&s.receiptDrafts[3].image&&s.receiptDrafts[4].image);
  assert.equal(deleteReceiptImages(s),1);assert.equal(s.receiptDrafts[5].image,null);
  assert.throws(()=>registerReceipt(s,'young',{...tx(),amount:NaN}),/整数/);
  assert.ok(s.receiptDrafts[1].image);
  registerReceipt(s,'young',tx());
  assert.equal(s.receiptDrafts[1].image,null);assert.equal(s.receiptDrafts[1].status,'registered');
  assert.equal(s.transactions.length,1);assert.equal(s.transactions[0].receiptId,'young');
  assert.throws(()=>registerReceipt(s,'young',tx()),/登録/);
  assert.equal(await validateReceiptImage(mockPhoto()).then(x=>x.type),'image/png');
  await assert.rejects(()=>validateReceiptImage(new Blob(['x'],{type:'image/png'})),/一致/);
});
test('native statement parser paths, strict vendor formats and UTF-8/CP932 boundaries',()=>{
  const r=parseStatementCSV(rakText(rakRow),'rakuten');
  assert.equal(r.length,1);assert.equal(r[0].amount,1250);assert.equal(r[0].date,date);
  const n=JSON.stringify(['rakuten_card','purchase',date,'合成店','1250','1回払い']);
  assert.equal(r[0].fingerprint,createHash('sha256').update(n).digest('hex'));
  assert.equal(statementDigest(enc.encode('abc')),createHash('sha256').update('abc').digest('hex'));
  assert.equal(parseStatementCSV(smbc,'smbc')[0].provider,'smbc_card');
  // CP932 encoding of full-width １ is 0x82 0x50. All other fields below are ASCII.
  const cp932=new Uint8Array(Buffer.concat([Buffer.from('holder,card,12\r\n2026/12/18,SYNTH,1250,'),Buffer.from([0x82,0x50,0x2c,0x82,0x50]),
    Buffer.from(',1250,\r\n,,,,,1250,')]));
  assert.equal(parseStatementCSV(cp932,'smbc')[0].payee,'SYNTH');
  const pp=parseStatementCSV(payHeader+'\n'+payRow,'paypay')[0];
  assert.equal(pp.provider,'paypay_card');
  assert.equal(pp.postedDate,undefined); // The CSV column is the payment due date, not a posting date.
  const feeInvalid=payRow.replace(',0,1250,1250,0,0,',',01,1250,1250,0,0,');
  const bad=parseStatementCSV(payHeader+'\n'+feeInvalid,'paypay');
  assert.equal(bad.length,0);assert.equal(bad.reviewRows.length,1);
  assert.throws(()=>parseStatementCSV(rakText(rakRow),'paypay'),/PayPay/);
  assert.throws(()=>parseStatementCSV(new Uint8Array([255,100]),'rakuten'),/文字コード/);
  assert.throws(()=>parseStatementCSV(rakHeader+'\n"broken','rakuten'),/引用符/);
  assert.throws(()=>parseStatementCSV(smbc.replace(',,,,,1250,',',,,,,99,'),'smbc'),/合計/);
});
test('import preserves identical distinct purchases and stops same-card repeats; different card is independent',()=>{
  const s=blank(),r=parseStatementCSV(rakText(rakRow,rakRow),'rakuten');
  assert.deepEqual(r.map(x=>x.duplicateOrdinal),[1,2]);
  assert.equal(importStatement(s,r,{provider:'rakuten',accountId:'card1'}).added,2);
  assert.equal(importStatement(s,r,{provider:'rakuten',accountId:'card1'}).duplicates,2);
  assert.equal(importStatement(s,r,{provider:'rakuten',accountId:'card2'}).added,2);
  assert.equal(new Set(s.statements.map(x=>x.id)).size,4);
  assert.equal(s.transactions.length,0);
  assert.throws(()=>importStatement(s,r,{provider:'rakuten',accountId:'bank'}),/カード/);
});
test('unique local matching and ambiguous same purchases do not auto-link; user decisions persist',()=>{
  const s=blank(),r=parseStatementCSV(rakText(rakRow),'rakuten');
  importStatement(s,r,{provider:'rakuten',accountId:'card1'});
  s.transactions.push(tx());
  assert.equal(runMatching(s).matched,1);
  const st=s.statements[0];
  resolveMatch(s,st.id,'different');assert.equal(runMatching(s).unmatched,1);
  assert.equal(s.matches[0].action,'different');
  resolveMatch(s,st.id,'same','tx');assert.equal(s.matches[0].transactionId,'tx');
  const q=blank();q.transactions.push(tx());
  importStatement(q,parseStatementCSV(rakText(rakRow,rakRow),'rakuten'),{provider:'rakuten',accountId:'card1'});
  assert.equal(runMatching(q).review,2);
  resolveMatch(q,q.statements[0].id,'same','tx');
  assert.throws(()=>resolveMatch(q,q.statements[1].id,'same','tx'),/照合済み/);
  resolveMatch(q,q.statements[1].id,'ignore');
  assert.equal(runMatching(q).matched,1);
  assert.equal(q.matches[1].status,'ignored');
});
test('v3 to v1/v2 embedded round-trip and back to v3, with actual SQLite and byte-identical originals',async()=>{
  const s=seedDemo(emptyState(),month),ledgerAccounts=s.accounts;
  s.transactions.push(tx({id:'w-transfer',kind:'transfer',accountId:ledgerAccounts[0].id,toAccountId:ledgerAccounts[2].id,categoryId:null}),
    tx({id:'w-adjustment',kind:'adjustment',accountId:ledgerAccounts[0].id,amount:17,delta:-17,categoryId:null}));
  s.receiptDrafts.push(photoRow({fields:{payee:'合成店',date,amount:'1250',accountId:ledgerAccounts[1].id,categoryId:s.categories[0].id}}));
  const r=parseStatementCSV(rakText(rakRow),'rakuten');
  importStatement(s,r,{provider:'rakuten',accountId:ledgerAccounts[1].id});
  const exported=await exportBackup(s,{exportedAt:now});
  const archive=await readNativeArchive(exported);
  assert.equal(archive.manifest.formatVersion,3);
  assert.equal(archive.artifacts.size,2);
  const SQL=await engine(),db=new SQL.Database(archive.database);
  let embedded;
  try {
    assert.equal(db.exec('PRAGMA user_version')[0].values[0][0],4);
    const groups=db.exec('SELECT CAST(json AS TEXT) FROM objects WHERE collection=?',["groups"])[0].values.map(([j])=>JSON.parse(j));
    assert.equal(groups.flatMap(g=>g.categoryIds).length,s.categories.length);
    assert.deepEqual(db.exec('SELECT length(payload) FROM artifacts ORDER BY id')[0].values,[[0],[0]]);
    for(const [id,b]of archive.artifacts)db.run('UPDATE artifacts SET payload=? WHERE id=?',[b,id]);
    embedded=db.export();
  } finally {db.close();}
  const forms=[await nativeV1(embedded,archive.artifacts),await createNativeArchive(embedded,archive.artifacts,now,2),exported];
  for(let i=0;i<forms.length;i++){
    const result=await readBackup(forms[i]);
    assert.equal(result.version,i+1);
    assert.deepEqual(result.counts,backupCounts(s));
    const re=await readNativeArchive(await exportBackup(result.state,{exportedAt:now}));
    for(const [id,b]of re.artifacts)assert.deepEqual(b,archive.artifacts.get(id));
    assert.equal(accountBalance(result.state,ledgerAccounts[0].id),accountBalance(s,ledgerAccounts[0].id));
    assert.equal(result.state.transactions.find(t=>t.id==='w-transfer').toAccountId,ledgerAccounts[2].id);
  }
});
test('archive truncation, checksum, unrelated ZIP, future format and invalid calendar fail closed',async()=>{
  const s=blank(), good=await exportBackup(s,{exportedAt:now});
  await assert.rejects(()=>readBackup(good.slice(0,good.size-3)),/データは変更/);
  const malformed=new Uint8Array(await good.arrayBuffer());malformed[60]^=32;
  await assert.rejects(()=>readBackup(new Blob([malformed])),/チェックサム|不正/);
  await assert.rejects(()=>readBackup(new Blob(['ordinary json that was renamed .kmib'])),/バックアップ/);
  const a=await readNativeArchive(good);
  const bad=await createNativeArchive(a.database,new Map(),now,3);
  assert.equal((await readBackup(bad)).version,3);
  const content=new Uint8Array(await good.arrayBuffer());
  assert.equal(content[0],80); assert.equal(content[1],75);
  await assert.rejects(()=>exportBackup(s,{exportedAt:'2026-02-30T10:00:00Z'}),/不正/);
});

const rawRows=(SQL,database)=>{
  const db=new SQL.Database(database);
  try {
    return db.exec('SELECT collection,id,ordinal,CAST(json AS TEXT) FROM objects ORDER BY collection,ordinal,id')[0].values
      .map(([col,id,ordinal,json])=>({col,id,ordinal,value:JSON.parse(json)}));
  } finally {db.close();}
};
test('unchanged native snapshot preserves receipt details and nil timestamps independently of its ledger row',async()=>{
  const s=blank();
  s.transactions.push(tx({note:'取引だけのメモ'}),tx({id:'same-date-transfer',kind:'transfer',accountId:'bank',toAccountId:'card1',amount:200,categoryId:null}));
  s.receiptDrafts.push(photoRow({status:'registered',transactionId:'tx'}));
  const SQL=await engine(), initial=await readNativeArchive(await exportBackup(s,{exportedAt:now})),db=new SQL.Database(initial.database);
  let newDB;
  try {
    const edits=rawRows(SQL,initial.database);
    for(const item of edits.filter(r=>r.col==='transactions')) {
      delete item.value.updatedAt;
      db.run('UPDATE objects SET json=? WHERE collection=? AND id=?',[utf8(JSON.stringify(item.value)),item.col,item.id]);
    }
    const receipt=edits.find(r=>r.col==='receipts');
    receipt.value.confirmedValue.memo='レシートの元メモ';
    db.run('UPDATE objects SET json=? WHERE collection=? AND id=?',[utf8(JSON.stringify(receipt.value)),receipt.col,receipt.id]);
    newDB=db.export();
  } finally {db.close();}
  const native=await createNativeArchive(newDB,initial.artifacts,now);
  const loaded=await readBackup(native);
  const again=await readNativeArchive(await exportBackup(loaded.state,{exportedAt:now}));
  assert.deepEqual(rawRows(SQL,newDB),rawRows(SQL,again.database));
  for(const [id,b]of again.artifacts)assert.deepEqual(b,initial.artifacts.get(id));
});
test('v3 refuses backup with valid archive digests but hidden or inconsistent database originals',async()=>{
  const s=blank();s.receiptDrafts.push(photoRow());
  const a=await readNativeArchive(await exportBackup(s,{exportedAt:now}));
  const SQL=await engine(),db=new SQL.Database(a.database);
  let duplicate;
  try {
    for(const [id,b]of a.artifacts)db.run('UPDATE artifacts SET payload=? WHERE id=?',[b,id]);
    duplicate=db.export();
  } finally {db.close();}
  await assert.rejects(()=>createNativeArchive(duplicate,a.artifacts,now,3).then(readBackup),/重複/);
  await assert.rejects(()=>createNativeArchive(a.database,new Map(),now,3).then(readBackup),/原本の件数/);
});

test('native manualStatementIds preserves the Web manual hold across kmib and prevents a later automatic match',async()=>{
  const s=blank(),rows=parseStatementCSV(rakText(rakRow),'rakuten');
  s.settings={theme:'dark',receiptMaskingEnabled:false};
  importStatement(s,rows,{provider:'rakuten',accountId:'card1'});
  s.transactions.push(tx());
  const id=s.statements[0].id;
  runMatching(s); resolveMatch(s,id,'different');
  const blob=await exportBackup(s,{exportedAt:now});
  const z=await readNativeArchive(blob),SQL=await engine();
  const service=rawRows(SQL,z.database).find(r=>r.col==='service-state').value.reconciliation;
  assert.deepEqual(service.manualStatementIds,[id]); assert.deepEqual(service.resolutions,[]);
  const restored=(await readBackup(blob)).state;
  assert.equal(restored.settings.theme,'dark');assert.equal(restored.settings.receiptMaskingEnabled,false);
  assert.equal(restored.matches[0].statementId,id);
  assert.equal(restored.matches[0].action,'different');
  assert.equal(runMatching(restored).matched,0);
  assert.equal(restored.matches[0].status,'missing');
  resolveMatch(restored,id,'same','tx');
  const finalized=(await readBackup(await exportBackup(restored,{exportedAt:now}))).state;
  assert.equal(finalized.matches[0].status,'matched');
});
