import initSqlJs from './vendor/sql-wasm.mjs';
import {emptyState,validateState,makeTransaction,newId,validDay,validId,validMonth,yen} from './ledger.mjs';
import {artifactPath,createNativeArchive,fromUTF8,readNativeArchive,sameBytes,sha256,utf8} from './native-archive.mjs';

const singletonNames = ['service-state','ledger-writes','master-writes','settings','monthly-settings','native-budgets'];
const collectionNames=['transactions','accounts','categories','groups','payees','receipts','receipt-drafts','imports','statements',
  'runs','resolutions','suspected','recurring','payroll','rules','rule-overrides',...singletonNames];
const supportedAccountTypes=new Set(['bank','credit_card','cash','other']);
const supportedProviders=new Set(['smbc_card','rakuten_card','aeon_card','paypay','paypay_card']);
const receiptStatuses=new Map([['applied','registered'],['deleted','deleted'],['pending','pending'],['processing','processing'],['failed','failed']]);
const EPOCH='1970-01-01T00:00:00Z';
const object=x=>x!==null&&typeof x==='object'&&!Array.isArray(x);
const check=(test,msg='バックアップのデータ構造が不正です。')=>{if(!test)throw Error(msg);};
const isInstant=x=>typeof x==='string'&&validDay(x.slice(0,10))&&/^\d{4}-\d{2}-\d{2}T/.test(x)&&Number.isFinite(Date.parse(x));
const clone=x=>structuredClone(x);
const stripUndefined=o=>Object.fromEntries(Object.entries(o).filter(([,v])=>v!==undefined));
let sql;
async function engine() {
  sql ??= initSqlJs({locateFile:(file)=>new URL('./vendor/'+file,import.meta.url).href});
  return sql;
}
function rows(db,q,arg) {
  const stmt=db.prepare(q);
  try {
    if(arg) stmt.bind(arg);
    const entries=[];
    while(stmt.step()) { if(entries.length===250000)throw Error('バックアップの記録数が上限を超えています。');entries.push(stmt.get()); }
    return entries;
  } finally {stmt.free();}
}
const sourceDefaults = (budgetId)=>({
  settings:{theme:'system',receiptMaskingEnabled:true,requireSamePaymentSourceForAutoMatch:true,
    requireSamePaymentSourceForAutoMatchDefaultMigrated:true,statementProviderDefaultMigrated:true},
  'monthly-settings':{budgetId,defaults:{},monthlyOverrides:{}}, 'native-budgets':{},
  'service-state':{observations:[],occurrences:[]},
  'ledger-writes':{tombstones:[],splitTombstones:[],deletions:[],edits:[]},
  'master-writes':{balanceEntries:[],scheduleAudits:[],catchUps:[],moneyForward:[],moneyForwardRules:{categories:{},accounts:{}}}
});
function parseJSON(bytes) {
  check(bytes instanceof Uint8Array && bytes.length>0 && bytes.length<=16*1024*1024);
  return JSON.parse(fromUTF8(bytes));
}
function domainIndex(values,label,id=(x)=>x.id) {
  const m=new Map();
  for(const v of values) {
    check(object(v)&&validId(id(v))&&!m.has(id(v)),label+'の識別子を確認できません。');
    m.set(id(v),v);
  }
  return m;
}
function parseDB(db) {
  db.run('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;');
  const [[version]]=rows(db,'PRAGMA user_version');
  check(Number.isSafeInteger(version)&&version>=1&&version<=4,'このSQLite世代は未対応です。');
  const schema=rows(db,"SELECT type,name,tbl_name FROM sqlite_schema ORDER BY name");
  const expected=new Set(['objects','artifacts','provenance','control']);
  check(schema.filter(([type])=>type==='table').length===4&&schema.every(([type,name,table])=>
    (type==='table'&&expected.has(name)) || (type==='index'&&/^sqlite_autoindex_(objects|artifacts|provenance)_1$/.test(name)&&expected.has(table))));
  check(rows(db,'PRAGMA quick_check(1)')[0]?.[0]==='ok','SQLiteの整合性を確認できません。');
  const control=rows(db,'SELECT id,revision FROM control');
  check(control.length===1&&control[0][0]===1&&Number.isSafeInteger(control[0][1])&&control[0][1]>=0);
  const collections=new Map(),objectKeys=new Set();
  for(const [name,id,ordinal,bytes]of rows(db,'SELECT collection,id,ordinal,json FROM objects ORDER BY collection,ordinal,id')) {
    check(typeof name==='string'&&/^[a-z0-9-]{1,100}$/.test(name)&&validId(id)&&Number.isSafeInteger(ordinal)&&ordinal>=0);
    const key=JSON.stringify([name,id]);check(!objectKeys.has(key));objectKeys.add(key);
    const v=parseJSON(bytes); check(object(v));
    const values=collections.get(name)??[];values.push({id,ordinal,v});collections.set(name,values);
  }
  const provenance=rows(db,'SELECT id,payload FROM provenance ORDER BY id');
  for(const [id,bytes]of provenance) check(validId(id)&&bytes instanceof Uint8Array);
  return {version,collections,provenance,parsedArtifacts:rows(db,'SELECT id,metadata,payload FROM artifacts ORDER BY id')};
}
function transactionProjection(raw, dateFallback) {
  check(validId(raw.id)&&validId(raw.accountId)&&validDay(raw.date)&&typeof raw.cleared==='boolean');
  const amount=yen(raw.amountYen);
  const tx={id:raw.id,kind:raw.kind,date:raw.date,amount:Math.abs(amount),signedAmount:raw.kind==='transfer'?undefined:amount,
    payee:raw.payeeName??'',memo:raw.memo??'',note:raw.memo??'',accountId:raw.accountId,categoryId:raw.categoryId??null,
    excluded:raw.excludedFromSpending===true,cleared:raw.cleared,reconciled:raw.reconciled===true,
    createdAt:raw.updatedAt??dateFallback,updatedAt:raw.updatedAt??dateFallback,_native:raw};
  if(raw.splits!=null) {
    check(Array.isArray(raw.splits));
    tx.splits=raw.splits.map(s=>({id:s.id,categoryId:s.categoryId??null,amount:Math.abs(yen(s.amountYen)),signedAmount:s.amountYen,
      note:s.memo??'',_native:s}));
  }
  return tx;
}
function decodeBalances(data) {
  const out=[];
  for(const [id,r]of domainIndex(data,'調整')) {
    check(validId(r.accountId)&&validDay(r.date));
    const amount=yen(r.amountYen);
    out.push({id,kind:'adjustment',date:r.date,amount:Math.abs(amount),delta:amount,payee:r.label??'残高調整',
      note:'',accountId:r.accountId,categoryId:null,excluded:false,_native:r});
  }
  return out;
}
function projectTransactions(values, adjustments, fallback, accounts) {
  const all=domainIndex(values,'取引'), ordinals=new Map(values.map((v,i)=>[v.id,i])), mapped=[];
  for(const t of values) {
    const row=transactionProjection(t,fallback); row._ordinal=ordinals.get(t.id);
    if(t.kind==='transfer') {
      const p=all.get(t.transferId);
      check(p?.kind==='transfer'&&p.transferId===t.id&&t.accountId===p.transferAccountId&&p.accountId===t.transferAccountId&&
        t.accountId!==p.accountId&&yen(p.amountYen)===-t.amountYen&&t.amountYen!==0&&validDay(p.date),
        '対になる振替を確認できません。iOSで修正してから書き出してください。');
      if(t.amountYen>0) continue;
      check(t.date===p.date,'日付が異なる振替はこのWeb版では安全に扱えません。');
      row.toAccountId=p.accountId; row._peer=p;row._peerOrdinal=ordinals.get(p.id);
    }
    mapped.push(makeTransaction(row));
  }
  for(const b of decodeBalances(adjustments)) mapped.push(makeTransaction({...b,createdAt:fallback,updatedAt:fallback}));
  check(mapped.every(t=>accounts.has(t.accountId)&&(!t.toAccountId||accounts.has(t.toAccountId))));
  return mapped;
}
function projectHistoryRows(values,fallback) {
  check(Array.isArray(values));
  const index=new Map(values.map(t=>[t.id,t])),out=[];
  for(const t of values){
    const row=transactionProjection(t,fallback);
    if(t.kind==='transfer'){
      const peer=index.get(t.transferId);
      if(peer&&t.amountYen>0)continue;
      row.toAccountId=peer?.accountId??t.transferAccountId;row._peer=peer;
    }
    out.push(row);
  }
  return out;
}
function projectRecurringGeneration(g,fallback) {
  check(validId(g.id)&&validId(g.scheduleId)&&Array.isArray(g.occurrences));
  return {...g,occurrences:g.occurrences.map(o=>{
    check(validDay(o.date)&&['created','retained','deleted'].includes(o.status));
    return {...o,transaction:transactionProjection(o.transaction,g.createdAt??fallback),_native:o};
  }),_native:g};
}
function projectMoneyForwardHistory(b,fallback) {
  check(validId(b.id)&&Array.isArray(b.rows)&&['completed','undone'].includes(b.status));
  return {...b,rows:b.rows.map(r=>({...r,transaction:r.transaction?transactionProjection(r.transaction,b.createdAt??fallback):undefined,
    retained:b.status==='undone'&&r.status==='created',_native:r})),_native:b};
}
function budgetRows(original,native) {
  const result=[];
  function put(categoryId,month,amount,source) {
    check(validId(categoryId)&&(month==='default'||validMonth(month)));
    yen(amount,{negative:false});
    const id=JSON.stringify([month,categoryId]);
    result.push({id,categoryId,month,amount,source});
  }
  function consider(value,category,month,source) {
    if(typeof value==='number') put(category,month,value,source);
    else check(object(value)&&value.inherit===true);
  }
  const overrides=original.monthlyOverrides;
  check(object(original.defaults)&&object(overrides)&&object(native));
  for(const [k,v]of Object.entries(original.defaults)) consider(v,k,'default','default');
  if(original.defaultTotal!=null)consider(original.defaultTotal,'__total__','default','default');
  for(const [m,v]of Object.entries(overrides)) {
    check(validMonth(m)&&object(v));
    for(const [k,x]of Object.entries(v)) consider(x,k,m,'override');
  }
  for(const [m,v]of Object.entries(original.monthlyTotals??{}))consider(v,'__total__',m,'override');
  for(const [m,v]of Object.entries(native)) {
    check(validMonth(m)&&object(v));
    for(const [k,a]of Object.entries(v)) {
      yen(a);
      if(a>0&&original.defaultTotal==null&&!Object.hasOwn(overrides[m]??{},k))put(k,m,a,'native');
    }
  }
  return result;
}
const fromStatement=s=>({id:s.id,importId:s.importId,provider:s.provider,accountId:s.accountId??null,externalId:s.externalId,
  date:s.usedDate,postedDate:s.postedDate,amount:yen(s.amountYen,{negative:false,zero:false}),kind:s.kind,payee:s.merchant,description:s.merchant,
  fingerprint:s.sourceFingerprint,duplicateOrdinal:s.duplicateOrdinal,paymentMethod:s.paymentMethod,_native:s});
