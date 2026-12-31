import * as ledger from './lib/ledger.mjs';
import * as backup from './lib/backup.mjs';
import * as statements from './lib/statements.mjs';
import {
  e,icon,yen,signed,amountLabel,kindLabel,dayLabel,dateTimeLabel,monthLabel,shiftMonth,
  accountLabel,categoryLabel,categoryTone,providerLabel,filteredRecords,parseYen,
} from './presentation.mjs';

const main=document.querySelector('#main');
const nav=document.querySelector('#navigation');
const modal=document.querySelector('#dialog');
const modalBody=document.querySelector('#dialog-body');
const toast=document.querySelector('#toast');
const $=(sel, root=document)=>root.querySelector(sel);
const now=()=>new Date().toISOString();
const today=()=>ledger.todayISO();
const originalMonth=()=>today().slice(0,7);
const freshFilter=()=>({q:'',month:'',kind:'',accountId:'',categoryId:''});
const tabs=[['home','ホーム','home'],['records','記録','records'],['add','追加','plus'],['check','確認','inbox'],['settings','設定','settings']];
const subToTab={entry:'add',receipt:'add',detail:'records',import:'check',review:'check',history:'check',backup:'settings',accounts:'settings',categories:'settings',budget:'settings',photos:'settings',theme:'settings',info:'settings',usage:'settings',schedules:'settings',rules:'settings',migration:'settings',payroll:'add'};
const keys={theme:'kakeimatch-web-theme-v1',download:'kakeimatch-web-download-v1'};
const media=matchMedia('(prefers-color-scheme: dark)');
const safeStorage={
  read(key){try{return localStorage.getItem(key)}catch{return null}},
  save(key,value){try{localStorage.setItem(key,value);return true}catch{return false}},
};
let store,state,route={page:'home'},month=originalMonth(),expanded=new Set(),filter=freshFilter(),showFilters=false,limit=60,recordReturn='records';
let editor=null, highlight='', working=false, formDirty=false, blockedStorage=false, lastError='', transient='', undoAction=null, continuation=null;
let prepared=null, prepRevision=null, prepName='', backupBusy=false, backupNote='', backupFailure='';
let activeObjectUrl='', chosenCSV=null, importDraft={provider:'rakuten',accountId:''}, matchFailure='', dialogCloseHandler=null, modalSource=null;
let offlineReady=false, localNote='', refreshPending=false;
let tabChanges;
try {tabChanges=new BroadcastChannel('kakeimatch-web-ledger-changed-v1')} catch {/* optional notification */}

function showTheme() {
  const preference=safeStorage.read(keys.theme) || 'system';
  document.documentElement.dataset.theme=preference==='dark'||(preference==='system'&&media.matches)?'dark':'light';
  document.querySelector('meta[name=theme-color]').content=document.documentElement.dataset.theme==='dark'?'#17120e':'#faf6f1';
}
showTheme();
media.addEventListener?.('change',showTheme);

function button(label,action,{className='btn',id='',iconName='',extra=''}={}) {
  return '<button type="button" class="'+className+'" data-action="'+action+'"'+(id?' data-id="'+e(id)+'"':'')+extra+'>'+(iconName?icon(iconName,18):'')+e(label)+'</button>';
}
function heading(title,help='',leading='',trailing='') {
  return '<header class="page-head"><div>'+leading+'<h1>'+e(title)+'</h1>'+(help?'<p class="small">'+e(help)+'</p>':'')+'</div>'+trailing+'</header>';
}
function back(label,page) {
  return button('‹ '+label,'go',{className:'btn text small',id:page});
}
function notice(text,kind='',detail='',action='') {
  return '<div '+(kind==='danger'?'role="alert" ':'')+'class="notice '+kind+'"><strong>'+e(text)+'</strong>'+(detail?'<p class="small">'+e(detail)+'</p>':'')+action+'</div>';
}
function empty(title,detail='',ic='records') {
  return '<div class="empty">'+icon(ic,31)+'<p><strong>'+e(title)+'</strong></p>'+(detail?'<p class="small">'+e(detail)+'</p>':'')+'</div>';
}
function row(title,sub,action,{id='',amount='',kind='',ic='tag',tone=6,highlighted=false,tag='',tagKind=''}={}) {
  return '<button type="button" class="row'+(highlighted?' row-new':'')+'" data-action="'+action+'" data-id="'+e(id)+'"><span class="icon-box tone-'+Math.max(0,Math.min(6,tone))+'">'+icon(ic,18)+'</span><span class="row-main"><span class="row-title">'+e(title)+'</span>'+(sub?'<span class="row-sub">'+e(sub)+'</span>':'')+'</span><span class="side">'+(tag?'<span class="pill '+tagKind+'">'+e(tag)+'</span>':'')+(amount?'<span class="num'+(kind==='income'?' income':'')+'">'+e(amount)+'</span>':'')+'<span class="chev" aria-hidden="true">'+icon('right',15)+'</span></span></button>';
}
function recordRow(t) {
  const name=categoryLabel(state,t.categoryId);
  const matched=state.matches?.some(m=>m.transactionId===t.id&&m.status==='matched');
  return row(t.payee||kindLabel(t.kind),[name,accountLabel(state,t.accountId),t.excluded?'集計対象外':''].filter(Boolean).join(' · '),'record',{
    id:t.id,amount:amountLabel(t),kind:t.kind,ic:t.kind==='transfer'?'transfer':t.kind==='income'?'income':t.kind==='adjustment'?'wallet':t.receiptId?'receipt':'tag',
    tone:categoryTone(name),highlighted:t.id===highlight,tag:matched?'済':'',tagKind:'success',
  });
}
function section(title,body,extra='') { return '<section class="section"><div class="section-head"><h2>'+e(title)+'</h2>'+extra+'</div>'+body+'</section>'; }
function renderRecordsRows(records, max=60, compact=false) {
  let old='', html='';
  for (const t of records.slice(0,max)) {
    if (!compact&&t.date!==old) { html+='<p class="day">'+e(dayLabel(t.date))+'</p>'; old=t.date; }
    html+=recordRow(t);
  }
  return html;
}
function counts() {
  const receipts=(state.receiptDrafts??[]).filter(d=>d.status==='pending'||d.status==='failed');
  const byStatement=new Map((state.matches??[]).map(m=>[m.statementId,m]));
  const pending=(state.statements??[]).map(s=>({s,m:byStatement.get(s.id)})).filter(({m})=>m?.status!=='matched'&&m?.status!=='ignored');
  return {receipts,pending,unmatched:pending.filter(x=>!x.m).length,total:receipts.length+pending.length};
}
function renderNav() {
  const selected=subToTab[route.page]||route.page;
  const n=counts().total;
  nav.innerHTML='<div class="brand"><img src="./icon-192.png" alt="">KakeiMatch</div>'+tabs.map(([id,label,i])=>
    '<button type="button" data-action="'+(id==='add'?'open-add':'go')+'" data-id="'+id+'" class="tab'+(id==='add'?' add':'')+'"'+(selected===id&&id!=='add'?' aria-current="page"':'')+
    (id==='add'?' aria-haspopup="dialog"':'')+(id==='check'&&n?' aria-label="確認 '+n+'件"':'')+'><span class="tab-icon">'+icon(i,id==='add'?26:23)+
    (id==='check'&&n?'<span class="badge" aria-hidden="true">'+(n>99?'99+':n)+'</span>':'')+'</span><span>'+label+'</span></button>'
  ).join('');
}
function categoryRows(items,type) {
  if (!items?.length) return '<p class="small">この月の'+(type==='expense'?'支出':'収入')+'はありません。</p>';
  const filtered=items.filter(x=>x.amount>0);
  const total=filtered.reduce((s,x)=>s+x.amount,0);
  const top=filtered.length<=4?filtered:[...filtered.slice(0,3),{name:'その他',amount:filtered.slice(3).reduce((a,b)=>a+b.amount,0)}];
  let cursor=0;
  const bars=top.map((x,i)=>{const w=x.amount/Math.max(total,1)*100;const here=cursor;cursor+=w;return '<rect x="'+here.toFixed(4)+'" y="0" width="'+w.toFixed(4)+'" height="10" class="tone-'+categoryTone(x.name,i)+'" fill="var(--tone)"/>';}).join('');
  const bar=type==='expense'&&total?'<svg class="category-bar" viewBox="0 0 100 10" preserveAspectRatio="none" role="img" aria-label="'+e(top.map(x=>x.name+' '+yen(x.amount)).join('、'))+'">'+bars+'</svg>':'';
  return bar+'<div class="cat-rows">'+filtered.map((r,i)=>{
    const key=type+'|'+(r.categoryId??'');const open=expanded.has(key);
    const records=(r.transactions??[]).map(t=>typeof t==='string'?state.transactions.find(x=>x.id===t):t).filter(Boolean);
    const label=r.name||categoryLabel(state,r.categoryId);
    return '<button class="row" type="button" data-action="expand-category" data-id="'+e(key)+'" aria-expanded="'+open+'"><span class="cat-dot tone-'+categoryTone(label,i)+'"></span><span class="row-main">'+e(label)+'</span><span class="num">'+yen(r.amount)+'</span>'+icon(open?'down':'right',15)+'</button>'+
      (open?'<div class="nested">'+(records.length?renderRecordsRows(records,10,true):'<p class="small">記録一覧で確認できます。</p>')+
        (records.length>10?button('すべての記録を見る','category-records',{className:'btn text',id:key}):'')+'</div>':'');
  }).join('')+'</div>';
}
function homePage() {
  const m=ledger.monthlyOverview(state,month);
  const countsHere=counts();
  const B=m.budget??{};
  const budgetTarget=B.amount>0?B.amount:0;
  const spent=B.spent??m.expense??0;
  const [yy,mm]=month.split('-').map(Number);
  const current=month===originalMonth();
  const day=current?Number(today().slice(-2)):0;
  const days=new Date(Date.UTC(yy,mm,0)).getUTCDate();
  const gap=spent-Math.round(budgetTarget*day/days);
  const budgetCaption=current?(gap===0?'今日は'+day+'日。目安どおりです。':'今日は'+day+'日。目安より '+yen(gap)+(gap>0?' 多め':' 少なめ')+'です。'):'この月の支出は '+yen(spent)+' です。';
  const marker=current?'<svg class="budget-marker" viewBox="0 0 100 8" preserveAspectRatio="none" aria-hidden="true"><line x1="'+(Math.min(day/days*100,99.5)).toFixed(3)+'" x2="'+(Math.min(day/days*100,99.5)).toFixed(3)+'" y1="0" y2="8" stroke="currentColor" vector-effect="non-scaling-stroke" stroke-width="2"/></svg>':'';
  const budgetText=budgetTarget?'<div class="budget-head"><span>予算 <span class="num">'+yen(budgetTarget)+'</span></span><span class="small'+(B.remaining<0?' danger':'')+'">'+(B.remaining<0?'超過 ':'残り ')+yen(B.remaining)+'</span>'+icon('right',16)+'</div><div class="budget-track"><progress aria-label="予算の進み具合" value="'+Math.max(0,Math.min(spent,budgetTarget))+'" max="'+budgetTarget+'" class="'+(spent>budgetTarget?'over':'')+'"></progress>'+marker+'</div><span class="small">'+e(budgetCaption)+'</span>':(B.configured?'<div class="budget-head"><span>予算 <span class="num">¥0</span></span><span class="small'+(spent>0?' danger':'')+'">'+(spent>0?'超過 '+yen(spent):'使用額 ¥0')+'</span>'+icon('right',16)+'</div>':'<div class="budget-head"><span>予算を設定する</span>'+icon('right',16)+'</div>');
  return heading('ホーム')+
    '<div class="month">'+button('','month-prev',{className:'round-btn',iconName:'left',extra:' aria-label="前月へ"'})+'<span>'+monthLabel(month)+'</span>'+button('','month-next',{className:'round-btn',iconName:'right',extra:' aria-label="翌月へ"'})+'</div>'+
    (month!==originalMonth()?button('当月へ戻る','month-reset',{className:'btn text small'}):'')+
    '<div class="home-grid"><div class="home-primary"><section class="hero"><p class="small">'+(month===originalMonth()?'今月使ったお金':'この月に使ったお金')+'</p><p class="hero-amount" data-testid="home-expense">'+yen(m.expense)+'</p>'+
    '<div class="totals"><button class="total" data-action="income-toggle" type="button" aria-expanded="'+expanded.has('income-block')+'"><span class="small">収入 '+(expanded.has('income-block')?'⌄':'›')+'</span><span class="num income">'+yen(m.income)+'</span></button><div class="total"><span class="small">収支</span><span class="num">'+signed(m.net)+'</span></div></div>'+
    (expanded.has('income-block')?section('収入の内訳',categoryRows(m.categories.income,'income')):'')+'</section><button type="button" class="budget" data-action="go" data-id="budget">'+budgetText+'</button>'+
    (countsHere.unmatched?notice('まだ照合していない明細があります','warning','確認画面からもう一度照合できます。',button('確認へ','go',{className:'btn text',id:'check'})):'')+
    '<button class="notice'+(countsHere.total?' warning':'')+'" type="button" data-action="go" data-id="check"><span class="notice-line"><strong>確認すること</strong><span>'+ (countsHere.total?'あと'+countsHere.total+'件':'ありません')+' '+icon('right',14)+'</span></span></button>'+
    '</div><div class="home-secondary">'+section('支出の内訳',categoryRows(m.categories.expense,'expense'))+
    section('支払元の残高',(m.balances??[]).map(b=>row(b.name,'','go',{id:'accounts',amount:signed(b.balance),ic:'wallet',tone:1})).join('')||'<p class="small">支払元を登録すると、残高がここに表示されます。</p>',button('支払元','go',{className:'btn text small',id:'accounts'}))+
    '</div><div class="home-recent">'+section('この月の記録',
      renderRecordsRows(filteredRecords(state,{month}),5,true)||'<p class="small">この月の記録はありません。</p>',
      button('一覧へ','month-records',{className:'btn text small'}))+'</div></div>';
}
function options(items,selected=null,placeholder=null) {
  return (placeholder!==null?'<option value="">'+e(placeholder)+'</option>':'')+items.map(x=>'<option value="'+e(x.id)+'"'+(String(selected??'')===String(x.id)?' selected':'')+'>'+e(x.name)+'</option>').join('');
}
function recordsPage() {
  const records=filteredRecords(state,filter);
  const useForm='<form id="records-search" class="record-tools" role="search"><input class="search" type="search" name="q" aria-label="記録を検索" placeholder="店名・メモ・金額" value="'+e(filter.q)+'" maxlength="220"><button class="btn small" type="submit">'+icon('search',18)+'検索</button></form>';
  const selectors=showFilters?'<form id="record-filters" class="filters"><label><span class="data-label">種類</span><select class="input-box" name="kind">'+options(['expense','income','transfer','adjustment'].map(id=>({id,name:kindLabel(id)})),filter.kind,'すべて')+'</select></label>'+
    '<label><span class="data-label">月</span><input class="input-box" type="month" name="month" value="'+e(filter.month)+'"></label>'+
    '<label><span class="data-label">支払元</span><select class="input-box" name="accountId">'+options(state.accounts,filter.accountId,'すべて')+'</select></label>'+
    '<label><span class="data-label">カテゴリ</span><select class="input-box" name="categoryId">'+options(state.categories,filter.categoryId,'すべて')+'</select></label>'+
    '<button class="btn small" type="submit">適用</button>'+button('解除','clear-filter',{className:'btn text small'})+'</form>':'';
  const passed=Object.values(filter).some(Boolean);
  const feedback=transient&&continuation?notice(transient,'success','', '<div class="button-row">'+(undoAction?button('元に戻す','undo',{className:'btn small'}):'')+button('続けて入力','continue-entry',{className:'btn text small'})+button('閉じる','clear-feedback',{className:'btn text small'})+'</div>'):'';
  return heading('記録','', '',button('絞り込み','toggle-filters',{className:'btn small',extra:' aria-expanded="'+showFilters+'"'}))+
    feedback+useForm+selectors+(passed?'<p class="small">検索・絞り込み結果 '+records.length+'件</p>':'')+
    (records.length ? renderRecordsRows(records,limit)+(records.length>limit?button('さらに表示','more-records',{className:'btn block'}):''):
      empty(passed?'条件に合う記録がありません。':'まだ記録がありません。',passed?'条件を変更してください。':'下の＋から記録を追加できます。'));
}
function pageDetail() {
  const t=state.transactions.find(x=>x.id===route.id);
  if (!t) return heading('記録の詳細','',back('記録','records'))+empty('この記録は見つかりません。');
  const detailBack=button('‹ '+(recordReturn==='home'?'ホーム':'記録'),'leave-record',{className:'btn text small'});
  const data=[
    ['日付',dayLabel(t.date)],['種類',kindLabel(t.kind)],['カテゴリ',categoryLabel(state,t.categoryId)],
    [t.kind==='transfer'?'振替元':'支払元',accountLabel(state,t.accountId)],
    ...(t.kind==='transfer'?[['振替先',accountLabel(state,t.toAccountId)]]:[]),
    ['メモ',t.note||'なし'],
  ];
  return heading('記録の詳細','',detailBack,button('編集','edit-record',{className:'btn small',id:t.id,iconName:'edit'}))+
    '<p class="small">'+e(t.payee||kindLabel(t.kind))+'</p><p class="hero-amount '+(t.kind==='income'?'income':'')+'">'+amountLabel(t)+'</p>'+
    '<dl class="ledger-detail">'+data.map(([k,v])=>'<div><dt>'+e(k)+'</dt><dd>'+e(v)+'</dd></div>').join('')+'</dl>'+
    ((t.splits??[]).length?section('品目',t.splits.map(s=>'<div class="row"><div class="row-main">'+e(s.note||categoryLabel(state,s.categoryId))+'</div><span class="num">'+yen(s.amount)+'</span></div>').join('')):'')+
    (t.kind==='expense'?'<label class="check-line"><input type="checkbox" data-input="exclude" data-id="'+e(t.id)+'"'+(t.excluded?' checked':'')+'>支出計算に含めない</label>':'')+
    '<div class="button-row">'+button('記録を削除','delete-record',{className:'btn danger',id:t.id})+'</div>';
}

