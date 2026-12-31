const arrays = ['transactions', 'accounts', 'categories', 'budgets', 'statements', 'matches', 'receiptDrafts', 'schedules', 'rules'];
const transactionKinds = new Set(['expense', 'income', 'transfer', 'adjustment']);
const photoStatuses = new Set(['pending','failed','registered','processing','deleted']);
const tz = new Intl.DateTimeFormat('en-CA', {timeZone:'Asia/Tokyo',year:'numeric',month:'2-digit',day:'2-digit'});
const DAY = 864e5;
const PHOTO_AGE = 30 * DAY;
const allowedImages = new Set(['image/jpeg','image/png','image/webp']);
export const newId = () => globalThis.crypto.randomUUID();
export function todayISO(offset = 0, instant = new Date()) {
  const parts = tz.formatToParts(new Date(Number(instant) + offset * DAY));
  return ['year','month','day'].map(k => parts.find(p => p.type === k).value).join('-');
}
export const validMonth = x => typeof x === 'string' && /^(?!0000)\d{4}-(?:0[1-9]|1[0-2])$/.test(x);
export function validDay(s) {
  if (typeof s !== 'string' || !/^(?!0000)\d{4}-(?:0[1-9]|1[0-2])-\d{2}$/.test(s)) return false;
  const d = Date.parse(s + 'T00:00:00Z');
  return Number.isFinite(d) && new Date(d).toISOString().slice(0,10) === s;
}
export function yen(n, {negative = true, zero = true} = {}) {
  if (!Number.isSafeInteger(n) || (!negative && n < 0) || (!zero && n === 0)) throw Error('金額は安全な整数の円で入力してください。');
  return n;
}
export function sumYen(a, b) { return yen(yen(a) + yen(b)); }
export function validId(x) { return typeof x === 'string' && x.trim().length > 0 && x.length <= 256 && !Array.from(x).some(c => c.charCodeAt(0) < 32); }
const checkId = x => { if (!validId(x)) throw Error('記録の識別子が不正です。'); return x; };
const shortText = (x, max = 1024) => {
  if (x == null) return '';
  if (typeof x !== 'string' || x.length > max || x.includes('\0')) throw Error('項目の形式または長さが不正です。');
  return x;
};
const unique = (rows, what) => {
  if (rows.length > 100000) throw Error(what+'の件数が多すぎます。');
  const ids = new Set();
  for (const row of rows) {
    if (!row || typeof row !== 'object' || !validId(row.id) || ids.has(row.id)) throw Error(what+'の識別子が重複または不正です。');
    ids.add(row.id);
  }
  return ids;
};
export function emptyState() {
  return {
    format: 'kakeimatch-web-ledger', version: 1, revision: 0, householdId: newId(), updatedAt: null,
    transactions:[], accounts:[], categories:[], budgets:[], statements:[], matches:[], receiptDrafts:[], schedules:[], rules:[],
    imports:[], settings:{}, balanceHistory:[], deleteHistory:[], payroll:[], recurringHistory:[], recurringGenerations:[], scheduleAudits:[],
    moneyForward:[], moneyForwardRules:{categories:{},accounts:{}}, editHistory:[], ruleOverrides:[], reconciliationRejections:[]
  };
}
export function makeTransaction(input) {
  const t = {...input};
  t.id = checkId(t.id || newId());
  if (!transactionKinds.has(t.kind) || !validDay(t.date)) throw Error('取引種別または日付が不正です。');
  t.accountId = checkId(t.accountId);
  const adjustment = t.kind === 'adjustment';
  t.amount = yen(typeof t.amount === 'string' && /^\d+$/.test(t.amount) ? Number(t.amount) : t.amount, {negative:false,zero:adjustment || t.allowZero === true || t.signedAmount === 0});
  if (adjustment) {
    t.delta = yen(t.delta ?? t.amount);
    if (Math.abs(t.delta) !== t.amount) throw Error('残高調整の金額が一致しません。');
  }
  if (t.signedAmount != null) {
    yen(t.signedAmount);
    if (Math.abs(t.signedAmount) !== t.amount || t.kind === 'transfer' || adjustment) throw Error('取引の金額が一致しません。');
  }
  if (t.kind === 'transfer') {
    checkId(t.toAccountId);
    if (t.accountId === t.toAccountId) throw Error('異なる支払元を選んでください。');
  } else if (t.toAccountId != null) throw Error('振替以外に振替先が指定されています。');
  t.categoryId = t.categoryId ? checkId(t.categoryId) : null;
  t.payee = shortText(t.payee, 1024);
  t.note = shortText(t.note, 4096);
  if (t.splits != null) {
    if (!Array.isArray(t.splits) || t.splits.length > 500) throw Error('品目の形式が不正です。');
    let total = 0;
    const desired=t.signedAmount??(t.kind==='expense'?-t.amount:t.amount);
    t.splits = t.splits.map(s => {
      const a = yen(s.amount, {negative:false});
      const sa = s.signedAmount == null ? undefined : yen(s.signedAmount);
      if (sa != null && Math.abs(sa) !== a) throw Error('品目の金額が一致しません。');
      total = sumYen(total, sa ?? (desired<0?-a:a));
      return {...s,id:checkId(s.id || newId()),amount:a,categoryId:s.categoryId ? checkId(s.categoryId) : null,note:shortText(s.note,4096)};
    });
    unique(t.splits, '品目');
    if (t.splits.length && (adjustment || t.kind === 'transfer' || total !== desired)) throw Error('品目の合計を取引金額と一致させてください。');
  }
  t.excluded = t.excluded === true;
  t.createdAt = t.createdAt ?? new Date().toISOString();
  t.updatedAt = t.updatedAt ?? t.createdAt;
  return t;
}
// Native KMPayrollRecord has no image storage. Reject malformed or unknown record
// structures before a restore instead of admitting image bytes or losing unsupported data.
function validateNativePayroll(record) {
  const check=(x)=>{if(!x)throw Error('給与明細の保存データが不正、または未対応の形式です。');};
  const keys=(x,allowed)=>x&&typeof x==='object'&&!Array.isArray(x)&&Object.getPrototypeOf(x)===Object.prototype&&
    Object.keys(x).every(k=>allowed.includes(k));
  const str=x=>typeof x==='string'&&x.length<=4096;
  const optionalInt=x=>x==null||Number.isSafeInteger(x);
  const instant=x=>typeof x==='string'&&Number.isFinite(Date.parse(x));
  check(keys(record,['id','actualTransactionId','status','confirmed','categoryId','accountId','extractionModel','promptVersion','createdAt','updatedAt']));
  check(['pending','applied'].includes(record.status)&&[record.id,record.categoryId,record.accountId].every(validId)&&
    (record.actualTransactionId==null||validId(record.actualTransactionId))&&str(record.extractionModel)&&str(record.promptVersion)&&instant(record.createdAt)&&instant(record.updatedAt));
  const v=record.confirmed,dk=['incomeTaxYen','residentTaxYen','healthInsuranceYen','pensionYen','employmentInsuranceYen','otherYen','totalYen'];
  check(keys(v,['documentKind','employerName','paymentDate','payPeriod','payType','grossPayYen','netPayYen','deductions','allowances','warnings']));
  check(v.documentKind==='pay_slip'&&['salary','bonus','other'].includes(v.payType)&&str(v.employerName)&&validDay(v.paymentDate)&&
    (v.payPeriod==null||str(v.payPeriod))&&optionalInt(v.grossPayYen)&&Number.isSafeInteger(v.netPayYen)&&
    keys(v.deductions,dk)&&Object.values(v.deductions).every(optionalInt));
  check(Array.isArray(v.allowances)&&v.allowances.length<=1000&&v.allowances.every(a=>keys(a,['name','amountYen'])&&str(a.name)&&optionalInt(a.amountYen)));
  const fields=['employerName','paymentDate','grossPayYen','netPayYen','deductions','allowances'];
  check(Array.isArray(v.warnings)&&v.warnings.length<=1000&&v.warnings.every(w=>keys(w,['field','code'])&&
    (w.field==null||fields.includes(w.field))&&['unreadable','uncertain','amount_mismatch'].includes(w.code)));
  // Native orphaned historical links are allowed. Do not make deletion depend on this metadata.
}
export function requiresSamePaymentSource(s) {
  // iOS Settings.swift migrates older stored false (without the marker) to true.
  if(s.native&&s.settings?.requireSamePaymentSourceForAutoMatchDefaultMigrated!==true)return true;
  return s.settings?.requireSamePaymentSourceForAutoMatch!==false;
}
export function validateState(s) {
  if (!s || s.format !== 'kakeimatch-web-ledger' || s.version !== 1 || !Number.isSafeInteger(s.revision) || s.revision < 0 || !validId(s.householdId))
    throw Error('端末データの形式が不正です。');
  for (const k of arrays) if (!Array.isArray(s[k])) throw Error('端末データの項目が不正です。');
  const accounts = unique(s.accounts,'支払元'); unique(s.categories,'カテゴリ');
  unique(s.transactions,'取引'); unique(s.statements,'明細'); unique(s.matches,'照合'); unique(s.budgets,'予算');
  unique(s.receiptDrafts,'レシート'); unique(s.schedules,'定期登録'); unique(s.rules,'分類ルール');
  for (const account of s.accounts) { shortText(account.name, 1024); if (account.initialBalance != null) yen(account.initialBalance); }
  for (const c of s.categories) { shortText(c.name,1024); if (!['income','expense'].includes(c.kind)) throw Error('カテゴリの区分が不正です。'); }
  for (const tx of s.transactions) {
    // Validation must not silently normalize the committed record.
    if (!Number.isSafeInteger(tx.amount) || !Array.isArray(tx.splits ?? []) || tx.splits?.some(x => !validId(x.id))) throw Error('取引額または品目が不正です。');
    const t=makeTransaction(tx);
    if (!accounts.has(t.accountId) || (t.kind==='transfer' && !accounts.has(t.toAccountId))) throw Error('取引の支払元が見つかりません。');
    // Historic category references remain valid even when hidden/unavailable in the Web UI.
  }
  for (const b of s.budgets) {
    if ((b.month!=='default' && !validMonth(b.month)) || !validId(b.categoryId)) throw Error('予算の年月・分類が不正です。');
    yen(b.amount,{negative:false});
  }
  for (const st of s.statements) {
    if (!validDay(st.date) || !['purchase','refund',undefined].includes(st.kind)) throw Error('明細の日付または種別が不正です。');
    yen(st.amount, {negative:false,zero:false});
    if (st.accountId != null && !accounts.has(st.accountId)) throw Error('明細の支払元が見つかりません。');
  }
  for (const p of s.receiptDrafts) {
    if (!photoStatuses.has(p.status)) throw Error('レシートの状態が不正です。');
    if (p.image != null && !(p.image instanceof Blob)) throw Error('レシート写真の形式が不正です。');
  }
  if (s.imports != null) { if (!Array.isArray(s.imports)) throw Error('取込情報が不正です。'); unique(s.imports,'明細取込'); }
  for(const k of ['payroll','recurringHistory','recurringGenerations','scheduleAudits','moneyForward','editHistory','ruleOverrides','reconciliationRejections']){
    if(s[k]!=null&&(!Array.isArray(s[k])||s[k].length>100000))throw Error('履歴・追加データの形式が不正です。');
  }
  for(const k of ['payroll','recurringGenerations','moneyForward','editHistory'])if(s[k])unique(s[k],'記録の追加履歴');
  for(const p of s.payroll??[])validateNativePayroll(p);
  if (s.updatedAt != null && !Number.isFinite(Date.parse(s.updatedAt))) throw Error('家計簿の保存日時が不正です。');
  return s;
}
const conflict = () => Error('別の画面で家計簿が更新されました。読み直してからやり直してください。');
export function openLedger({name='kakeimatch-local-web'} = {}) {
  return new Promise((resolve,reject)=>{
    if (!globalThis.indexedDB) return reject(Error('このブラウザは端末内保存に対応していません。'));
    const req = indexedDB.open(name,1);
    req.onupgradeneeded = ()=>req.result.createObjectStore('ledger');
    req.onerror = ()=>reject(req.error);
    req.onblocked = ()=>reject(Error('別のタブを閉じて家計簿を開き直してください。'));
    req.onsuccess = async ()=>{
      const db = req.result;
      db.onversionchange = ()=>db.close();
      function access(write, step, {key='active',withPrevious=false,withOlder=false}={}) {
        return new Promise((ok,bad)=>{
          let tx, output, failure;
          try {
            tx = db.transaction('ledger',write?'readwrite':'readonly');
            tx.onabort=()=>bad(failure ?? tx.error ?? Error('家計簿の保存に失敗しました。'));
            tx.onerror=()=>{};
            tx.oncomplete=()=>ok(output);
            const os=tx.objectStore('ledger');
            const previous=withPrevious?os.get('previous'):null, older=withOlder?os.get('older'):null, get=os.get(key);
            get.onsuccess=()=>{
              try { output=step(get.result,os,previous?.result,older?.result); }
              catch (e) { failure=e; tx.abort(); }
            };
          } catch (e) { bad(e); }
        });
      }
      try {
        await access(true,(current,os)=>{if (current===undefined) os.add(emptyState(),'active'); else validateState(current);});
        resolve({
          read:()=>access(false,current=>validateState(current)),
          readPrevious:()=>access(false,current=>current===undefined?null:validateState(current),{key:'previous'}),
          readOlder:()=>access(false,current=>{
            if(current===undefined)return [];
            if(!Array.isArray(current)||current.length>4)throw Error('過去の家計簿の保存情報を確認してください。');
            return current.map(validateState);
          },{key:'older'}),
          update:(mutate,{expectedRevision}={})=>access(true,(current,os)=>{
            validateState(current);
            if (expectedRevision!=null && expectedRevision!==current.revision) throw conflict();
            const next = structuredClone(current);
            const replacement=mutate(next);
            if (replacement && typeof replacement.then==='function') throw Error('保存操作は同期処理に限ります。');
            // A sync mutator may return an operation result; only an explicitly provided full ledger replaces it.
            const value=replacement?.format==='kakeimatch-web-ledger' ? replacement : next;
            value.revision=current.revision+1;
            value.updatedAt=new Date().toISOString();
            validateState(value); os.put(value,'active'); return value;
          }),
          restore:(incoming, {expectedRevision}={})=>access(true,(current,os,previous,older)=>{
            validateState(current);
            if (!Number.isSafeInteger(expectedRevision) || expectedRevision!==current.revision) throw conflict();
            const next=structuredClone(incoming);
            next.revision=current.revision+1;
            next.updatedAt=new Date().toISOString();
            // The Web appearance is device-local outside this payload. Keep imported native settings.
            validateState(next);
            const history=older??[];
            if(!Array.isArray(history)||history.length>4)throw Error('過去の家計簿の保存情報を確認してください。');
            if(previous) {
              validateState(previous);
              if(history.length>=4)throw Error('過去の家計簿の保持上限に達しました。復元は停止され、現在と過去の家計簿は全てそのままです。');
              os.put([previous,...history],'older');
            }
            os.put(current,'previous');
            os.put(next,'active');
            return next;
          },{withPrevious:true,withOlder:true}),
          swapPrevious:({expectedRevision}={})=>access(true,(current,os,previous)=>{
            validateState(current);
            if (!Number.isSafeInteger(expectedRevision) || expectedRevision!==current.revision) throw conflict();
            if (!previous) throw Error('使用中の前の家計簿はありません。');
            const next=structuredClone(validateState(previous));
            next.revision=current.revision+1;
            next.updatedAt=new Date().toISOString();
            validateState(next);
            os.put(current,'previous');os.put(next,'active');return next;
          },{withPrevious:true}),
          swapOlder:(index,{expectedRevision}={})=>access(true,(current,os,previous,older)=>{
            validateState(current);
            if(!Number.isSafeInteger(expectedRevision)||expectedRevision!==current.revision)throw conflict();
            if(!previous||!Array.isArray(older)||older.length>4||!Number.isInteger(index)||index<0||index>=older.length)
              throw Error('切替先の過去の家計簿を確認してください。');
            validateState(previous);older.forEach(validateState);
            const next=structuredClone(older[index]),history=older.slice();
            history[index]=previous;next.revision=current.revision+1;next.updatedAt=new Date().toISOString();
            validateState(next);
            os.put(current,'previous');os.put(history,'older');os.put(next,'active');return next;
          },{withPrevious:true,withOlder:true}),
          close:()=>db.close()
        });
      } catch (e) { db.close();reject(e); }
    };
  });
}
export function transactionDelta(t) {
  if (t.kind==='adjustment') return yen(t.delta ?? t.amount);
  if (t.kind==='transfer') return -t.amount;
  return t.signedAmount ?? (t.kind==='expense' ? -t.amount : t.amount);
}
export function accountBalance(state, accountId, asOf='9999-12-31') {
  let balance=state.accounts.find(a=>a.id===accountId)?.initialBalance ?? 0;
  for(const t of state.transactions) {
    if(t.date>asOf) continue;
    if(t.accountId===accountId) balance=sumYen(balance,transactionDelta(t));
    if(t.kind==='transfer' && t.toAccountId===accountId) balance=sumYen(balance,t.amount);
  }
  return balance;
}
export function monthlyOverview(s, month=todayISO().slice(0,7)) {
  if(!validMonth(month)) throw Error('年月が不正です。');
  let income=0, expense=0;
  const keys={expense:new Map(), income:new Map()}, includedRows=new WeakMap();
  const names=new Map(s.categories.map(c=>[c.id,c.name]));
  const offbudget=new Set(s.accounts.filter(a=>a.offbudget===true).map(a=>a.id));
  const catName = id=>id==null?'未分類':(names.get(id)??'カテゴリ名不明');
  function add(kind,categoryId,amount,t) {
    const k=categoryId??null;
    const item=keys[kind].get(k) ?? {categoryId:k,name:catName(k),amount:0,transactions:[]};
    item.amount=sumYen(item.amount,amount);
    const visible=includedRows.get(item)??new Set();
    if(!visible.has(t.id)){item.transactions.push(t);visible.add(t.id);includedRows.set(item,visible);}
    keys[kind].set(k,item);
  }
  for (const t of s.transactions) {
    if(!t.date.startsWith(month+'-') || !['expense','income'].includes(t.kind) || offbudget.has(t.accountId)) continue;
    const signed=transactionDelta(t);
    if(signed===0||(signed<0&&t.excluded)) continue;
    const kind=signed<0?'expense':'income', sign=signed<0?-1:1, value=signed*sign;
    if(kind==='expense') expense=sumYen(expense,value);
    else income=sumYen(income,value);
    if(t.splits?.length) for(const part of t.splits) add(kind,part.categoryId,part.signedAmount!=null?part.signedAmount*sign:part.amount,t);
    else add(kind,t.categoryId,value,t);
  }
  const asOf=month+'-31';
  const byAccount=new Map(s.accounts.map(a=>[a.id,a.initialBalance??0]));
  for (const t of s.transactions) {
    if (t.date>asOf) continue;
    if (byAccount.has(t.accountId)) byAccount.set(t.accountId,sumYen(byAccount.get(t.accountId),transactionDelta(t)));
    if (t.kind==='transfer'&&byAccount.has(t.toAccountId)) byAccount.set(t.toAccountId,sumYen(byAccount.get(t.toAccountId),t.amount));
  }
  const balances=s.accounts.filter(a=>!a.closed).map(a=>({accountId:a.id,id:a.id,name:a.name,balance:byAccount.get(a.id)}));
  const chosen=new Map();
  for(const b of s.budgets) if(b.month==='default') chosen.set(b.categoryId,b);
  for(const b of s.budgets) if(b.month===month) chosen.set(b.categoryId,b);
  const overall=chosen.get('__total__');
  chosen.delete('__total__');
  // Native KMInMemoryStore.budgetSummary passes registered expense categories
  // (including hidden ones) to KMMonthlyBudgetService. Keep all other spending
  // in the monthly expense total, not in this separate budget projection.
  const expenseCategories=s.categories.filter(c=>c.kind==='expense');
  const expenseCategoryIds=new Set(expenseCategories.map(c=>c.id));
  const items=Array.from(chosen.values()).filter(b=>expenseCategoryIds.has(b.categoryId)).map(b=>{
    const spent=keys.expense.get(b.categoryId)?.amount??0;
    return {...b,name:catName(b.categoryId),spent,remaining:sumYen(b.amount,-spent)};
  });
  const budgetAmount=overall?.amount??items.reduce((a,b)=>sumYen(a,b.amount),0);
  // Explicit zero is configured. With an explicit overall budget, include
  // every native expense category; otherwise only those with an allocation.
  const budgetSpent=expenseCategories.reduce((a,c)=>
    overall!==undefined||chosen.has(c.id)?sumYen(a,keys.expense.get(c.id)?.amount??0):a,0);
  const categories={};
  for(const kind of ['expense','income']) categories[kind]=Array.from(keys[kind].values()).filter(v=>v.amount!==0).sort((a,b)=>b.amount-a.amount||a.name.localeCompare(b.name,'ja'));
  const considered=new Set(s.matches.map(m=>m.statementId));
  const pending=s.matches.filter(m=>['review','missing'].includes(m.status)).length + s.statements.filter(t=>!considered.has(t.id)).length;
  return {income,expense,net:sumYen(income,-expense),balances,categories,budget:{amount:budgetAmount,spent:budgetSpent,remaining:sumYen(budgetAmount,-budgetSpent),items,configured:overall!==undefined||items.length>0},pending};
}
export async function validateReceiptImage(blob) {
  if(!(blob instanceof Blob)||!blob.size||blob.size>10*1024*1024||!allowedImages.has(blob.type))
    throw Error('JPEG、PNG、WebP（10 MiB以下）を選択してください。');
  const b=new Uint8Array(await blob.slice(0,12).arrayBuffer());
  const ascii=(i,n)=>String.fromCharCode(...b.slice(i,i+n));
  const type=b[0]===255 && b[1]===216 && b[2]===255 ? 'image/jpeg'
    : [137,80,78,71,13,10,26,10].every((x,i)=>b[i]===x) ? 'image/png'
    : ascii(0,4)==='RIFF' && ascii(8,4)==='WEBP' ? 'image/webp' : null;
  if(type!==blob.type) throw Error('画像の内容とファイル形式が一致しません。');
  return blob;
}
export function registerReceipt(state,draftId,input) {
  const r=state.receiptDrafts.find(x=>x.id===draftId);
  if(!r||!['pending','failed'].includes(r.status)||r.transactionId) throw Error('登録できるレシートがありません。');
  const t=makeTransaction({...input,receiptId:r.id});
  if(state.transactions.some(x=>x.id===t.id)) throw Error('すでに登録されています。');
  state.transactions.push(t);
  r.transactionId=t.id; r.status='registered'; r.updatedAt=new Date().toISOString();
  if(r.image) r.removedImageSize=r.image.size;
  r.image=null; r.imageRetention='removed';
  delete r._draft;
  if(r.nativeImageId) r.nativeImageRemoved=true;
  return t;
}
function clearPhoto(r) {
  if(r.image) r.removedImageSize=r.image.size;
  r.image=null;r.imageRetention='removed';
  if(r.nativeImageId) r.nativeImageRemoved=true;
}
export function pruneReceiptImages(state,now=new Date(),{activeDraftId,activeDraftIds=[]}={}) {
  const time=Number(now instanceof Date ? now : typeof now==='number' ? now : Date.parse(now));
  if(!Number.isFinite(time)) return 0;
  const exclude=new Set([...activeDraftIds,activeDraftId]);
  let count=0;
  for(const r of state.receiptDrafts) {
    if(exclude.has(r.id)||!r.image||!['pending','failed'].includes(r.status)||r.transactionId||r.nativeImageId?.startsWith('statement-source:')) continue;
    const values=[r.createdAt,r.updatedAt,r.draftUpdatedAt].filter(x=>x!=null).map(x=>typeof x==='string'&&validDay(x.slice(0,10))?Date.parse(x):NaN);
    if(r.createdAt==null||r.updatedAt==null||values.some(x=>!Number.isFinite(x))) continue;
    const last=Math.max(...values);
    if(last<=time && time-last>=PHOTO_AGE) {clearPhoto(r);count++;}
  }
  return count;
}
export function deleteReceiptImages(state,{protectedReceiptIds=[]}={}) {
  let count=0;
  const exclude=new Set(protectedReceiptIds);
  for(const r of state.receiptDrafts) {
    if(exclude.has(r.id)||!r.image||!['registered','deleted'].includes(r.status)||!r.transactionId||r.nativeImageId?.startsWith('statement-source:')) continue;
    clearPhoto(r);count++;
  }
  return count;
}
export function seedDemo(state,month=todayISO().slice(0,7)) {
  if([...arrays].some(key=>state[key]?.length)) throw Error('既存データのある家計簿には見本を追加しません。');
  if(!validMonth(month)) throw Error('年月が不正です。');
  const account=(name,type,initialBalance)=>({id:newId(),name,type,initialBalance,closed:false});
  const a=account('メイン口座','bank',126500),c=account('楽天カード','credit_card',0),h=account('現金','cash',3500);
  c.statementProvider='rakuten_card';
  state.accounts.push(a,c,h);
  const category=(name,kind,color)=>({id:newId(),name,kind,color});
  const f=category('食費','expense','#f68c5b'),d=category('日用品','expense','#5bad9e'),p=category('交通','expense','#799ee5'),s=category('給与','income','#61a48a'),o=category('その他収入','income','#879fd9');
  state.categories.push(f,d,p,s,o);
  for (const [day,kind,amount,payee,accountId,categoryId] of [
    ['01','income',262000,'給与',a.id,s.id],['03','expense',3270,'まちのスーパー',c.id,f.id],
    ['08','expense',1680,'日用品店',c.id,d.id],['10','expense',1240,'乗車券',h.id,p.id],
    ['15','expense',580,'ベーカリー',h.id,f.id],['19','income',2800,'立替精算',a.id,o.id]
  ]) state.transactions.push(makeTransaction({date:month+'-'+day,kind,amount,payee,accountId,categoryId}));
  for(const [categoryId,amount]of [[f.id,40000],[d.id,16000],[p.id,10000]])state.budgets.push({id:newId(),categoryId,month,amount});
  return state;
}