function statementProjection(s) {
  check(validId(s.id)&&validId(s.importId)&&supportedProviders.has(s.provider)&&validDay(s.usedDate)&&['purchase','refund'].includes(s.kind)
    &&validId(s.sourceFingerprint)&&Number.isSafeInteger(s.duplicateOrdinal)&&s.duplicateOrdinal>=0&&typeof s.merchant==='string');
  return fromStatement(s);
}
function readMatches(resolutions, statements, txs) {
  const latest=new Map();
  for(const r of resolutions) {
    if(!statements.has(r.statementId)) continue;
    if(!latest.has(r.statementId)||(Date.parse(r.updatedAt??r.createdAt??EPOCH)>=Date.parse(latest.get(r.statementId).updatedAt??latest.get(r.statementId).createdAt??EPOCH)))latest.set(r.statementId,r);
  }
  return Array.from(latest.values(),r=>{
    const attached=txs.has(r.actualTransactionId);
    return {id:r.id,statementId:r.statementId,transactionId:attached?r.actualTransactionId:null,candidates:[],reason:r.status==='failed'?'照合結果を確認してください。':'iOSから復元',
      status:r.status==='applied' ? (r.resolution==='ignored'?'ignored':attached?'matched':'review') : 'review',
      action:r.resolution==='ignored'?'ignore':undefined, manual:r.source==='user',source:'ios',_native:r};
  });
}
async function decodeArtifacts(entries, archive, version) {
  check(entries.length===archive.size,'原本の件数が一致しません。');
  const artifacts=new Map();
  for(const [id,bytes,embedded]of entries) {
    const blob=archive.get(id),m=parseJSON(bytes);
    check(typeof m.id==='string'&&m.id===id&&typeof m.contentType==='string'&&m.contentType.length>0&&typeof m.ownerKind==='string'&&validId(m.ownerId)
      &&m.present===true&&isInstant(m.createdAt)&&blob&&embedded instanceof Uint8Array,'原本の情報を確認できません。');
    if(version===3)check(embedded.length===0,'v3の原本がデータベースに重複しています。');
    else check(sameBytes(embedded,blob),'同じ原本の内容が一致しません。');
    check(m.size==null||m.size===blob.length,'原本のサイズが一致しません。');
    check(m.sha256==null||m.sha256===''||m.sha256===await sha256(blob),'原本のチェックサムが一致しません。');
    artifacts.set(id,{metadata:m,bytes:new Blob([blob],{type:m.contentType})});
  }
  return artifacts;
}
const safeImageType = new Set(['image/jpeg','image/png','image/webp']);
function projectReceipts(values, drafts, artifacts) {
  const byDraft=domainIndex(drafts,'レシート下書き');
  const items=[],used=new Map();
  for(const raw of values) {
    check(validId(raw.id)&&isInstant(raw.createdAt)&&isInstant(raw.updatedAt)&&object(raw.aiSuggestion)&&object(raw.registration)
      &&receiptStatuses.has(raw.registration.status),'レシートの形式が不正です。');
    const d=byDraft.get(raw.id)??byDraft.get('receipt-draft:'+raw.id);
    if(d) byDraft.delete(d.id);
    const v=d?.value, confirmed=raw.confirmedValue;
    const fields=v?{payee:v.merchant,date:v.purchasedDate,amount:v.totalAmountText,accountId:v.accountId,categoryId:v.categoryId,note:v.memo??'',excluded:v.excludedFromSpending??false}
      :confirmed?{payee:confirmed.merchant,date:confirmed.purchasedDate,amount:confirmed.totalAmountYen,accountId:confirmed.accountId,categoryId:confirmed.categoryId,note:confirmed.memo??'',excluded:confirmed.excludedFromSpending??false}:{};
    if(v) {
      fields.splits=(v.items??[]).map(i=>({...i,amount:i.amountYen??'',note:i.name,categoryId:i.categoryId??'',taxRate:i.taxRatePercent??''}));
      fields.adjustments=(v.adjustments??[]).map(a=>({...a,amount:a.amountYen,targetItemId:a.targetItemId??''}));
      if(v.taxes!=null)fields.taxes=v.taxes.map(t=>({...t,rate:t.ratePercent,base:t.taxableAmountYen,amount:t.taxAmountYen}));
      fields.taxAmount=v.taxAmountText;
    }
    const item={id:raw.id,status:receiptStatuses.get(raw.registration.status),transactionId:raw.registration.actualTransactionId??null,
      createdAt:raw.createdAt,updatedAt:raw.updatedAt,draftUpdatedAt:d?.updatedAt,fields,image:null,confirmedValue:confirmed?clone(confirmed):undefined,_native:raw,_draft:d};
    const id=raw.image?.blobId;
    if(raw.image && id) {
      const artifact=artifacts.get(id);
      item.nativeImageId=id;
      const allowed=safeImageType.has(raw.image.contentType)&&!id.startsWith('statement-source:');
      if(artifact && allowed && raw.image.retention!=='removed') {
        check(artifact.metadata.contentType===raw.image.contentType&&artifact.bytes.size===raw.image.sizeBytes,'レシート画像の情報が一致しません。');
        item._nativeImageMetadata=artifact.metadata;item.image=artifact.bytes;
        used.set(id,true);
      } else if (raw.image.retention==='removed') {
        item.imageRetention='removed';
        item.nativeImageRemoved=true;
        if(artifact&&allowed)used.set(id,true);
      }
    }
    items.push(item);
  }
  for(const id of used.keys()) artifacts.delete(id);
  // Valid standalone editor documents are preserved even if a prior native cleanup hid their parent.
  return {items,orphanDrafts:[...byDraft.values()]};
}
function materialize(v) {const out=[];for(const r of v??[])out.push(r.v);return out;}
export async function readBackup(blob) {
  try {
    const {manifest,database,artifacts}=await readNativeArchive(blob);
    check(sameBytes(database.subarray(0,16),utf8('SQLite format 3\0')));
    const SQL=await engine(); const db=new SQL.Database(database);
    let parsed;
    try { parsed=parseDB(db); } finally {db.close();}
    const {version,collections,provenance,parsedArtifacts}=parsed;
    const vals=n=>materialize(collections.get(n));
    const one=(n,fallback)=>{
      const values=vals(n);
      check(values.length===1||(values.length===0&&fallback!==undefined),n+'の設定を確認できません。');
      return values[0]??fallback;
    };
    const state=emptyState(), defaults=sourceDefaults(state.householdId), exportedAt=manifest.exportedAt;
    const monthly=one('monthly-settings');
    check(validId(monthly.budgetId));
    const nativeBudgets=one('native-budgets');
    state.householdId=monthly.budgetId;
    const ledger=one('ledger-writes',version<=2?defaults['ledger-writes']:undefined);
    const service=one('service-state',version===1?defaults['service-state']:undefined);
    check(Array.isArray(service.observations)&&Array.isArray(service.occurrences),'照合・定期登録の履歴を確認できません。');
    const master=one('master-writes',version<=3?defaults['master-writes']:undefined);
    check(Array.isArray(master.balanceEntries)&&Array.isArray(ledger.tombstones)&&Array.isArray(ledger.splitTombstones)&&Array.isArray(ledger.deletions)&&Array.isArray(ledger.edits));
    // Old native DB migrations can reconstruct dated opening balances from Actual CRDT provenance.
    // Do not present guessed balances; re-export that particular old family with current iOS first.
    if(version<=3&&master.balanceEntries.length===0&&provenance.some(([id])=>id==='actual-budget.zip'))
      throw Error('古いActual由来の開始残高は現在のiOS版で開いてから書き出してください。');
    if(version===1&&provenance.some(([id])=>id==='manifest.json'||id==='local-data.json'))
      throw Error('古い統合履歴は現在のiOS版で開いてから書き出してください。');

    const accounts=domainIndex(vals('accounts'),'支払元');
    state.accounts=Array.from(accounts.values(),a=>{
      check(typeof a.name==='string'&&typeof a.closed==='boolean'&&supportedAccountTypes.has(a.accountType),'支払元の形式が不正です。');
      return {id:a.id,name:a.name,initialBalance:yen(a.balanceYen),type:a.accountType,closed:a.closed,offbudget:a.offbudget,statementProvider:a.statementProvider,_native:a};
    });
    state.categories=Array.from(domainIndex(vals('categories'),'カテゴリ').values(),c=>{
      check(typeof c.name==='string'&&typeof c.isIncome==='boolean'&&typeof c.hidden==='boolean');
      return {id:c.id,name:c.name,kind:c.isIncome?'income':'expense',hidden:c.hidden,groupId:c.groupId,tone:c.tone,_native:c};
    });
    state.transactions=projectTransactions(vals('transactions'),master.balanceEntries,exportedAt,accounts);
    const tombstoneIds=new Set(ledger.tombstones.filter(x=>x.tombstone!==false).map(x=>x.transaction?.id));
    check(!state.transactions.some(t=>tombstoneIds.has(t.id)||tombstoneIds.has(t._peer?.id)),'削除済み取引の重複を確認できません。');
    state.budgets=budgetRows(monthly,nativeBudgets);
    state.statements=Array.from(domainIndex(vals('statements'),'明細').values(),statementProjection);
    state.imports=Array.from(domainIndex(vals('imports'),'明細取込').values(),r=>{
      check(r.kind==='statement-import'&&object(r.value)&&supportedProviders.has(r.value.provider)&&isInstant(r.updatedAt));
      return {id:r.id,provider:r.value.provider,accountId:r.value.accountId,createdAt:r.value.createdAt,updatedAt:r.updatedAt,
        fileHash:r.value.fileHash,totalRows:r.value.totalRows,reviewRows:r.value.needsReviewRows??[],_native:r};
    });
    const imports=new Set(state.imports.map(x=>x.id));
    check(state.statements.every(x=>imports.has(x.importId)),'明細の取込元を確認できません。');
    const txs=new Set(state.transactions.map(t=>t.id));
    const statements=new Set(state.statements.map(t=>t.id));
    state.matches=readMatches(vals('resolutions'),statements,txs);
    // Native manualStatementIds blocks automatic selection until a human decides. It is a
    // statement-wide hold, not an assertion that a particular iOS candidate was rejected.
    const manual = service.reconciliation?.manualStatementIds ?? [];
    check(Array.isArray(manual)&&manual.every(validId),'手動確認の履歴を読み取れません。');
    for(const id of new Set(manual)) {
      if(!statements.has(id))continue;
      const prior=state.matches.find(m=>m.statementId===id);
      if(prior) {
        if(prior.status!=='matched'&&prior.status!=='ignored')Object.assign(prior,{manual:true,action:'different'});
      } else {
        state.matches.push({id:newId(),statementId:id,transactionId:null,status:'missing',action:'different',manual:true,
          candidates:[],reason:'自動照合を止めた手動確認待ち',source:'ios'});
      }
    }
    const art=await decodeArtifacts(parsedArtifacts,artifacts,manifest.formatVersion);
    const {items,orphanDrafts}=projectReceipts([...domainIndex(vals('receipts'),'レシート').values()],vals('receipt-drafts'),art);
    state.receiptDrafts=items;
    state.payroll=clone(vals('payroll'));
    check(![...art.values()].some(a=>/payroll|salary|pay-slip/i.test(a.metadata.ownerKind)),'給与明細の写真を含む形式は復元できません。iOS版から写真なしで書き出してください。');
    state.recurringHistory=clone(service.occurrences);
    state.scheduleAudits=clone(master.scheduleAudits??[]);
    state.recurringGenerations=(master.catchUps??[]).map(g=>projectRecurringGeneration(g,exportedAt));
    state.moneyForward=(master.moneyForward??[]).map(b=>projectMoneyForwardHistory(b,exportedAt));
    state.moneyForwardRules=clone(master.moneyForwardRules??{categories:{},accounts:{}});
    state.editHistory=ledger.edits.map(e=>({...e,before:projectHistoryRows(e.before,exportedAt),after:projectHistoryRows(e.after,exportedAt),_native:e}));
    state.ruleOverrides=clone(vals('rule-overrides'));
    state.reconciliationRejections=clone(service.reconciliation?.rejections??[]);
    state.schedules=Array.from(domainIndex(vals('recurring'),'定期登録').values(),s=>({...s,amount:yen(s.amountYen),date:s.startDate,excluded:s.excludedFromSpending===true,_native:s}));
    state.rules=vals('rules').map(r=>({...r,id:r.targetType+':'+r.normalizedName,_native:r}));
    state.settings={...one('settings')};
    check(['system','light','dark'].includes(state.settings.theme),'端末設定の形式が不正です。');
    const mappedNames=new Set(['transactions','accounts','categories','receipts','receipt-drafts','imports','statements','recurring','rules','master-writes']);
    const extra=[];
    for(const [name,entries]of collections)if(!mappedNames.has(name))extra.push([name,entries]);
    state.native={databaseVersion:version,extra,master,orphans:orphanDrafts,provenance,
      artifacts:Array.from(art,([id,a])=>({id,...a})),exportedAt,budgetProjection:clone(state.budgets),
      snapshots:await Promise.all(['transactions','accounts','categories','receipts','statements','imports','resolutions'].map(n=>projectionDigest(vals(n))))};
    state.updatedAt=exportedAt;
    validateState(state);
    const warnings=[];
    if(state.native.extra.some(([n,e])=>e.length&&!collectionNames.includes(n)))warnings.push('Webで表示しないiOSの記録はそのまま保持します。');
    if(version<4)warnings.push('旧SQLite世代の既知の設定を補完しました。');
    return {state,exportedAt,version:manifest.formatVersion,sqliteVersion:version,counts:backupCounts(state),warnings};
  } catch(e) {
    throw Error((e?.message||'バックアップを読み込めませんでした。').replace(/ 現在のデータは変更されていません。$/,'')+' 現在のデータは変更されていません。',{cause:e});
  }
}
const projectionDigest=async values=>sha256(utf8(JSON.stringify(values)));
const nativeAccount=(a)=>stripUndefined({...a._native,id:a.id,name:a.name,closed:a.closed===true,
  accountType:supportedAccountTypes.has(a.type)?a.type:'other',balanceYen:yen(a.initialBalance??0),
  offbudget:a.offbudget,statementProvider:a.statementProvider&&supportedProviders.has(a.statementProvider)?a.statementProvider:undefined});
