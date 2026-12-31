import {makeTransaction,newId,todayISO,validDay,validId,yen,transactionDelta} from './ledger.mjs';
import {statementDigest} from './statements.mjs';
import {sameGeneratedTransaction,linkedLedgerRecord} from './recurring.mjs';

const MAX_BYTES=5*1024*1024, MAX_ROWS=20000, MAX_FIELD=2000, DAY=86400000;
const check=(x,msg='Money Forwardの取引データを確認できません。')=>{if(!x)throw Error(msg);};
const aliases={date:['日付'],description:['内容','摘要'],amount:['金額(円)','金額（円）','金額'],account:['保有金融機関','口座'],
  major:['大項目'],minor:['中項目'],memo:['メモ'],transfer:['振替','振替フラグ'],calculation:['計算対象'],id:['ID','取引ID','明細ID']};
const expenseTargets={'食費':'食費','日用品':'日用品','趣味・娯楽':'趣味・娯楽','交際費':'交際費','交通費':'交通','衣服・美容':'衣服・美容',
  '健康・医療':'医療・健康','自動車':'交通','教養・教育':'教育・学習','特別な支出':'その他','現金・カード':'現金・カード',
  '水道・光熱費':'水道・光熱','通信費':'通信','住宅':'住居','税・社会保障':'税・社会保障','保険':'保険','その他':'その他','未分類':'未分類'};