function field(label,id,markup,cls='') {
  return '<div class="field '+cls+'"><label for="'+id+'">'+label+'</label><div class="entry-value">'+markup+'</div></div>';
}
function input(name,label,value='',opts='') {
  return '<input id="'+name+'" name="'+name+'" aria-label="'+label+'" value="'+e(value)+'" '+opts+'>';
}
function select(name,label,items,value,placeholder=null) {
  return '<select id="'+name+'" name="'+name+'" aria-label="'+label+'">'+options(items,value,placeholder)+'</select>';
}
function dateBackOne(date) {
  const d=new Date(date+'T12:00:00Z');d.setUTCDate(d.getUTCDate()-1);return d.toISOString().slice(0,10);
}
function currentDraft() { return editor?.draftId?state.receiptDrafts.find(d=>d.id===editor.draftId):null; }
function openEditor(kind, initial={}, {receipt=false, editId='',draftId='',returnTo='records',statementId=''}={}) {
  const rec=draftId?state.receiptDrafts.find(d=>d.id===draftId):null;
  const initialFields={date:today(),payee:'',note:'',amount:'',accountId:'',categoryId:'',toAccountId:'',splits:[],repeat:'',...initial,...rec?.fields};
  const kindCats=state.categories.filter(c=>!c.kind||c.kind===kind||c.kind==='both');
  const active=state.accounts.filter(a=>!a.closed);
  editor={kind,receipt,editId,draftId,statementId,returnTo,
    initialFields:{...initialFields,accountId:initialFields.accountId||active[0]?.id||'',categoryId:initialFields.categoryId||kindCats[0]?.id||''},
    fields:{...initialFields,accountId:initialFields.accountId||active[0]?.id||'',categoryId:initialFields.categoryId||kindCats[0]?.id||''},
  };
  formDirty=false;lastError='';
  setRoute(receipt?'receipt':'entry');
}
function readEditor() {
  const form=$('#entry-form');
  if (!form||!editor) return;
  const v=new FormData(form);
  for (const k of ['date','payee','note','amount','accountId','categoryId','toAccountId','repeat']) if (v.has(k)) editor.fields[k]=String(v.get(k));
  const oldSplits=editor.fields.splits??[];
  editor.fields.splits=[...form.querySelectorAll('[data-split-index]')].map((div,i)=>({
    id:oldSplits[i]?.id,
    amount:String(div.querySelector('[data-split=amount]').value||''),
    categoryId:div.querySelector('[data-split=category]').value,
    note:div.querySelector('[data-split=note]').value,
  }));
}
function splitHtml(f) {
  return (f.splits??[]).map((s,i)=>
    '<div data-split-index="'+i+'">'+input('split-amount-'+i,'品目'+(i+1)+'の金額',s.amount,'inputmode="numeric" data-split="amount" class="input-box" placeholder="円" maxlength="11"')+
    '<select class="input-box" data-split="category" aria-label="品目'+(i+1)+'のカテゴリ">'+options(state.categories.filter(c=>c.kind!=='income'&&(!c.hidden||c.id===s.categoryId)),s.categoryId,'未選択')+'</select>'+
    button('','remove-split',{id:String(i),className:'round-btn',iconName:'close',extra:' aria-label="品目'+(i+1)+'を外す"'})+
    '<input class="input-box split-note" data-split="note" aria-label="品目'+(i+1)+'の名前" placeholder="品目名（任意）" maxlength="180" value="'+e(s.note??'')+'"></div>'
  ).join('');
}
function renderImage(image,alt) {
  if (!(image instanceof Blob)) return '';
  activeObjectUrl=URL.createObjectURL(image);
  return '<img class="photo" src="'+e(activeObjectUrl)+'" alt="'+e(alt)+'">';
}
function entryPage() {
  if (!editor) return heading('記録を追加')+empty('追加する種類を選んでください。')+button('追加を開く','open-add',{className:'btn primary'});
  const {fields:f,kind,editId,receipt}=editor;
  const draft=currentDraft();
  const active=state.accounts.filter(a=>!a.closed||a.id===f.accountId||a.id===f.toAccountId);
  const categories=state.categories.filter(c=>!c.kind||c.kind===kind||c.kind==='both'||c.id===f.categoryId).filter(c=>!c.hidden||c.id===f.categoryId);
  const title=receipt?'レシートを登録する':editId?'記録を編集':kindLabel(kind)+'を記録する';
  const photos=receipt?'<section aria-label="レシート写真">'+renderImage(draft?.image,'選んだレシート写真')+
    (draft&&!draft.image?notice('アプリ内のレシート写真はありません。','','入力した内容は残っています。必要なら写真を選び直してください。'):'')+
    '<div class="files"><label class="btn file-button">'+icon('camera',18)+'レシートを撮る<input type="file" accept="image/jpeg,image/png,image/webp" capture="environment" data-input="receipt-file" aria-label="レシートを撮る"></label>'+
    '<label class="btn file-button">'+icon('image',18)+'写真から<input type="file" accept="image/jpeg,image/png,image/webp" data-input="receipt-file" aria-label="レシート写真を選ぶ"></label></div>'+
    '<p class="small">写真はこのブラウザー内に保存し、登録したら画像だけを削除します。未登録の画像も無操作で30日後に削除対象になります。</p>'+
    notice('Web版のAI読み取りは利用できません。','warning','写真を送らず、下の欄に手で入力できます。','<button class="btn small" disabled type="button">AIで読み取る</button>')+'</section>':'';
  const catInput=kind==='expense'||kind==='income'?field('カテゴリ','categoryId',select('categoryId','カテゴリ',categories,f.categoryId,'未分類')):'';
  const transfer=kind==='transfer'?field('振替先','toAccountId',select('toAccountId','振替先',active,f.toAccountId,'選んでください')):'';
  return heading(title,'',button('‹ '+(editor.returnTo==='check'?'確認':'戻る'),'leave-editor',{className:'btn text small'}))+
    photos+
    '<form id="entry-form" class="entry" novalidate>'+
    field('金額（円）','amount',input('amount','金額（円）',f.amount,'inputmode="numeric" placeholder="0" maxlength="11" required'),'amount')+
    (kind==='transfer'?'':field(kind==='income'?'内容':'店名','payee',input('payee',kind==='income'?'内容':'店名',f.payee,'placeholder="任意" maxlength="180"')))+
    field('日付','date','<div class="dual">'+input('date','日付',f.date,'type="date" required')+button('今日','date-today',{className:'btn text small'})+button('昨日','date-yesterday',{className:'btn text small'})+'</div>')+
    catInput+
    field(kind==='transfer'?'振替元':'支払元','accountId','<div class="dual">'+select('accountId',kind==='transfer'?'振替元':'支払元',active,f.accountId,'選んでください')+button('＋追加','new-account-inline',{className:'btn text small'})+'</div>')+transfer+
    field('メモ','note',input('note','メモ',f.note,'placeholder="任意" maxlength="500"'))+
    (kind==='expense'?'<section class="section"><div class="section-head"><h2>品目</h2>'+button('品目を分ける','add-split',{className:'btn text small'})+'</div><div class="split-list">'+splitHtml(f)+'</div><p class="small">品目を分ける場合は、金額の合計を支出と一致させます。</p></section>':'')+
    (!editId&&!receipt&&!editor.statementId&&kind!=='transfer'?field('くり返し','repeat',select('repeat','くり返し',[{id:'weekly',name:'毎週'},{id:'monthly',name:'毎月'},{id:'yearly',name:'毎年'}],f.repeat,'しない')):'')+
    '<p id="entry-error" class="form-error" role="alert">'+e(lastError)+'</p><div class="save-strip"><button class="btn primary block" type="submit">'+(editId?'変更を保存する':'登録する')+'</button></div>'+
    (receipt&&draft?'<div class="button-row">'+button('下書きを保存','save-receipt-draft',{className:'btn'})+button('下書きを削除','delete-receipt-draft',{className:'btn danger'})+'</div>':'')+(kind==='income'&&!editId?button('給与明細','go',{id:'payroll',className:'btn text'}):'')+'</form>';
}
function showDialog(title,content,onClose=null) {
  if (!modal.open) modalSource=document.activeElement;
  dialogCloseHandler=onClose;
  modal.classList.remove('busy');
  modalBody.innerHTML='<div class="sheet-head"><h2 id="dialog-title">'+e(title)+'</h2>'+button('','close-dialog',{className:'close',iconName:'close',extra:' aria-label="閉じる"'})+'</div>'+content;
  if (!modal.open) modal.showModal();
  const focus=modalBody.querySelector('[autofocus], input:not([type=file]), button:not([data-action=close-dialog])');
  focus?.focus();
}
function shutDialog({keepFocus=false}={}) {
  if (modal.open) modal.close();
  dialogCloseHandler=null;
  if (!keepFocus) modalSource?.focus?.();
  modalSource=null;
}
function confirmDialog(title,copy,ok,action,{danger=false,cancel='キャンセル'}={}) {
  showDialog(title,'<p class="sheet-body">'+e(copy)+'</p><p class="form-error" data-modal-error role="alert"></p><div class="button-row"><button class="btn '+(danger?'danger':'primary')+'" type="button" data-action="confirm">'+e(ok)+'</button>'+button(cancel,'close-dialog',{className:'btn'})+'</div>');
  confirmOperation=action;
}
let confirmOperation=null;
function addDialog() {
  if (modal.open) return;
  showDialog('記録を追加','<div class="sheet-main">'+
    '<button class="btn primary sheet-feature" type="button" data-action="add-kind" data-id="receipt-camera">'+icon('camera',24)+'<span class="sheet-title">レシートを撮る</span>' +icon('right',18)+'</button>'+
    '<button class="btn sheet-feature" type="button" data-action="add-kind" data-id="expense">'+icon('edit',24)+'<span class="sheet-title">支出を手で入力</span>'+icon('right',18)+'</button>'+
    button('写真から','add-kind',{className:'btn text',id:'receipt',iconName:'image'})+
    '<div class="sheet-row">'+button('収入','add-kind',{id:'income',iconName:'income'})+button('振替','add-kind',{id:'transfer',iconName:'transfer'})+'</div></div>');
}
function providerOptions(selected='rakuten') {
  return options(['rakuten','smbc','paypay'].map(id=>({id,name:providerLabel(id)})),selected);
}
function checkPage() {
  const c=counts();
  const flagged=c.pending.filter(x=>x.m?.status==='review');
  const missing=c.pending.filter(x=>x.m?.status==='missing');
  const waiting=c.pending.filter(x=>!x.m);
  const provided=state.statements?.length??0;
  const rr=({s,m})=>row(s.payee||'カード明細',[dayLabel(s.date),providerLabel(s.provider),accountLabel(state,s.accountId)].join(' · '),'review-open',{
    id:s.id,amount:'−'+yen(s.amount),ic:'card',tone:2,tag:m?.status==='review'?'要確認':m?.status==='missing'?'記録なし':'未照合',tagKind:m?.status==='review'?'warning':m?.status==='missing'?'missing':'',
  });
  return heading('確認','', '',button('取り込み履歴','go',{id:'history',className:'btn small'}))+
    (matchFailure?notice('照合が終わりませんでした','danger',matchFailure,button('もう一度照合する','match-retry',{className:'btn text',iconName:'retry'})):'')+
    (waiting.length?notice('未照合の明細があります','warning','保存済みの明細をこの端末内でもう一度照合できます。',button('もう一度照合する','match-retry',{className:'btn text',iconName:'retry'})):'')+
    (c.total===0?empty('確認することはありません','カード明細を取り込むと、記録と合わないものだけをここに出します。','check'):'')+
    '<div class="button-row">'+button('カード明細を取り込む','go',{id:'import',className:'btn primary',iconName:'upload'})+
    (provided&&!waiting.length?button('もう一度照合する','match-retry',{className:'btn',iconName:'retry'}):'')+'</div>'+
    (c.receipts.length?section('未登録のレシート',c.receipts.map(d=>row(d.fields?.payee||'レシートの下書き',dayLabel(d.fields?.date||d.createdAt?.slice(0,10))+(d.image?' · 写真あり':' · 写真なし'),'receipt-draft',{id:d.id,ic:'receipt',tone:0})).join('')):'')+
    (flagged.length?section('要確認',flagged.map(rr).join('')):'')+
    (missing.length?section('記録なし',missing.map(rr).join('')):'')+
    (waiting.length?section('未照合',waiting.map(rr).join('')):'');
}
function importPage() {
  return heading('カード明細を取り込む','',back('確認','check'))+
    '<p class="small">楽天・三井住友・PayPayの明細CSVを選びます。ファイルも照合結果もサーバーには送りません。</p>'+
    '<form id="csv-form" class="entry">'+
    field('明細サービス','provider','<select id="provider" name="provider">'+providerOptions(importDraft.provider)+'</select>')+
    field('支払元','accountId','<div class="dual">'+select('accountId','支払元',state.accounts.filter(x=>!x.closed&&x.type==='credit_card'),importDraft.accountId,'カードを選んでください')+button('＋追加','new-card-inline',{className:'btn text small'})+'</div>')+
    field('ファイル','statement-file','<input id="statement-file" name="file" type="file" accept=".csv,text/csv">')+
    '<p class="small">別のカードは別の支払元を選んでください。カード番号の入力は不要です。</p>'+(chosenCSV?'<p class="small">選択済み：'+e(chosenCSV.name)+'</p>':'')+
    '<p class="form-error" role="alert" id="csv-error"></p><div class="save-strip"><button type="submit" class="btn primary block">取り込んで照合</button></div></form>';
}
function reviewPage() {
  const s=state.statements.find(x=>x.id===route.id);
  if (!s) return heading('明細の確認','',back('確認','check'))+empty('この明細は見つかりません。');
  const m=state.matches.find(x=>x.statementId===s.id);
  const ids=(m?.candidates??[]).map(x=>typeof x==='string'?x:x.id);
  if (m?.transactionId&&!ids.includes(m.transactionId)) ids.unshift(m.transactionId);
  const ts=ids.map(id=>state.transactions.find(t=>t.id===id)).filter(Boolean);
  return heading('明細の確認','',back('確認','check'))+
    '<div class="notice"><p class="small">'+e(providerLabel(s.provider)+' · '+dayLabel(s.date))+'</p><strong>'+e(s.payee||'カード明細')+'</strong><div class="num">−'+yen(s.amount)+'</div></div>'+
    notice(m?.status==='review'?'△ 要確認':m?.status==='matched'?'✓ 照合済み':m?.status==='ignored'?'登録しない':'記録なし',
      m?.status==='matched'?'success':m?.status==='review'?'warning':'',
      m?.status==='missing'?'明細と合う記録が見つかりませんでした。不正利用と判定したものではありません。':'明細と記録を比べて、処理を選びます。')+
    (ts.length?section('記録の候補',ts.map(t=>'<div class="row"><div class="row-main"><span class="row-title">'+e(t.payee||'支出')+'</span><span class="row-sub">'+e(dayLabel(t.date)+' · '+accountLabel(state,t.accountId))+'</span></div><span class="num">'+amountLabel(t)+'</span>'+button('同じ支出','match-same',{id:t.id,className:'btn small'})+'</div>').join('')):'')+
    '<div class="button-row">'+button('別の支出','match-different',{className:'btn'})+button('登録しない','match-ignore',{className:'btn'})+
    button('その場で登録','match-register',{className:'btn primary'})+'</div>';
}
function historyPage() {
  const disk=state.imports??[];
  const matched=state.matches.filter(m=>m.status==='matched').length;
  const listed=disk.length?disk.map(x=>'<div class="row"><div class="row-main"><span class="row-title">'+e(providerLabel(x.provider))+'</span><span class="row-sub">'+e(dateTimeLabel(x.importedAt||x.createdAt))+'</span></div></div>').join(''):'';
  return heading('明細の取り込みと履歴','',back('確認','check'))+
    section('現在の照合結果','<dl class="ledger-detail"><div><dt>明細</dt><dd>'+state.statements.length+'件</dd></div><div><dt>照合済み</dt><dd>'+matched+'件</dd></div><div><dt>確認すること</dt><dd>'+counts().pending.length+'件</dd></div></dl>')+
    (listed?section('取り込み履歴',listed):'')+
    '<div class="button-row">'+button('カード明細を取り込む','go',{id:'import',className:'btn primary'})+'</div>';
}

