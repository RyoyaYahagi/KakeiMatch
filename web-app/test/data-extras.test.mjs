import test from 'node:test';
import assert from 'node:assert/strict';
import {emptyState,makeTransaction,validateState,requiresSamePaymentSource} from '../lib/ledger.mjs';
import {exportBackup,readBackup} from '../lib/backup.mjs';
import {scheduleNextDate,scheduleOccurrenceDates,generateRecurring,previewRecurring,recordScheduleChange,undoRecurringGeneration,
  parseMoneyForwardCSV,suggestMoneyForwardMappings,previewMoneyForward,applyMoneyForward,undoMoneyForward,
  saveCategoryRule,suggestCategory,applyCategoryRules,allocateReceipt,recordTransactionEdit} from '../lib/extras.mjs';
import {parseStatementCSV,importStatement,runMatching,resolveMatch} from '../lib/statements.mjs';
import {savePayroll} from '../lib/payroll.mjs';

const now='2026-12-31T10:00:00.000Z';
const opts={today:'2026-12-31',now};
const blank=()=>{
  const s=emptyState();
  s.accounts.push({id:'bank',name:'合成銀行',type:'bank',initialBalance:0},{id:'card',name:'合成カード',type:'credit_card',initialBalance:0},
    {id:'othercard',name:'別カード',type:'credit_card',initialBalance:0});
  s.categories.push({id:'food',name:'食費',kind:'expense'},{id:'daily',name:'日用品',kind:'expense'},{id:'salary',name:'給与',kind:'income'});
  return s;
};
const expense=(v={})=>makeTransaction({id:'purchase',kind:'expense',date:'2026-12-23',payee:'合成スーパー',accountId:'bank',categoryId:'food',amount:1250,createdAt:now,updatedAt:now,...v});
const schedule=(v={})=>({id:'sched',name:'合成定期',kind:'expense',amount:1000,accountId:'bank',categoryId:'food',frequency:'monthly',
  startDate:'2026-08-31',nextDate:'2026-10-31',postsTransaction:true,...v});
const rt=async s=>(await readBackup(await exportBackup(s,{exportedAt:now}))).state;

