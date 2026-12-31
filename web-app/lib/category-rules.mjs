// Native KMJSString.normalizedLearningName / KMCategoryLearningService suggestion normalization.
export function normalizeCategoryName(value) {
  const result=String(value??'').normalize('NFKC').trim().replace(/\s+/gu,' ').replace(/[A-Z]/g,c=>c.toLowerCase());
  return result.length<=1000?result:'';
}
const available=(s,id,kind)=>s.categories.some(c=>c.id===id&&!c.hidden&&c.kind===kind);
function findRule(state,targetType,name,kind) {
  const key=normalizeCategoryName(name);
  if(!key)return null;
  const rules=state.rules.filter(r=>(r.targetType??'merchant')===targetType&&normalizeCategoryName(r.normalizedName??r.payee??r.name)===key);
  const overrides=(state.ruleOverrides??[]).filter(r=>r.targetType===targetType&&r.normalizedName===key);
  const override=overrides.at(-1);
  if(override?.disabled||override?.deleted||rules.some(r=>r.deleted||r.enabled===false))return null;
  if(override?.categoryId&&available(state,override.categoryId,kind))return override.categoryId;
  const ids=new Set(rules.filter(r=>r.enabled!==false&&!r.deleted&&available(state,r.categoryId,kind)).map(r=>r.categoryId));
  return ids.size===1?[...ids][0]:null;
}
export function suggestCategory(state,{payee,merchant,kind='expense',items}={}) {
  if(!['expense','income'].includes(kind)) return null;
  if(Array.isArray(items)&&items.length>0) {
    const ids=items.map(item=>findRule(state,'item',typeof item==='string'?item:item.name,kind));
    if(ids.every(Boolean)&&new Set(ids).size===1)return ids[0];
    if(new Set(ids.filter(Boolean)).size>1)return null;
  }
  return findRule(state,'merchant',payee??merchant,kind);
}
export function suggestItemCategory(state,name,kind='expense') {
  return findRule(state,'item',name,kind);
}
// Never replace an explicit user category or a signed imported split.
export function applyCategoryRules(state,tx) {
  if(tx.categoryId!=null&&tx.categoryId!=='')return tx;
  if(!['expense','income'].includes(tx.kind))return tx;
  if(tx._native||tx.splits?.length||tx.ruleOptOut===true)return tx;
  const categoryId=suggestCategory(state,tx);
  return categoryId?{...tx,categoryId,ruleApplied:true}:tx;
}
export function saveCategoryRule(state,input) {
  const targetType=input.targetType??'merchant';
  const normalizedName=normalizeCategoryName(input.name??input.normalizedName);
  if(!['merchant','item'].includes(targetType)||!normalizedName||normalizedName.length>240)throw Error('分類ルールの種類・名前を確認してください。');
  const id=targetType+':'+normalizedName;
  const existing=state.rules.find(r=>(r.targetType??'merchant')===targetType&&r.normalizedName===normalizedName);
  const categoryId=input.categoryId??existing?.categoryId;
  const category=state.categories.find(c=>c.id===categoryId&&!c.hidden);
  if(!category)throw Error('利用中のカテゴリを選んでください。');
  // A manually created rule is represented in the native override table as well as the
  // display projection; iOS derives its own display rules from those overrides.
  const value={...existing,id,targetType,normalizedName,categoryId,
    receipts:existing?.receipts??1,matchingReceipts:existing?.matchingReceipts??1,agreementPercent:existing?.agreementPercent??100,
    enabled:input.enabled??existing?.enabled??true,deleted:input.deleted??existing?.deleted??false};
  if(value.deleted)value.enabled=false;
  if(existing)state.rules[state.rules.indexOf(existing)]=value;else state.rules.push(value);
  const list=state.ruleOverrides??(state.ruleOverrides=[]);
  const prior=list.find(r=>r.targetType===targetType&&r.normalizedName===normalizedName);
  const override={targetType,normalizedName,categoryId,disabled:value.enabled===false,deleted:value.deleted===true};
  if(prior)list[list.indexOf(prior)]=override;else list.push(override);
  return value;
}
