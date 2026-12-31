import {makeTransaction, newId, sumYen, validDay, validId, yen} from './ledger.mjs';

// Native field names from KMPayrollRecord and KMPayrollPresentation.
// No File, Blob, image bytes, masks, filename or OCR result is accepted into this record.
export const deductionFields = [
  ['incomeTaxYen','所得税'], ['residentTaxYen','住民税'], ['healthInsuranceYen','健康保険'],
  ['pensionYen','厚生年金'], ['employmentInsuranceYen','雇用保険'], ['otherYen','その他控除'],
  ['totalYen','控除合計'],
];
export const payTypes = [['salary','給与'],['bonus','賞与'],['other','その他']];
const personal = /(?:\p{Decimal_Number}[\s-]*){7,}|マイナンバー|個人番号|社員番号|従業員番号|口座番号|生年月日|住所|氏名|https?:|@/iu;
const identityPrefix = 'kakeimatch:payroll:';
function text(value,label,{optional=false}={}) {
  const clean=typeof value==='string'?value.trim():'';
  if(!clean&&!optional)throw Error(label+'を1〜120文字で入力してください。');
  if(clean.length>120)throw Error(label+'は120文字以内で入力してください。');
  if(personal.test(clean.normalize('NFKC'))||/\p{Cc}/u.test(clean))
    throw Error('個人識別情報や連絡先を含む値は保存できません。');
  return clean||undefined;
}
function number(value,label,{required=false}={}) {
  const raw=typeof value==='number'?String(value):typeof value==='string'?value.trim():'';
  if(!raw&&!required)return undefined;
  const compact=raw.normalize('NFKC');
  // Accept ungrouped whole yen or explicitly correct grouping, never decimals/exponents.
  if(!/^(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)$/.test(compact))
    throw Error(label+(required?'を1円以上':'は0円以上')+'の整数で入力してください。');
  const amount=Number(compact.replaceAll(',',''));
  if(!Number.isSafeInteger(amount)||amount<(required?1:0))
    throw Error(label+(required?'を1円以上':'は0円以上')+'の安全な整数で入力してください。');
  return amount;
}
const sumOptional=values=>{
  const amounts=values.filter(x=>x!==undefined);
  return amounts.length ? amounts.reduce((a,b)=>sumYen(a,b),0) : undefined;
};
export function payrollTotals(value) {
  const {grossPayYen:gross,netPayYen:net,deductions={},allowances=[]}=value;
  const deductionTotal=deductions.totalYen;
  const componentDeduction=sumOptional(deductionFields.slice(0,-1).map(([k])=>deductions[k]));
  const componentAllowance=sumOptional(allowances.map(a=>a.amountYen));
  const calculatedNet=(gross!=null&&deductionTotal!=null)?sumYen(gross,-deductionTotal):undefined;
  return {componentDeduction,componentAllowance,calculatedNet,
    unequalNet:calculatedNet!=null&&net!=null&&calculatedNet!==net,
    excessDeduction:componentDeduction!=null&&deductionTotal!=null&&componentDeduction>deductionTotal,
    excessAllowance:componentAllowance!=null&&gross!=null&&componentAllowance>gross};
}
export function validatePayrollFields(f,{checkTotals=true}={}) {
  const employerName=text(f.employerName,'勤務先');
  const paymentDate=f.paymentDate;
  if(!validDay(paymentDate))throw Error('支給日を確認してください。');
  if(!payTypes.some(([k])=>k===f.payType))throw Error('給与の種類を選んでください。');
  if(!Array.isArray(f.allowances)||f.allowances.length>30)throw Error('支給項目は30件以内にしてください。');
  const netPayYen=number(f.netPay,'手取り',{required:true});
  const grossPayYen=number(f.grossPay,'総支給額');
  const payPeriod=text(f.payPeriod,'対象期間',{optional:true});
  const deductions={};
  for(const [k,label] of deductionFields){
    const amount=number(f.deductions?.[k],label);
    if(amount!==undefined)deductions[k]=amount;
  }
  const allowances=f.allowances.map(row=>{
    const name=text(row.name,'支給項目名');
    const amountYen=number(row.amount,'支給額');
    return amountYen==null?{name}:{name,amountYen};
  });
  const confirmed={documentKind:'pay_slip',employerName,paymentDate,...(payPeriod?{payPeriod}:{}),payType:f.payType,
    ...(grossPayYen==null?{}:{grossPayYen}),netPayYen,deductions,allowances,warnings:[]};
  const totals=payrollTotals(confirmed);
  if(checkTotals&&totals.unequalNet)throw Error('総支給額から控除合計を引いた額と、手取りが一致しません。');
  if(checkTotals&&totals.excessDeduction)throw Error('入力した控除の内訳が控除合計を超えています。');
  if(checkTotals&&totals.excessAllowance)throw Error('入力した支給項目が総支給額を超えています。');
  return confirmed;
}
export const payrollAccounts = state => state.accounts.filter(a=>a.type==='bank'&&!a.closed);
export const payrollCategories = state => state.categories.filter(a=>a.kind==='income'&&!a.hidden);
const nameKey = x => String(x??'').normalize('NFKC').toLowerCase().replace(/[\s・]/gu,'');
function sameEmployer(x,key) {return Boolean(key)&&nameKey(x)===key;}
export function hasPayrollDuplicate(state,confirmed,recordId) {
  const month=confirmed.paymentDate.slice(0,7), employer=nameKey(confirmed.employerName);
  return state.transactions.some(t=>t.kind==='income'&&t.date.startsWith(month)&&
    (t.importedId??t._native?.importedId)!==identityPrefix+recordId&&sameEmployer(t.payee,employer)) ||
    (state.schedules??[]).some(r=>{
      const date=r.startDate??r.date??r._native?.startDate;
      // The older Web 'repeat' option only left a non-posting note. Warn for native or enabled schedules.
      return (r.kind??r._native?.kind)==='income'&&!r.completed&&!r._native?.completed&&r.enabled!==false&&
        typeof date==='string'&&date.slice(0,7)<=month&&sameEmployer(r.name??r.payee??r._native?.name,employer);
    }) ||
    (state.payroll??[]).some(p=>p.id!==recordId&&p.status==='pending'&&
      p.confirmed?.paymentDate?.startsWith(month)&&sameEmployer(p.confirmed?.employerName,employer));
}
export class PayrollDuplicate extends Error {
  constructor() {super('この給与はすでに登録されている可能性があります。同じ月の給与・定期給与を確認してください。');this.name='PayrollDuplicate';}
}
export function savePayroll(state,fields,{id=newId(),allowDuplicate=false,now=new Date().toISOString()}={}) {
  if(!validId(id)||!Number.isFinite(Date.parse(now)))throw Error('給与の識別子または保存時刻を確認してください。');
  const confirmed=validatePayrollFields(fields);
  if(fields.reviewed!==true)throw Error('勤務先・支給日・手取りと内訳を確認してください。');
  const {categoryId,accountId}=fields;
  if(!payrollCategories(state).some(c=>c.id===categoryId)||!payrollAccounts(state).some(a=>a.id===accountId))
    throw Error('銀行口座・収入カテゴリを選んでください。');
  const link=identityPrefix+id;
  const prior=(state.payroll??[]).find(p=>p.id===id);
  if(prior){
    const tx=state.transactions.find(t=>t.id===prior.actualTransactionId);
    if(prior.status!=='applied'||(tx?.importedId??tx?._native?.importedId)!==link||
        tx.kind!=='income'||tx.amount!==confirmed.netPayYen||tx.date!==confirmed.paymentDate||
        tx.payee!==confirmed.employerName||tx.categoryId!==categoryId||tx.accountId!==accountId||
        prior.categoryId!==categoryId||prior.accountId!==accountId||!sameValue(prior.confirmed,confirmed))
      throw Error('この給与の登録内容が一致しません。記録を確認してください。');
    return tx;
  }
  if(state.transactions.some(t=>(t.importedId??t._native?.importedId)===link))throw Error('すでに給与の記録があります。');
  if(!allowDuplicate&&hasPayrollDuplicate(state,confirmed,id))throw new PayrollDuplicate();
  const tx=makeTransaction({kind:'income',amount:yen(confirmed.netPayYen,{negative:false,zero:false}),
    date:confirmed.paymentDate,payee:confirmed.employerName,accountId,categoryId,importedId:link,createdAt:now,updatedAt:now});
  const record={id,actualTransactionId:tx.id,status:'applied',confirmed,categoryId,accountId,
    extractionModel:'manual',promptVersion:'payroll-v1',createdAt:now,updatedAt:now};
  // Only the synchronous ledger mutator calls this; both rows commit or roll back together.
  state.payroll??=[];
  state.transactions.push(tx);
  state.payroll.push(record);
  return tx;
}
function sameValue(a,b){
  if(a===b)return true;
  if(Array.isArray(a)||Array.isArray(b))return Array.isArray(a)&&Array.isArray(b)&&a.length===b.length&&a.every((x,i)=>sameValue(x,b[i]));
  if(!a||!b||typeof a!=='object'||typeof b!=='object')return false;
  const keys=Object.keys(a);return keys.length===Object.keys(b).length&&keys.every(k=>Object.hasOwn(b,k)&&sameValue(a[k],b[k]));
}