test('iOS day-of-month and leap-year recurrence: skip nonexistent days, keep today inclusive',()=>{
  assert.equal(scheduleNextDate('2026-01-31','monthly','2026-02-01'),'2026-03-31');
  assert.equal(scheduleNextDate('2024-02-29','yearly','2025-02-28'),'2028-02-29');
  assert.equal(scheduleNextDate('2026-12-24','weekly','2026-12-31'),'2026-12-31');
  assert.deepEqual(scheduleOccurrenceDates('2026-09-30','monthly','2026-09-30','2026-12-31'),['2026-09-30','2026-10-30','2026-11-30','2026-12-30']);
});
test('automatic overdue catch-up, consumed days, later edits and missing references: no duplicate or unsafe undo',async()=>{
  let s=blank();const active=schedule();s.schedules.push(active,schedule({id:'blocked',name:'口座なし',accountId:'removed'}));
  recordScheduleChange(s,active,'create',{now});
  const p=previewRecurring(s,{...opts,includePast:'automatic'});
  assert.deepEqual(p[0].dates,['2026-10-31','2026-12-31']);assert.ok(p[1].blocked);
  const g=generateRecurring(s,{...opts,includePast:'automatic'});
  assert.equal(g.created.length,2);assert.equal(g.blocked.length,1);assert.equal(s.schedules[1].nextDate,'2026-10-31');
  s.transactions[0].note='後で編集';s.transactions[0].updatedAt='2026-12-31T10:10:00.000Z';
  // Remove the blocked source before native backup; an invalid account reference is not exportable.
  s.schedules.pop();
  s=await rt(s);
  assert.equal(s.scheduleAudits.length,1);assert.equal(s.recurringHistory.length,2);
  const u=undoRecurringGeneration(s,g.generations[0].id,{now});
  assert.deepEqual(u,{removed:1,retained:1,alreadyUndone:false});
  assert.equal(s.transactions[0].note,'後で編集');
  assert.equal(generateRecurring(s,{...opts,includePast:'all'}).created.filter(t=>t.date>='2026-10-31').length,0);
  const r=await rt(s);assert.ok(r.recurringHistory.some(o=>o.date==='2026-12-31'));
  assert.equal(generateRecurring(r,{...opts,includePast:'automatic'}).created.length,0);
});
test('rule suggestion honors explicit input, disabled/unclassified and native override roundtrip',async()=>{
  let s=blank();
  saveCategoryRule(s,{targetType:'merchant',name:'  ＡＢＣ　店 ',categoryId:'food'});
  saveCategoryRule(s,{targetType:'item',name:'石鹸',categoryId:'daily'});
  assert.equal(suggestCategory(s,{payee:'abc 店'}),'food');
  assert.equal(suggestCategory(s,{payee:'ABC 店',items:[{name:'石鹸'}]}),'daily');
  assert.equal(applyCategoryRules(s,expense({payee:'ABC 店',categoryId:'daily'})).categoryId,'daily');
  assert.equal(applyCategoryRules(s,expense({payee:'ABC 店',categoryId:null,ruleOptOut:true})).categoryId,null);
  s=await rt(s);assert.equal(suggestCategory(s,{payee:'ＡＢＣ 店'}),'food');
  saveCategoryRule(s,{targetType:'merchant',name:'ABC 店',enabled:false});
  assert.equal(suggestCategory(s,{payee:'ABC 店'}),null);
  s=await rt(s);assert.equal(suggestCategory(s,{payee:'ABC 店'}),null);
});
const mfHeader='計算対象,日付,内容,金額（円）,保有金融機関,大項目,中項目,メモ,振替,ID';
const mfSource=[mfHeader,
  '1,2026/12/23,合成スーパー,-1250,合成銀行,食費,食料品,,0,synthetic-a',
  '1,2026/12/24,合成店B,-1500,合成銀行,食費,食料品,,0,synthetic-b',
  '1,2026/12/25,合成店C,-1700,合成銀行,食費,食料品,,0,synthetic-c',
  '1,2027/01/01,未来,-90,合成銀行,食費,食料品,,0,synthetic-future',
  '1,2026/12/25,振替,-80,合成銀行,振替,,,1,synthetic-transfer',
  '0,2026/12/25,除外,-70,合成銀行,食費,食料品,,0,synthetic-excluded'].join('\r\n');