function settingsPage() {
  const entries=[
    ['家計簿',[
      ['カテゴリ','categories','tag'],['支払元','accounts','wallet'],['予算設定','budget','calendar'],
      ['定期登録','schedules','retry'],['分類ルール','rules','records'],
    ]],
    ['データ',[
      ['バックアップと復元','backup','folder'],['レシート写真の整理','photos','image'],
      ['マネーフォワードから移行','migration','transfer'],
    ]],
    ['写真の読み取り',[['AI読み取り・利用状況','usage','receipt']]],
    ['アプリ',[['外観','theme','settings'],['アプリ情報','info','info']]],
  ];
  return heading('設定')+entries.map(([title,links])=>section(title,links.map(([label,id,ic])=>row(label,id==='usage'?'このWeb版では利用できません':'','go',{id,ic,tone:6})).join(''))).join('')+
    '<p class="small section">家計簿はこのブラウザー内に保存されます。ブラウザーのデータを消す前に、バックアップを書き出してください。</p>';
}
function accountsPage() {
  const list=state.accounts.map(a=>row(a.name,a.closed?'利用終了':accountTypeLabel(a.type),'manage-account',{id:a.id,amount:signed(ledger.accountBalance(state,a.id)),ic:'wallet',tone:1})).join('');
  return heading('支払元','',back('設定','settings'),button('追加','new-account',{className:'btn small',iconName:'plus'}))+
    (list||empty('支払元がまだありません。','現金、口座、カードなどを追加できます。','wallet'));
}
const accountTypes=[
  ['cash','現金'],['bank','銀行口座'],['credit_card','クレジットカード'],['other','その他'],
];
function accountTypeLabel(type) { return accountTypes.find(([id])=>id===type)?.[1]??'支払元'; }
function accountDialog(id='',inline=false) {
  const a=id?state.accounts.find(x=>x.id===id):null;
  const balance=a?ledger.accountBalance(state,id):0;
  showDialog(a?'支払元を編集':'支払元を追加','<form id="account-form" data-id="'+e(a?.id??'')+'" data-inline="'+inline+'">'+
    field('名前','a-name',input('a-name','支払元の名前',a?.name??'','required maxlength="160" autocomplete="off" autofocus'))+
    field('種類','a-type',select('a-type','種類',accountTypes.map(([id,name])=>({id,name})),a?.type??(inline==='card'?'credit_card':'cash')))+
    (a?'<dl class="ledger-detail"><div><dt>現在の残高</dt><dd class="num">'+signed(balance)+'</dd></div></dl>':
      field('初期残高','a-balance',input('a-balance','初期残高','0','inputmode="text" maxlength="12"')))+
    '<p class="form-error" data-modal-error role="alert"></p><div class="button-row"><button type="submit" class="btn primary">'+(a?'変更を保存':'追加する')+'</button>'+button('キャンセル','close-dialog',{className:'btn'})+'</div></form>'+
    (a&&!a.closed?'<div class="button-row">'+button('残高を調整','adjust-balance',{id:a.id})+button('ゼロにして利用終了','close-account',{className:'btn danger',id:a.id})+'</div>':''));
}
function categoriesPage() {
  const list=(kind)=>state.categories.filter(c=>c.kind===kind).map((c,i)=>row(c.name,'','manage-category',{id:c.id,ic:'tag',tone:categoryTone(c.name,i)})).join('');
  return heading('カテゴリ','',back('設定','settings'),button('追加','new-category',{className:'btn small',iconName:'plus'}))+
    section('支出',list('expense')||'<p class="small">支出カテゴリはありません。</p>')+
    section('収入',list('income')||'<p class="small">収入カテゴリはありません。</p>');
}
function categoryDialog(id='') {
  const c=id?state.categories.find(x=>x.id===id):null;
  showDialog(c?'カテゴリを編集':'カテゴリを追加','<form id="category-form" data-id="'+e(c?.id??'')+'">'+
    field('名前','c-name',input('c-name','カテゴリの名前',c?.name??'','required maxlength="100" autocomplete="off" autofocus'))+
    (c?'<div class="row"><span>種類</span><span>'+kindLabel(c.kind)+'</span></div>':field('種類','c-type',select('c-type','カテゴリの種類',[{id:'expense',name:'支出'},{id:'income',name:'収入'}],'expense')))+
    '<p class="form-error" data-modal-error role="alert"></p><button type="submit" class="btn primary">保存する</button></form>');
}
function budgetPage() {
  const o=ledger.monthlyOverview(state,month);
  const values=Object.fromEntries((state.budgets??[]).filter(b=>b.month===month).map(b=>[b.categoryId,b.amount]));
  const inputs=[{id:'__total__',name:'全体予算'},...state.categories.filter(c=>c.kind==='expense')];
  return heading('予算設定',monthLabel(month),back('設定','settings'))+
    '<p class="small">この月に使ったお金 '+yen(o.expense)+'。月の上書きを解除するには、欄を空にして保存します。</p>'+
    '<form id="budget-form" class="entry">'+inputs.map((c,i)=>field(e(c.name),'budget-'+i,
      '<input id="budget-'+i+'" data-budget-id="'+e(c.id)+'" aria-label="'+e(c.name)+'" inputmode="numeric" maxlength="11" placeholder="未設定" value="'+e(values[c.id]??'')+'">')).join('')+
    '<p class="form-error" role="alert" id="budget-error"></p><div class="save-strip"><button type="submit" class="btn primary block">予算を保存する</button></div></form>'+
    (o.budget.items?.length?section('カテゴリ別の進み具合',o.budget.items.map(b=>'<div class="row"><div class="row-main">'+e(b.name||categoryLabel(state,b.categoryId))+'</div><span class="num">'+e(b.remaining<0?'超過 ':'残り ')+yen(b.remaining)+'</span></div>').join('')):'');
}
function snapshotCounts(s) {
  let newest='';
  for (const t of s?.transactions??[]) if(t.date>newest)newest=t.date;
  return {records:s?.transactions?.length??0,receipts:s?.receiptDrafts?.filter(d=>d.status!=='deleted').length??0,accounts:s?.accounts?.length??0,latest:newest||'なし',updated:dateTimeLabel(s?.updatedAt)};
}
let previousBackup=null,previousFailure='',olderBackups=[];
function backupPage() {
  const local=snapshotCounts(state);
  const incoming=prepared?snapshotCounts(prepared.state):null;
  const exportTime=safeStorage.read(keys.download);
  const warning=prepared?.warnings?.length?'<ul>'+prepared.warnings.map(x=>'<li>'+e(String(x))+'</li>').join('')+'</ul>':'';
  const older=incoming&&local.latest!=='なし'&&(incoming.latest==='なし'||incoming.latest<local.latest);
  const comparison=incoming?section('復元する前に比較',
    '<p class="small">'+e(prepName)+' · '+e(String(prepared.version??''))+' · '+e(dateTimeLabel(prepared.exportedAt))+'</p>'+
    '<table class="compare"><thead><tr><th scope="col">項目</th><th scope="col">今のデータ</th><th scope="col">復元するデータ</th></tr></thead><tbody>'+
    [['最後の記録','latest'],['取引','records'],['レシート','receipts'],['支払元','accounts']].map(([label,k])=>'<tr><th scope="row">'+label+'</th><td>'+e(local[k])+(k==='latest'?'':'件')+'</td><td>'+e(incoming[k])+(k==='latest'?'':'件')+'</td></tr>').join('')+'</tbody></table>'+
    (older?notice('今の最新の記録日までの記録は含まれていません。','warning'):'')+warning+
    (prepared.restoreSupported===false?notice('このバックアップを安全に復元できません。','warning','元ファイルは変更していません。iOS版で復元してください。'):'')+
    (previousBackup?notice(store.readOlder?'復元すると前のデータを履歴に移します。':'直前に戻せるデータは一世代です。','warning',
      store.readOlder?'元のデータは、前の家計簿と過去の世代に残します。保存上限に達した場合は復元を止めます。':'続けて復元すると、以前に残っていた世代が上書きされます。残したい場合は先に書き出してください。',
      button('前のデータを書き出す','export-previous',{className:'btn text',iconName:'download',extra:backupBusy?' disabled':''})):'')+
    (previousFailure?notice('以前のデータを確認できません。','danger','上書きを避けるため、別のバックアップへ切り替えずに止めます。'):'')+
    '<div class="button-row">'+button('バックアップを復元する','restore-backup',{className:'btn primary',extra:prepared.restoreSupported===false||previousFailure||backupBusy?' disabled':''})+
    button('やめる','cancel-backup',{className:'btn'})+'</div>'
  ):'';
  return heading('バックアップと復元','',back('設定','settings'))+
    '<p class="small">最後に書き出した日</p><h2>'+e(exportTime?dateTimeLabel(exportTime):'まだ書き出していません')+'</h2>'+
    '<p class="small">書き出したファイルは暗号化されていません。このブラウザーの外に大切に保管してください。</p>'+
    '<div class="button-row">'+button('バックアップを書き出す','export-backup',{className:'btn primary',iconName:'download',extra:backupBusy?' disabled':''})+'</div>'+
    section('データを戻す','<p class="small">.kmibを選び、復元する内容を確認します。今の家計簿と混ぜずに切り替えます。</p>'+
      '<div class="button-row"><label class="btn file-button">'+icon('upload',18)+'バックアップファイルを選ぶ<input id="backup-file" type="file" accept=".kmib,application/octet-stream,application/zip" data-input="backup-file" aria-label="バックアップファイルを選ぶ"'+(backupBusy?' disabled':'')+'></label></div>')+
    (backupBusy?notice('処理しています…'):'')+(backupFailure?notice('バックアップを処理できませんでした。','danger',backupFailure):'')+
    (backupNote?notice(backupNote,'success'):'')+comparison+
    section('このブラウザーに残っているデータ',
      '<div class="notice"><strong>✓ 使用中</strong><p class="small">最後の記録 '+e(local.latest)+' · 取引 '+local.records+'件 · 支払元 '+local.accounts+'件</p><p class="small">最終保存 '+e(local.updated)+'</p></div>'+
      (previousBackup?'<div class="notice"><strong>変更前のデータ</strong><p class="small">取引 '+snapshotCounts(previousBackup).records+'件 · '+e(dateTimeLabel(previousBackup.updatedAt))+'</p>'+
      button('変更前のデータに戻す','swap-backup',{className:'btn'})+'</div>':'')+
      (olderBackups.length?'<h3>過去の世代</h3>'+olderBackups.map((s,i)=>'<div class="row"><span class="row-main">取引 '+snapshotCounts(s).records+'件<br><span class="small">'+e(dateTimeLabel(s.updatedAt))+'</span></span>'+button('書き出す','export-older',{id:String(i),className:'btn small',extra:' aria-label="過去の世代'+(i+1)+'を書き出す"'})+'</div>').join(''):'')
    );
}
function photosPage() {
  const registered=state.receiptDrafts.filter(d=>d.status==='registered'&&d.image instanceof Blob);
  const bytes=registered.reduce((s,r)=>s+r.image.size,0);
  return heading('レシート写真の整理','',back('設定','settings'))+
    notice('登録済みの写真 '+registered.length+'件','','合計 約'+Intl.NumberFormat('ja-JP',{maximumFractionDigits:1}).format(bytes/1024)+' KB。消えるのはアプリ内の写真だけです。家計簿の記録は消えません。')+
    '<p class="small">未登録の写真は操作がない状態で30日後に削除対象になります。入力した内容は残ります。端末の写真ライブラリや過去のバックアップは変更しません。</p>'+
    '<div class="button-row">'+button('登録済みの写真を一括削除','cleanup-photos',{className:'btn danger',extra:registered.length?'':' disabled'})+'</div>';
}
function themePage() {
  const current=safeStorage.read(keys.theme)||'system';
  return heading('外観','',back('設定','settings'))+
    '<form id="theme-form"><label class="data-label" for="theme-select">表示モード</label><select id="theme-select" name="theme" class="input-box">'+
    options([{id:'system',name:'システム'},{id:'light',name:'ライト'},{id:'dark',name:'ダーク'}],current)+'</select>'+
    '<p class="small">「システム」は端末の設定に合わせます。このブラウザーに保存されます。</p><p class="form-error" id="theme-error" role="alert"></p></form>';
}
function usagePage() {
  return heading('AI読み取り・利用状況','',back('設定','settings'))+
    notice('Web版のAI読み取りは無効です。','warning','画像・家計データは送信しません。レシートは写真を見ながら手で入力できます。')+
    '<p>iOS版の本人確認と利用枠はWeb版では引き継がれません。利用回数の消費・課金はありません。</p>'+
    '<label class="check-line"><input type="checkbox" checked disabled>写真を送る前のマスキング（Web版では送信なし）</label>';
}
function infoPage() {
  return heading('アプリ情報','',back('設定','settings'))+
    section('バージョン','<p>Webプレビュー 0.1.0</p><p class="small">iOS参照: 3cdc8f37。ブラウザーの家計データはここでしか使えません。端末間の自動同期はありません。</p>')+
    section('ホーム画面とオフライン','<p>'+(offlineReady?'オフライン用の画面を準備しました。':'オフライン用の画面をまだ確認できていません。')+'</p><p class="small">対応ブラウザーのメニューから「ホーム画面に追加」または「インストール」を選べます。初回は画面ファイルの読み込みが必要です。</p>')+
    section('お問い合わせ','<p class="small">Web版からのお問い合わせ送信は未実装です。iOS版の「お問い合わせ」を利用してください。</p>');
}
function schedulesPage() {
  const labels={weekly:'毎週',monthly:'毎月',yearly:'毎年'};
  const list=state.schedules.map(s=>'<div class="row"><div class="row-main"><span class="row-title">'+e(s.payee||s.name||'定期登録')+'</span><span class="row-sub">'+e(labels[s.frequency]||'iOSの定期登録')+'</span></div>'+
    (s.webSchedule===true?button('確認・編集','edit-schedule',{id:s.id,className:'btn small'}):'')+'</div>').join('');
  return heading('定期登録','',back('設定','settings'))+
    notice('自動登録・履歴は未実装です。','','設定を表示するだけで、取引は勝手に作りません。')+
    (list||empty('定期登録がありません。','手入力の「くり返し」で設定を残せます。','calendar'));
}
function rulesPage() {
  const rows=state.rules.map(r=>'<div class="row"><div class="row-main"><span class="row-title">'+e(r.payee||r.merchant||r.pattern||r.name||'分類ルール')+'</span></div><span class="small">'+e(categoryLabel(state,r.categoryId))+'</span></div>').join('');
  return heading('分類ルール','',back('設定','settings'))+notice('Web版では表示のみです。','','ルールの新規登録・編集・自動適用は未実装です。')+rows;
}
function pendingPage(page) {
  const payroll=page==='payroll';
  return heading(payroll?'給与明細':'マネーフォワードから移行','',back(payroll?'ホーム':'設定',payroll?'home':'settings'))+
    notice('この機能はWeb版ではまだ使えません。','warning',
      payroll?'給与明細の画像を保存・送信する機能はありません。収入は手で記録できます。':'対応付け・プレビュー・取り込みと取り消しはiOS版をご利用ください。',
      payroll?button('収入を手で入力','add-kind',{id:'income',className:'btn primary'}):'');
}

