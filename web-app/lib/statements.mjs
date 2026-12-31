import {newId,validDay,yen,transactionDelta,requiresSamePaymentSource} from './ledger.mjs';
import {suggestCategory} from './category-rules.mjs';
import {runReconciliationEngine,merchantAliasKey} from './reconciliation-engine-ios-port.mjs';

const DAY=864e5,MAX_BYTES=5*1024*1024,MAX_ROWS=20000,MAX_FIELD=2000;
const paypayHeader=['利用日/キャンセル日','利用店名・商品名','利用者','決済方法','支払区分','利用金額','手数料','支払総額','当月支払金額','翌月以降繰越金額','調整額','当月お支払日'];
const rakuten11=['利用日','利用店名・商品名','利用者','支払方法','利用金額','手数料/利息','支払総額','{month}月支払金額','当月請求額','{month}月繰越残高','新規サイン'];
const rakuten12=['利用日','利用店名・商品名','利用者','支払方法','利用金額','手数料/利息','支払総額','支払月','{month}月支払金額','当月請求額','{month}月繰越残高','{month}月以降請求額'];
const aliases=new Map([['rakuten','rakuten_card'],['rakuten_card','rakuten_card'],['smbc','smbc_card'],['smbc_card','smbc_card'],['paypay','paypay_card'],['paypay_card','paypay_card'],['aeon','aeon_card'],['aeon_card','aeon_card']]);
export const statementProvider=p=>aliases.get(p)??null;
const enc=new TextEncoder();
const matchHeader=(row,tmpl)=>row?.length===tmpl.length&&tmpl.every((x,i)=>{
  const at=x.indexOf('{month}');
  if(at<0)return x===row[i];
  const suffix=x.slice(at+7);
  return row[i].endsWith(suffix)&&/^(?:[1-9]|1[0-2])$/.test(row[i].slice(0,-suffix.length));
});
const date=(s,flex=false)=>{
  const p=(flex?/^(\d{4})\/(\d{1,2})\/(\d{1,2})$/:/^(\d{4})\/(\d{2})\/(\d{2})$/).exec(s??'');
  if(!p)return null;
  const d=p[1]+'-'+p[2].padStart(2,'0')+'-'+p[3].padStart(2,'0');
  return validDay(d)?d:null;
};
const strictYen=s=>/^[1-9][0-9]*$/.test(s??'')&&Number.isSafeInteger(Number(s))?Number(s):null;
function parseYen(s,signed=false) {
  const v=(s??'').trim();
  if(!v)return 0;
  if(!(signed?/^-?(?:0|[1-9][0-9]*|[1-9][0-9]{0,2}(?:,[0-9]{3})+)$/:/^(?:0|[1-9][0-9]*|[1-9][0-9]{0,2}(?:,[0-9]{3})+)$/).test(v))return null;
  const n=Number(v.replaceAll(',',''));return Number.isSafeInteger(n)?n:null;
}
const fails=why=>Error('明細を取り込めませんでした。'+why);
// FIPS 180-4 SHA-256; used synchronously to preserve the identity key of the iOS parser inside an IDB transaction.
const K=new Uint32Array([0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]);
const right=(x,n)=>(x>>>n)|(x<<(32-n));
export function statementDigest(input) {
  const bytes=typeof input==='string'?enc.encode(input):input;
  const size=Math.ceil((bytes.length+9)/64)*64;
  const padded=new Uint8Array(size);padded.set(bytes);padded[bytes.length]=0x80;
  const v=new DataView(padded.buffer);v.setUint32(size-8,Math.floor(bytes.length/0x20000000));v.setUint32(size-4,bytes.length*8);
  const h=new Uint32Array([0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]),w=new Uint32Array(64);
  for(let base=0;base<size;base+=64) {
    for(let i=0;i<16;i++)w[i]=v.getUint32(base+i*4);
    for(let i=16;i<64;i++){
      const x=w[i-15],y=w[i-2];
      w[i]=w[i-16]+(right(x,7)^right(x,18)^(x>>>3))+w[i-7]+(right(y,17)^right(y,19)^(y>>>10));
    }
    let [a,b,c,d,e,f,g,z]=h;
    for(let i=0;i<64;i++){
      const r1=(z+(right(e,6)^right(e,11)^right(e,25))+((e&f)^(~e&g))+K[i]+w[i])>>>0;
      const r2=((right(a,2)^right(a,13)^right(a,22))+((a&b)^(a&c)^(b&c)))>>>0;
      z=g;g=f;f=e;e=(d+r1)>>>0;d=c;c=b;b=a;a=(r1+r2)>>>0;
    }
    h[0]+=a;h[1]+=b;h[2]+=c;h[3]+=d;h[4]+=e;h[5]+=f;h[6]+=g;h[7]+=z;
  }
  return Array.from(h,x=>x.toString(16).padStart(8,'0')).join('');
}
function csvRecords(text) {
  const records=[];let row=[],field='',quoted=false,closed=false;
  function putField(){
    if(field.length>MAX_FIELD||row.length>=80)throw fails('明細の長さが上限を超えています。');
    row.push(field);field='';closed=false;
  }
  function putRow() {
    putField();if(row.length!==1||row[0]!=='')records.push(row);row=[];
    if(records.length>MAX_ROWS+2)throw fails('明細が20,000件を超えています。');
  }
  for(let i=0;i<text.length;i++){
    const c=text[i];
    if(quoted){
      if(c==='"'){
        if(text[i+1]==='"'){field+='"';i++;}
        else{quoted=false;closed=true;}
      }else field+=c;
    } else if(c===',')putField();
    else if(c==='\n'||c==='\r'){putRow();if(c==='\r'&&text[i+1]==='\n')i++;}
    else if(c==='"'){if(field||closed)throw fails('CSVの引用符を確認してください。');quoted=true;}
    else {if(closed)throw fails('CSVの引用符を確認してください。');field+=c;}
  }
  if(quoted)throw fails('CSVの引用符を確認してください。');
  if(field||row.length||closed)putRow();
  return records;
}
const resultRow=(provider,d,a,merchant,fields,detail={})=>({provider,date:d,amount:a,payee:merchant,description:merchant,kind:'purchase',
  fingerprint:statementDigest(JSON.stringify([provider,'purchase',d,merchant,String(a),...fields])),...detail});
