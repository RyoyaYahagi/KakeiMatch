import {newId,validId,yen,sumYen} from './ledger.mjs';
export * from './category-rules.mjs';
export * from './recurring.mjs';
export * from './moneyforward.mjs';

const check=(x,msg='品目・値引き・税の合計を入力した金額に合わせてください。')=>{if(!x)throw Error(msg);};
const sum=values=>values.reduce((a,b)=>sumYen(a,b),0);
const amount=(n,{signed=false}={})=>yen(n,{negative:signed});
const rateValid=n=>typeof n==='number'&&Number.isFinite(n)&&n>0&&n<=100;
// Native KMReceiptAllocation.allocateShares uses full-width exact division. BigInt keeps the
// Web implementation exact even close to safe-integer boundaries.
function shares(weights,total) {
  const s=sum(weights);
  check(s>0&&weights.every(x=>x>=0));
  const n=amount(total,{signed:true}),abs=BigInt(Math.abs(n)),den=BigInt(s);
  const base=weights.map(w=>Number(BigInt(w)*abs/den));
  const remainder=weights.map(w=>BigInt(w)*abs%den);
  const order=weights.map((_,i)=>i).sort((a,b)=>remainder[a]===remainder[b]?a-b:remainder[a]>remainder[b]?-1:1);
  const remaining=Math.abs(n)-sum(base);
  for(let i=0;i<remaining;i++)base[order[i]]++;
  return n<0?base.map(x=>-x):base;
}
function addShares(values,weights,value) {
  for(const [i,a]of shares(weights,value).entries())values[i]=sumYen(values[i],a);
}
export function allocateReceipt(value,{allowZero=false}={}) {
  const items=value.items??[],adjustments=value.adjustments??[],taxes=value.taxes??[];
  check(validId(value.categoryId)&&Array.isArray(items)&&Array.isArray(adjustments)&&Array.isArray(taxes)&&
    items.length<=100&&adjustments.length<=100&&taxes.length<=10);
  const total=amount(value.totalAmountYen);check(allowZero||total>0);
  const ids=[...items,...adjustments].map(x=>x.id);
  check(ids.every(validId)&&new Set(ids).size===ids.length);
  if(value.taxAmountYen!=null)amount(value.taxAmountYen);
  for(const i of items){
    check(typeof i.name==='string'&&i.name.trim()&&(i.categoryId==null||validId(i.categoryId)));
    if(i.amountYen!=null)amount(i.amountYen);
    if(i.unitPriceYen!=null)amount(i.unitPriceYen);
    if(i.quantity!=null)check(Number.isFinite(i.quantity)&&i.quantity>0);
    if(i.taxRatePercent!=null)check(rateValid(i.taxRatePercent));
  }
  for(const a of adjustments){
    check(typeof a.label==='string'&&a.label.trim()&&(!a.targetItemId||items.some(i=>i.id===a.targetItemId)));
    amount(a.amountYen,{signed:true});
  }
  for(const t of taxes){check(rateValid(t.ratePercent));amount(t.taxableAmountYen);amount(t.taxAmountYen);}
  if(total===0)return [{categoryId:value.categoryId,amountYen:0}];
  const keys=[...new Set(items.map(x=>x.categoryId??value.categoryId))];
  if(keys.length===0)return [{categoryId:value.categoryId,amountYen:total}];
  if(keys.length===1&&items.some(i=>i.amountYen==null)){
    check(!adjustments.length&&!taxes.length&&value.taxAmountYen==null,'未入力の品目金額があるため税・値引きを確認できません。');
    return [{categoryId:keys[0],amountYen:total}];
  }
  // iOS short-circuits a single category. The Web checks a fully-entered item breakdown
  // even in that case, so an explicitly entered tax/discount cannot mask inconsistent totals.
  const totals=keys.map(()=>0),rateGroups=new Map();
  for(const i of items){
    const j=keys.indexOf(i.categoryId??value.categoryId),a=amount(i.amountYen);
    totals[j]=sumYen(totals[j],a);
    if(i.taxRatePercent!=null){
      const weights=rateGroups.get(i.taxRatePercent)??keys.map(()=>0);
      weights[j]=sumYen(weights[j],a);rateGroups.set(i.taxRatePercent,weights);
    }
  }
  let untargeted=0;
  for(const a of adjustments){
    if(!a.targetItemId){untargeted=sumYen(untargeted,a.amountYen);continue;}
    const item=items.find(x=>x.id===a.targetItemId),j=keys.indexOf(item.categoryId??value.categoryId);
    totals[j]=sumYen(totals[j],a.amountYen);check(totals[j]>=0);
    if(item.taxRatePercent!=null){
      const weights=rateGroups.get(item.taxRatePercent);
      if(weights)weights[j]=sumYen(weights[j],a.amountYen);
    }
  }
  if(untargeted){addShares(totals,totals.slice(),untargeted);check(totals.every(x=>x>=0));}
  const base=sum(totals);
  if(base!==total){
    const diff=sumYen(total,-base);check(base>0&&diff>0);
    if(!taxes.length){
      check(value.taxAmountYen!=null&&value.taxAmountYen>0&&value.taxAmountYen===diff);
      addShares(totals,totals.slice(),diff);
    }else{
      const merged=new Map();
      for(const t of taxes){
        const p=merged.get(t.ratePercent)??{rate:t.ratePercent,taxable:0,tax:0};
        p.taxable=sumYen(p.taxable,t.taxableAmountYen);p.tax=sumYen(p.tax,t.taxAmountYen);merged.set(t.ratePercent,p);
      }
      const rows=[...merged.values()],taxSum=sum(rows.map(x=>x.tax)),baseWeights=totals.slice();
      let external=[],fallback=0;
      if(taxSum===diff)external=rows;
      else{
        const exact=[],nonInclusive=[];
        for(const r of rows){
          if(r.tax<=0)continue;
          const weights=rateGroups.get(r.rate),group=weights?sum(weights):0;
          if(group>0&&group===r.taxable)exact.push(r);
          if(!(group>0&&group===sumYen(r.taxable,r.tax)))nonInclusive.push(r);
        }
        if(sum(exact.map(r=>r.tax))===diff)external=exact;
        else if(sum(nonInclusive.map(r=>r.tax))===diff)external=nonInclusive;
        else if(value.taxAmountYen>0&&value.taxAmountYen===diff&&taxSum<=diff){external=rows;fallback=sumYen(diff,-taxSum);}
        else throw Error('税額と入力した合計金額が一致しません。');
      }
      for(const r of external){
        if(r.tax<=0)continue;
        const weights=rateGroups.get(r.rate);
        if(weights&&weights.every(x=>x>=0)&&sum(weights)>0){addShares(totals,weights,r.tax);continue;}
        fallback=sumYen(fallback,r.tax);
      }
      if(fallback>0)addShares(totals,baseWeights,fallback);
    }
  }
  check(sum(totals)===total);
  return keys.map((categoryId,i)=>({categoryId,amountYen:totals[i]})).filter(x=>x.amountYen>0);
}
function safeReceiptHistory(receipt) {
  if(!receipt)return undefined;
  // Only native metadata may be retained by an edit audit; never keep an image Blob.
  const base=receipt._native??{id:receipt.id,createdAt:receipt.createdAt,updatedAt:receipt.updatedAt,aiSuggestion:{source:'unclassified'}};
  const image=base.image?{...base.image}:undefined;
  if(image&&(!receipt.image)&&receipt.imageRetention==='removed')image.retention='removed';
  return structuredClone({...base,updatedAt:receipt.updatedAt??base.updatedAt,image,confirmedValue:receipt.confirmedValue??base.confirmedValue,
    registration:{...base.registration,status:receipt.status==='registered'?'applied':receipt.status,actualTransactionId:receipt.transactionId??undefined}});

}
export function recordTransactionEdit(state,before,after,{now=new Date(),receiptBefore,receiptAfter}={}) {
  const b=Array.isArray(before)?before:[before],a=Array.isArray(after)?after:[after],timestamp=new Date(now);
  check(b.length&&a.length&&b.every(t=>validId(t?.id))&&a.every(t=>validId(t?.id))&&Number.isFinite(+timestamp),'編集前後の記録を確認してください。');
  if([...b,...a].some(t=>t.kind==='adjustment'))return null; // Native balance entries do not have transaction-edit snapshots.
  const record={id:newId(),before:structuredClone(b),after:structuredClone(a),
    receiptBefore:safeReceiptHistory(receiptBefore),receiptAfter:safeReceiptHistory(receiptAfter),appliedAt:timestamp.toISOString()};
  (state.editHistory??=[]).push(record);
  return record;
}