const pages={
  home:homePage,records:recordsPage,detail:pageDetail,entry:entryPage,receipt:entryPage,check:checkPage,import:importPage,
  review:reviewPage,history:historyPage,settings:settingsPage,accounts:accountsPage,categories:categoriesPage,budget:budgetPage,
  backup:backupPage,photos:photosPage,theme:themePage,usage:usagePage,info:infoPage,schedules:schedulesPage,rules:rulesPage,
  payroll:()=>pendingPage('payroll'),migration:()=>pendingPage('migration'),
};
let activeReceiptLock=null;
function holdReceiptLock() {
  if (activeReceiptLock||!navigator.locks?.request) return;
  const lock={release:null};
  const held=new Promise(resolve=>{lock.release=resolve;});
  activeReceiptLock=lock;
  navigator.locks.request('kakeimatch-web-receipt-active',{mode:'shared'},()=>held).catch(()=>{if(activeReceiptLock===lock) activeReceiptLock=null;});
}
function releaseReceiptLock() {
  activeReceiptLock?.release();
  activeReceiptLock=null;
}
function render(focus=false) {
  if (!state||blockedStorage) return;
  if (activeObjectUrl) {URL.revokeObjectURL(activeObjectUrl);activeObjectUrl='';}
  try {
    renderNav();
    main.dataset.tab=subToTab[route.page]||route.page;
    main.innerHTML=(pages[route.page]??homePage)();
    document.title=(main.querySelector('h1')?.textContent||'家計簿')+' | KakeiMatch';
    if (localNote&&!['entry','receipt'].includes(route.page))
      main.insertAdjacentHTML('afterbegin',notice('端末内データのお知らせ','warning',localNote));
  } catch (err) {
    main.innerHTML=heading('家計簿を表示できませんでした')+notice('保存したデータは変更していません。','danger',message(err),button('読み直す','reload',{className:'btn'}));
  }
  if (focus) {scrollTo(0,0);main.focus({preventScroll:true});}
  paintToast();
}
function setRoute(page,id='') {
  if (!pages[page]) return;
  if (page!=='receipt') releaseReceiptLock();
  else holdReceiptLock();
  route={page,id};
  if (page==='backup') refreshPrevious();
  if (page!=='import') {chosenCSV=null;importDraft={provider:'rakuten',accountId:''};}
  render(true);
}
function editorRoute() {return route.page==='entry'||route.page==='receipt';}
function requestLeave(effect) {
  if ((!editorRoute()&&route.page!=='budget')||!formDirty) {
    editor=null;formDirty=false;effect();return;
  }
  confirmDialog('入力を破棄しますか？',
    editor?.receipt&&editor.draftId?'保存済みの下書きと写真は残ります。この後に入力した未保存の内容は破棄されます。':'保存していない変更は残りません。',
    '保存せずに戻る',()=>{formDirty=false;editor=null;shutDialog({keepFocus:true});effect();},{danger:true,cancel:'入力に戻る'});
}
function paintToast() {
  const show=Boolean(transient)&&!(route.page==='records'&&continuation)&&!['entry','receipt','backup','import'].includes(route.page)&&!(route.page==='detail'&&undoAction);
  toast.hidden=!show;
  toast.innerHTML=show?'<span>'+e(transient)+'</span>'+(undoAction?button('元に戻す','undo',{className:'btn text small'}):'')+button('','clear-feedback',{className:'round-btn',iconName:'close',extra:' aria-label="お知らせを閉じる"'}):'';
}
let toastTimer;
function feedback(text, undo=null, next=null) {
  clearTimeout(toastTimer);
  transient=text;undoAction=undo;continuation=next;paintToast();
  if(text&&!undo&&!next) toastTimer=setTimeout(()=>{if(transient===text){transient='';paintToast();}},6000);
}
function message(err) {
  if (err?.name==='QuotaExceededError') return 'このブラウザーの保存容量が足りません。元のデータは変更していません。';
  if (err?.name==='AbortError') return '端末内の保存を完了できませんでした。元のデータは変更していません。';
  return typeof err?.message==='string'&&err.message.length<=260?err.message:'操作を完了できませんでした。';
}
function showError(err, scope) {
  const text=message(err);
  lastError=text;
  const target=scope?document.querySelector(scope):(modal.open?document.querySelector('[data-modal-error]'):document.querySelector('#entry-error'));
  if (target) target.textContent=text;
  else feedback(text);
  if (text.includes('別の画面で家計簿が更新')) {
    refreshPending=true;
    tabChanges?.postMessage({type:'read-status'});
  }
}
function blockControls(lock) {
  for (const root of [main,nav,modalBody,toast]) root.inert=lock;
  main.setAttribute('aria-busy',String(lock));
}
async function operation(fn,scope) {
  if (working) return;
  working=true;blockControls(true);
  try {await fn();}
  catch (err) {showError(err,scope);}
  finally {working=false;blockControls(false);}
}
async function changed(mutate,rev=state.revision) {
  state=await store.update(mutate,{expectedRevision:rev});
  tabChanges?.postMessage({type:'changed',revision:state.revision});
  return state;
}
async function reloadFromDisk({force=false}={}) {
  if (!store||!force&&(working||formDirty||modal.open||prepared||route.page==='import')) {refreshPending=true;return;}
  const n=await store.read();
  if (n.revision!==state.revision||force) {
    state=n;refreshPending=false;
    if (force) {prepared=null;prepRevision=null;editor=null;formDirty=false;releaseReceiptLock();route={page:'home'};}
    render(force);
  }
}
async function checkPhotoExpiry() {
  if (!store||working||blockedStorage||editorRoute()||formDirty||modal.open||backupBusy||prepared) return;
  if (!navigator.locks?.request) return; // Avoid stripping a photo active in a different tab without the cross-tab gate.
  await navigator.locks.request('kakeimatch-web-receipt-active',{mode:'exclusive',ifAvailable:true},async lock=>{
    if (!lock||working||editorRoute()||backupBusy||prepared) return;
    const probe=structuredClone(state);
    if (!ledger.pruneReceiptImages(probe)) return;
    await changed(s=>{ledger.pruneReceiptImages(s);});
    render();
  }).catch(()=>{}); // Foreground cleanup is best-effort; explicit saves surface their own errors.
}
async function refreshPrevious() {
  if (!store?.readPrevious) return;
  try {
    const [next,rawOlder]=await Promise.all([store.readPrevious(),store.readOlder?store.readOlder():[]]);
    const older=rawOlder.map(v=>v.state??v.snapshot??v);
    const distinct=next?.revision!==previousBackup?.revision||Boolean(next)!==Boolean(previousBackup)||previousFailure
      ||older.length!==olderBackups.length||older.some((x,i)=>x.revision!==olderBackups[i]?.revision);
    previousBackup=next;olderBackups=older;previousFailure='';
    if(route.page==='backup'&&distinct&&!backupBusy)render();
  } catch (err) {
    previousFailure=message(err);
    if(route.page==='backup'&&!backupBusy)render();
  }
}
function validateEntry(data) {
  if (!data.accountId||!state.accounts.some(a=>a.id===data.accountId)) throw Error('支払元を選んでください。');
  if (!ledger.validDay(data.date)) throw Error('日付を正しく入力してください。');
  const old=editor.editId?state.transactions.find(t=>t.id===editor.editId):null;
  if (editor.editId&&!old) throw Error('この記録は見つかりません。');
  const amount=parseYen(data.amount,{zero:old?.amount===0});
  const next={...old,id:old?.id||ledger.newId(),kind:editor.kind,date:data.date,amount,accountId:data.accountId,
    payee:(data.payee||'').trim(),note:(data.note||'').trim(),categoryId:data.categoryId||null,
    createdAt:old?.createdAt||now(),updatedAt:now(),
  };
  if (old?.signedAmount!=null) next.signedAmount=Math.sign(old.signedAmount||((old.kind==='expense')?-1:1))*amount;
  if (next.kind==='transfer') {
    if (!data.toAccountId||data.toAccountId===data.accountId) throw Error('振替先には別の支払元を選んでください。');
    next.toAccountId=data.toAccountId;
    next.categoryId=null;
    next.payee=old?.payee||'振替';
  }
  if (next.kind==='adjustment') {
    if (amount!==old.amount||data.accountId!==old.accountId) throw Error('残高の変更は「支払元」から行ってください。');
    next.delta=old.delta;
  }
  if (next.kind==='expense') {
    if (old?.splits?.some(s=>s.signedAmount!=null)) {
      if (amount!==old.amount||old.splits.length!==data.splits.length||
        old.splits.some((s,i)=>parseYen(data.splits[i].amount,{zero:true})!==s.amount||String(s.categoryId??'')!==data.splits[i].categoryId))
        throw Error('iOSから取り込んだ符号付きの品目・金額は、この画面では変更できません。');
      next.splits=old.splits;
    } else {
      next.splits=data.splits.map(x=>{
        if (!x.categoryId) throw Error('品目にカテゴリを選んでください。');
        return {id:x.id||ledger.newId(),amount:parseYen(x.amount,{zero:true}),categoryId:x.categoryId,note:x.note};
      });
    }
  }
  return ledger.makeTransaction(next);
}
function receiptStateStatus(r,status) {
  r.status=status;
  r.updatedAt=now();
  if (status==='deleted'||status==='registered') {
    if (r.image) r.removedImageSize=r.image.size;
    r.image=null;r.imageRetention='removed';
    if(r.nativeImageId)r.nativeImageRemoved=true;
  }
}
function transitionRemoved(s, transactionId) {
  const t=s.transactions.find(t=>t.id===transactionId);
  if (!t) throw Error('この記録は見つかりません。');
  const beforeMatch=structuredClone(s.matches.filter(m=>m.transactionId===t.id||(m.candidates??[]).includes(t.id)));
  const beforeReceipts=s.receiptDrafts.filter(d=>d.transactionId===t.id||d.id===t.receiptId).map(d=>({id:d.id,status:d.status,updatedAt:d.updatedAt}));
  s.transactions=s.transactions.filter(x=>x.id!==t.id);
  for (const m of s.matches) {
    if (m.transactionId===t.id) {
      delete m.transactionId;
      m.status='missing';
      delete m.manual;
      delete m.decision;
      delete m.decisionKind;
      delete m.manualAction;
      delete m.action;
      m.reason='record_deleted';
    }
    if (Array.isArray(m.candidates)) m.candidates=m.candidates.filter(x=>x!==t.id);
  }
  // Native legacy rows may still have a registered photo. Keep the existing photo
  // on a record soft-delete so that Undo does not destroy it; a new registration
  // has already cleared its own picture. Explicit draft deletion is separate.
  for (const d of s.receiptDrafts) if (d.transactionId===t.id||d.id===t.receiptId) {
    d.status='deleted';d.updatedAt=now();
  }
  return {t,beforeMatch,beforeReceipts};
}
function restoreRemoved(s,snap) {
  if (!snap?.t||s.transactions.some(t=>t.id===snap.t.id)) throw Error('すでに元の記録があります。');
  s.transactions.push(snap.t);
  for (const old of snap.beforeMatch) {
    const i=s.matches.findIndex(m=>m.id===old.id);
    if (i>=0) s.matches[i]=old;
  }
  for (const old of snap.beforeReceipts) {
    const d=s.receiptDrafts.find(x=>x.id===old.id);
    if (d) {d.status=old.status;d.updatedAt=old.updatedAt;}
  }
}
function nextOccurrence(date,frequency) {
  if(frequency==='weekly'){
    const d=new Date(date+'T12:00:00Z');d.setUTCDate(d.getUTCDate()+7);return d.toISOString().slice(0,10);
  }
  const offset=frequency==='yearly'?12:1;
  const next=shiftMonth(date.slice(0,7),offset);
  const [y,m]=next.split('-').map(Number);
  const days=new Date(Date.UTC(y,m,0)).getUTCDate();
  return next+'-'+String(Math.min(Number(date.slice(-2)),days)).padStart(2,'0');
}
async function submitEntry() {
  readEditor();
  const editing=editor;
  const t=validateEntry(editing.fields);
  let scheduleId='';
  const statementBefore=editing.statementId?structuredClone(state.matches.find(m=>m.statementId===editing.statementId)??null):null;
  await changed(s=>{
    if (editing.editId) {
      const i=s.transactions.findIndex(x=>x.id===editing.editId);
      if (i<0) throw Error('この記録は見つかりません。');
      s.transactions[i]=t;
      for(const m of s.matches) if(m.transactionId===t.id) {
        const old=state.transactions.find(x=>x.id===t.id);
        if(old.amount!==t.amount||old.accountId!==t.accountId||old.date!==t.date||(m.manual!==true&&old.payee!==t.payee)) {
          delete m.transactionId;
          delete m.manual;
          delete m.decision;
          delete m.decisionKind;
          delete m.manualAction;
      delete m.action;
          delete m.action;
          m.candidates=[];m.status='missing';m.reason='record_changed';
        }
      }
    } else if (editing.receipt) {
      if (!editing.draftId) {
        editing.draftId=ledger.newId();
      }
      if (!s.receiptDrafts.some(r=>r.id===editing.draftId)) s.receiptDrafts.push({
        id:editing.draftId,status:'pending',image:null,createdAt:now(),updatedAt:now(),draftUpdatedAt:now(),fields:editing.fields,
      });
      ledger.registerReceipt(s,editing.draftId,t);
    } else s.transactions.push(t);
    if (editing.statementId) statements.resolveMatch(s,editing.statementId,'register',t.id);
    if (editing.fields.repeat&&!editing.editId&&['expense','income'].includes(t.kind)) {
      if (!t.categoryId) throw Error('くり返しにはカテゴリを選んでください。');
      scheduleId=ledger.newId();
      s.schedules.push({id:scheduleId,webSchedule:true,frequency:editing.fields.repeat,payee:t.payee,name:t.payee||kindLabel(t.kind),kind:t.kind,amount:t.amount,date:t.date,startDate:t.date,accountId:t.accountId,categoryId:t.categoryId,postsTransaction:false,nextDate:nextOccurrence(t.date,editing.fields.repeat),createdAt:now()});
    }
  });
  const revision=state.revision;
  formDirty=false;editor=null;lastError='';
  if (editing.editId) {
    feedback('変更を保存しました。');
    setRoute('detail',t.id);
  } else {
    highlight=t.id;filter=freshFilter();showFilters=false;limit=60;
    feedback('登録しました。',async()=>{
      await changed(s=>{
        transitionRemoved(s,t.id);
        if(editing.statementId){
          s.matches=s.matches.filter(m=>m.statementId!==editing.statementId);
          if(statementBefore)s.matches.push(statementBefore);
        }
        if(scheduleId)s.schedules=s.schedules.filter(x=>x.id!==scheduleId);
      },revision);
      highlight='';feedback('登録を元に戻しました。');render();
    },{kind:editing.kind,receipt:editing.receipt,accountId:t.accountId,categoryId:t.categoryId});
    setRoute('records');
  }
}
async function storePhoto(file) {
  if (!file||!editor?.receipt) return;
  readEditor();
  const validated=await ledger.validateReceiptImage(file);
  const id=editor.draftId||ledger.newId();
  const values=structuredClone(editor.fields);
  await changed(s=>{
    const d=s.receiptDrafts.find(r=>r.id===id);
    if (d) {
      if (!['pending','failed'].includes(d.status)||d.transactionId) throw Error('登録済みのレシート写真は変更できません。');
      d.image=validated;d.imageName=file.name;d.updatedAt=now();d.draftUpdatedAt=now();d.fields=values;d.imageRetention='retained';
      if(d.nativeImageId)d.nativeImageRemoved=false;
    } else s.receiptDrafts.push({id,status:'pending',image:validated,imageName:file.name,createdAt:now(),updatedAt:now(),draftUpdatedAt:now(),fields:values});
  });
  editor.draftId=id;formDirty=false;lastError='';
  render();
}
async function saveReceiptDraft() {
  if(!editor?.receipt||!editor.draftId) return;
  readEditor();
  await changed(s=>{
    const d=s.receiptDrafts.find(d=>d.id===editor.draftId);
    if (!d||!['pending','failed'].includes(d.status)) throw Error('保存できる下書きがありません。');
    d.fields=structuredClone(editor.fields);d.updatedAt=now();d.draftUpdatedAt=now();
  });
  formDirty=false;editor=null;feedback('下書きを保存しました。');setRoute('check');
}
function deleteRecord(id) {
  const t=state.transactions.find(x=>x.id===id);
  if (!t) return;
  confirmDialog('この記録を削除しますか？',
    (t.payee||kindLabel(t.kind))+'の記録を削除します。照合済みなら明細が確認へ戻ります。',
    '削除する',async()=>{
      let snap;
      await changed(s=>{snap=transitionRemoved(s,id);});
      const rev=state.revision;
      shutDialog({keepFocus:true});highlight='';
      feedback('記録を削除しました。',async()=>{await changed(s=>restoreRemoved(s,snap),rev);feedback('削除を取り消しました。');setRoute('detail',id);});
      setRoute('records');
    },{danger:true});
}
async function submitCSV(values) {
  const file=chosenCSV||values.get('file');
  if (!(file instanceof Blob)||!file.size) throw Error('カード明細CSVを選んでください。');
  if(file.size>5*1024*1024) throw Error('5 MiB以下の明細CSVを選んでください。');
  const provider=String(values.get('provider')||'');
  const accountId=String(values.get('accountId')||'')||null;
  if (!accountId) throw Error('支払元を選んでください。');
  const bytes=new Uint8Array(await file.arrayBuffer());
  const rows=statements.parseStatementCSV(bytes,provider);
  let result;
  await changed(s=>{result=statements.importStatement(s,rows,{provider,accountId});});
  matchFailure='';
  try {
    await changed(s=>{statements.runMatching(s);});
    feedback('明細を '+(result?.added??0)+'件取り込みました。'+(result?.duplicates?' 重複 '+result.duplicates+'件。':''));
  } catch (err) {
    matchFailure=message(err);
  }
  setRoute('check');
}
async function retryMatching() {
  matchFailure='';
  try {await changed(s=>{statements.runMatching(s);});feedback('照合結果を更新しました。');}
  catch (err) {matchFailure=message(err);}
  render();
}
function resolveReview(action,id='') {
  const statementId=route.id;
  const selected=state.statements.find(x=>x.id===statementId);
  if (!selected) return;
  const save=async()=>{
    await changed(s=>{statements.resolveMatch(s,statementId,action,id||undefined);});
    shutDialog({keepFocus:true});feedback(action==='same'?'照合しました。':action==='ignore'?'「登録しない」にしました。':'別の支出として確認に残しました。');setRoute('check');
  };
  const labels={same:['同じ支出として照合しますか？','照合する'],ignore:['この明細を登録しないことにしますか？','登録しない'],different:['別の支出として扱いますか？','別の支出']};
  confirmDialog(labels[action][0],(selected.payee||'カード明細')+' · '+yen(selected.amount),labels[action][1],save);
}