const incomeTargets=new Set(['収入','臨時収入','給与','賞与','事業・副業','年金','配当','配当所得','一時所得','不動産所得','不明な入金','その他入金','その他','未分類']);
const minorRules=new Map();
function addMinor(major,target,items){for(const value of items)minorRules.set(JSON.stringify([major,value]),target);}
addMinor('食費','食費',['食料品']);addMinor('食費','外食',['外食','朝ご飯','昼ご飯','夜ご飯','カフェ']);
addMinor('趣味・娯楽','趣味・娯楽',['アウトドア','スポーツ','映画・音楽・ゲーム','本','旅行']);
addMinor('交通費','交通',['電車','バス','タクシー','航空券']);addMinor('衣服・美容','衣服・美容',['衣服','クリーニング','美容院・理髪','化粧品','アクセサリー']);
addMinor('健康・医療','医療・健康',['医療費','薬','フィットネス','ボディケア']);addMinor('自動車','交通',['ガソリン','自動車ローン','駐車場','高速道路','自動車保険']);
addMinor('教養・教育','教育・学習',['学費','習い事','塾','子育て','本','雑誌']);addMinor('水道・光熱費','水道・光熱',['電気','ガス','水道']);
addMinor('通信費','通信',['携帯電話','インターネット']);addMinor('住宅','住居',['家賃','住宅ローン','管理費・積立金','地震・火災保険']);
addMinor('税・社会保障','その他',['所得税','住民税','年金保険料']);addMinor('税・社会保障','医療・健康',['健康保険']);addMinor('保険','保険',['生命保険','医療保険']);
const headerKey=s=>s.normalize('NFKC').trim().replace(/\s/gu,'').toLowerCase();
const day=s=>{
  const m=/^(\d{4})[/-](\d{1,2})[/-](\d{1,2})$/.exec(s);
  if(!m)return null;
  const d=m[1]+'-'+m[2].padStart(2,'0')+'-'+m[3].padStart(2,'0');
  return validDay(d)?d:null;
};
function amount(s){
  const normalized=s.normalize('NFKC').trim().replace(/[￥¥円]/g,'');
  if(!/^-?(?:0|[1-9][0-9]*|[1-9][0-9]{0,2}(?:,[0-9]{3})+)$/.test(normalized))return null;
  const n=Number(normalized.replaceAll(',',''));return Number.isSafeInteger(n)?n:null;
}
function flag(s,fallback) {
  s=s.normalize('NFKC').trim().toLowerCase();
  if(!s)return fallback;
  if(/^(?:1|true|yes|on|対象|振替|はい|する)$/.test(s))return true;
  if(/^(?:0|false|no|off|対象外|計算対象外|振替ではない|いいえ|しない)$/.test(s))return false;
  return null;
}
function csvRecords(text){
  const out=[];let fields=[],field='',quoted=false,closed=false,line=1;
  const addField=()=>{
    check(field.length<=MAX_FIELD&&fields.length<100,'CSV項目が長すぎます。');fields.push(field);field='';closed=false;
  };
  const addRow=()=>{
    addField();if(fields.length!==1||fields[0]!=='')out.push({fields,line});fields=[];
    check(out.length<=MAX_ROWS+1,'CSVの行数が上限（20,000）を超えています。');
  };
  for(let i=0;i<text.length;i++){
    const c=text[i];
    if(quoted){
      if(c==='"'){if(text[i+1]==='"'){field+='"';i++;}else{quoted=false;closed=true;}}
      else{field+=c;if(c==='\r'||c==='\n'){if(c==='\r'&&text[i+1]==='\n'){field+='\n';i++;}line++;}}
    } else if(c===',')addField();
    else if(c==='\r'||c==='\n'){addRow();if(c==='\r'&&text[i+1]==='\n')i++;line++;}
    else if(c==='"'){check(!field&&!closed,'CSVの引用符を確認してください。');quoted=true;}
    else {check(!closed,'CSVの引用符を確認してください。');field+=c;}
  }
  check(!quoted,'CSVの引用符を確認してください。');
  if(field||fields.length||closed)addRow();
  return out;
}
export function parseMoneyForwardCSV(input,{today=todayISO()}={}) {
  check(validDay(today));
  const raw=typeof input==='string'?new TextEncoder().encode(input):input instanceof Uint8Array?input:input instanceof ArrayBuffer?new Uint8Array(input):null;
  check(raw?.length&&raw.length<=MAX_BYTES&&!raw.includes(0),'空のファイル・5 MiB超・無効な文字は取り込めません。');
  const bom=raw[0]===239&&raw[1]===187&&raw[2]===191;
  let text, encoding=bom?'utf-8-bom':'utf-8';
  try{text=typeof input==='string'?input.replace(/^\uFEFF/,''):new TextDecoder('utf-8',{fatal:true}).decode(raw);}
  catch{try{text=new TextDecoder('shift_jis',{fatal:true}).decode(raw);encoding='shift_jis';}catch{throw Error('Money Forward CSVの文字コードを確認してください。');}}
  const records=csvRecords(text).filter((r,i)=>i===0||r.fields.some(s=>s.trim()));
  check(records.length>=2,'見出しだけのCSVは取り込めません。');
  const headers=records[0].fields,normalized=headers.map(headerKey),columns={};
  for(const [key,options]of Object.entries(aliases)){
    const choices=new Set(options.map(headerKey));
    const indices=normalized.flatMap((h,i)=>choices.has(h)?[i]:[]);
    if(['date','description','amount','major'].includes(key))check(indices.length===1,'必要な見出し（日付・内容・金額・大項目）を確認してください。');
    // Optional ambiguous columns also fail closed rather than selecting an arbitrary field.
    check(indices.length<=1,'同じ意味の見出しが重複しています。');
    columns[key]=indices[0]??-1;
  }
  const transactions=[],excludedRows=[],rowErrors=[];
  for(const {fields,line}of records.slice(1)){
    const bad=reason=>rowErrors.push({rowNumber:line,reason});
    const excluded=reason=>excludedRows.push({rowNumber:line,reason});
    if(fields.length!==headers.length){bad('CSVの列数が見出しと一致しません');continue;}
    const get=k=>columns[k]<0?'':fields[columns[k]].trim();
    const d=day(get('date')),a=amount(get('amount'));
    if(!d){bad('日付を確認できません');continue;}
    if(d>today){excluded('future_date');continue;}
    if(a==null||a===0){bad('金額を確認できません');continue;}
    const major=get('major'),minor=get('minor'),transfer=get('transfer'),calc=get('calculation');
    const tf=flag(transfer,false),cf=flag(calc,true);
    if(tf==null){bad('振替の値を確認できません');continue;}
    if(cf==null){bad('計算対象の値を確認できません');continue;}
    if(tf||major==='振替'||minor==='振替'){excluded('transfer');continue;}
    if(!cf){excluded('excluded_from_calculation');continue;}
    const description=get('description'),account=get('account'),memo=get('memo'),id=get('id');
    const key=id?['id',id]:['row',d,description,String(a),account||null,major,minor,memo,transfer,calc];
    transactions.push({rowNumber:line,date:d,description,amountYen:a,kind:a<0?'expense':'income',accountName:account||undefined,
      majorCategory:major,minorCategory:minor,memo,sourceTransactionId:id||undefined,sourceKey:statementDigest(JSON.stringify(['moneyforward',key])),
      isTransfer:false,isIncludedInCalculation:true,categoryNeedsReviewReason:major==='現金・カード'?'現金・カードの分類を確認してください':undefined});
  }
  return {transactions,excludedRows,rowErrors,totalRows:records.length-1,encoding,headerSignature:JSON.stringify(normalized),
    foundHeaders:headers.filter(h=>Object.values(aliases).some(v=>v.map(headerKey).includes(headerKey(h))))};
}
export const moneyForwardCategoryKey=r=>JSON.stringify([r.kind,r.majorCategory.trim(),r.minorCategory.trim()]);
const importedId=t=>t.importedId??t._native?.importedId;
const own=(o,k)=>Object.hasOwn(o??{},k)?o[k]:undefined;
const choiceType=(choice,fallback)=>choice==null?fallback:typeof choice==='string'?choice:Object.keys(choice)[0];
const getChoice=(choice,key)=>choice?.[key]??{};
const label=name=>String(name??'').trim();
const clone=structuredClone;
const mapObj=(entries=[])=>Object.assign(Object.create(null),Object.fromEntries(entries));
function mergeMappings(base={},next={}) {
  return {categories:mapObj([...Object.entries(base.categories??{}),...Object.entries(next.categories??{})]),
    accounts:mapObj([...Object.entries(base.accounts??{}),...Object.entries(next.accounts??{})])};
}
function activeCategories(s,r){return s.categories.filter(c=>!c.hidden&&c.kind===r.kind);}
function categorySuggestion(state,r) {
  const cs=activeCategories(state,r),major=r.majorCategory.trim(),minor=r.minorCategory.trim();
  if(major==='現金・カード')return {unresolved:{}};
  const individual=r.kind==='expense'?minorRules.get(JSON.stringify([major,minor])):undefined;
  let matches=cs.filter(c=>c.name===(individual??minor));
  if(matches.length===1)return {existing:{id:matches[0].id}};
  if(matches.length>1)return {unresolved:{}};
  if(!individual){matches=cs.filter(c=>c.name===major);if(matches.length===1)return {existing:{id:matches[0].id}};if(matches.length>1)return {unresolved:{}};}
  const target=individual??(r.kind==='expense'?own(expenseTargets,major):incomeTargets.has(major)?major:null);
  if(!target)return {unresolved:{}};
  matches=cs.filter(c=>c.name===target);
  return matches.length===1?{existing:{id:matches[0].id}}:matches.length?{unresolved:{}}:{new:{name:target}};
}
export function suggestMoneyForwardMappings(state,rows) {
  const remembered=state.moneyForwardRules??{}, categories=mapObj(),accounts=mapObj();
  for(const r of rows){
    const key=moneyForwardCategoryKey(r),account=r.accountName??'';
    if(!Object.hasOwn(categories,key))categories[key]=own(remembered.categories,key)??categorySuggestion(state,r);
    if(!Object.hasOwn(accounts,account)){
      const matches=state.accounts.filter(a=>!a.closed&&a.name===account);
      accounts[account]=own(remembered.accounts,account)??(matches.length===1?{existing:{id:matches[0].id}}:account?{new:{name:account}}:{unset:{}});
    }
  }
  return {categories,accounts};
}
function computeToday(options){
  const now=options.now instanceof Date?options.now:new Date(options.now??Date.now());
  check(Number.isFinite(+now),'移行日時を確認してください。');
  const actual=todayISO(0,now),today=options.today??actual;check(validDay(today));
  return {today:today<=actual?today:actual,now:now.toISOString()};
}
const canonical=v=>v==null?null:Array.isArray(v)?v.map(canonical):typeof v==='object'?
  Object.fromEntries(Object.keys(v).sort().filter(k=>v[k]!==undefined).map(k=>[k,canonical(v[k])])):v;