test('MF preview and explicit duplicate resolution, native roundtrip, edited and linked undo protection',async()=>{
  let s=blank();s.transactions.push(expense());
  const parsed=parseMoneyForwardCSV('\uFEFF'+mfSource,{today:opts.today});assert.equal(parsed.encoding,'utf-8-bom');
  assert.equal(parsed.transactions.length,3);assert.equal(parsed.excludedRows.length,3);
  const maps=suggestMoneyForwardMappings(s,parsed.transactions), rows=parsed.transactions,p=previewMoneyForward(s,rows,maps,{},opts);
  assert.deepEqual(p.map(x=>x.status),['review','ready','ready']);
  assert.throws(()=>applyMoneyForward(s,rows,maps,{},opts),/未解決/);
  const choices={[p[0].importedId]:{separate:{}}};
  const batch=applyMoneyForward(s,rows,maps,choices,{...opts,id:'mf-batch'});
  assert.equal(batch.rows.filter(r=>r.status==='created').length,3);assert.equal(s.transactions.length,4);
  const [a,b,c]=batch.rows.map(x=>x.transaction.id);
  s.transactions.find(t=>t.id===a).note='後で編集';
  s.receiptDrafts.push({id:'linked',transactionId:b,status:'registered',createdAt:now,updatedAt:now,image:null,fields:{}});
  s=await rt(s);
  assert.equal(s.moneyForward.length,1);
  const result=undoMoneyForward(s,batch.id,{now});assert.equal(result.retained,2);assert.equal(result.removed,1);
  assert.ok(s.transactions.find(t=>t.id===a));assert.ok(s.transactions.find(t=>t.id===b));assert.ok(!s.transactions.find(t=>t.id===c));
  assert.ok(s.transactions.find(t=>t.id==='purchase'));
  const again=previewMoneyForward(s,rows,maps,{},opts);
  assert.deepEqual(again.map(x=>x.status),['duplicate','duplicate','duplicate']);
  const after=await rt(s);assert.equal(after.moneyForward[0].status,'undone');
});
test('tax allocation, targeted discount, integer category shares and strict entered totals',()=>{
  const items=[{id:'i1',name:'品目A',amountYen:1000,categoryId:'food',taxRatePercent:8},{id:'i2',name:'品目B',amountYen:700,categoryId:'daily',taxRatePercent:10}];
  const adjustments=[{id:'adj',label:'値引',amountYen:-100,targetItemId:'i1'}];
  const taxes=[{ratePercent:8,taxableAmountYen:900,taxAmountYen:72},{ratePercent:10,taxableAmountYen:700,taxAmountYen:70}];
  assert.deepEqual(allocateReceipt({categoryId:'food',items,adjustments,taxes,totalAmountYen:1742}),[{categoryId:'food',amountYen:972},{categoryId:'daily',amountYen:770}]);
  assert.throws(()=>allocateReceipt({categoryId:'food',items:[items[0]],taxAmountYen:80,totalAmountYen:1040}),/合計/);
  assert.deepEqual(allocateReceipt({categoryId:'food',items:[items[0]],taxAmountYen:80,totalAmountYen:1080}),[{categoryId:'food',amountYen:1080}]);
});
test('signed edit and receipt tax draft roundtrip records exact before/after and no photo in edit audit',async()=>{
  let s=blank(),before=expense(),after=expense({amount:1100,splits:[{id:'charge',categoryId:'food',amount:1200,signedAmount:-1200,note:'品目'},
    {id:'refund',categoryId:'daily',amount:100,signedAmount:100,note:'値引'}]});
  s.transactions.push(after);recordTransactionEdit(s,before,after,{now});
  s.receiptDrafts.push({id:'draft',status:'pending',createdAt:now,updatedAt:now,image:null,fields:{
    payee:'合成店',date:'2026-12-23',amount:'1080',categoryId:'food',accountId:'bank',
    splits:[{id:'item',note:'合成品目',amount:'1000',categoryId:'food',taxRate:'8'}],
    adjustments:[{id:'discount',label:'値引',amount:'-20',targetItemId:'item'}],
    taxes:[{rate:'8',base:'1000',amount:'80'}],taxAmount:'80'}});
  s=await rt(s);
  assert.equal(s.transactions[0].splits[1].signedAmount,100);assert.equal(s.editHistory[0].before[0].amount,1250);
  const fields=s.receiptDrafts[0].fields;assert.equal(Number(fields.splits[0].amount),1000);
  assert.equal(Number(fields.adjustments[0].amount??fields.adjustments[0].amountYen),-20);
  assert.equal(Number(fields.taxes[0].amount??fields.taxes[0].taxAmountYen),80);
});
const statementHeader='利用日,利用店名・商品名,利用者,支払方法,利用金額,手数料/利息,支払総額,12月支払金額,当月請求額,12月繰越残高,新規サイン';
const oneStatement=()=>parseStatementCSV(statementHeader+'\n2026/12/25,合成スーパー,本人,1回払い,1250,0,1250,1250,1250,0,','rakuten');
const reconciliation=(txs)=>{const s=blank();s.transactions.push(...txs);importStatement(s,oneStatement(),{provider:'rakuten',accountId:'card'});return s;};
test('ported matching: nearby date, amount discrepancy, source setting, exact-amount merchant guard and durable pair rejection',async()=>{
  let s=reconciliation([expense({accountId:'card'})]);assert.equal(runMatching(s).matched,1);
  s=reconciliation([expense({accountId:'card',amount:1190})]);assert.equal(runMatching(s).review,1);assert.equal(s.matches[0].candidateDetails[0].amountDeltaYen,60);
  s=reconciliation([expense({accountId:'othercard'})]);assert.equal(runMatching(s).review,1);
  s.settings.requireSamePaymentSourceForAutoMatch=false;s.settings.requireSamePaymentSourceForAutoMatchDefaultMigrated=true;
  assert.equal(runMatching(s).matched,1);
  s=reconciliation([expense({accountId:'card',payee:'XYZ航空便'})]);assert.equal(runMatching(s).matched,0);
  s=reconciliation([expense({accountId:'card'}),expense({id:'other',accountId:'othercard'})]);assert.equal(runMatching(s).review,1);
  const st=s.statements[0];resolveMatch(s,st.id,'different','purchase');
  assert.equal(s.reconciliationRejections.length,1);s=await rt(s);assert.equal(s.reconciliationRejections.length,1);
  assert.equal(runMatching(s).matched,0);assert.ok(s.matches[0].manual);
  s.settings.requireSamePaymentSourceForAutoMatch=false;delete s.settings.requireSamePaymentSourceForAutoMatchDefaultMigrated;
  assert.equal(requiresSamePaymentSource(s),true);s.settings.requireSamePaymentSourceForAutoMatchDefaultMigrated=true;
  assert.equal(requiresSamePaymentSource(s),false);
});
test('AEON native CSV structure recognizes a normal purchase, refuses unsupported claims',()=>{
  const row=(...x)=>[...x,...Array(9-x.length).fill('')].join(',');
  const csv=[row('ご利用カード','テスト専用'),row('今回ご請求金額','1250'),row('お支払い日','2027/1/1'),row('ご指定口座'),
    row('金融機関','支店','口座番号','名義人'),row('合成銀行','合成支店','0000','合成名義'),
    row('ご利用明細'),row('ご利用日','利用者区分','ご利用先','支払方法','','','ご利用金額','備考'),
    row('261225','本人','合成店','１回','','','1250'),
    row('分割・ボーナス払い明細'),row('ご利用日','ご利用先','支払回数','ご利用金額','実質年率','お支払い総額','今回ご請求金額','内手数料','今回回数')].join('\r\n');
  const parsed=parseStatementCSV(csv,'aeon');assert.equal(parsed.length,1);assert.equal(parsed[0].provider,'aeon_card');
  assert.equal(parsed[0].amount,1250);assert.equal(parsed[0].date,'2026-12-25');
  assert.throws(()=>parseStatementCSV(csv.replace('今回ご請求金額,1250','今回ご請求金額,10'),'aeon'),/合計/);
});
test('native payroll structured data only, orphan links survive, invalid shape/photo rejected',async()=>{
  let s=blank();
  const tx=savePayroll(s,{employerName:'合成製作所',paymentDate:'2026-12-25',payType:'salary',payPeriod:'12月',grossPay:'2000',netPay:'1500',
    deductions:{totalYen:'500'},allowances:[{name:'通勤手当',amount:'10'}],categoryId:'salary',accountId:'bank',reviewed:true},{id:'payroll-synthetic',now});
  validateState(s);
  s=await rt(s);assert.equal(s.payroll[0].actualTransactionId,tx.id);
  s.transactions=[];validateState(s);s=await rt(s);assert.equal(s.payroll[0].actualTransactionId,tx.id);
  const t=structuredClone(s);t.payroll[0].confirmed.allowances={};assert.throws(()=>validateState(t),/給与明細/);
  const p=structuredClone(s);p.payroll[0].photo='binary';assert.throws(()=>validateState(p),/給与明細/);
  await assert.rejects(()=>exportBackup(p,{exportedAt:now}),/給与明細/);
});
test('native edit audit prevents undo even if visible values return to the original',async()=>{
  let s=blank();
  const parsed=parseMoneyForwardCSV([mfHeader,'1,2026/12/25,合成店C,-1700,合成銀行,食費,食料品,,0,synthetic-c'].join('\n'),{today:opts.today});
  const rows=parsed.transactions,maps=suggestMoneyForwardMappings(s,rows);
  const batch=applyMoneyForward(s,rows,maps,{},opts);
  s=await rt(s);
  const original=s.transactions[0],changed={...original,updatedAt:'2026-12-31T11:00:00.000Z'};
  s.transactions[0]=changed;recordTransactionEdit(s,original,changed,{now});
  s=await rt(s);
  assert.equal(s.transactions[0].updatedAt,changed.updatedAt);
  // Even if an explicit edit returns the financial values to their original form,
  // the ledger's native edit history still prevents an unsafe batch undo.
  s.transactions[0].updatedAt=original.updatedAt;
  assert.equal(undoMoneyForward(s,batch.id,{now}).retained,1);
});