async function prepareBackupFile(file) {
  if (!(file instanceof Blob)||!file.size) return;
  prepared=null;backupFailure='';backupNote='';backupBusy=true;
  const revision=state.revision;
  render();
  try {
    prepared=await backup.readBackup(file);
    await refreshPrevious();
    if (!prepared?.state) throw Error('バックアップの内容を読み取れませんでした。');
    prepName=file.name||'バックアップ';prepRevision=revision;
  } catch (err) {prepared=null;backupFailure=message(err);}
  backupBusy=false;render();
}
async function exportFile(previous=false) {
  backupFailure='';backupNote='';backupBusy=true;render();
  const historical=previous!==false;
  try {
    const snapshot=typeof previous==='number'?olderBackups[previous]:previous?previousBackup:state;
    if(!snapshot)throw Error('書き出せる前のデータはありません。');
    const blob=await backup.exportBackup(snapshot);
    if (!(blob instanceof Blob)||!blob.size) throw Error('ファイルを書き出せませんでした。');
    const url=URL.createObjectURL(blob);
    const a=document.createElement('a');a.href=url;a.download='KakeiMatch-'+(historical?'previous-':'')+today()+'.kmib';a.hidden=true;
    document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),30000);
    if(!historical)safeStorage.save(keys.download,now());
    backupNote=historical?'前のデータを書き出しました。保存先をご確認ください。':'バックアップファイルを作成しました。保存先をご確認ください。';
  } catch (err) {backupFailure=message(err);}
  backupBusy=false;render();
}
function restoreDialog() {
  if (!prepared||backupBusy||previousFailure||prepared.restoreSupported===false) return;
  confirmDialog('家計簿を復元しますか？','比較したバックアップへ切り替えます。今の記録に追加する操作ではありません。'+(previousBackup?(store.readOlder?' 以前の家計簿は履歴に移します。':' 以前に残っていた世代は上書きされます。'):''),'復元する',async()=>{
    try {
      if(!Number.isSafeInteger(prepRevision))throw Error('比較をやり直してください。');
      state=await backup.restoreBackup(store,prepared,prepRevision);
      tabChanges?.postMessage({type:'changed',revision:state.revision});
      prepared=null;prepRevision=null;backupFailure='';backupNote='バックアップの家計簿に切り替えました。';
      filter=freshFilter();highlight='';feedback('');shutDialog({keepFocus:true});
      await refreshPrevious();render();
    } catch (err) {
      backupFailure=message(err);
      shutDialog({keepFocus:true});render();
    }
  });
}
function switchPreviousDialog() {
  if (!previousBackup||!store?.swapPrevious) return;
  confirmDialog('変更前のデータに戻しますか？','今のデータは変更前として保存したまま、前の家計簿へ切り替えます。','切り替える',async()=>{
    state=await store.swapPrevious({expectedRevision:state.revision});
    tabChanges?.postMessage({type:'changed',revision:state.revision});
    prepared=null;prepRevision=null;filter=freshFilter();highlight='';backupFailure='';backupNote='変更前の家計簿に切り替えました。';
    shutDialog({keepFocus:true});await refreshPrevious();render();
  });
}
function closeAccount(a) {
  if(!a||a.closed) return;
  confirmDialog('残高をゼロにして利用を終了しますか？',a.name+'の現在の残高を調整します。過去の取引や収支合計は変えません。','利用を終了する',async()=>{
    await changed(s=>{
      const acc=s.accounts.find(x=>x.id===a.id);
      if(!acc||acc.closed)throw Error('この支払元は選べません。');
      if(s.transactions.some(t=>t.date>today()&&(t.accountId===a.id||t.toAccountId===a.id))) throw Error('未来日の取引がある支払元は利用終了できません。');
      const balance=ledger.accountBalance(s,a.id,today());
      if(balance) s.transactions.push(ledger.makeTransaction({kind:'adjustment',date:today(),accountId:a.id,amount:Math.abs(balance),delta:-balance,payee:'残高調整（利用終了）',note:''}));
      acc.closed=true;acc.closedAt=now();acc.updatedAt=now();
    });
    shutDialog({keepFocus:true});feedback('支払元の利用を終了しました。');render();
  },{danger:true});
}
function adjustmentDialog(id) {
  const a=state.accounts.find(x=>x.id===id&&!x.closed);
  if(!a)return;
  showDialog('残高を調整','<p class="small">'+e(a.name)+'の残高：'+signed(ledger.accountBalance(state,id))+'。収入・支出の合計には入りません。</p><form id="adjust-form" data-id="'+e(id)+'">'+
    field('調整後','adjust-amount',input('adjust-amount','調整後の残高',String(ledger.accountBalance(state,id)),'inputmode="text" maxlength="12" required autofocus'))+
    field('メモ','adjust-note',input('adjust-note','メモ','','maxlength="200" placeholder="任意"'))+
    '<p class="form-error" data-modal-error role="alert"></p><button type="submit" class="btn primary">残高を調整する</button></form>');
}
function editSchedule(id) {
  const s=state.schedules.find(x=>x.id===id&&x.webSchedule===true);
  if(!s)return;
  showDialog('くり返しの設定','<form id="schedule-form" data-id="'+e(id)+'">'+
    field('くり返し','schedule-repeat',select('schedule-repeat','くり返し',[{id:'weekly',name:'毎週'},{id:'monthly',name:'毎月'},{id:'yearly',name:'毎年'}],s.frequency))+
    '<p class="small">設定を変更しても既に登録した取引は変わりません。自動登録は未実装です。</p>'+
    '<p class="form-error" data-modal-error role="alert"></p><button type="submit" class="btn primary">保存する</button></form>');
}
const actionHandlers={
  go:(id)=>{requestLeave(()=>{if(id==='records'){filter=freshFilter();showFilters=false;limit=60;}setRoute(id);});},
  'open-add':()=>{if(editorRoute()||route.page==='budget')requestLeave(()=>{setRoute('home');addDialog()});else addDialog();},
  'close-dialog':()=>shutDialog(),
  confirm:()=>{const fn=confirmOperation;if(fn)operation(fn,'[data-modal-error]');},
  'month-prev':()=>{const newMonth=shiftMonth(month,-1);if(ledger.validMonth(newMonth)){month=newMonth;expanded.clear();render();}},
  'month-next':()=>{const newMonth=shiftMonth(month,1);if(ledger.validMonth(newMonth)){month=newMonth;expanded.clear();render();}},
  'month-reset':()=>{month=originalMonth();expanded.clear();render();},
  'income-toggle':()=>{const k='income-block';expanded.has(k)?expanded.delete(k):expanded.add(k);render();document.querySelector('[data-action=income-toggle]')?.focus({preventScroll:true});},
  'expand-category':(id)=>{expanded.has(id)?expanded.delete(id):expanded.add(id);render();[...main.querySelectorAll('[data-action=expand-category]')].find(x=>x.dataset.id===id)?.focus({preventScroll:true});},
  'category-records':(id)=>{const [kind,categoryId]=id.split('|');filter={...freshFilter(),month,kind,categoryId};showFilters=true;setRoute('records');},
  'month-records':()=>{filter={...freshFilter(),month};showFilters=true;setRoute('records');},
  record:(id)=>{recordReturn=route.page==='home'?'home':'records';setRoute('detail',id);},
  'leave-record':()=>setRoute(recordReturn),
  'toggle-filters':()=>{showFilters=!showFilters;render();},
  'clear-filter':()=>{filter=freshFilter();render();},
  'more-records':()=>{limit+=60;render();},
  'clear-feedback':()=>{feedback('');highlight='';render();},
  undo:()=>{const fn=undoAction;if(fn)operation(fn);},
  'continue-entry':()=>{const next=continuation;if(next){feedback('');openEditor(next.kind,{accountId:next.accountId,categoryId:next.categoryId},{receipt:next.receipt});}},
  'add-kind':(id)=>{
    shutDialog({keepFocus:true});
    if(id==='receipt'||id==='receipt-camera'){
      openEditor('expense',{}, {receipt:true});
      if(id==='receipt-camera')document.querySelector('input[capture]')?.click();
    } else if(['expense','income','transfer'].includes(id)) openEditor(id);
  },
  'edit-record':(id)=>{
    const t=state.transactions.find(x=>x.id===id);
    if(!t)return;
    openEditor(t.kind,t,{editId:id,returnTo:'detail'});
  },
  'leave-editor':()=>{
    const from=editor?.returnTo||'records';const id=editor?.editId||'';
    requestLeave(()=>setRoute(from,id));
  },
  'delete-record':deleteRecord,
  'date-today':()=>{const f=$('#date');if(f){f.value=today();formDirty=true;}},
  'date-yesterday':()=>{const f=$('#date');if(f){f.value=dateBackOne(today());formDirty=true;}},
  'add-split':()=>{readEditor();editor.fields.splits.push({amount:'',categoryId:editor.fields.categoryId||'',note:''});formDirty=true;render();},
  'remove-split':(id)=>{readEditor();if(Number.isInteger(+id)&&+id>=0)editor.fields.splits.splice(+id,1);formDirty=true;render();},
  'new-account-inline':()=>{readEditor();accountDialog('',true);},
  'new-card-inline':()=>accountDialog('','card'),
  'new-account':()=>accountDialog(),
  'manage-account':accountDialog,
  'adjust-balance':adjustmentDialog,
  'close-account':(id)=>closeAccount(state.accounts.find(x=>x.id===id)),
  'new-category':()=>categoryDialog(),
  'manage-category':categoryDialog,
  'receipt-draft':(id)=>openEditor('expense',{}, {receipt:true,draftId:id,returnTo:'check'}),
  'save-receipt-draft':()=>operation(saveReceiptDraft,'#entry-error'),
  'delete-receipt-draft':()=>{
    const id=editor?.draftId;
    if (!id) return;
    confirmDialog('未登録のレシートを削除しますか？','この下書きとアプリ内の写真を削除します。登録済みの取引には影響しません。','下書きを削除',async()=>{
      await changed(s=>{
        const r=s.receiptDrafts.find(d=>d.id===id);
        if(!r||r.transactionId||!['pending','failed'].includes(r.status))throw Error('登録済みのレシートは削除できません。');
        receiptStateStatus(r,'deleted');
      });
      editor=null;formDirty=false;shutDialog({keepFocus:true});feedback('下書きを削除しました。');setRoute('check');
    },{danger:true});
  },
  'cleanup-photos':()=>{
    confirmDialog('登録済みの写真を削除しますか？','アプリ内の写真だけを削除します。取引・レシートの内容・照合結果、端末の写真ライブラリは変更しません。','写真だけ削除',async()=>{
      let n=0;await changed(s=>{n=ledger.deleteReceiptImages(s);});shutDialog({keepFocus:true});feedback(n+'件の写真を削除しました。');render();
    },{danger:true});
  },
  'match-retry':()=>operation(retryMatching),
  'review-open':(id)=>setRoute('review',id),
  'match-same':(id)=>resolveReview('same',id),
  'match-different':()=>resolveReview('different'),
  'match-ignore':()=>resolveReview('ignore'),
  'match-register':()=>{
    const s=state.statements.find(x=>x.id===route.id);
    if(s)openEditor('expense',{accountId:s.accountId||'',payee:s.payee||'',amount:s.amount,date:s.date},{returnTo:'check',statementId:s.id});
  },
  'export-backup':()=>{if(!backupBusy)operation(exportFile);},
  'export-previous':()=>{if(!backupBusy)operation(()=>exportFile(true));},
  'export-older':(id)=>{if(!backupBusy&&/^\d+$/.test(id))operation(()=>exportFile(+id));},
  'cancel-backup':()=>{prepared=null;prepRevision=null;backupFailure='';render();reloadFromDisk().catch(()=>{});},
  'restore-backup':restoreDialog,
  'swap-backup':switchPreviousDialog,
  'edit-schedule':editSchedule,
  reload:()=>blockedStorage?location.reload():operation(()=>reloadFromDisk({force:true})),
};