const nativeCategory=(c)=>stripUndefined({...c._native,id:c.id,name:c.name,isIncome:c.kind==='income',hidden:c.hidden===true,
  groupName:c._native?.groupName??(c.kind==='income'?'収入':'支出'),groupId:c.groupId,usageCount:c._native?.usageCount??0,
  tone:['food','daily','transport','fun','util','comm','other'].includes(c.tone)?c.tone:undefined});
function nativeCategories(state,originalGroups) {
  const groups=clone(originalGroups);
  const categories=state.categories.map(nativeCategory);
  // Native lists use groupIds/categoryIds. Fresh Web categories do not leave that index empty.
  for(let i=0;i<categories.length;i++){
    const category=categories[i], input=state.categories[i];
    if(input._native)continue;
    let group=category.groupId?groups.find(g=>g.id===category.groupId):null;
    if(!group)group=groups.find(g=>!g.hidden&&g.name===category.groupName&&g.isIncome===category.isIncome);
    if(!group){
      const prefix='web-category-group:'+(category.isIncome?'income':'expense');
      const used=new Set(groups.map(g=>g.id));let id=prefix,n=0;
      while(used.has(id)){n++;id=prefix+':'+n;}
      group={id,name:category.groupName,isIncome:category.isIncome,hidden:false,categoryIds:[]};
      groups.push(group);
    }
    category.groupId=group.id;category.groupName=group.name;
    if(!group.categoryIds.includes(category.id)) group.categoryIds.push(category.id);
  }
  return {categories,groups};
}
function signed(t) {return t.kind==='transfer'?-t.amount:t.signedAmount??(t.kind==='expense'?-t.amount:t.amount);}
function sameProjectedTransaction(t) {
  const o=t._native;
  if(!o||t.id!==o.id||t.kind!==o.kind||t.date!==o.date||t.accountId!==o.accountId||
    signed(t)!==o.amountYen||t.payee!==(o.payeeName??'')||t.note!==(o.memo??'')||
    (t.categoryId??null)!==(o.categoryId??null)||Boolean(t.excluded)!==Boolean(o.excludedFromSpending)||
    Boolean(t.cleared)!==Boolean(o.cleared)||Boolean(t.reconciled)!==Boolean(o.reconciled)||
    (t.importedId??o.importedId)!==o.importedId||t.updatedAt!==(o.updatedAt??t.createdAt)) return false;
  if(t.kind==='transfer'&&t.toAccountId!==t._peer?.accountId)return false;
  const parts=t.splits??[], prior=o.splits??[];
  return parts.length===prior.length&&parts.every((p,i)=>{
    const q=prior[i];
    return p.id===q.id&&(p.categoryId??null)===(q.categoryId??null)&&(p.signedAmount??(signed(t)<0?-p.amount:p.amount))===q.amountYen
      &&(p.note??'')===(q.memo??'');
  });
}
function nativeTransactions(s,payees) {
  const txs=[],entries=[],ids=new Set(),order=new Map();
  const accountName=id=>s.accounts.find(a=>a.id===id)?.name??'';
  const getTransferPayee=accountId=>{
    const prior=payees.find(p=>p.transferAccountId===accountId);
    if(prior)return prior;
    const value={id:'web-transfer-payee:'+accountId,name:accountName(accountId),transferAccountId:accountId};
    payees.push(value);return value;
  };
  const put=(r,i)=>{check(!ids.has(r.id)&&validId(r.id));ids.add(r.id);txs.push(r);if(Number.isSafeInteger(i))order.set(r.id,i);};
  for(const t of s.transactions) {
    if(t.kind==='adjustment') {
      entries.push(stripUndefined({...t._native,id:t.id,date:t.date,accountId:t.accountId,amountYen:yen(t.delta??t.amount),label:t.payee||undefined}));continue;
    }
    if(sameProjectedTransaction(t)) {put(t._native,t._ordinal);if(t._peer)put(t._peer,t._peerOrdinal);continue;}
    const item=stripUndefined({...t._native,id:t.id,date:t.date,amountYen:signed(t),kind:t.kind,
      payeeName:t.payee||undefined,accountId:t.accountId,cleared:t.cleared??t._native?.cleared??false,
      excludedFromSpending:t.excluded===true,categoryId:t.categoryId??undefined,memo:t.note||undefined,
      importedId:t.importedId||t._native?.importedId||(t.kind==='transfer'?'web:'+t.id:undefined),
      reconciled:Boolean(t.reconciled)!==Boolean(t._native?.reconciled)?t.reconciled:t._native?.reconciled,
      updatedAt:isInstant(t.updatedAt)?t.updatedAt:undefined});
    if(t.kind!=='transfer'&&t._native?.payeeId&&t.payee!==(t._native.payeeName??'')) {
      // Do not keep an old merchant ID attached to a changed merchant name.
      // Preserve all existing payees; the native domain permits a nil payee ID.
      const exact=payees.filter(p=>!p.transferAccountId&&p.name===t.payee);
      if(exact.length===1)item.payeeId=exact[0].id;else delete item.payeeId;
    }
    if(t.kind==='transfer') {
      const outPayee=getTransferPayee(t.toAccountId), inPayee=getTransferPayee(t.accountId);
      const peerId=t._peer?.id??'web-transfer:'+t.id;
      put({...item,amountYen:-t.amount,payeeName:outPayee.name,payeeId:outPayee.id,transferAccountId:t.toAccountId,transferId:peerId,
        categoryId:undefined,categoryName:undefined},t._ordinal);
      put({...t._peer,id:peerId,date:t.date,amountYen:t.amount,kind:'transfer',accountId:t.toAccountId,cleared:t._peer?.cleared??false,
        payeeName:inPayee.name,payeeId:inPayee.id,memo:t.note||undefined,transferAccountId:t.accountId,transferId:t.id},t._peerOrdinal);
    } else {
      if(t.splits?.length) {
        item.isSplit=true;const sign=item.amountYen<0?-1:1;
        item.splits=t.splits.map(p=>stripUndefined({...p._native,id:p.id,amountYen:p.signedAmount??sign*p.amount,categoryId:p.categoryId??undefined,memo:p.note||undefined}));
      } else {delete item.splits;delete item.isSplit;}
      const category=s.categories.find(x=>x.id===t.categoryId);
      if(category)item.categoryName=category.name;
      else if(!t.categoryId)delete item.categoryName;
      put(item,t._ordinal);
    }
  }
  return {txs:txs.sort((a,b)=>(order.get(a.id)??Infinity)-(order.get(b.id)??Infinity)||0),entries};
}
function updateBudgets(current,previous,macro,nativeBudgets) {
  const key=b=>JSON.stringify([b.month,b.categoryId]);
  const old=new Map(previous.map(b=>[key(b),b])),next=new Map(current.map(b=>[key(b),b]));
  const remove=b=>{
    if(b.month==='default'&&b.categoryId==='__total__')delete macro.defaultTotal;
    else if(b.month==='default')delete macro.defaults[b.categoryId];
    else if(b.categoryId==='__total__'&&macro.monthlyTotals)delete macro.monthlyTotals[b.month];
    else if(b.source==='native'&&nativeBudgets[b.month])delete nativeBudgets[b.month][b.categoryId];
    else if(macro.monthlyOverrides[b.month])delete macro.monthlyOverrides[b.month][b.categoryId];
  };
  for(const [k,b]of old)if(!next.has(k))remove(b);
  for(const [k,b]of next) {
    if(old.get(k)?.amount===b.amount)continue;
    if(b.month==='default'&&b.categoryId==='__total__')macro.defaultTotal=b.amount;
    else if(b.month==='default')macro.defaults[b.categoryId]=b.amount;
    else if(b.categoryId==='__total__') (macro.monthlyTotals??={})[b.month]=b.amount;
    else if(old.get(k)?.source==='native') (nativeBudgets[b.month]??={})[b.categoryId]=b.amount;
    else (macro.monthlyOverrides[b.month]??={})[b.categoryId]=b.amount;
  }
}
function addArtifact(art,id,blob,meta,preserve=false) {
  if(art.has(id)) {
    const existing=art.get(id);
    check(existing.blob===blob||existing.blob.size===blob.size,'同じ原本IDに異なる写真があります。');
    if(existing.blob!==blob)existing.checkPeers.push(blob);
    return;
  }
  check(artifactPath(id).length<=256&&blob instanceof Blob);
  art.set(id,{blob,meta,preserve,checkPeers:[]});
}
function draftNumber(value,{optional=false}={}) {
  if(value==null||value===''){if(optional)return undefined;throw Error('レシート下書きの税・調整を確認してください。');}
  const text=String(value).normalize('NFKC').trim();
  check(/^-?(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)$/.test(text),'レシート下書きの未確定の金額はiOS形式に書き出せません。入力を確認してください。');
  return yen(Number(text.replaceAll(',','')));
}
function draftItems(fields,old) {
  if(!Array.isArray(fields.splits))return fields.receiptItems??fields.items??old?.items??[];
  return fields.splits.map(x=>{
    const prior=(old?.items??[]).find(y=>y.id===x.id)??{};
    const id=x.id??prior.id;check(validId(id),'品目の識別子を確認してください。');
    const rate=x.taxRate===''||x.taxRate==null?undefined:Number(x.taxRate);
    check(rate==null||(Number.isFinite(rate)&&rate>0&&rate<=100),'品目の税率を確認してください。');
    return stripUndefined({...prior,id,name:x.note??x.name??prior.name??'',
      amountYen:draftNumber(x.amount??x.amountYen,{optional:true}),categoryId:x.categoryId||undefined,
      quantity:x.quantity??prior.quantity,unitPriceYen:x.unitPriceYen??prior.unitPriceYen,taxRatePercent:rate});
  });
}
function draftAdjustments(fields,old) {
  if(!Array.isArray(fields.adjustments))return old?.adjustments??[];
  return fields.adjustments.map(x=>{
    const prior=(old?.adjustments??[]).find(y=>y.id===x.id)??{};
    const id=x.id??prior.id;check(validId(id),'調整の識別子を確認してください。');
    return stripUndefined({...prior,id,label:x.label??prior.label??'',
      amountYen:draftNumber(x.amount??x.amountYen),targetItemId:x.targetItemId||undefined});
  });
}
function draftTaxes(fields,old) {
  if(!Array.isArray(fields.taxes))return old?.taxes;
  return fields.taxes.map(x=>{
    const rate=Number(x.rate??x.ratePercent);check(Number.isFinite(rate)&&rate>0&&rate<=100,'税率を確認してください。');
    return {ratePercent:rate,taxableAmountYen:draftNumber(x.base??x.taxableAmountYen),taxAmountYen:draftNumber(x.amount??x.taxAmountYen)};
  });
}
function nativeReceipts(s,artifacts,now) {
  const oldDrafts=s.native?.orphans??[];
  const raws=[],drafts=oldDrafts.slice();
  for(const r of s.receiptDrafts) {
    const raw=r._native??{};
    const fields=r.fields??{};
    const status=r.status==='registered'?'applied':r.status;
    const t=s.transactions.find(tx=>tx.id===r.transactionId);
    const id=r.nativeImageId??'web-receipt:'+r.id;
    const updatedAt=isInstant(r.updatedAt)?r.updatedAt:now,createdAt=isInstant(r.createdAt)?r.createdAt:updatedAt;
    const original=raw.image;
    let image;
    if(r.image&&!r.nativeImageRemoved) {
      const type=r.image.type;
      check(safeImageType.has(type),'レシート画像の形式を確認できません。');
      image={...(original??{}),blobId:id,contentType:type,sizeBytes:r.image.size};
      addArtifact(artifacts,id,r.image,r._nativeImageMetadata??{id,ownerKind:'receipt',ownerId:r.id,contentType:type,createdAt,present:true},r._nativeImageMetadata!=null);
    } else if(original || r.removedImageSize!=null || r.imageRetention==='removed') {
      image={blobId:id,contentType:original?.contentType??'image/jpeg',sizeBytes:original?.sizeBytes??r.removedImageSize??0,
        retention:r.nativeImageRemoved||r.imageRetention==='removed'?'removed':original?.retention};
    }
    if(raw.image?.retention==='removed'&&!r.image)image={...raw.image,retention:'removed'};
    let confirmed=r.confirmedValue??raw.confirmedValue;
    if(t&&status==='applied'&&(!confirmed||raw.registration?.status!=='applied')) {
      confirmed=stripUndefined({...confirmed,merchant:t.payee||fields.payee||'',purchasedDate:t.date,totalAmountYen:t.amount,
        accountId:t.accountId,categoryId:t.categoryId??'',excludedFromSpending:t.excluded,memo:t.note||undefined});
    } else if(t&&confirmed&&t._native) {
      const o=t._native;confirmed={...confirmed};
      if(t.payee!==(o.payeeName??''))confirmed.merchant=t.payee;
      if(t.date!==o.date)confirmed.purchasedDate=t.date;
      if(t.amount!==Math.abs(o.amountYen))confirmed.totalAmountYen=t.amount;
      if(t.accountId!==o.accountId)confirmed.accountId=t.accountId;
      if((t.categoryId??null)!==(o.categoryId??null))confirmed.categoryId=t.categoryId??'';
      if(Boolean(t.excluded)!==Boolean(o.excludedFromSpending))confirmed.excludedFromSpending=Boolean(t.excluded);
      if(t.note!==(o.memo??''))confirmed.memo=t.note||undefined;
    }
    const Registration={...raw.registration,status,actualTransactionId:r.transactionId??undefined};
    raws.push(stripUndefined({...raw,id:r.id,createdAt,updatedAt,image,aiSuggestion:raw.aiSuggestion??{source:'unclassified'},
      confirmedValue:confirmed,registration:Registration}));
    if(r._draft||((r.status==='pending'||r.status==='failed'||r.status==='processing')&&Object.keys(fields).length)) {
      const d=r._draft??{};
      const value={...(d.value??{}),merchant:fields.payee??fields.merchant??d.value?.merchant??'',purchasedDate:fields.date??d.value?.purchasedDate??'',
        totalAmountText:String(fields.amount??d.value?.totalAmountText??''),categoryId:fields.categoryId??d.value?.categoryId??'',
        accountId:fields.accountId??d.value?.accountId??'',items:draftItems(fields,d.value),adjustments:draftAdjustments(fields,d.value),
        taxes:draftTaxes(fields,d.value),
        taxAmountText:fields.taxAmount??fields.taxAmountText??(fields.taxAmountYen!=null?String(fields.taxAmountYen):undefined)??d.value?.taxAmountText??'',excludedFromSpending:fields.excluded??d.value?.excludedFromSpending??false,
        memo:fields.note===''&&d.value?.memo==null?undefined:fields.note??d.value?.memo};
      if(r._draft&&JSON.stringify(value)===JSON.stringify(d.value)&&!r.draftUpdatedAt)drafts.push(d);
      else drafts.push({id:d.id??r.id,kind:d.kind??'category-state',value,updatedAt:isInstant(r.draftUpdatedAt)?r.draftUpdatedAt:updatedAt});
    }
  }
  return {raws,drafts};
}
function nativeStatement(s) {
  if(s._native)return s._native;
  check(supportedProviders.has(s.provider)&&validId(s.importId));
  return stripUndefined({...s._native,id:s.id,importId:s.importId,provider:s.provider,externalId:s.externalId,
    kind:s.kind??'purchase',usedDate:s.date,postedDate:s.postedDate,merchant:s.payee??s.description??'',amountYen:s.amount,
    paymentMethod:s.paymentMethod,sourceFingerprint:s.fingerprint,duplicateOrdinal:s.duplicateOrdinal??1,accountId:s.accountId??undefined});
}
function nativeImport(r,artifacts,now) {
  if(r._native)return r._native;
  const fallback=r._native?.value??{};
  const createdAt=r.createdAt??fallback.createdAt??now;
  const data=r.csv;
  if(data instanceof Blob) {
    const id='statement-source:'+r.id;
    addArtifact(artifacts,id,data,{id,ownerKind:'statement-import',ownerId:r.id,contentType:'text/csv',createdAt,present:true});
  }
  return {id:r.id,kind:'statement-import',updatedAt:r.updatedAt??now,value:stripUndefined({...fallback,provider:r.provider,
    fileHash:r.fileHash??fallback.fileHash??'',encoding:r.encoding??fallback.encoding??'utf-8',accountId:r.accountId??undefined,
    headerSignature:r.headerSignature??fallback.headerSignature??'web',totalRows:r.totalRows??fallback.totalRows??0,
    excludedRows:r.excludedRows??fallback.excludedRows??0,duplicateRowsInFile:r.duplicateRowsInFile??fallback.duplicateRowsInFile??0,
    needsReviewRows:r.reviewRows??fallback.needsReviewRows,createdAt})};
}
function nativeMatching(s,prior,runs,now) {
  const original=new Map(prior.map(r=>[r.id,r]));
  const known=new Map(s.statements.map(r=>[r.id,r]));
  const txs=new Map(s.transactions.map(t=>[t.id,t]));
  const represented=new Set(s.matches.map(m=>m._native?.id).filter(Boolean));
  const survive=prior.filter(r=>!represented.has(r.id)&&(!r.actualTransactionId||txs.has(r.actualTransactionId)));
  let run=null;
  for(const m of s.matches) {
    if(!known.has(m.statementId))continue;
    const old=m._native&&original.get(m._native.id);
    const tx=txs.get(m.transactionId);
    if(old&&m.source==='ios'&&((m.status==='matched'&&old.actualTransactionId===tx?.id)||
          (m.status==='ignored'&&old.resolution==='ignored')||(m.status==='review'&&old.status!=='applied'))) {
      survive.push(old);continue;
    }
    if(!['matched','ignored'].includes(m.status))continue;
    if(m.status==='matched'&&!tx)continue;
    const statement=known.get(m.statementId);
    const receipt=s.receiptDrafts.find(r=>r.transactionId===tx?.id&&r.status==='registered');
    run??={runId:newId(),createdAt:now,completedAt:now,mode:'web',ruleVersion:'web-local-v1',candidates:[],statementResults:[],receiptResults:[]};
    const receiptId=receipt?.id??(tx?'actual:'+tx.id:undefined);
    const resolution=m.status==='ignored'?'ignored':m.action==='register'?'no_receipt':'same_expense';
    survive.push(stripUndefined({id:m.id,runId:run.runId,statementId:m.statementId,resolution,source:m.manual===false?'automatic':'user',
      receiptId,accountId:statement.accountId??undefined,categoryId:tx?.categoryId??undefined,statementAmountYen:statement.amount,status:'applied',
      actualTransactionId:tx?.id,actualSnapshot:tx?{date:tx.date,amountYen:signed(tx),payeeName:tx.payee,accountId:tx.accountId,
        isSplit:Boolean(tx.splits?.length),cleared:tx.cleared??false}:undefined,
      statementSnapshot:{usedDate:statement.date,merchant:statement.payee,kind:statement.kind??'purchase'},createdAt:m.createdAt??now,updatedAt:m.updatedAt??now}));
    run.statementResults.push({statementTransactionId:m.statementId,status:tx?'matched':'unmatched_statement',matchedReceiptId:receiptId,reasonCodes:[]});
    if(tx&&receiptId)run.receiptResults.push({receiptId,status:'matched',matchedStatementTransactionId:m.statementId,reasonCodes:[]});
  }
  if(run)runs.push(run);
  // The native reconciliation cache includes old copies of materialized rows and candidates.
  // Keep learned aliases, rejections and undo history, invalidate only its cached calculation.
  return {resolutions:survive,appendedRun:run};
}
function historyTransactions(state,list,payees) {
  return nativeTransactions({...state,transactions:list},payees).txs;
}
function historyTransaction(state,t,payees) {
  const one=historyTransactions(state,[t],payees);check(one.length===1,'履歴の取引形式を確認してください。');return one[0];
}
function nativeRecurringGeneration(state,g,payees) {
  return stripUndefined({...g._native,id:g.id,scheduleId:g.scheduleId,input:g.input,createdAt:g.createdAt,undoneAt:g.undoneAt,
    occurrences:g.occurrences.map(o=>stripUndefined({...o._native,date:o.date,status:o.status,
      transaction:o._native?.transaction??historyTransaction(state,o.transaction,payees)}))});
}
function nativeMoneyForwardBatch(state,b,payees) {
  return stripUndefined({...b._native,id:b.id,createdAt:b.createdAt,updatedAt:b.updatedAt,status:b.status,mappings:b.mappings,
    rows:b.rows.map(r=>stripUndefined({...r._native,row:r.row,importedId:r.importedId,status:r.status,recordChoice:r.recordChoice,
      transaction:r.transaction?(r._native?.transaction??historyTransaction(state,r.transaction,payees)):undefined}))});
}
function nativeEditHistory(state,e,payees) {
  if(e._native)return e._native;
  const before=historyTransactions(state,e.before,payees),after=historyTransactions(state,e.after,payees);
  check(before.length>0&&after.length>0,'編集履歴を確認してください。');
  return stripUndefined({id:e.id,before,after,appliedAt:e.appliedAt,receiptBefore:e.receiptBefore,receiptAfter:e.receiptAfter});
}
function nativeRule(r) {
  return stripUndefined({...r._native,targetType:r.targetType??'merchant',normalizedName:r.normalizedName,categoryId:r.categoryId,
    receipts:r.receipts??r._native?.receipts??1,matchingReceipts:r.matchingReceipts??r._native?.matchingReceipts??1,
    agreementPercent:r.agreementPercent??r._native?.agreementPercent??100,enabled:r.enabled??r._native?.enabled??true,
    deleted:r.deleted??r._native?.deleted??false});
}
function scheduleProjection(r) {
  const old=r._native??{};
  const name=r.name??'',kind=r.kind??old.kind;
  check(['expense','income'].includes(kind)&&validDay(r.startDate??r.date)&&validId(r.accountId)&&validId(r.categoryId)
    &&['weekly','monthly','yearly'].includes(r.frequency),'定期登録の書き出し形式を確認してください。');
  return stripUndefined({...old,id:r.id,name,kind,amountYen:yen(r.amount??r.amountYen,{negative:false,zero:false}),
    categoryId:r.categoryId,accountId:r.accountId,frequency:r.frequency,startDate:r.startDate??r.date,
    postsTransaction:r.postsTransaction??old.postsTransaction??true,nextDate:Object.hasOwn(r,'nextDate')?r.nextDate??undefined:old.nextDate,
    completed:r.completed??false,editable:r.editable??true,excludedFromSpending:r.excluded??old.excludedFromSpending??false});
}
function safeSpecialKey(v) {return ['__proto__','prototype','constructor'].includes(v);}
export async function exportBackup(s,{exportedAt=new Date().toISOString()}={}) {
  validateState(s);
  const now=exportedAt;
  check(isInstant(now));
  const d=sourceDefaults(s.householdId);
  const extra=new Map(clone(s.native?.extra??[]));
  const prior=name=>materialize(extra.get(name));
  const singleton=name=>clone(prior(name)[0]??d[name]);
  const put=(name,values)=>extra.set(name,values.map((v,i)=>({id:name==='receipt-drafts'?v.id:String(i),ordinal:i,v})));
  const art=new Map();
  for(const a of s.native?.artifacts??[])addArtifact(art,a.id,a.bytes,a.metadata,true);
  const payees=clone(prior('payees'));
  const {txs,entries}=nativeTransactions(s,payees);
  const {raws,drafts}=nativeReceipts(s,art,now);
  const accounts=s.accounts.map(nativeAccount),{categories,groups}=nativeCategories(s,prior('groups'));
  const master=clone(s.native?.master??d['master-writes']);master.balanceEntries=entries;
  if(s.scheduleAudits)master.scheduleAudits=clone(s.scheduleAudits);
  if(s.recurringGenerations)master.catchUps=s.recurringGenerations.map(g=>nativeRecurringGeneration(s,g,payees));
  if(s.moneyForward)master.moneyForward=s.moneyForward.map(b=>nativeMoneyForwardBatch(s,b,payees));
  if(s.moneyForwardRules)master.moneyForwardRules=clone(s.moneyForwardRules);
  const monthly=singleton('monthly-settings'),nativeBudgets=singleton('native-budgets');
  check(s.budgets.every(b=>!safeSpecialKey(b.categoryId)),'予算分類名をこの形式に書き出せません。');
  updateBudgets(s.budgets,s.native?.budgetProjection??[],monthly,nativeBudgets);
  const service=singleton('service-state');
  if(s.recurringHistory)service.occurrences=clone(s.recurringHistory);
  const runs=clone(prior('runs'));
  const statements=s.statements.map(nativeStatement),imports=(s.imports??[]).map(r=>nativeImport(r,art,now));
  const {resolutions:rs,appendedRun}=nativeMatching(s,prior('resolutions'),runs,now);
  const webHolds=s.matches.filter(m=>m.manual&&m.action==='different'&&m.status!=='matched'&&m.status!=='ignored').map(m=>m.statementId);
  if(service.reconciliation||webHolds.length||s.reconciliationRejections?.length) {
    const isNew=!service.reconciliation;
    const rc=service.reconciliation??(service.reconciliation={statements,imports,transactions:txs,accounts,categories,receipts:raws,
      resolutions:rs,aliases:[],rejections:[],suspected:[],manualStatementIds:[],undoHistory:[],
      requireSamePaymentSourceForAutoMatch:s.settings?.requireSamePaymentSourceForAutoMatch??true});
    const manual=[...new Set([...(rc.manualStatementIds??[]),...webHolds])];
    const rejections=s.reconciliationRejections??rc.rejections;
    const oldSettings=singleton('settings');
    const paymentSettingChanged=s.settings?.requireSamePaymentSourceForAutoMatchDefaultMigrated===true&&
      (s.settings.requireSamePaymentSourceForAutoMatch!==oldSettings.requireSamePaymentSourceForAutoMatch||
      oldSettings.requireSamePaymentSourceForAutoMatchDefaultMigrated!==true);
    const changed=isNew||manual.length!==(rc.manualStatementIds??[]).length||JSON.stringify(rejections)!==JSON.stringify(rc.rejections)||paymentSettingChanged;
    const snapshots=await Promise.all([txs,accounts,categories,raws,statements,imports,rs].map(projectionDigest));
    if(changed||snapshots.some((x,i)=>x!==s.native?.snapshots?.[i])) {
      Object.assign(rc,{transactions:txs,accounts,categories,receipts:raws,statements,imports,resolutions:rs,manualStatementIds:manual,rejections});
      if(paymentSettingChanged)rc.requireSamePaymentSourceForAutoMatch=s.settings.requireSamePaymentSourceForAutoMatch!==false;
      delete rc.preparedAtRun;
      if(appendedRun)rc.latest=appendedRun;
    }
  }
  const ledger=singleton('ledger-writes');
  if(s.editHistory)ledger.edits=s.editHistory.map(e=>nativeEditHistory(s,e,payees));
  const active=new Set(txs.map(t=>t.id));
  check(!ledger.tombstones.some(x=>x.tombstone!==false&&active.has(x.transaction?.id)),'削除済み取引と同じIDのため書き出しを停止しました。');
  for(const [name,values] of Object.entries({transactions:txs,accounts,categories,groups,payees,receipts:raws,'receipt-drafts':drafts,
    imports,statements,runs,resolutions:rs,recurring:s.schedules.map(scheduleProjection),
    rules:s.rules.map(nativeRule),payroll:s.payroll??prior('payroll'),'rule-overrides':s.ruleOverrides??prior('rule-overrides'),
    'service-state':[service],'ledger-writes':[ledger],'master-writes':[master],
    settings:[{...singleton('settings'),...s.settings,theme:s.settings?.theme??'system',receiptMaskingEnabled:s.settings?.receiptMaskingEnabled??true}],
    'monthly-settings':[monthly],'native-budgets':[nativeBudgets]}))put(name,values);
  const SQL=await engine(),db=new SQL.Database();
  const payloads=new Map();let database;
  try {
    db.run('PRAGMA user_version=4; CREATE TABLE objects(collection TEXT NOT NULL,id TEXT NOT NULL,ordinal INTEGER NOT NULL,json BLOB NOT NULL,PRIMARY KEY(collection,id)); CREATE TABLE artifacts(id TEXT PRIMARY KEY NOT NULL,metadata BLOB NOT NULL,payload BLOB NOT NULL); CREATE TABLE provenance(id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL); CREATE TABLE control(id INTEGER PRIMARY KEY CHECK(id=1),revision INTEGER NOT NULL);');
    db.run('INSERT INTO control VALUES(1,?)',[s.revision]);
    const stmt=db.prepare('INSERT INTO objects(collection,id,ordinal,json)VALUES(?,?,?,?)');
    try { for(const [name,vals]of extra) for(const item of vals)stmt.run([name,item.id,item.ordinal,utf8(JSON.stringify(item.v))]); }
    finally{stmt.free();}
    for(const [name,payload]of s.native?.provenance??[])db.run('INSERT INTO provenance VALUES(?,?)',[name,payload]);
    for(const [id,a]of art) {
      const b=new Uint8Array(await a.blob.arrayBuffer());
      for(const peer of a.checkPeers)check(sameBytes(b,new Uint8Array(await peer.arrayBuffer())),'同じ原本IDに異なる内容があります。');
      const digest=await sha256(b);
      const untouched=a.preserve&&(a.meta.size==null||a.meta.size===b.length)&&(a.meta.sha256==null||a.meta.sha256===''||a.meta.sha256===digest);
      const metadata=untouched?a.meta:{...a.meta,id,present:true,size:b.length,sha256:digest};
      db.run('INSERT INTO artifacts VALUES(?,?,?)',[id,utf8(JSON.stringify(metadata)),new Uint8Array(0)]);
      payloads.set(id,b);
    }
    database=db.export();
  } finally {db.close();}
  return createNativeArchive(database,payloads,now);
}
export function backupCounts(s) {
  return {transactions:s.transactions.filter(t=>t.kind!=='adjustment').length,accounts:s.accounts.length,categories:s.categories.length,
    statements:s.statements.length,receipts:s.receiptDrafts.length,matches:s.matches.length,adjustments:s.transactions.filter(t=>t.kind==='adjustment').length};
}
export function compareBackup(current,prepared) {
  const incoming=prepared.state??prepared;
  return {current:{updatedAt:current.updatedAt,counts:backupCounts(current)},
    incoming:{exportedAt:prepared.exportedAt??incoming.updatedAt,updatedAt:prepared.exportedAt??incoming.updatedAt,counts:backupCounts(incoming)},
    warnings:prepared.warnings??[],expectedRevision:current.revision};
}
export function restoreBackup(store,prepared,expectedRevision) {
  return store.restore(validateState(prepared.state),{expectedRevision});
}