function rakuten(rows, out, review, exempt) {
  const twelve=matchHeader(rows[0],rakuten12), template=twelve?rakuten12:rakuten11;
  if(!matchHeader(rows[0],template)||rows.length<2)throw fails('楽天カードのCSV見出しを確認してください。');
  const body=rows.slice(1);
  if(body.some(r=>r.length!==template.length))throw fails('楽天カードの行数・列数を確認してください。');
  let last=null,inCancellation=false;
  for(let i=0;i<body.length;i++){
    const r=body[i],n=i+2;
    if(r.every(x=>!x.trim())){exempt(n);last=null;continue;}
    if(r[0].trim()==='■ご利用キャンセルなど'&&r.slice(1).every(x=>!x.trim())){exempt(n);last=null;inCancellation=true;continue;}
    if(inCancellation){review(n,'返金・取消の可能性があります');continue;}
    const annotation=r[1].normalize('NFKC').trim();
    if(last===n-1&&!r[0].trim()&&/^現地利用額\s*\d+(?:\.\d+)?\s*変換レート\s*\d+(?:\.\d+)?円$/.test(annotation)&&r.slice(2).every(x=>!x.trim())){
      exempt(n);last=null;continue;
    }
    const d=date(r[0]),merchant=r[1],method=r[3],a=parseYen(r[4]);
    const monthly=r[twelve?8:7],current=r[twelve?9:8],carry=r[twelve?10:9],sign=twelve?'':r[10],future=twelve?r[11]:'';
    const rest=[r[5],r[6],monthly,current,carry,future].map(x=>parseYen(x));
    const missing=[r[6],monthly,current].some(x=>!x.trim());
    const continuation=!r[0].trim()||!merchant.trim()||(!twelve&&missing);
    let why;
    if(!r[0].trim()||!merchant.trim())why='継続行または部分行の可能性があります';
    else if(!d)why='利用日を確認できません';
    else if(r[4].trim().startsWith('-')||/取消|キャンセル|返金|返品/.test(merchant))why='返金・取消の可能性があります';
    else if(method!=='1回払い')why='1回払い以外の可能性があります';
    else if(a==null||a<=0)why='利用金額を確認できません';
    else if(rest.includes(null))why='支払金額欄を確認できません';
    else if(twelve&&!/^(?:[1-9]|1[0-2])月$/.test(r[7]))why='支払月を確認できません';
    else if(rest[0]>0||!['','*'].includes(sign.trim())||rest[5]>0)why='通常購入の形式ではありません';
    else if(missing)why='複数行明細または部分行の可能性があります';
    if(why){
      if(continuation&&last===n-1){out.pop();review(last,'複数行明細の可能性があるため確認してください');}
      review(n,why);last=null;continue;
    }
    out.push(resultRow('rakuten_card',d,a,merchant,[method],{paymentMethod:method}));last=n;
  }
  return {headerSignature:JSON.stringify(template).replaceAll('/','\\/'),totalRows:body.length};
}
function smbc(rows,out,review) {
  const footer=rows.at(-1);
  const total=strictYen(footer?.[5]);
  if(rows[0]?.length!==3||rows.length<3||footer?.length!==7||footer.slice(0,5).some(Boolean)||footer[6]||!total)
    throw fails('三井住友カード Vpass のCSV形式を確認してください。');
  const body=rows.slice(1,-1);if(body.some(r=>r.length!==7))throw fails('三井住友カードの列数を確認してください。');
  let sum=0;
  for(let i=0;i<body.length;i++){
    const r=body[i],n=i+2,d=date(r[0]),merchant=r[1],a=strictYen(r[2]),b=strictYen(r[5]);
    if(!d||!merchant.trim()||/年会費|手数料|キャッシング|利息|遅延損害金|取消|キャンセル|返金|返品|ボーナス|海外利用/.test(merchant)
      ||!a||r[3]!=='１'||r[4]!=='１'||!b||a!==b||r[6]){
      review(n,'通常の1回払い・金額・利用先を確認できません');continue;
    }
    sum=yen(sum+b,{negative:false});
    out.push(resultRow('smbc_card',d,a,merchant,['１回払い'],{paymentMethod:'1回払い'}));
  }
  if(out.length===body.length&&sum!==total)throw fails('三井住友カードの請求合計が一致しません。');
  return {headerSignature:'smbc-vpass-cp932-v1',totalRows:body.length};
}
function paypay(rows,out,review) {
  if(!matchHeader(rows[0],paypayHeader)||rows.length<2)throw fails('PayPayカードのCSV見出しを確認してください。');
  const body=rows.slice(1);
  if(body.some(r=>r.length!==12))throw fails('PayPayカードの列数を確認してください。');
  const cancelled=new Set();
  for(const r of body)for(const x of r.slice(5,11)){const n=parseYen(x,true);if(n<0)cancelled.add(JSON.stringify([r[1].trim(),-n]));}
  for(let i=0;i<body.length;i++){
    const r=body[i],n=i+2,d=date(r[0].trim(),true),pd=date(r[11].trim(),true),merchant=r[1].trim(),method=r[3].trim(),type=r[4].trim();
    const [a,fee,total,current,carry,adj]=r.slice(5,11).map(x=>parseYen(x,true));
    if(!d||!pd||!merchant||method!=='PayPayクレジット'||type!=='1回'||!a||a<0||/(キャンセル|取消|返金|返品)/.test(merchant)
      ||fee!==0||total!==a||current!==a||carry!==0||adj!==0||cancelled.has(JSON.stringify([merchant,a]))) {
      review(n,'通常の1回払い・返金・請求額を確認できません');continue;
    }
    out.push(resultRow('paypay_card',d,a,merchant,[method,type],{paymentMethod:method+'（'+type+'）'}));
  }
  return {headerSignature:'paypay-card-statement-v1',totalRows:body.length};
}
function aeon(rows,out,review,exempt) {
  const same=(a,b)=>Array.isArray(a)&&a.length===b.length&&a.every((x,i)=>x===b[i]);
  const accountHeader=['金融機関','支店','口座番号','名義人','','','','',''];
  const detailTitle=['ご利用明細','','','','','','','',''];
  const detailHeader=['ご利用日','利用者区分','ご利用先','支払方法','','','ご利用金額','備考',''];
  const splitTitle=['分割・ボーナス払い明細','','','','','','','',''];
  const splitHeaders=['ご利用日','ご利用先','支払回数','ご利用金額','実質年率','お支払い総額','今回ご請求金額','内手数料','今回回数'];
  const empty=arr=>arr.every(x=>!x);
  if(rows.length<10||rows.some(r=>r.length!==9)||
    rows[0][0]!=='ご利用カード'||!rows[0][1].trim()||!empty(rows[0].slice(2))||
    rows[1][0]!=='今回ご請求金額'||!rows[1][1].trim()||parseYen(rows[1][1])==null||!empty(rows[1].slice(2))||
    rows[2][0]!=='お支払い日'||!rows[2][1].trim()||!empty(rows[2].slice(2))||
    rows[3][0]!=='ご指定口座'||!empty(rows[3].slice(1))||!same(rows[4],accountHeader)||!empty(rows[5].slice(4))||
    !same(rows[6],detailTitle)||!same(rows[7],detailHeader))throw fails('イオンカードのCSV構造を確認してください。');
  const splitIndex=rows.findIndex((r,i)=>i>=8&&same(r,splitTitle));
  if(splitIndex<8||!same(rows[splitIndex+1],splitHeaders))throw fails('イオンカードの分割明細の見出しを確認してください。');
  const detail=rows.slice(8,splitIndex),split=rows.slice(splitIndex+2);
  if(!detail.length&&!split.length||split.some(r=>[detailTitle,detailHeader,splitTitle,splitHeaders].some(h=>same(r,h))))
    throw fails('イオンカードの明細構造を確認してください。');
  const canceled=new Set();let reviewed=0,sum=0;
  const invalid=(n,reason)=>{review(n,reason);reviewed++;};
  for(const r of detail){const a=parseYen(r[6],true);if(a!=null&&a<0)canceled.add(JSON.stringify([r[2].trim(),-a]));}
  for(let i=0;i<detail.length;i++){
    const r=detail[i],n=i+9;
    if(r.every(x=>!x.trim())){exempt(n);continue;}
    const raw=r[0].trim(),d=/^\d{6}$/.test(raw)?'20'+raw.slice(0,2)+'-'+raw.slice(2,4)+'-'+raw.slice(4,6):null;
    const a=parseYen(r[6],true),merchant=r[2],method=r[3].trim(),note=r[7].trim();
    let reason;
    if(!d||!validDay(d))reason='利用日を確認できません';
    else if(!merchant.trim())reason='利用先を確認できません';
    else if(/年会費|手数料|キャッシング|利息|遅延損害金|取消|キャンセル|返金|返品|ボーナス|海外利用/.test(merchant))reason='特殊な利用の可能性があります';
    else if(/取消|キャンセル|返金|返品/.test(note))reason='返金・取消の可能性があります';
    else if(!r[6].trim()||a==null)reason='利用金額を確認できません';
    else if(a<0)reason='返金・取消の可能性があります';
    else if(canceled.has(JSON.stringify([merchant.trim(),a])))reason='同じCSVにキャンセル明細があるため確認してください';
    else if(a<=0)reason='利用金額を確認できません';
    else if(method!=='１回')reason='1回払い以外の可能性があります';
    else if(r[4].trim()||r[5].trim()||r[8].trim())reason='通常購入の形式ではありません';
    if(reason){invalid(n,reason);continue;}
    sum=yen(sum+a,{negative:false});
    out.push(resultRow('aeon_card',d,a,merchant,[method],{paymentMethod:'1回払い'}));
  }
  for(let i=0;i<split.length;i++){
    const n=splitIndex+3+i;
    if(split[i].every(x=>!x.trim()))exempt(n);
    else invalid(n,'分割・ボーナス払い明細のため確認してください');
  }
  if(!reviewed&&sum!==parseYen(rows[1][1]))throw fails('イオンカードの請求合計が一致しません。');
  return {headerSignature:'aeon-card-cp932-v1',totalRows:detail.length+split.length};
}
export function parseStatementCSV(input,provider) {
  const p=statementProvider(provider);if(!p)throw fails('対応するカード明細を選択してください。');
  const raw=typeof input==='string'?enc.encode(input):input instanceof Uint8Array?input:input instanceof ArrayBuffer?new Uint8Array(input):null;
  if(!raw?.length||raw.length>MAX_BYTES||raw.includes(0))throw fails('空のファイル・5 MiB超・無効な文字は取り込めません。');
  const legacyEncoding=p==='smbc_card'||p==='aeon_card';
  let text, encoding=legacyEncoding?'cp932':raw[0]===239&&raw[1]===187&&raw[2]===191?'utf-8-bom':'utf-8';
  try{text=typeof input==='string'?input.replace(/^\uFEFF/,''):new TextDecoder(legacyEncoding?'shift_jis':'utf-8',{fatal:true}).decode(raw);}
  catch{throw fails('明細ファイルの文字コードを確認してください。');}
  const rows=csvRecords(text);
  const reviewRows=[],excludedRows=[],out=[];
  const parse=p==='rakuten_card'?rakuten:p==='smbc_card'?smbc:p==='aeon_card'?aeon:paypay;
  const result=parse(rows,out,(rowNumber,reason)=>reviewRows.push({rowNumber,reason}),rowNumber=>excludedRows.push(rowNumber));
  if(result.totalRows>MAX_ROWS)throw fails('明細が20,000件を超えています。');
  const counts=new Map();
  for(const row of out) {
    const n=(counts.get(row.fingerprint)??0)+1;counts.set(row.fingerprint,n);row.duplicateOrdinal=n;
  }
  Object.assign(out,{...result,provider:p,encoding,reviewRows,excludedRows:excludedRows.length,duplicateRowsInFile:0,fileHash:statementDigest(raw),
    csv:new Blob([raw],{type:'text/csv'})});
  return out;
}
export function importStatement(state,rows,{provider,accountId,cardId}={}) {
  const p=statementProvider(provider??rows.provider),account=state.accounts.find(a=>a.id===accountId);
  if(!p||!account||account.closed||account.type!=='credit_card'||(account.statementProvider&&account.statementProvider!==p))
    throw Error('対応する利用中のカードを選択してください。');
  if(!Array.isArray(rows)||rows.provider!==p||!rows.fileHash||!rows.headerSignature)throw Error('取込前にCSVを確認してください。');
  const imports=state.imports??(state.imports=[]);
  const prior=imports.find(x=>x.provider===p&&x.fileHash===rows.fileHash&&x.accountId===accountId);
  // A legacy import has no account. Do not guess its owner or duplicate its data.
  if(imports.some(x=>x.provider===p&&x.fileHash===rows.fileHash&&x.accountId==null))
    throw Error('同じファイルが支払元未指定で取り込まれています。重複防止のため追加しません。');
  if(prior) return {added:0,duplicates:rows.length,reviewRows:rows.reviewRows??[],excludedRows:rows.excludedRows??0,importId:prior.id};
  const targetId=newId(),now=new Date().toISOString();
  const identity=(r,acct=r.accountId)=>JSON.stringify([p,acct,r.externalId??r.fingerprint,r.externalId?null:r.duplicateOrdinal]);
  const keys=new Map();
  const legacy=new Set(),legacyOrdinals=new Set();
  for(const row of state.statements)if(row.provider===p){keys.set(identity(row),row);if(row.accountId==null)legacy.add(identity(row,null));if(row.duplicateOrdinal===0)legacyOrdinals.add(JSON.stringify([row.accountId,row.fingerprint]));}
  const additions=[];let duplicates=0;
  for(const row of rows){
    if(row.provider!==p||!validDay(row.date)||!Number.isSafeInteger(row.amount)||row.amount<=0)throw Error('明細の内容を確認してください。');
    const k=identity(row,accountId),existing=keys.get(k);
    if(existing) {
      if(row.externalId&&(existing.date!==row.date||existing.amount!==row.amount||existing.payee!==row.payee))throw Error('同じ取引番号に異なる明細があります。');
      duplicates++;continue;
    }
    if(legacy.has(identity(row,null))||legacyOrdinals.has(JSON.stringify([accountId,row.fingerprint])))throw Error('支払元未指定の既存明細と重複するため取り込みを止めました。');
    const item={...row,id:statementDigest(JSON.stringify([p,row.externalId??row.fingerprint,row.externalId?null:row.duplicateOrdinal,accountId])),accountId,cardId:cardId??accountId,importId:targetId,
      suggestedCategoryId:suggestCategory(state,{payee:row.payee,kind:'expense'})};
    additions.push(item);keys.set(k,item);
  }
  imports.push({id:targetId,provider:p,accountId,cardId:cardId??accountId,fileHash:rows.fileHash,encoding:rows.encoding,
    headerSignature:rows.headerSignature,totalRows:rows.totalRows,reviewRows:rows.reviewRows,excludedRows:rows.excludedRows,
    duplicateRowsInFile:rows.duplicateRowsInFile,createdAt:now,updatedAt:now,csv:rows.csv});
  state.statements.push(...additions);
  return {added:additions.length,duplicates,reviewRows:rows.reviewRows??[],excludedRows:rows.excludedRows??0,importId:targetId};
}
function nativeRecon(state) {
  return state.native?.extra?.find(([key])=>key==='service-state')?.[1]?.[0]?.v?.reconciliation??{};
}
function receiptIdentity(state,txId) {
  const receipt=state.receiptDrafts.find(r=>r.status==='registered'&&r.transactionId===txId);
  return receipt?.id??'actual:'+txId;
}
export function runMatching(state) {
  const latest=new Map(state.matches.map(x=>[x.statementId,x]));
  const allTx=new Map(state.transactions.map(t=>[t.id,t]));
  const active=new Map(state.accounts.filter(a=>!a.closed&&a.type!=='cash').map(a=>[a.id,a]));
  const locked=new Set(),held=new Set(),native=nativeRecon(state);
  const heldManual=new Set();
  for(const row of state.matches) {
    if(row.status==='matched'&&allTx.has(row.transactionId)){locked.add(row.transactionId);held.add(row.statementId);}
    if(row.status==='ignored')held.add(row.statementId);
    if(row.manual&&row.action==='different'){held.add(row.statementId);heldManual.add(row.statementId);}
    if(row.source==='ios'&&row._native&&['pending','processing','failed'].includes(row._native.status))held.add(row.statementId);
  }
  for(const x of native.manualStatementIds??[])heldManual.add(x);
  const actualReceiptIds=new Map();
  for(const r of state.receiptDrafts)if(r.status==='registered'&&r.transactionId&&!actualReceiptIds.has(r.transactionId))actualReceiptIds.set(r.transactionId,r.id);
  const receipts=[],byReceipt=new Map(),counts=new Map();
  for(const t of state.transactions){
    if(t.kind!=='expense'||transactionDelta(t)>=0||t.cleared||locked.has(t.id)||!active.has(t.accountId))continue;
    const id=actualReceiptIds.get(t.id)??'actual:'+t.id;
    if(byReceipt.has(id))throw Error('照合対象のレシートが重複しています。');
    byReceipt.set(id,t);
    receipts.push({receiptId:id,actualTransactionId:t.id,merchant:t.payee??'',purchasedDate:t.date,amountYen:t.amount,actualAccountId:t.accountId});
    const day=Math.floor(Date.parse(t.date+'T00:00:00Z')/DAY);counts.set(day,(counts.get(day)??0)+1);
  }
  const imports=new Map((state.imports??[]).map(r=>[r.id,r]));
  const statements=state.statements.map(r=>{
    const explicit=r.accountId??imports.get(r.importId)?.accountId;
    const ids=active.has(explicit)?[explicit]:[...active.values()].filter(a=>a.statementProvider===r.provider).map(a=>a.id);
    return {statementTransactionId:r.id,provider:r.provider,externalId:r.externalId??null,kind:r.kind??'purchase',
      usedDate:r.date,postedDate:r.postedDate??null,merchant:r.payee??'',amountYen:r.amount,paymentMethod:r.paymentMethod??null,preferredAccountIds:ids};
  });
  let cells=0;
  for(const row of statements){
    if(row.kind!=='purchase'||held.has(row.statementTransactionId))continue;
    const day=Math.floor(Date.parse(row.usedDate+'T00:00:00Z')/DAY);
    for(let delta=-7;delta<=7;delta++)cells+=counts.get(day+delta)??0;
    if(cells>250000)throw Error('照合候補が多すぎます。明細の対象期間を分けて確認してください。');
  }
  const pairs=new Set((state.reconciliationRejections??native.rejections??[]).map(r=>r.statementId+'\0'+r.receiptId));
  const aliasSet=new Set((native.aliases??[]).map(r=>merchantAliasKey(r.merchant,r.aliasMerchant)));
  const suspectIds=new Set((state.native?.extra?.find(([n])=>n==='suspected')?.[1]??[]).map(r=>r.v?.statementId));
  const blockedIds=new Set([...held,...suspectIds]);
  const requireSource=requiresSamePaymentSource(state);
  const result=runReconciliationEngine({statements,receipts,aliases:aliasSet,excludedStatementIds:blockedIds,
    manualStatementIds:heldManual,rejectedPairs:pairs,requireSamePaymentSourceForAutoMatch:requireSource});
  const byStatement=new Map(result.statementResults.map(r=>[r.statementTransactionId,r]));
  const candidateIndex=new Map();
  for(const c of result.candidates){
    const tx=byReceipt.get(c.receiptId);if(!tx)continue;
    const list=candidateIndex.get(c.statementTransactionId)??[];
    list.push({...c,transactionId:tx.id});candidateIndex.set(c.statementTransactionId,list);
  }
  const now=new Date().toISOString(),results=[];
  for(const s of state.statements){
    const previous=latest.get(s.id);
    if(held.has(s.id)&&previous){results.push(previous);continue;}
    const c=candidateIndex.get(s.id)??[],ids=c.map(x=>x.transactionId),calc=byStatement.get(s.id);
    const tx=calc?.matchedReceiptId?byReceipt.get(calc.matchedReceiptId):null;
    // Excluded spending is never silently auto-confirmed. The generated engine also
    // requires actual merchant evidence instead of the native amount-only score promotion.
    const matched=calc?.status==='matched'&&tx&&!tx.excluded;
    results.push({id:previous?.id??newId(),statementId:s.id,transactionId:matched?tx.id:null,
      status:matched?'matched':c.length||suspectIds.has(s.id)?'review':'missing',
      manual:false,action:matched?'same':undefined,candidates:ids,candidateDetails:c,ruleVersion:result.ruleVersion,
      reason:matched?'利用先・金額・日付の確信度が高く、競合がありません':suspectIds.has(s.id)?'iOSからの確認待ち':c.length?'候補を確認してください':s.kind==='refund'?'返金は手動で確認してください':'一致候補が見つかりません',
      createdAt:previous?.createdAt??now,updatedAt:now,_native:previous?._native});
  }
  state.matches=results;
  return {matched:results.filter(x=>x.status==='matched').length,review:results.filter(x=>x.status==='review').length,unmatched:results.filter(x=>x.status==='missing').length};
}
export function resolveMatch(state,statementId,action,transactionId) {
  const s=state.statements.find(t=>t.id===statementId);
  if(!s||!['same','different','ignore','register'].includes(action))throw Error('確認する明細がありません。');
  let tx=null;
  if(action==='same'||action==='register'){
    tx=state.transactions.find(t=>t.id===transactionId);
    if(!tx||tx.kind!=='expense'||tx.amount!==s.amount||s.kind==='refund')throw Error('同額の支出を選んでください。');
    if(state.matches.some(m=>m.statementId!==s.id&&m.status==='matched'&&m.transactionId===tx.id))throw Error('この支出は別の明細で照合済みです。');
  }
  const now=new Date().toISOString(),prior=state.matches.find(m=>m.statementId===s.id);
  let rejected;
  if(action==='different'&&transactionId){
    if(!prior?.candidates?.includes(transactionId)||!state.transactions.some(t=>t.id===transactionId))throw Error('候補が変更されています。再照合してください。');
    const receiptId=receiptIdentity(state,transactionId),list=state.reconciliationRejections??(state.reconciliationRejections=[]);
    if(!list.some(r=>r.statementId===s.id&&r.receiptId===receiptId))list.push({runId:newId(),statementId:s.id,receiptId});
    rejected=transactionId;
  }
  const value={...prior,id:prior?.id??newId(),statementId:s.id,transactionId:tx?.id??null,status:tx?'matched':action==='ignore'?'ignored':'missing',
    action,manual:true,candidates:rejected?(prior?.candidates??[]).filter(id=>id!==rejected):prior?.candidates,reason:action==='different'?'別の支出として確認':'利用者が確認',createdAt:prior?.createdAt??now,updatedAt:now,source:'web'};
  if(prior)state.matches[state.matches.indexOf(prior)]=value;
  else state.matches.push(value);
  return value;
}