document.addEventListener('click',event=>{
  const target=event.target.closest?.('[data-action]');
  if(!target||target.disabled||working) return;
  const fn=actionHandlers[target.dataset.action];
  if (!fn) return;
  event.preventDefault();
  try {fn(target.dataset.id||'',target);}
  catch (err) {showError(err);}
});
document.addEventListener('input',event=>{
  if (event.target.closest?.('#entry-form,#budget-form')) formDirty=true;
});
document.addEventListener('change',event=>{
  const target=event.target;
  if (target.dataset.input==='receipt-file') {
    if(!working)operation(()=>storePhoto(target.files?.[0]),'#entry-error');
  } else if (target.dataset.input==='backup-file') {
    if(!backupBusy&&!working)operation(()=>prepareBackupFile(target.files?.[0]));
  } else if (target.dataset.input==='exclude') {
    if (working) return;
    const checked=target.checked;
    target.checked=!checked;
    operation(async()=>{
      await changed(s=>{
        const t=s.transactions.find(x=>x.id===target.dataset.id);
        if(!t||t.kind!=='expense')throw Error('この記録は見つかりません。');
        t.excluded=checked;t.updatedAt=now();
      });
      feedback(checked?'支出の合計から外しました。':'支出の合計に含めました。');render();
    });
  } else if(target.id==='theme-select') {
    if (!safeStorage.save(keys.theme,target.value)) showError(Error('外観を保存できませんでした。'),'#theme-error');
    else showTheme();
  } else if(target.closest?.('#csv-form')&&target.id==='provider') {importDraft.provider=target.value;
  } else if(target.closest?.('#csv-form')&&target.id==='accountId') {importDraft.accountId=target.value;
  } else if(target.id==='statement-file') {
    chosenCSV=target.files?.[0]||null;
  }
});
document.addEventListener('submit',event=>{
  const form=event.target;
  event.preventDefault();
  if(working) return;
  const v=new FormData(form);
  if(form.id==='entry-form') operation(submitEntry,'#entry-error');
  else if(form.id==='records-search'){
    filter.q=String(v.get('q')??'');limit=60;render();$('#records-search input')?.focus({preventScroll:true});
  } else if(form.id==='record-filters'){
    for (const key of ['kind','month','accountId','categoryId']) filter[key]=String(v.get(key)??'');
    limit=60;render();
  } else if(form.id==='csv-form') operation(()=>submitCSV(v),'#csv-error');
  else if(form.id==='account-form') operation(async()=>{
    const id=form.dataset.id||ledger.newId(),name=String(v.get('a-name')||'').trim(),type=String(v.get('a-type')||'');
    if(!name) throw Error('支払元の名前を入力してください。');
    await changed(s=>{
      const existing=s.accounts.find(a=>a.id===id);
      if (s.accounts.some(a=>a.id!==id&&a.name===name&&!a.closed)) throw Error('同じ名前の支払元があります。');
      if(existing){existing.name=name;existing.type=type;existing.updatedAt=now();}
      else {
        const initialBalance=parseYen(v.get('a-balance'),{zero:true,signed:true});
        s.accounts.push({id,name,type,initialBalance,closed:false,createdAt:now(),updatedAt:now()});
      }
    });
    const inline=form.dataset.inline==='true',card=form.dataset.inline==='card';
    shutDialog({keepFocus:inline||card});
    if(inline&&editor) editor.fields.accountId=id;
    if(card) importDraft.accountId=id;
    if(!inline&&!card)feedback(form.dataset.id?'支払元を更新しました。':'支払元を追加しました。');
    render();
  },'[data-modal-error]');
  else if(form.id==='adjust-form') operation(async()=>{
    const id=form.dataset.id,target=parseYen(v.get('adjust-amount'),{signed:true,zero:true});
    await changed(s=>{
      if(!s.accounts.some(a=>a.id===id&&!a.closed))throw Error('この支払元は利用できません。');
      const balance=ledger.accountBalance(s,id,today());
      const delta=ledger.sumYen(target,-balance);
      if(delta) s.transactions.push(ledger.makeTransaction({kind:'adjustment',date:today(),accountId:id,amount:Math.abs(delta),delta,payee:'残高調整',note:String(v.get('adjust-note')||'')}));
    });shutDialog({keepFocus:true});feedback('残高を調整しました。');render();
  },'[data-modal-error]');
  else if(form.id==='category-form') operation(async()=>{
    const id=form.dataset.id||ledger.newId(),name=String(v.get('c-name')||'').trim();
    if(!name)throw Error('カテゴリの名前を入力してください。');
    await changed(s=>{
      const c=s.categories.find(c=>c.id===id);
      const kind=c?.kind||String(v.get('c-type')||'');
      if(s.categories.some(x=>x.id!==id&&x.kind===kind&&x.name===name))throw Error('同じ名前のカテゴリがあります。');
      if(c){c.name=name;c.updatedAt=now();}
      else s.categories.push({id,name,kind,createdAt:now(),updatedAt:now()});
    });shutDialog({keepFocus:true});feedback('カテゴリを保存しました。');render();
  },'[data-modal-error]');
  else if(form.id==='budget-form') operation(async()=>{
    const values=[...form.querySelectorAll('[data-budget-id]')].map(x=>({id:x.dataset.budgetId,value:x.value.trim()}));
    await changed(s=>{
      for(const {id,value} of values){
        const index=s.budgets.findIndex(b=>b.month===month&&b.categoryId===id);
        if(value===''){if(index>=0)s.budgets.splice(index,1);continue;}
        const amount=parseYen(value,{zero:true});
        if(index>=0) s.budgets[index].amount=amount;
        else s.budgets.push({id:ledger.newId(),categoryId:id,month,amount,createdAt:now()});
      }
    });formDirty=false;feedback('予算を保存しました。');render();
  },'#budget-error');
  else if(form.id==='schedule-form') operation(async()=>{
    await changed(s=>{
      const q=s.schedules.find(x=>x.id===form.dataset.id&&x.webSchedule===true);
      const freq=String(v.get('schedule-repeat')||'');
      if(!q||!['weekly','monthly','yearly'].includes(freq))throw Error('設定の値が不正です。');
      q.frequency=freq;q.nextDate=nextOccurrence(q.startDate||q.date,freq);q.updatedAt=now();
    });
    shutDialog({keepFocus:true});feedback('くり返しの設定を保存しました。');render();
  },'[data-modal-error]');
});
modal.addEventListener('cancel',event=>{event.preventDefault();if(!working)shutDialog();});
modal.addEventListener('close',()=>{const fn=dialogCloseHandler;dialogCloseHandler=null;fn?.();});
window.addEventListener('beforeunload',event=>{ if(formDirty){event.preventDefault();event.returnValue='';}});
tabChanges?.addEventListener('message',event=>{
  if (event.data?.type==='changed') reloadFromDisk().catch(()=>{});
});
document.addEventListener('visibilitychange',async()=>{
  if(document.visibilityState!=='visible'||!store||blockedStorage)return;
  if(refreshPending||!working)await reloadFromDisk().catch(()=>{});
  await checkPhotoExpiry();
});

async function start() {
  try {
    store=await ledger.openLedger();
    state=await store.read();
    if(state.revision===0&&state.categories.length===0){
      const defaults=[['expense','食費'],['expense','日用品'],['expense','交通'],['expense','水道・光熱'],['expense','その他'],['income','給与'],['income','その他の収入']];
      try{await changed(s=>{for(const [kind,name] of defaults)s.categories.push({id:ledger.newId(),name,kind});});}
      catch {state=await store.read();}
    }
    main.dataset.ready='true';
    render();
    await checkPhotoExpiry();
  }catch(err){
    blockedStorage=true;
    nav.innerHTML='';
    main.innerHTML=heading('家計簿を開けませんでした')+notice('保存済みの家計データは初期化していません。','danger',message(err),button('読み直す','reload',{className:'btn'}));
    return;
  }
  if ('serviceWorker' in navigator&&window.isSecureContext){
    try {
      await navigator.serviceWorker.register('./sw.js');
      navigator.serviceWorker.ready.then(()=>{offlineReady=true;if(route.page==='info')render();}).catch(()=>{});
    } catch {localNote='オフライン用の画面を準備できません。このタブを閉じる前に、オンラインで起動を確認してください。';if(!formDirty&&!modal.open)render();}
  }
}
start();