function equivalent(a,b){return JSON.stringify(canonical(a))===JSON.stringify(canonical(b));}
function priorConsumed(state) {
  const consumed=new Set(state.transactions.map(importedId).filter(Boolean));
  // A removed/undone import must not reappear merely because the same file is selected later.
  for(const b of state.moneyForward??[])for(const row of b.rows??[])if(row.status==='created'||row.status==='undone'||row.status==='duplicate')
    consumed.add(row.importedId);
  return consumed;
}
function nativeChoiceValid(choice,type) {
  if(type==='category'){
    const name=choiceType(choice,'unresolved');
    return ['existing','new','unclassified','exclude','unresolved'].includes(name);
  }else return ['existing','new','unset'].includes(choiceType(choice,'unset'));
}
function categoryStatus(state,r,c) {
  const type=choiceType(c,'unresolved');
  if(type==='existing')return activeCategories(state,r).some(x=>x.id===getChoice(c,type).id);
  if(type==='new')return label(getChoice(c,type).name).length>0&&label(getChoice(c,type).name).length<=200;
  return ['unclassified','exclude'].includes(type);
}
function accountStatus(state,c){
  const type=choiceType(c,'unset');
  if(type==='existing')return state.accounts.some(a=>a.id===getChoice(c,type).id&&!a.closed);
  if(type==='new')return label(getChoice(c,type).name).length>0&&label(getChoice(c,type).name).length<=200;
  return type==='unset';
}
function similarCandidates(state,r,c,today,index) {
  const type=choiceType(c,'unresolved');
  const day=Date.parse(r.date+'T00:00:00Z');
  const candidates=[];
  for(let diff=-3;diff<=3;diff++){
    const date=new Date(day+diff*DAY).toISOString().slice(0,10);
    const items=index.get(JSON.stringify([r.kind,r.amountYen,date]))??[];
    for(const v of items){
      if(v.date>today)continue;
      const ok=type==='existing'?v.categoryId===getChoice(c,type).id:type==='new'?
        state.categories.some(cat=>cat.id===v.categoryId&&cat.name===label(getChoice(c,type).name)):type==='unclassified'?!v.categoryId:false;
      if(ok)candidates.push(v);
    }
  }
  return candidates.sort((a,b)=>Math.abs(Date.parse(a.date)-day)-Math.abs(Date.parse(b.date)-day)||a.id.localeCompare(b.id));
}
export function previewMoneyForward(state,rows,mappings={},choices={},options={}) {
  check(Array.isArray(rows)&&rows.length<=MAX_ROWS);
  const resolved=mergeMappings(state.moneyForwardRules,mappings),{today}=computeToday(options);
  const consumed=priorConsumed(state),seen=new Map(),index=new Map();
  for(const t of state.transactions){
    if(!['expense','income'].includes(t.kind)||t.splits?.length)continue;
    const key=JSON.stringify([t.kind,transactionDelta(t),t.date]),xs=index.get(key)??[];
    xs.push(t);index.set(key,xs);
  }
  return rows.map(r=>{
    check(r&&validDay(r.date)&&Number.isSafeInteger(r.amountYen)&&r.amountYen!==0&&(['expense','income'].includes(r.kind))&&
      (r.amountYen<0)===(r.kind==='expense')&&/^[0-9a-f]{64}$/.test(r.sourceKey)&&Number.isSafeInteger(r.rowNumber)&&r.rowNumber>0&&
      typeof r.description==='string'&&r.description.length<=200&&typeof r.memo==='string'&&r.memo.length<=2000);
    const importedId='moneyforward:'+r.sourceKey,categoryKey=moneyForwardCategoryKey(r),accountKey=r.accountName??'';
    const category=own(resolved.categories,categoryKey)??{unresolved:{}},account=own(resolved.accounts,accountKey)??{unset:{}};
    check(nativeChoiceValid(category,'category')&&nativeChoiceValid(account,'account'),'対応先を確認してください。');
    let status='ready',reason='';
    if(r.date>today||r.isTransfer||!r.isIncludedInCalculation||choiceType(category,'unresolved')==='exclude'){status='excluded';reason='除外対象';}
    else if(!categoryStatus(state,r,category)||!accountStatus(state,account)){status='unresolved';reason='対応先を確認してください';}
    else if(consumed.has(importedId)){status='duplicate';reason='同じ移行元の取引が存在するか、過去に処理済み';}
    const earlier=seen.get(importedId);
    if(earlier){
      if([r.date,r.description,r.amountYen,r.accountName,r.majorCategory,r.minorCategory,r.memo].some((v,i)=>v!==[earlier.date,earlier.description,earlier.amountYen,earlier.accountName,earlier.majorCategory,earlier.minorCategory,earlier.memo][i]))
        throw Error('同じ取引番号に異なる移行元の取引があります。');
      if(status==='ready'){status='duplicate';reason='このファイル内の同じ識別子';}
    }
    if(status==='ready')seen.set(importedId,r);
    const candidates=status==='ready'?similarCandidates(state,r,category,today,index):[];
    const recordChoice=status==='ready'?own(choices,importedId):undefined;
    if(recordChoice){
      const type=choiceType(recordChoice,'');
      check(['keep','separate'].includes(type),'既存記録との対応を確認してください。');
      if(type==='keep'){
        check(candidates.some(t=>t.id===getChoice(recordChoice,type).transactionId),'統一先の記録が変更されています。候補を確認し直してください。');
        status='duplicate';reason='利用者が既存記録を選択';
      }
    }else if(candidates.length){status='review';reason='似ている既存記録の処理を選択してください（自動では統合しません）';}
    return {row:r,importedId,status,candidates,recordChoice,reason,categoryKey,accountKey};
  });
}
function resolveNewAccount(s,name) {
  name=label(name);check(name&&name.length<=200);
  const same=s.accounts.filter(a=>a.name===name&&!a.closed);
  check(same.length<=1,'同じ名前の支払元が複数あります。選択してください。');
  if(same.length)return same[0].id;
  const id=newId();s.accounts.push({id,name,type:'other',initialBalance:0,closed:false});return id;
}
function resolveNewCategory(s,name,kind) {
  name=label(name);check(name&&name.length<=200);
  const same=s.categories.filter(c=>c.name===name&&c.kind===kind&&!c.hidden);
  check(same.length<=1,'同じ名前のカテゴリが複数あります。選択してください。');
  if(same.length)return same[0].id;
  const id=newId();s.categories.push({id,name,kind});return id;
}
export function applyMoneyForward(state,rows,mappings={},choices={},options={}) {
  const working=clone(state),{now,today}=computeToday(options),id=options.id??newId();
  const batches=working.moneyForward??(working.moneyForward=[]);
  const old=batches.find(b=>b.id===id);
  if(old){
    check(old.status!=='undone'&&equivalent(old.rows.map(x=>x.row),rows),'同じ移行IDの内容が異なるか、取り消し済みです。');
    return old;
  }
  check(validId(id)&&batches.length<100,'移行IDまたは履歴件数を確認してください。');
  const resolved=mergeMappings(working.moneyForwardRules,mappings);
  const preview=previewMoneyForward(working,rows,resolved,choices,{today,now});
  check(!preview.some(x=>x.status==='review'||x.status==='unresolved'),'未解決のカテゴリ・口座または似ている既存記録があります。取り込み前に確認してください。');
  const result=[];
  for(const item of preview){
    const r=item.row;
    if(item.status==='excluded'||item.status==='duplicate'){
      result.push({row:r,importedId:item.importedId,status:item.status,recordChoice:item.recordChoice});continue;
    }
    const account=own(resolved.accounts,item.accountKey)??{unset:{}};
    const accountId=choiceType(account,'unset')==='existing'?getChoice(account,'existing').id:
      resolveNewAccount(working,choiceType(account,'unset')==='new'?getChoice(account,'new').name:'移行元未設定');
    resolved.accounts[item.accountKey]={existing:{id:accountId}};
    const category=own(resolved.categories,item.categoryKey),type=choiceType(category,'unresolved');
    const categoryId=type==='existing'?getChoice(category,'existing').id:type==='new'?resolveNewCategory(working,getChoice(category,'new').name,r.kind):null;
    if(categoryId)resolved.categories[item.categoryKey]={existing:{id:categoryId}};
    const tx=makeTransaction({id:newId(),kind:r.kind,date:r.date,amount:Math.abs(yen(r.amountYen)),accountId,categoryId,
      payee:r.description.trim()||'内容なし',note:r.memo,importedId:item.importedId,createdAt:now,updatedAt:now});
    working.transactions.push(tx);
    result.push({row:r,importedId:item.importedId,status:'created',recordChoice:item.recordChoice,transaction:clone(tx)});
  }
  const batch={id,createdAt:now,updatedAt:now,status:'completed',mappings:resolved,rows:result};
  batches.push(batch);
  if(options.rememberMappings!==false)working.moneyForwardRules=resolved;
  for(const key of ['accounts','categories','transactions','moneyForward','moneyForwardRules'])state[key]=working[key];
  return batch;
}
export function undoMoneyForward(state,id,{now}={}) {
  const batch=(state.moneyForward??[]).find(b=>b.id===id);
  check(batch,'移行履歴がありません。');
  if(batch.status==='undone')return {removed:0,retained:0,alreadyUndone:true};
  const timestamp=computeToday({now}).now;
  let removed=0,retained=0;
  for(const item of batch.rows){
    if(item.status!=='created'||!item.transaction)continue;
    const old=item.transaction,i=state.transactions.findIndex(t=>t.id===old.id);
    if(i<0){item.status='undone';continue;}
    const tx=state.transactions[i];
    if(importedId(tx)!==item.importedId||!sameGeneratedTransaction(tx,old)||linkedLedgerRecord(state,tx.id)){
      item.retained=true;item.retainedReason='編集済みまたは別の記録と関連しているため保持';retained++;continue;
    }
    state.transactions.splice(i,1);item.status='undone';removed++;
  }
  // Unlike the native legacy undo, changed rows are never deleted. Keep their native
  // .created row status under the .undone batch so iOS also leaves them alone.
  batch.status='undone';batch.updatedAt=timestamp;
  return {removed,retained,alreadyUndone:false};
}
