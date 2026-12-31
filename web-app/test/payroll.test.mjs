import test from 'node:test';
import assert from 'node:assert/strict';
import {emptyState} from '../lib/ledger.mjs';
import {hasPayrollDuplicate, PayrollDuplicate, payrollTotals, savePayroll, validatePayrollFields} from '../lib/payroll.mjs';
import {payrollBreakdown, payrollMaskRectangle, selectedPhotoType} from '../features/payroll.mjs';

const now='2026-12-31T00:00:00.000Z';
const account='synthetic-bank', category='synthetic-pay-category';
function fixture(){
  const s=emptyState();
  s.accounts.push({id:account,name:'検証銀行',type:'bank',closed:false});
  s.categories.push({id:category,name:'給与',kind:'income',hidden:false});
  return s;
}
function fields(overrides={}){
  return {employerName:'合成合同会社',paymentDate:'2026-12-25',netPay:'１８０,０００',payType:'salary',
    payPeriod:'12月分',grossPay:'200000',deductions:{incomeTaxYen:'12500',otherYen:'2500',totalYen:'20000'},
    allowances:[{name:'基本給',amount:'190000'},{name:'通勤手当',amount:'10000'}],
    reviewed:true,accountId:account,categoryId:category,...overrides};
}
test('給与: 手取り・総支給・控除と支給項目をnative wireへ変換し計算',()=>{
  const c=validatePayrollFields(fields());
  assert.deepEqual(c,{documentKind:'pay_slip',employerName:'合成合同会社',paymentDate:'2026-12-25',
    payType:'salary',payPeriod:'12月分',grossPayYen:200000,netPayYen:180000,
    deductions:{incomeTaxYen:12500,otherYen:2500,totalYen:20000},
    allowances:[{name:'基本給',amountYen:190000},{name:'通勤手当',amountYen:10000}],warnings:[]});
  assert.deepEqual(payrollTotals(c),{componentAllowance:200000,componentDeduction:15000,calculatedNet:180000,
    unequalNet:false,excessDeduction:false,excessAllowance:false});
});
test('給与: 3値不一致・控除超過・支給超過は保存前に拒否、内訳未記載は認める',()=>{
  assert.throws(()=>validatePayrollFields(fields({netPay:'179999'})),/一致しません/);
  assert.throws(()=>validatePayrollFields(fields({deductions:{otherYen:'20001',totalYen:'20000'}})),/控除合計を超え/);
  assert.throws(()=>validatePayrollFields(fields({allowances:[{name:'仮',amount:'200001'}]})),/総支給額を超え/);
  const c=validatePayrollFields(fields({payPeriod:'',grossPay:'',deductions:{totalYen:''},allowances:[]}));
  assert.equal(Object.hasOwn(c,'grossPayYen'),false);
  assert.equal(Object.hasOwn(c,'payPeriod'),false);
  assert.deepEqual(c.deductions,{});
  assert.equal(payrollTotals(c).calculatedNet,undefined);
});
test('給与: 暦外、小数・0・桁溢れ・不整合なカンマ・識別情報・30超支給行は拒否',()=>{
  for(const key of ['0','150.5','-1','1e2','1,23','9007199254740992'])assert.throws(()=>validatePayrollFields(fields({netPay:key})),/整数/);
  assert.throws(()=>validatePayrollFields(fields({paymentDate:'2026-02-29'})),/支給日/);
  assert.throws(()=>validatePayrollFields(fields({employerName:'０１２３４５６'})),/個人識別/);
  assert.throws(()=>validatePayrollFields(fields({payPeriod:'口座番号'})),/個人識別/);
  assert.throws(()=>validatePayrollFields(fields({employerName:'検証\n株式会社'})),/個人識別/);
  assert.throws(()=>validatePayrollFields(fields({allowances:Array(31).fill({name:'仮',amount:''})})),/30件/);
});
test('給与: 1手取り行と写真を含まないnative内訳を同じmutatorへ、同一IDの再送で二重化なし',()=>{
  const s=fixture();
  const id='demo-payroll-a';
  const f=fields({image:new Blob(['sentinel-not-a-photo']),mask:{source:'must-not-be-in-record'}});
  const tx=savePayroll(s,f,{id,now});
  assert.equal(tx.kind,'income');
  assert.equal(tx.amount,180000);
  assert.equal(tx.importedId,'kakeimatch:payroll:'+id);
  assert.equal(s.payroll[0].actualTransactionId,tx.id);
  assert.equal(s.payroll[0].status,'applied');
  assert.equal(s.payroll[0].createdAt,now);
  assert.equal(s.payroll[0].promptVersion,'payroll-v1');
  assert.doesNotMatch(JSON.stringify(s),/sentinel-not-a-photo|must-not-be-in-record|"image"|"mask"/);
  assert.equal(savePayroll(s,f,{id,now}).id,tx.id);
  assert.equal(s.transactions.length,1);
  assert.equal(s.payroll.length,1);
  assert.throws(()=>savePayroll(s,fields({employerName:'別合成会社'}),{id,now}),/一致しません/);
  s.transactions.length=0;
  assert.throws(()=>savePayroll(s,f,{id,now}),/一致しません/);
  assert.equal(s.transactions.length,0);
  assert.equal(s.payroll.length,1);
});
test('給与: 銀行と収入カテゴリに限定し、未レビューや変更では記帳しない',()=>{
  const s=fixture();
  assert.throws(()=>savePayroll(s,fields({reviewed:false}),{now}),/確認してください/);
  s.accounts[0].type='credit_card';
  assert.throws(()=>savePayroll(s,fields(),{now}),/銀行口座/);
  s.accounts[0].type='bank'; s.accounts[0].closed=true;
  assert.throws(()=>savePayroll(s,fields(),{now}),/銀行口座/);
  s.accounts[0].closed=false; s.categories[0].hidden=true;
  assert.throws(()=>savePayroll(s,fields(),{now}),/収入カテゴリ/);
  assert.equal(s.transactions.length,0);
  assert.equal(s.payroll?.length??0,0);
});
test('給与: 同じ月の給与・定期給与・旧保留を検出、別月と別取引を暗黙統合しない',()=>{
  const s=fixture();
  s.schedules.push({id:'a',name:'合成・合同会社',kind:'income',startDate:'2026-09-10'});
  const f=fields();
  assert.equal(hasPayrollDuplicate(s,validatePayrollFields(f),'r'),true);
  assert.throws(()=>savePayroll(s,f,{id:'r',now}),PayrollDuplicate);
  s.schedules[0].completed=true;
  s.payroll=[{id:'native-pending-1',status:'pending',confirmed:validatePayrollFields(f)}];
  assert.throws(()=>savePayroll(s,f,{id:'r',now}),PayrollDuplicate);
  const tx=savePayroll(s,f,{id:'r',now,allowDuplicate:true});
  assert.equal(s.payroll.length,2);
  assert.throws(()=>savePayroll(s,f,{id:'second',now}),PayrollDuplicate);
  assert.match(payrollBreakdown(s,tx.id),/登録時に確認した内訳/);
  assert.match(payrollBreakdown(s,tx.id),/通勤手当/);
  assert.doesNotThrow(()=>savePayroll(s,fields({paymentDate:'2027-01-25'}),{id:'next-month',now}));
});
test('給与ブラウザ: 黒塗り境界は反対方向を正規化、切り詰め、無面積を拒否',()=>{
  assert.deepEqual(payrollMaskRectangle({x:1.3,y:.7},{x:-.02,y:.1}),{x1:0,y1:.1,x2:1,y2:.7});
  assert.equal(payrollMaskRectangle({x:.5,y:.5},{x:.5005,y:.7}),null);
  assert.equal(payrollMaskRectangle({x:NaN,y:.1},{x:.8,y:.7}),null);
});
test('給与ブラウザ: 選択画像は宣言MIMEを信頼せずバイト署名を確認',async()=>{
  const jpg=new Uint8Array([255,216,255,224,...Array(12).fill(0)]);
  assert.equal(await selectedPhotoType(new Blob([jpg])), 'image/jpeg');
  const heic=new Uint8Array([0,0,0,20,102,116,121,112,104,101,105,99,0,0,0,0,109,105,102,49]);
  assert.equal(await selectedPhotoType(new Blob([heic])), 'image/heic');
  await assert.rejects(()=>selectedPhotoType(new Blob(['<svg viewBox="0 0 10 10">'],{type:'image/png'})),/選んでください/);
  await assert.rejects(()=>selectedPhotoType(new Blob([new Uint8Array(21*1024*1024)])),/20 MB/);
});
