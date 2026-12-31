import * as ledger from './lib/ledger.mjs';
import * as backup from './lib/backup.mjs';
import * as statements from './lib/statements.mjs';
import * as extras from './lib/extras.mjs';
import {payrollPage,bindPayroll,clearPayroll,payrollBreakdown,convertHeicForReceipt} from './features/payroll.mjs';
import {
  e,icon,yen,signed,amountLabel,kindLabel,dayLabel,dateTimeLabel,monthLabel,shiftMonth,
  accountLabel,categoryLabel,categoryTone,providerLabel,filteredRecords,parseYen,categoryContribution,categoryRank,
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
const subToTab={entry:'add',receipt:'add',detail:'records',import:'check',review:'check',history:'check',backup:'settings',accounts:'settings',categories:'settings',budget:'settings',photos:'settings',theme:'settings',info:'settings',usage:'settings',schedules:'settings','schedule-detail':'settings',rules:'settings','reconciliation-settings':'settings',migration:'settings',payroll:'add'};
const keys={theme:'kakeimatch-web-theme-v1',download:'kakeimatch-web-download-v1'};
const media=matchMedia('(prefers-color-scheme: dark)');
const safeStorage={
  read(key){try{return localStorage.getItem(key)}catch{return null}},
  save(key,value){try{localStorage.setItem(key,value);return true}catch{return false}},
};
let store,state,route={page:'home'},month=originalMonth(),expanded=new Set(),filter=freshFilter(),showFilters=false,limit=60,recordReturn='records',categoryLimit=10;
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
  const filtered=items.filter(x=>x.amount!==0);
  const positive=filtered.filter(x=>x.amount>0),total=positive.reduce((s,x)=>s+x.amount,0);
  const top=positive.length<=4?positive:[...positive.slice(0,3),{name:'その他',amount:positive.slice(3).reduce((a,b)=>a+b.amount,0)}];
  let cursor=0;
  const bars=top.map((x,i)=>{const w=x.amount/Math.max(total,1)*100;const here=cursor;cursor+=w;return '<rect x="'+here.toFixed(4)+'" y="0" width="'+w.toFixed(4)+'" height="10" class="tone-'+categoryTone(x.name,i)+'" fill="var(--tone)"/>';}).join('');
  const bar=type==='expense'&&total?'<svg class="category-bar" viewBox="0 0 100 10" preserveAspectRatio="none" role="img" aria-label="'+e(top.map(x=>x.name+' '+yen(x.amount)).join('、'))+'">'+bars+'</svg>':'';
  return bar+'<div class="cat-rows">'+filtered.map((r,i)=>{
    const key=type+'|'+(r.categoryId??'');const open=expanded.has(key);
    const records=(r.transactions??[]).map(t=>typeof t==='string'?state.transactions.find(x=>x.id===t):t).filter(Boolean).slice().sort((a,b)=>String(b.date).localeCompare(String(a.date))||String(b.createdAt??'').localeCompare(String(a.createdAt??'')));
    const label=r.name||categoryLabel(state,r.categoryId);
    return '<button class="row" type="button" data-action="expand-category" data-id="'+e(key)+'" aria-expanded="'+open+'"><span class="cat-dot tone-'+categoryTone(label,i)+'"></span><span class="row-main">'+e(label)+'</span><span class="num">'+(r.amount<0?'−':'')+yen(r.amount)+'</span>'+icon(open?'down':'right',15)+'</button>'+
      (open?'<div class="nested">'+(records.length?records.slice(0,categoryLimit).map(t=>{
        const value=categoryContribution(t,r.categoryId);
        return row(t.payee||kindLabel(t.kind),[label,accountLabel(state,t.accountId),dayLabel(t.date)].join(' · '),'record',{id:t.id,amount:(value<0?'−':'')+yen(value),kind:type,ic:'tag',tone:categoryTone(label),highlighted:t.id===highlight});
      }).join(''):'<p class="small">記録一覧で確認できます。</p>')+
        (records.length>categoryLimit?button('さらに表示','category-more',{className:'btn text',id:key}):'')+'</div>':'');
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
    (countsHere.unmatched?notice('照合が終わっていません','warning','確認画面からもう一度照合できます。',button('確認へ','go',{className:'btn text',id:'check'})):'')+
    (countsHere.total?'<section class="notice"><div class="notice-line"><strong>確認することが '+countsHere.total+'件あります</strong>'+button('確認する','go',{id:'check',className:'btn text small',iconName:'right'})+'</div>'+
      [...countsHere.receipts.map(d=>({name:d.fields?.payee||'未登録のレシート',sub:'レシートを確認する',amount:d.fields?.amount?yen(d.fields.amount):'',id:d.id,action:'receipt-draft',ic:'receipt',tone:0})),
        ...countsHere.pending.map(({s,m})=>({name:s.payee||'カード明細',sub:dayLabel(s.date)+' · '+(m?.status==='missing'?'記録なし':m?.status==='review'?'要確認':'未照合'),amount:yen(s.amount),id:s.id,action:'review-open',ic:'card',tone:2}))].slice(0,3)
        .map(x=>row(x.name,x.sub,x.action,{id:x.id,ic:x.ic,tone:x.tone,amount:x.amount})).join('')+'</section>':'')+
    '</div><div class="home-secondary">'+section('支出の内訳',categoryRows(m.categories.expense,'expense'))+
    section('支払元の残高',(m.balances??[]).map(b=>row(b.name,'','go',{id:'accounts',amount:accountAmount(state.accounts.find(a=>a.id===b.accountId),b.balance),ic:'wallet',tone:1})).join('')||'<p class="small">支払元を登録すると、残高がここに表示されます。</p>',button('支払元','go',{className:'btn text small',id:'accounts'}))+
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
  const receipt=state.receiptDrafts.find(d=>d.id===t.receiptId||d.transactionId===t.id),cv=receipt?.confirmedValue;
  const receiptBreakdown=cv?.items?.length?section('レシートの品目・税・値引き',
    (cv.items??[]).map(i=>'<div class="row"><span class="row-main">'+e(i.name??'品目')+'<span class="row-sub">'+e(categoryLabel(state,i.categoryId??cv.categoryId))+(i.taxRatePercent?' · '+e(String(i.taxRatePercent))+'%':'')+'</span></span><span class="num">'+(i.amountYen==null?'金額不明':yen(i.amountYen))+'</span></div>').join('')+
    (cv.adjustments??[]).map(a=>'<div class="row"><span class="row-main">'+e(a.label??'調整')+'</span><span class="num">'+signed(a.amountYen)+'</span></div>').join('')+
    (cv.taxes??[]).map(tax=>'<div class="row"><span class="row-main">税率 '+e(String(tax.ratePercent))+'%（対象 '+yen(tax.taxableAmountYen)+'）</span><span class="num">'+yen(tax.taxAmountYen)+'</span></div>').join('')+
    (cv.taxAmountYen!=null?'<div class="row"><span class="row-main">税額合計</span><span class="num">'+yen(cv.taxAmountYen)+'</span></div>':'')):'';
  const detailBack=button('‹ '+(recordReturn==='home'?'ホーム':'記録'),'leave-record',{className:'btn text small'});
  const data=[
    ['日付',dayLabel(t.date)],['種類',kindLabel(t.kind)],['カテゴリ',categoryLabel(state,t.categoryId)],
    [t.kind==='transfer'?'振替元':'支払元',accountLabel(state,t.accountId)],
    ...(t.kind==='transfer'?[['振替先',accountLabel(state,t.toAccountId)]]:[]),
    ['メモ',t.note||'なし'],
  ];
  return heading('記録の詳細','',detailBack,button('編集','edit-record',{className:'btn small',id:t.id,iconName:'edit'}))+
    (transient&&!undoAction?notice(transient,'success'):'')+
    '<p class="small">'+e(t.payee||kindLabel(t.kind))+'</p><p class="hero-amount '+(t.kind==='income'?'income':'')+'">'+amountLabel(t)+'</p>'+
    '<dl class="ledger-detail">'+data.map(([k,v])=>'<div><dt>'+e(k)+'</dt><dd>'+e(v)+'</dd></div>').join('')+'</dl>'+
    ((t.splits??[]).length?section('品目',t.splits.map(s=>'<div class="row"><div class="row-main">'+e(s.note||categoryLabel(state,s.categoryId))+'</div><span class="num">'+(s.signedAmount!=null?signed(s.signedAmount):yen(s.amount))+'</span></div>').join('')):'')+
    receiptBreakdown+
    (t.kind==='expense'?'<label class="check-line"><input type="checkbox" data-input="exclude" data-id="'+e(t.id)+'"'+(t.excluded?' checked':'')+'>支出計算に含めない</label>':'')+
    ((state.editHistory??[]).some(h=>[...(h.before??[]),...(h.after??[])].some(x=>x.id===t.id))?
      section('編集履歴',(state.editHistory??[]).filter(h=>[...(h.before??[]),...(h.after??[])].some(x=>x.id===t.id)).slice().reverse().map(h=>{
        const before=(h.before??[]).find(x=>x.id===t.id),after=(h.after??[]).find(x=>x.id===t.id);
        return '<div class="notice"><p class="small">'+e(dateTimeLabel(h.appliedAt))+'</p><p>変更前：'+e(before?amountLabel(before)+' '+(before.payee||''):'なし')+'</p><p>変更後：'+e(after?amountLabel(after)+' '+(after.payee||''):'なし')+'</p></div>';
      }).join('')):'')+
    payrollBreakdown(state,t.id)+'<div class="button-row">'+button('記録を削除','delete-record',{className:'btn danger',id:t.id})+'</div>';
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
function priorCategory(kind) {
  const available=new Set(state.categories.filter(c=>!c.hidden&&(c.kind===kind||c.kind==='both')).map(c=>c.id));
  const recent=state.transactions.slice().sort((a,b)=>String(b.date).localeCompare(String(a.date))||String(b.createdAt??'').localeCompare(String(a.createdAt??''))).slice(0,100).filter(t=>t.kind===kind&&available.has(t.categoryId));
  return recent[0]?.categoryId??'';
}
function currentDraft() { return editor?.draftId?state.receiptDrafts.find(d=>d.id===editor.draftId):null; }
function openEditor(kind, initial={}, {receipt=false, editId='',draftId='',returnTo='records',statementId=''}={}) {
  const rec=draftId?state.receiptDrafts.find(d=>d.id===draftId):null;
  const initialFields={date:today(),payee:'',note:'',amount:'',accountId:'',categoryId:'',toAccountId:'',splits:[],repeat:'',adjustments:[],taxes:[],taxAmount:'',
    ...(editId?{...initial}: {...initial,...rec?.fields})};
  if(editId&&initial.splits?.length) {
    const sign=Math.sign(initial.signedAmount??(kind==='expense'?-1:1))||-1;
    initialFields.splits=initial.splits.map(x=>({...x,amount:x.signedAmount==null?x.amount:x.signedAmount*sign}));
  }
  if(receipt&&editId&&rec?.confirmedValue){
    const cv=rec.confirmedValue;
    initialFields.splits=(cv.items??[]).map(x=>({...x,id:x.id||ledger.newId(),amount:x.amountYen,note:x.name||'',categoryId:x.categoryId??initial.categoryId??'',taxRate:x.taxRatePercent??''}));
    initialFields.adjustments=(cv.adjustments??[]).map(x=>({...x,id:x.id||ledger.newId(),amount:x.amountYen,label:x.label||'',targetItemId:x.targetItemId||''}));
    initialFields.taxes=(cv.taxes??[]).map(x=>({...x,rate:x.ratePercent??'',base:x.taxableAmountYen??'',amount:x.taxAmountYen??''}));
    initialFields.taxAmount=cv.taxAmountYen??'';
  }
  const active=state.accounts.filter(a=>!a.closed);
  const fallback=!editId&&!receipt&&!draftId&&!statementId&&!Object.hasOwn(initial,'categoryId')?priorCategory(kind):'';
  const initialCategory=initialFields.categoryId||fallback;
  const initialAccount=initialFields.accountId||(active.length===1?active[0].id:'');
  editor={kind,receipt,editId,draftId,statementId,returnTo,categoryExplicit:Boolean(editId||initialFields.categoryId),
    fallbackCategory:fallback,
    initialFields:{...initialFields,accountId:initialAccount,categoryId:initialCategory},
    fields:{...initialFields,accountId:initialAccount,categoryId:initialCategory},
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
    categoryExplicit:div.querySelector('[data-split=category]').dataset.explicit==='true',
    note:div.querySelector('[data-split=note]').value,
    taxRate:div.querySelector('[data-split=tax-rate]')?.value??'',
  }));
  if(v.has('receipt-tax-total'))editor.fields.taxAmount=String(v.get('receipt-tax-total'));
  if(editor.receipt){
    const oldAdjustments=editor.fields.adjustments??[];
    editor.fields.adjustments=[...form.querySelectorAll('[data-adjust-index]')].map((el,i)=>({
      id:oldAdjustments[i]?.id||ledger.newId(),amount:el.querySelector('[data-adjust=amount]').value,
      label:el.querySelector('[data-adjust=label]').value,targetItemId:el.querySelector('[data-adjust=target]').value,
    }));
    editor.fields.taxes=[...form.querySelectorAll('[data-tax-index]')].map(el=>({
      rate:el.querySelector('[data-tax=rate]').value,base:el.querySelector('[data-tax=base]').value,amount:el.querySelector('[data-tax=amount]').value,
    }));
  }
}
function categoryChoices(kind,keepId=''){
  const categoryUse=new Map();
  for(const t of state.transactions){
    if(t.kind==='transfer')continue;
    for(const id of new Set([t.categoryId,...(t.splits??[]).map(x=>x.categoryId)].filter(Boolean)))categoryUse.set(id,(categoryUse.get(id)||0)+1);
  }
  return state.categories.filter(c=>(!c.kind||c.kind===kind||c.kind==='both'||c.id===keepId)&&(!c.hidden||c.id===keepId)).slice().sort((a,b)=>(categoryUse.get(b.id)||0)-(categoryUse.get(a.id)||0)||categoryRank(a.name)-categoryRank(b.name));
}
function splitHtml(f) {
  const choices=categoryChoices('expense');
  const itemChoices=s=>choices.some(x=>x.id===s.categoryId)?choices:[...choices,...state.categories.filter(x=>x.id===s.categoryId)];
  return (f.splits??[]).map((s,i)=>
    '<div data-split-index="'+i+'">'+input('split-amount-'+i,'品目'+(i+1)+'の金額',s.amount,'inputmode="text" data-split="amount" class="input-box" placeholder="円" maxlength="12"')+
    '<select class="input-box" data-split="category"'+(s.categoryExplicit?' data-explicit="true"':'')+' aria-label="品目'+(i+1)+'のカテゴリ">'+options(itemChoices(s),s.categoryId,'未選択')+'</select>'+
    button('','remove-split',{id:String(i),className:'round-btn',iconName:'close',extra:' aria-label="品目'+(i+1)+'を外す"'})+
    '<input class="input-box split-note" data-split="note" aria-label="品目'+(i+1)+'の名前" placeholder="品目名（任意）" maxlength="180" value="'+e(s.note??'')+'">'+
    (editor.receipt?'<label class="data-label split-tax-label">税率（任意）<select class="input-box" data-split="tax-rate" aria-label="品目'+(i+1)+'の税率">'+options([{id:'8',name:'8%'},{id:'10',name:'10%'},{id:'0',name:'非課税・不明'}],s.taxRate??'','不明')+'</select></label>':'')+'</div>'
  ).join('');
}
function receiptCharges(f){
  const targets=(f.splits??[]).map((x,i)=>({id:x.id,name:x.note||'品目'+(i+1)})).filter(x=>x.id);
  const adjustments=(f.adjustments??[]).map((x,i)=>'<div class="notice edit-extra" data-adjust-index="'+i+'"><label class="data-label">内容<input class="input-box" data-adjust="label" maxlength="120" aria-label="値引き'+(i+1)+'の名前" value="'+e(x.label||'')+'"></label>'+
    '<label class="data-label">金額（値引きはマイナス）<input class="input-box" inputmode="text" maxlength="12" data-adjust="amount" aria-label="値引き'+(i+1)+'の金額" value="'+e(x.amount??'')+'"></label>'+
    '<label class="data-label">対象<select class="input-box" data-adjust="target" aria-label="値引き'+(i+1)+'の対象">'+options(targets,x.targetItemId,'レシート全体')+'</select></label>'+button('この調整を外す','remove-adjustment',{id:String(i),className:'btn text small'})+'</div>').join('');
  const taxes=(f.taxes??[]).map((x,i)=>'<div class="notice edit-extra" data-tax-index="'+i+'"><label class="data-label">税率<select class="input-box" data-tax="rate" aria-label="税'+(i+1)+'の税率">'+options([{id:'8',name:'8%'},{id:'10',name:'10%'}],x.rate??'','選択')+'</select></label>'+
    '<label class="data-label">対象額<input class="input-box" data-tax="base" inputmode="numeric" aria-label="税'+(i+1)+'の対象額" value="'+e(x.base??'')+'"></label>'+
    '<label class="data-label">税額<input class="input-box" data-tax="amount" inputmode="numeric" aria-label="税'+(i+1)+'の税額" value="'+e(x.amount??'')+'"></label>'+button('この税額を外す','remove-tax',{id:String(i),className:'btn text small'})+'</div>').join('');
  return section('値引き・調整',adjustments+button('値引き・調整を追加','add-adjustment',{className:'btn text small'}))+
    section('税額',field('税額合計','receipt-tax-total',input('receipt-tax-total','レシートの税額合計',f.taxAmount??'','inputmode="numeric" placeholder="任意" maxlength="11"'))+
    '<p class="small">税込の合計と照合し、税率別の入力がある場合は税額内訳の一致を確認します。</p>'+taxes+button('税率別の税額を追加','add-tax',{className:'btn text small'}));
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
  const categories=categoryChoices(kind,f.categoryId);
  const title=editId?'記録を編集':receipt?'レシートを登録する':kindLabel(kind)+'を記録する';
  const photos=receipt?'<section aria-label="レシート写真">'+renderImage(draft?.image,'選んだレシート写真')+
    (draft&&!draft.image?notice('アプリ内のレシート写真はありません。','','入力した内容は残っています。必要なら写真を選び直してください。'):'')+
    (!editId?'<div class="files"><label class="btn file-button">'+icon('camera',18)+'レシートを撮る<input type="file" accept="image/jpeg,image/png,image/webp,image/heic,image/heif,.heic,.heif" capture="environment" data-input="receipt-file" aria-label="レシートを撮る"></label>'+
    '<label class="btn file-button">'+icon('image',18)+'写真から<input type="file" accept="image/jpeg,image/png,image/webp,image/heic,image/heif,.heic,.heif" data-input="receipt-file" aria-label="レシート写真を選ぶ"></label></div>':'')+
    '<p class="small">写真はこのブラウザー内に保存し、登録後は画像だけを削除します。未登録も30日で削除対象です。HEICは端末で開ける場合だけJPEGへ変換し、開けなければ変換・撮り直しを案内します。</p>'+
    notice('Web版のAI読み取りは利用できません。','warning','写真を送らず、下の欄に手で入力できます。','<button class="btn small" disabled type="button">AIで読み取る</button>')+'</section>':'';
  const catInput=kind==='expense'||kind==='income'?field('カテゴリ','categoryId',select('categoryId','カテゴリ',categories,f.categoryId,'未分類')):'';
  const transfer=kind==='transfer'?field('振替先','toAccountId',select('toAccountId','振替先',active,f.toAccountId,'選んでください')):'';
  return heading(title,'',button('‹ '+(editor.returnTo==='check'?'確認':'戻る'),'leave-editor',{className:'btn text small'}))+
    photos+
    '<form id="entry-form" class="entry" novalidate>'+
    field('金額（円）','amount',input('amount','金額（円）',f.amount,'inputmode="numeric" placeholder="0" maxlength="11" required'),'amount')+
    (kind==='transfer'?'':field(kind==='income'?'内容':'店名','payee',input('payee',kind==='income'?'内容':'店名',f.payee,'placeholder="任意" maxlength="180"')))+
    field('日付','date','<div class="dual">'+input('date','日付',f.date,'type="date" required')+button('今日','date-today',{className:'btn text small'})+button('昨日','date-yesterday',{className:'btn text small'})+'</div>')+
    catInput+'<p class="small" id="entry-rule-note" aria-live="polite">'+(editor.fallbackCategory&&f.categoryId===editor.fallbackCategory?'前回と同じ':'')+'</p>'+
    field(kind==='transfer'?'振替元':'支払元','accountId','<div class="dual">'+select('accountId',kind==='transfer'?'振替元':'支払元',active,f.accountId,'選んでください')+button('＋追加','new-account-inline',{className:'btn text small'})+'</div>')+transfer+
    field('メモ','note',input('note','メモ',f.note,'placeholder="任意" maxlength="500"'))+
    (kind==='expense'?'<section class="section"><div class="section-head"><h2>品目</h2>'+button('品目を分ける','add-split',{className:'btn text small'})+'</div>'+(!receipt?'<div class="button-row">'+button('税額を追加','add-tax-split',{className:'btn text small'})+button('値引きを追加','add-discount-split',{className:'btn text small'})+'</div>':'')+'<div class="split-list">'+splitHtml(f)+'</div><p class="small">品目を分ける場合は、金額の合計を支出と一致させます。</p></section>':'')+
    (receipt?receiptCharges(f):'')+
    (!editId&&!receipt&&!editor.statementId&&kind!=='transfer'?field('くり返し','repeat',select('repeat','くり返し',[{id:'weekly',name:'毎週'},{id:'monthly',name:'毎月'},{id:'yearly',name:'毎年'}],f.repeat,'しない')):'')+
    '<p id="entry-error" class="form-error" role="alert">'+e(lastError)+'</p><div class="save-strip"><button class="btn primary block" type="submit">'+(editId?'変更を保存する':'登録する')+'</button></div>'+
    (receipt&&draft&&!editId?'<div class="button-row">'+button('下書きを保存','save-receipt-draft',{className:'btn'})+button('下書きを削除','delete-receipt-draft',{className:'btn danger'})+'</div>':'')+(kind==='income'&&!editId?button('給与明細','go',{id:'payroll',className:'btn text'}):'')+'</form>';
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
  return options(['rakuten','smbc','paypay','aeon'].map(id=>({id,name:providerLabel(id)})),selected);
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
    '<p class="small">楽天・三井住友・PayPayカード・イオンの対応明細CSVを選びます。ファイルも照合結果もサーバーには送りません。</p>'+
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
  const rationale=t=>{const c=(m?.candidateDetails??[]).find(x=>x.transactionId===t.id);return c?['日付差 '+c.dateDistanceDays+'日','金額差 '+yen(c.amountDeltaYen??0)].join(' · '):'';};
  return heading('明細の確認','',back('確認','check'))+
    '<div class="notice"><p class="small">'+e(providerLabel(s.provider)+' · '+dayLabel(s.date))+'</p><strong>'+e(s.payee||'カード明細')+'</strong><div class="num">−'+yen(s.amount)+'</div></div>'+
    notice(m?.status==='review'?'△ 要確認':m?.status==='matched'?'✓ 照合済み':m?.status==='ignored'?'登録しない':'記録なし',
      m?.status==='matched'?'success':m?.status==='review'?'warning':'',
      m?.status==='missing'?'明細と合う記録が見つかりませんでした。不正利用と判定したものではありません。':'明細と記録を比べて、処理を選びます。')+
    (ts.length?section('記録の候補',ts.map(t=>'<div class="row"><div class="row-main"><span class="row-title">'+e(t.payee||'支出')+'</span><span class="row-sub">'+e(dayLabel(t.date)+' · '+accountLabel(state,t.accountId))+'</span>'+(rationale(t)?'<span class="row-sub">'+e(rationale(t))+'</span>':'')+'</div><span class="num">'+amountLabel(t)+'</span><div class="candidate-actions">'+button('同じ支出','match-same',{id:t.id,className:'btn small'})+button('この候補は別の支出','match-reject',{id:t.id,className:'btn text small'})+'</div></div>').join('')):'')+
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
    ['詳細設定',[['照合の自動一致','reconciliation-settings','check']]],
    ['写真の読み取り',[['AI読み取り・利用状況','usage','receipt']]],
    ['アプリ',[['外観','theme','settings'],['アプリ情報','info','info']]],
  ];
  return heading('設定')+entries.map(([title,links])=>section(title,links.map(([label,id,ic])=>row(label,id==='usage'?'このWeb版では利用できません':'','go',{id,ic,tone:6})).join(''))).join('')+
    '<p class="small section">家計簿はこのブラウザー内に保存されます。ブラウザーのデータを消す前に、バックアップを書き出してください。</p>';
}
function accountsPage() {
  const list=state.accounts.map(a=>row(a.name,a.closed?'利用終了':accountTypeLabel(a.type),'manage-account',{id:a.id,amount:accountAmount(a,ledger.accountBalance(state,a.id)),ic:'wallet',tone:1})).join('');
  return heading('支払元','',back('設定','settings'),button('追加','new-account',{className:'btn small',iconName:'plus'}))+
    (list||empty('支払元がまだありません。','現金、口座、カードなどを追加できます。','wallet'));
}
const accountTypes=[
  ['cash','現金'],['bank','銀行口座'],['credit_card','クレジットカード'],['other','その他'],
];
function accountAmount(account,value){return signed(account?.type==='credit_card'?-value:value);}
function accountTypeLabel(type) { return accountTypes.find(([id])=>id===type)?.[1]??'支払元'; }
function accountDialog(id='',inline=false) {
  const a=id?state.accounts.find(x=>x.id===id):null;
  const balance=a?ledger.accountBalance(state,id):0;
  showDialog(a?'支払元を編集':'支払元を追加','<form id="account-form" data-id="'+e(a?.id??'')+'" data-inline="'+inline+'">'+
    field('名前','a-name',input('a-name','支払元の名前',a?.name??'','required maxlength="160" autocomplete="off" autofocus'))+
    field('種類','a-type',select('a-type','種類',accountTypes.map(([id,name])=>({id,name})),a?.type??(inline==='card'?'credit_card':'cash')))+
    field('明細サービス','a-provider',select('a-provider','明細サービス',['paypay_card','smbc_card','rakuten_card','aeon_card'].map(id=>({id,name:providerLabel(id)})),a?.statementProvider??'','未設定'))+
    (a?'<dl class="ledger-detail"><div><dt>'+(a.type==='credit_card'?'まだ支払っていない額':'現在の残高')+'</dt><dd class="num">'+accountAmount(a,balance)+'</dd></div></dl>':
      field('初期残高','a-balance',input('a-balance','初期残高','0','inputmode="text" maxlength="12"')))+
    '<p class="small">クレジットカードの初期値は、まだ支払っていない額を入力します。</p><p class="form-error" data-modal-error role="alert"></p><div class="button-row"><button type="submit" class="btn primary">'+(a?'変更を保存':'追加する')+'</button>'+button('キャンセル','close-dialog',{className:'btn'})+'</div></form>'+
    (a&&!a.closed?'<div class="button-row">'+button('残高を合わせる','adjust-balance',{id:a.id})+button('この支払元の利用を終える','ask-close-account',{className:'btn danger',id:a.id})+'</div>':a?.closed?'<div class="button-row">'+button('利用を再開する','reopen-account',{className:'btn',id:a.id})+'</div>':''));
}
function categoriesPage() {
  const list=(kind)=>state.categories.filter(c=>c.kind===kind).map((c,i)=>row(c.name,c.hidden?'非表示':'表示中','manage-category',{id:c.id,ic:'tag',tone:categoryTone(c.name,i)})).join('');
  return heading('カテゴリ','',back('設定','settings'),button('追加','new-category',{className:'btn small',iconName:'plus'}))+
    section('支出',list('expense')||'<p class="small">支出カテゴリはありません。</p>')+
    section('収入',list('income')||'<p class="small">収入カテゴリはありません。</p>');
}
function categoryDialog(id='') {
  const c=id?state.categories.find(x=>x.id===id):null;
  showDialog(c?'カテゴリを編集':'カテゴリを追加','<form id="category-form" data-id="'+e(c?.id??'')+'">'+
    field('名前','c-name',input('c-name','カテゴリの名前',c?.name??'','required maxlength="100" autocomplete="off" autofocus'))+
    (c?'<div class="row"><span>種類</span><span>'+kindLabel(c.kind)+'</span></div>':field('種類','c-type',select('c-type','カテゴリの種類',[{id:'expense',name:'支出'},{id:'income',name:'収入'}],'expense')))+
    '<p class="form-error" data-modal-error role="alert"></p><button type="submit" class="btn primary">保存する</button></form>'+(c?'<div class="button-row">'+button(c.hidden?'カテゴリを表示する':'カテゴリを非表示にする','toggle-category-visibility',{id:c.id,className:'btn'})+'</div>':''));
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
      (olderBackups.length?'<h3>過去の世代</h3>'+olderBackups.map((s,i)=>'<div class="row"><span class="row-main">取引 '+snapshotCounts(s).records+'件<br><span class="small">'+e(dateTimeLabel(s.updatedAt))+'</span></span>'+button('書き出す','export-older',{id:String(i),className:'btn small',extra:' aria-label="過去の世代'+(i+1)+'を書き出す"'})+button('切り替える','swap-older',{id:String(i),className:'btn small',extra:' aria-label="過去の世代'+(i+1)+'に切り替える"'})+'</div>').join(''):'')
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
function reconciliationSettingsPage(){
  const require=ledger.requiresSamePaymentSource(state);
  return heading('照合の自動一致','',back('設定','settings'))+
    '<label class="check-line"><input type="checkbox" data-input="same-payment-source"'+(require?' checked':'')+'>支払元が一致した記録だけ自動で一致させる</label>'+
    '<p class="small">オフにしても金額だけで一致させません。金額・日付・利用先の根拠と候補の競合を確認します。オンでは支払元の一致も必要です。候補の表示と手動の照合は変わりません。変更は次回の照合に反映されます。</p>';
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
const frequencyLabels={weekly:'毎週',monthly:'毎月',yearly:'毎年'};
let recurringStatus='', pendingSchedule=null, recurringBusy=false;
let mf=null, mfError='', mfResult='', mfBusy=false, mfLimit=40;

function schedulesPage() {
  const list=state.schedules.map(s=>row(s.name||s.payee||'定期登録',
    [kindLabel(s.kind),frequencyLabels[s.frequency]||'未対応条件',accountLabel(state,s.accountId),
      s.completed?'終了済み':'次回 '+(s.nextDate||'未定'),s.postsTransaction?'自動登録オン':'自動登録オフ'].join(' · '),
    'schedule-detail',{id:s.id,amount:yen(s.amount??s.amountYen),ic:'calendar',tone:2})).join('');
  const needPast=state.schedules.some(s=>s.postsTransaction&&!s.completed&&s.nextDate&&s.nextDate<today());
  return heading('定期登録','',back('設定','settings'),button('追加','new-schedule',{className:'btn small',iconName:'plus'}))+
    '<p class="small">決まった日に自動で記録します。過去の未処理日がある場合は、どこから記録するか選べます。</p>'+
    (recurringStatus?notice(recurringStatus,'warning'):'')+
    (needPast?notice('過去分の記録','warning','すでに保存している次回予定は起動・復帰時に処理します。過去の開始日にさかのぼる場合は範囲を選んでください。',
      '<div class="button-row">'+button('全件を記録','recurring-past',{id:'all',className:'btn primary'})+button('今月分から記録','recurring-past',{id:'month',className:'btn'})+'</div>'):'')+
    (list||empty('定期登録はありません。','手入力の「くり返し」や、ここから定期登録を追加できます。','calendar'))+
    '<div class="button-row">'+button('今日の予定を確認','recurring-today',{className:'btn'})+'</div>';
}
function scheduleDetailPage() {
  const s=state.schedules.find(x=>x.id===route.id);
  if(!s)return heading('定期登録','',back('定期登録','schedules'))+empty('定期登録が見つかりません。');
  const history=(state.recurringHistory??[]).filter(x=>x.scheduleId===s.id);
  const generations=(state.recurringGenerations??[]).filter(x=>x.scheduleId===s.id);
  const details=[['種類',kindLabel(s.kind)],['金額',yen(s.amount??s.amountYen)],['カテゴリ',categoryLabel(state,s.categoryId)],
    ['口座',accountLabel(state,s.accountId)],['頻度',frequencyLabels[s.frequency]||'未対応'],['開始日',s.startDate||s.date||'未定'],
    ['次回',s.nextDate||'未定'],['自動登録',s.postsTransaction?'オン':'オフ'],['状態',s.completed?'終了済み':'継続中']];
  return heading(s.name||s.payee||'定期登録','',back('定期登録','schedules'))+
    '<dl class="ledger-detail">'+details.map(([k,v])=>'<div><dt>'+e(k)+'</dt><dd>'+e(v)+'</dd></div>').join('')+'</dl>'+
    section('生成履歴',history.length?history.slice().sort((a,b)=>String(b.date).localeCompare(String(a.date))).map(h=>{
      const tx=state.transactions.find(t=>t.id===h.transactionId||t.importedId===h.importedId);
      return '<div class="row"><div class="row-main">'+e(h.date??'日付不明')+'<span class="row-sub">'+e(tx?'記録済み':h.status==='skipped'?'対象外':'消費済み（自動で再登録しません）')+'</span></div>'+(tx?button('記録を見る','record',{id:tx.id,className:'btn text small'}):'')+'</div>';
    }).join(''):'<p class="small">生成履歴はありません。</p>')+
    (generations.length?section('まとめて起票した履歴',generations.slice().reverse().map(g=>'<div class="notice"><strong>'+e(dateTimeLabel(g.createdAt))+'</strong><p>'+e(String(g.occurrences?.length??0))+'件 · '+e(g.undoneAt?'取消済み':'自動起票済み')+'</p>'+(!g.undoneAt?button('この起票を取り消す','undo-recurring',{id:g.id,className:'btn danger small'}):'')+'</div>').join('')):'')+
    '<div class="button-row">'+(s.editable!==false&&frequencyLabels[s.frequency]?button('編集する','edit-schedule',{id:s.id,className:'btn primary'}):'<span class="small">未対応の予定条件は編集できません。</span>')+
    (!s.completed?button('自動登録を終了する','stop-schedule',{id:s.id,className:'btn danger'}):'')+'</div>';
}
function editSchedule(id='',initial=null) {
  const s=id?state.schedules.find(x=>x.id===id):null;
  if(s&&s.editable===false)return;
  const base={name:s?.name??s?.payee??'',kind:s?.kind??'expense',amount:s?.amount??s?.amountYen??'',categoryId:s?.categoryId??'',
    accountId:s?.accountId??'',frequency:s?.frequency??'monthly',startDate:s?.startDate??s?.date??today(),
    postsTransaction:s?.postsTransaction??true,excluded:s?.excluded??false};
  const v={...base,...initial};
  showDialog(s?'定期登録を編集':'定期登録を追加','<form id="schedule-form" data-id="'+e(id)+'">'+
    field('名前','schedule-name',input('schedule-name','定期登録の名前',v.name,'maxlength="120" required autofocus'))+
    field('種類','schedule-kind',select('schedule-kind','定期登録の種類',[{id:'expense',name:'支出'},{id:'income',name:'収入'}],v.kind))+
    field('金額（円）','schedule-amount',input('schedule-amount','定期登録の金額',v.amount,'inputmode="numeric" maxlength="11" required'))+
    field('カテゴリ','schedule-category',select('schedule-category','定期登録のカテゴリ',state.categories.filter(c=>c.kind===v.kind&&!c.hidden),v.categoryId,'選択してください'))+
    field('口座','schedule-account',select('schedule-account','定期登録の口座',state.accounts.filter(a=>!a.closed),v.accountId,'選択してください'))+
    field('頻度','schedule-repeat',select('schedule-repeat','頻度',Object.entries(frequencyLabels).map(([id,name])=>({id,name})),v.frequency))+
    field('開始日','schedule-start',input('schedule-start','開始日',v.startDate,'type="date" required'))+
    '<label class="check-line"><input type="checkbox" name="schedule-auto"'+(v.postsTransaction?' checked':'')+'>予定日に自動登録する</label>'+
    (v.kind==='expense'?'<label class="check-line"><input type="checkbox" name="schedule-excluded"'+(v.excluded?' checked':'')+'>支出の計算に含めない</label>':'')+
    '<p class="form-error" data-modal-error role="alert"></p><button type="submit" class="btn primary block">保存する</button></form>');
}
function scheduleFormValues(form) {
  const v=new FormData(form);
  return {name:String(v.get('schedule-name')||'').trim(),kind:String(v.get('schedule-kind')||''),
    amount:String(v.get('schedule-amount')||''),categoryId:String(v.get('schedule-category')||''),
    accountId:String(v.get('schedule-account')||''),frequency:String(v.get('schedule-repeat')||''),
    startDate:String(v.get('schedule-start')||''), postsTransaction:v.has('schedule-auto'),excluded:v.has('schedule-excluded')};
}
function requestScheduleSave(form) {
  const values=scheduleFormValues(form),id=form.dataset.id||ledger.newId(),old=state.schedules.find(s=>s.id===id);
  if(!values.name||!ledger.validDay(values.startDate)||!frequencyLabels[values.frequency]) throw Error('名前・開始日・頻度を確認してください。');
  if(!state.accounts.some(a=>a.id===values.accountId&&!a.closed)||!state.categories.some(c=>c.id===values.categoryId&&c.kind===values.kind&&!c.hidden))throw Error('口座とカテゴリを選んでください。');
  const amount=parseYen(values.amount);
  const next=extras.scheduleNextDate(values.startDate,values.frequency,old?.nextDate&&old.nextDate>values.startDate?old.nextDate:values.startDate);
  pendingSchedule={id,old,values,record:{...old,id,webSchedule:true,name:values.name,payee:values.name,kind:values.kind,amount,amountYen:amount,date:values.startDate,startDate:values.startDate,
    accountId:values.accountId,categoryId:values.categoryId,frequency:values.frequency,postsTransaction:values.postsTransaction,
    excluded:values.excluded,nextDate:next,completed:false,editable:true,updatedAt:now(),createdAt:old?.createdAt||now()}};
  if(values.postsTransaction&&next&&next<today()){
    const prospective={...state,schedules:[...state.schedules.filter(x=>x.id!==id),pendingSchedule.record]};
    const all=extras.previewRecurring(prospective,{today:today(),includePast:true,scheduleId:id})[0];
    const monthPlan=extras.previewRecurring(prospective,{today:today(),includePast:'currentMonth',scheduleId:id})[0];
    showDialog('過去分の記録','<p>開始日が過去です。未処理の予定をどこから記録するか選んでください。記録済み・消費済みの日は重ねません。</p><p class="small">全件 '+e(String(all?.dates?.length??0))+'件 / 今月 '+e(String(monthPlan?.dates?.length??0))+'件</p>'+
      '<p class="form-error" data-modal-error role="alert"></p><div class="sheet-main">'+button('全件を記録','schedule-catchup',{id:'all',className:'btn primary'})+
      button('今月分から記録','schedule-catchup',{id:'month',className:'btn'})+
      button('今日以降のみ','schedule-catchup',{id:'today',className:'btn'})+
      button('キャンセル','schedule-cancel-catchup',{className:'btn'})+'</div>');
  }else operation(()=>completeScheduleSave(false),'[data-modal-error]');
}
async function completeScheduleSave(past) {
  const p=pendingSchedule;
  if(!p)return;
  let result;
  await changed(s=>{
    const i=s.schedules.findIndex(x=>x.id===p.id);
    if(i>=0)s.schedules[i]=p.record;else s.schedules.push(p.record);
    extras.recordScheduleChange(s,p.record,p.old?'update':'create',{now:now()});
    if(p.record.postsTransaction)result=extras.generateRecurring(s,{today:today(),now:now(),includePast:past,scheduleId:p.id,scheduleIds:[p.id]});
  });
  pendingSchedule=null;shutDialog({keepFocus:true});
  const generated=result?.created?.length??0;
  recurringStatus=result?.blocked?.map(x=>x.reason).filter(Boolean).join('。')||'';
  feedback('定期登録を保存しました。'+(generated?' '+generated+'件を記録しました。':''));
  setRoute('schedules');
}
async function generateDue(includePast='automatic',{explicit=false}={}) {
  if(!store||!state||recurringBusy||blockedStorage||formDirty||(!explicit&&(working||modal.open||editorRoute()||route.page==='payroll'||route.page==='migration'||prepared||backupBusy)))return;
  recurringBusy=true;
  try {
    const probe=structuredClone(state);
    const options={today:today(),now:now(),includePast};
    const first=extras.generateRecurring(probe,options);
    const moved=first.created?.length>0||JSON.stringify(probe.schedules)!==JSON.stringify(state.schedules)||
      (probe.recurringHistory?.length??0)!==(state.recurringHistory?.length??0);
    recurringStatus=first.blocked?.map(x=>x.reason).filter(Boolean).join('。')||'';
    if(moved){
      let actual;await changed(s=>{actual=extras.generateRecurring(s,options);});
      if(actual?.created?.length) feedback('定期登録の '+actual.created.length+'件を記録しました。');
    }
    if(explicit||moved||recurringStatus)render();
  }catch(err){recurringStatus=message(err);if(!formDirty&&!modal.open)render();}
  finally{recurringBusy=false;}
}
function ruleDialog(id='',initial=null) {
  const r=id?state.rules.find(x=>x.id===id):null;
  const v={name:r?.normalizedName??'',targetType:r?.targetType??'merchant',categoryId:r?.categoryId??'',enabled:r?Boolean(r.enabled&&!r.deleted):true,...initial};
  showDialog(r?'分類ルールを編集':'分類ルールを追加','<form id="rule-form" data-id="'+e(id)+'">'+
     (r?'<p class="small">'+e(v.name)+' · '+(v.targetType==='item'?'品目':'店舗')+'</p>':
     field('対象','rule-target',select('rule-target','分類ルールの対象',[{id:'merchant',name:'店舗'},{id:'item',name:'品目'}],v.targetType))+
     field('名前','rule-name',input('rule-name','分類ルールの名前',v.name,'maxlength="180" required autofocus')))+
     field('カテゴリ','rule-category',select('rule-category','分類ルールのカテゴリ',state.categories.filter(c=>!c.hidden),v.categoryId,'選択してください'))+
     '<label class="check-line"><input type="checkbox" name="rule-enabled"'+(v.enabled?' checked':'')+'>有効</label>'+
     '<p class="small">名前が一致し、未選択のカテゴリの候補が一つだけの場合に適用します。明示選択は上書きしません。</p><p class="form-error" role="alert" data-modal-error></p>'+
     '<div class="button-row"><button type="submit" class="btn primary">保存する</button>'+
     (r?button(r.deleted?'削除を取り消す':'削除する',r.deleted?'undo-rule':'delete-rule',{id:r.id,className:r.deleted?'btn':'btn danger'}):'')+'</div></form>');
}
function rulesPage() {
  const rows=state.rules.map(r=>row((r.normalizedName||r.payee||r.name||'分類ルール')+' → '+categoryLabel(state,r.categoryId),
    [r.targetType==='item'?'品目':'店舗',r.deleted?'削除済み':r.enabled?'有効':'無効',r.receipts?'根拠 '+(r.matchingReceipts??0)+'/'+r.receipts+'件':'手動設定'].join(' · '),
    'edit-rule',{id:r.id,ic:'tag',tone:0})).join('');
  return heading('分類ルール','',back('設定','settings'),button('追加','new-rule',{className:'btn small',iconName:'plus'}))+
    '<p class="small">登録した店舗・品目の名前で分類します。候補が曖昧なとき、また自分でカテゴリを選んだときは変更しません。</p>'+
    (rows||empty('分類ルールはまだありません。','追加すると未分類の手入力・明細登録で候補が使えます。','tag'));
}
function mfMappingTag(v) {
  return v?.existing?.id?'existing:'+v.existing.id:v?.new?'new':v?.unclassified?'unclassified':v?.exclude?'exclude':v?.unset?'unset':'unresolved';
}
function mfRowTitle(row) {
  return [row.date||row.usedDate||'',row.description||row.payeeName||row.payee||row.content||row.name||row.merchant||'記録',yen(row.amountYen??row.amount??0)].filter(Boolean).join(' · ');
}
function mfGroupList() {
  const rows=mf?.parsed?.transactions??[];
  const categories=new Map(),accounts=new Map();
  for(const r of rows){const key=extras.moneyForwardCategoryKey(r);if(!categories.has(key))categories.set(key,r);const source=r.accountName??'';if(!accounts.has(source))accounts.set(source,r);}
  return {categories:[...categories],accounts:[...accounts]};
}
function mfCategoryLabel(r) {
  return [r.majorCategory??r.largeCategory??r.largeCategoryName??r.categoryLarge??r.category??'未分類',r.minorCategory??r.smallCategory??r.smallCategoryName??r.categorySmall??'',kindLabel(r.kind)].filter(Boolean).join(' / ');
}
function mfMappingHTML() {
  const groups=mfGroupList();
  return '<form id="mf-map-form">'+section('カテゴリをまとめて変換',groups.categories.map(([key,r],i)=>{
    const v=mf.mappings.categories[key], tag=mfMappingTag(v),label=mfCategoryLabel(r);
    const choices=[{id:'unresolved',name:'選択してください'},...state.categories.filter(c=>!c.hidden&&c.kind===r.kind).map(c=>({id:'existing:'+c.id,name:c.name})),
      {id:'new',name:'新規カテゴリとして作成'},{id:'unclassified',name:'未分類で取り込む'},{id:'exclude',name:'取り込まない'}];
    return '<div class="section"><label class="data-label" for="mfc-'+i+'">'+e(label)+'</label><select id="mfc-'+i+'" class="input-box" data-mf-map="categories" data-mf-index="'+i+'" aria-label="'+e(label)+'の変換先">'+options(choices,tag)+'</select>'+
      (tag==='new'?'<label class="data-label" for="mfcn-'+i+'">新しいカテゴリ名</label><input id="mfcn-'+i+'" class="input-box" maxlength="100" value="'+e(v?.new?.name||'')+'" data-mf-name="categories" data-mf-index="'+i+'">':'')+'</div>';
  }).join(''))+
  section('支払元・口座の対応',groups.accounts.map(([key],i)=>{
    const v=mf.mappings.accounts[key],tag=mfMappingTag(v),label=key||'元の支払元なし';
    const choices=[...state.accounts.filter(a=>!a.closed).map(a=>({id:'existing:'+a.id,name:a.name})),
      {id:'new',name:'新しい支払元として作成'},{id:'unset',name:'未設定で取り込む'}];
    return '<div class="section"><label class="data-label" for="mfa-'+i+'">'+e(label)+'</label><select id="mfa-'+i+'" class="input-box" data-mf-map="accounts" data-mf-index="'+i+'" aria-label="'+e(label)+'の移行先">'+options(choices,tag==='unresolved'?'unset':tag)+'</select>'+
      (tag==='new'?'<label class="data-label" for="mfan-'+i+'">新しい支払元名</label><input id="mfan-'+i+'" class="input-box" maxlength="120" value="'+e(v?.new?.name||'')+'" data-mf-name="accounts" data-mf-index="'+i+'">':'')+'</div>';
  }).join(''))+'<p class="form-error" role="alert" id="mf-error">'+e(mfError)+'</p>'+
  '<div class="button-row"><button type="submit" class="btn primary">取り込み内容を確認する</button>'+button('別のCSVを選ぶ','mf-reset',{className:'btn'})+'</div></form>';
}
function mfTarget(v,which){
  const tag=mfMappingTag(v);
  if(tag.startsWith('existing:'))return which==='categories'?categoryLabel(state,v.existing.id):accountLabel(state,v.existing.id);
  if(tag==='new')return (v.new?.name||'名称未定')+'（新規）';
  return tag==='unclassified'?'未分類':tag==='unset'?'支払元なし':tag==='exclude'?'対象外':'未選択';
}
function mfPreviewHTML() {
  let preview;
  try{preview=extras.previewMoneyForward(state,mf.parsed.transactions,mf.mappings,mf.choices,{today:today()});}catch(err){return notice('確認できませんでした。','danger',message(err),button('対応を変更する','mf-back',{className:'btn'}));}
  mf.preview=preview;
  const groups=preview.reduce((m,r)=>{(m[r.status]??=[]).push(r);return m;},Object.create(null));
  const reviews=groups.review??[],ready=groups.ready??[],duplicate=groups.duplicate??[],excluded=groups.excluded??[],unresolved=groups.unresolved??[];
  return '<form id="mf-apply-form">'+section('取り込み前の確認','<dl class="ledger-detail">'+
    [['新規候補',ready.length],['既存・重複',duplicate.length],['対象外',excluded.length],['似ている記録',reviews.length],['対応未確定',unresolved.length]].map(([k,v])=>'<div><dt>'+k+'</dt><dd>'+v+'件</dd></div>').join('')+'</dl>')+
    (reviews.length?section('似ている既存記録を確認',reviews.slice(0,mfLimit).map((x,i)=>{
      const v=mf.choices[x.importedId],tag=v?.keep?.transactionId?'keep:'+v.keep.transactionId:v?.separate?'separate':'';
      const choices=[{id:'',name:'扱いを選んでください'},{id:'separate',name:'別の記録として取り込む（両方残す）'},
        ...(x.candidates??[]).map(t=>({id:'keep:'+t.id,name:'既存の記録を残す: '+mfRowTitle(t)}))];
      return '<div class="section"><label class="data-label" for="mfr-'+i+'">'+e(mfRowTitle(x.row))+'</label><select id="mfr-'+i+'" class="input-box" data-mf-choice="'+e(x.importedId)+'">'+options(choices,tag)+'</select></div>';
    }).join('')+(reviews.length>mfLimit?button('さらに表示','mf-more',{className:'btn block'}):'')):'')+
    (unresolved.length?notice('対応を選んでいない行があります。','warning','対応付けに戻ってください。'):'')+
    (ready.length?section('新しい記録',ready.slice(0,mfLimit).map(x=>'<div class="row"><span class="row-main">'+e(mfRowTitle(x.row))+'<span class="row-sub">'+e(mfTarget(mf.mappings.categories[x.categoryKey],'categories')+' · '+mfTarget(mf.mappings.accounts[x.accountKey],'accounts'))+'</span></span></div>').join('')+(ready.length>mfLimit?button('さらに表示','mf-more',{className:'btn block'}):'')):'')+
    (mf.parsed.rowErrors?.length||mf.parsed.excludedRows?.length?section('取り込まない行','<p class="small">エラー行と対象外の行は登録しません。</p>'+[...(mf.parsed.rowErrors??[]),...(mf.parsed.excludedRows??[])].slice(0,mfLimit).map(x=>'<div class="row"><span class="row-main">'+e(String(x.rowNumber))+'行目<span class="row-sub">'+e(String(x.reason))+'</span></span></div>').join('')):'')+
    '<label class="check-line"><input type="checkbox" name="remember-mappings"'+(mf.remember?' checked':'')+'>この対応を今後も使用する</label><p class="form-error" role="alert" id="mf-error">'+e(mfError)+'</p>'+
    '<div class="button-row"><button type="submit" class="btn primary"'+(reviews.length||unresolved.length?' disabled':'')+'>取り込む</button>'+button('対応を変更する','mf-back',{className:'btn'})+'</div></form>';
}
function moneyForwardPage() {
  const history=(state.moneyForward??[]).map(b=>'<div class="row"><div class="row-main"><span class="row-title">'+e(dateTimeLabel(b.createdAt??b.appliedAt??b.completedAt))+'</span><span class="row-sub">'+e(b.status==='completed'?'取り込み済み':b.status==='undone'?'取消済み':'取り込み')+' · '+(b.rows?.length??0)+'行</span></div>'+
    (b.status!=='undone'&&!b.undoneAt?button('取り消す','mf-undo',{id:b.id,className:'btn small danger'}):'')+'</div>').join('');
  return heading('マネーフォワードから移行','',back('設定','settings'))+
    '<p class="small">CSVは端末内で読み込みます。似ている記録と対応先を確認してから登録します。今ある家計簿に追加します。</p>'+
    (mfResult?notice(mfResult,'success'):'')+
    (mfBusy?notice('CSVを読み込んでいます。'):'')+
    (mfError&&!mf?notice('CSVを取り込めませんでした。','danger',mfError):'')+
    (!mf?'<div class="button-row"><label class="btn primary file-button">'+icon('upload',18)+'MoneyForward CSVを選択<input id="mf-file" type="file" accept=".csv,text/csv" data-input="mf-file" aria-label="MoneyForward CSVを選択"></label></div>':
     '<p class="small">'+e(mf.name)+' · '+mf.parsed.transactions.length+'件の対象行'+(mf.parsed.rowErrors?.length?' · エラー行 '+mf.parsed.rowErrors.length+'件':'')+'</p>'+
      (mf.phase==='preview'?mfPreviewHTML():mfMappingHTML()))+
    (history?section('取り込み履歴',history):'');
}
async function readMoneyForwardFile(file) {
  if(!(file instanceof Blob)||!file.size)return;
  mf=null;mfError='';mfResult='';mfBusy=true;formDirty=false;render();
  try{
    if(file.size>10*1024*1024)throw Error('10 MiB以下のCSVを選んでください。');
    const parsed=extras.parseMoneyForwardCSV(new Uint8Array(await file.arrayBuffer()),{today:today()});
    if(!parsed?.transactions||!parsed.transactions.length)throw Error('取り込み対象の行が見つかりません。');
    const mappings=extras.suggestMoneyForwardMappings(state,parsed.transactions);
    mf={name:file.name,parsed,mappings:{categories:Object.assign(Object.create(null),mappings.categories),accounts:Object.assign(Object.create(null),mappings.accounts)},choices:Object.create(null),remember:true,phase:'mapping'};
    formDirty=true;mfLimit=40;
  }catch(err){mfError=message(err);}
  mfBusy=false;render();
}
function chooseMFMap(element) {
  const group=element.dataset.mfMap, i=Number(element.dataset.mfIndex),g=mfGroupList()[group]?.[i];
  if(!mf||!g)return;
  const key=g[0],v=element.value;
  const selected=mf.mappings[group][key];
  mf.mappings[group][key]=v.startsWith('existing:')?{existing:{id:v.slice(9)}}:
    v==='new'?{new:{name:selected?.new?.name||''}}:{[v]:{}};
  mfError='';render();
}
function undoMF(id) {
  const batch=(state.moneyForward??[]).find(b=>b.id===id);
  if(!batch)return;
  confirmDialog('取り込みを取り消しますか？','取り込みで追加した記録のうち、その後に編集されたものや関連付けが変わったものは残します。','取り消す',async()=>{
    let res;await changed(s=>{res=extras.undoMoneyForward(s,id,{now:now()});});
    const count=v=>Array.isArray(v)?v.length:Number(v)||0;
    mfResult='取り消しました。削除 '+count(res?.removed)+'件、後編集などで保持 '+count(res?.retained)+'件。';
    shutDialog({keepFocus:true});render();
  },{danger:true});
}
const pages={
  home:homePage,records:recordsPage,detail:pageDetail,entry:entryPage,receipt:entryPage,check:checkPage,import:importPage,
  review:reviewPage,history:historyPage,settings:settingsPage,accounts:accountsPage,categories:categoriesPage,budget:budgetPage,
  backup:backupPage,photos:photosPage,theme:themePage,'reconciliation-settings':reconciliationSettingsPage,usage:usagePage,info:infoPage,schedules:schedulesPage,rules:rulesPage,
  payroll:()=>payrollPage(state),migration:moneyForwardPage,'schedule-detail':scheduleDetailPage,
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
    main.dataset.tab=subToTab[route.page]||route.page;main.dataset.page=route.page;
    main.innerHTML=(pages[route.page]??homePage)();
    if(route.page==='payroll') bindPayroll(main,{
      commit:mutator=>changed(mutator),
      onDirty:dirty=>{formDirty=Boolean(dirty);},
      onCancel:()=>requestLeave(()=>openEditor('income')),
      onSaved:id=>{
        formDirty=false;clearPayroll();highlight=id;filter=freshFilter();showFilters=false;limit=60;
        const revision=state.revision;feedback('給与を登録しました。',async()=>{
          await changed(s=>transitionRemoved(s,id),revision);
          feedback('登録を元に戻しました。');render();
        },{kind:'income',payroll:true});setRoute('records');
      },
    });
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
  if (page!=='payroll'&&route.page==='payroll') clearPayroll();
  if(page!=='migration'&&route.page==='migration'){mf=null;mfError='';mfResult='';}
  if (page!=='receipt') releaseReceiptLock();
  else holdReceiptLock();
  route={page,id};
  if (page==='backup') refreshPrevious();
  if (page!=='import') {chosenCSV=null;importDraft={provider:'rakuten',accountId:''};}
  render(true);
  if(page==='schedules'&&!working)void generateDue('automatic');
}
function editorRoute() {return route.page==='entry'||route.page==='receipt';}
function requestLeave(effect) {
  if ((!editorRoute()&&!['budget','payroll','migration'].includes(route.page))||!formDirty) {
    editor=null;formDirty=false;effect();return;
  }
  confirmDialog('入力を破棄しますか？',
    editor?.receipt&&editor.draftId?'保存済みの下書きと写真は残ります。この後に入力した未保存の内容は破棄されます。':'保存していない変更は残りません。',
    '保存せずに戻る',()=>{formDirty=false;editor=null;shutDialog({keepFocus:true});effect();},{danger:true,cancel:'入力に戻る'});
}
function paintToast() {
  const show=Boolean(transient)&&!(route.page==='records'&&continuation)&&!['entry','receipt','backup','import','payroll','migration'].includes(route.page)&&route.page!=='detail';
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
    if (force) {prepared=null;prepRevision=null;editor=null;mf=null;clearPayroll();formDirty=false;releaseReceiptLock();route={page:'home'};}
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
    createdAt:old?.createdAt||now(),updatedAt:now(),ruleOptOut:editor.categoryExplicit&&!data.categoryId,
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
    if(!next.categoryId&&!editor.categoryExplicit)next.categoryId=extras.suggestCategory(state,{kind:next.kind,payee:next.payee,items:data.splits})||null;
    if(editor.receipt&&!next.categoryId)throw Error('レシート全体のカテゴリを選んでください。');
    if(editor.receipt&&data.splits?.length){
      const cvOld=currentDraft()?.confirmedValue??{};
      const items=data.splits.map((x,i)=>{
        const prior=(cvOld.items??[]).find(v=>v.id===x.id)||{};
        const categoryId=x.categoryId||(!x.categoryExplicit?extras.suggestItemCategory(state,x.note,'expense'):null)||next.categoryId||null;
        const v={...prior,id:x.id||ledger.newId(),name:x.note||'品目'+(i+1),amountYen:parseYen(x.amount,{zero:true,signed:true}),categoryId};
        if(x.taxRate!==''&&x.taxRate!=null&&Number(x.taxRate)>0)v.taxRatePercent=Number(x.taxRate);else delete v.taxRatePercent;
        return v;
      });
      const adjustments=(data.adjustments??[]).map((x,i)=>{
        const prior=(cvOld.adjustments??[]).find(v=>v.id===x.id)||{};
        const v={...prior,id:x.id||ledger.newId(),label:x.label||'調整'+(i+1),amountYen:parseYen(x.amount,{signed:true})};
        if(x.targetItemId)v.targetItemId=x.targetItemId;else delete v.targetItemId;
        return v;
      });
      const taxes=(data.taxes??[]).map(x=>({ratePercent:parseYen(x.rate),taxableAmountYen:parseYen(x.base,{zero:true}),taxAmountYen:parseYen(x.amount,{zero:true})}));
      const cv={...cvOld,merchant:next.payee,purchasedDate:next.date,totalAmountYen:next.amount,categoryId:next.categoryId,accountId:next.accountId,items,adjustments,taxes};
      if(data.taxAmount!==''&&data.taxAmount!=null)cv.taxAmountYen=parseYen(data.taxAmount,{zero:true});else delete cv.taxAmountYen;
      const allocations=extras.allocateReceipt(cv);
      if(!Array.isArray(allocations)||allocations.reduce((n,x)=>n+x.amountYen,0)!==next.amount)throw Error('品目、税、調整の合計が登録金額と一致していません。');
      next.splits=allocations.map(x=>{
        const prior=old?.splits?.find(v=>v.categoryId===x.categoryId);
        return {...prior,id:prior?.id||ledger.newId(),amount:Math.abs(x.amountYen),signedAmount:-x.amountYen,categoryId:x.categoryId,note:prior?.note||''};
      });
      editor.confirmedValue=cv;
    }else{
      if(editor.receipt&&((data.adjustments??[]).length||(data.taxes??[]).length||data.taxAmount!==''))throw Error('税額や値引きを記録するには品目を入力してください。');
      const polarity=Math.sign(next.signedAmount??-1)||-1;
      next.splits=(data.splits??[]).map(x=>{
        const prior=old?.splits?.find(v=>v.id===x.id)||{};
        const categoryId=x.categoryId||(!x.categoryExplicit?extras.suggestItemCategory(state,x.note,'expense'):null)||next.categoryId||null;
        if(!categoryId)throw Error('品目のカテゴリを選んでください。');
        const n=parseYen(x.amount,{zero:true,signed:true});
        return {...prior,id:x.id||ledger.newId(),amount:Math.abs(n),signedAmount:n*polarity,categoryId,note:x.note};
      });
      if(editor.receipt){
        const oldValue=currentDraft()?.confirmedValue??{};
        editor.confirmedValue={...oldValue,merchant:next.payee,purchasedDate:next.date,totalAmountYen:next.amount,categoryId:next.categoryId,accountId:next.accountId,items:[],adjustments:[],taxes:[]};
        delete editor.confirmedValue.taxAmountYen;
      }
    }
  }else if(next.kind==='income'&&!next.categoryId&&!editor.categoryExplicit){
    next.categoryId=extras.suggestCategory(state,{kind:next.kind,payee:next.payee})||null;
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
function dayAfter(date){const d=new Date(date+'T12:00:00Z');d.setUTCDate(d.getUTCDate()+1);return d.toISOString().slice(0,10);}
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
      const old=s.transactions[i];
      s.transactions[i]=t;
      const r=s.receiptDrafts.find(d=>d.id===old.receiptId||d.transactionId===old.id);
      const receiptBefore=r?structuredClone(r):null;
      if(r?.confirmedValue){
        r.confirmedValue=editing.confirmedValue??{...r.confirmedValue,merchant:t.payee,purchasedDate:t.date,totalAmountYen:t.amount,categoryId:t.categoryId,accountId:t.accountId};
        r.updatedAt=now();
      }
      extras.recordTransactionEdit(s,old,t,{now:now(),receiptBefore,receiptAfter:r});
      for(const m of s.matches) if(m.transactionId===t.id) {
        const old=state.transactions.find(x=>x.id===t.id);
        if(old.amount!==t.amount||old.accountId!==t.accountId||old.date!==t.date||(m.manual!==true&&old.payee!==t.payee)) {
          delete m.transactionId;
          delete m.manual;
          delete m.decision;
          delete m.decisionKind;
          delete m.manualAction;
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
      const r=s.receiptDrafts.find(d=>d.id===editing.draftId);
      if(r&&editing.confirmedValue) r.confirmedValue=editing.confirmedValue;
    } else s.transactions.push(t);
    if (editing.statementId) statements.resolveMatch(s,editing.statementId,'register',t.id);
    if (editing.fields.repeat&&!editing.editId&&['expense','income'].includes(t.kind)) {
      if (!t.categoryId) throw Error('くり返しにはカテゴリを選んでください。');
      scheduleId=ledger.newId();
      s.schedules.push({id:scheduleId,webSchedule:true,frequency:editing.fields.repeat,payee:t.payee,name:t.payee||kindLabel(t.kind),kind:t.kind,amount:t.amount,date:t.date,startDate:t.date,accountId:t.accountId,categoryId:t.categoryId,postsTransaction:true,nextDate:extras.scheduleNextDate(t.date,editing.fields.repeat,dayAfter(t.date)),createdAt:now()});
      extras.recordScheduleChange(s,s.schedules.find(x=>x.id===scheduleId),'create',{now:now()});
      (s.recurringHistory??=[]).push({scheduleId,date:t.date,importedId:'kakeimatch:schedule:'+scheduleId+':'+t.date,transactionId:t.id,processedAt:now()});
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
async function localReceiptImage(file){return ledger.validateReceiptImage(await convertHeicForReceipt(file));}
async function storePhoto(file) {
  if (!file||!editor?.receipt) return;
  readEditor();
  const validated=await localReceiptImage(file);
  const id=editor.draftId||ledger.newId();
  const values=structuredClone(editor.fields);
  await changed(s=>{
    const d=s.receiptDrafts.find(r=>r.id===id);
    if (d) {
      if (!['pending','failed'].includes(d.status)||d.transactionId) throw Error('登録済みのレシート写真は変更できません。');
      d.image=validated;d.imageName=validated.type==='image/jpeg'&&/\.hei[cf]$/i.test(file.name||'')?file.name.replace(/\.hei[cf]$/i,'.jpg'):file.name;d.updatedAt=now();d.draftUpdatedAt=now();d.fields=values;d.imageRetention='retained';
      if(d.nativeImageId)d.nativeImageRemoved=false;
    } else s.receiptDrafts.push({id,status:'pending',image:validated,imageName:validated.type==='image/jpeg'&&/\.hei[cf]$/i.test(file.name||'')?file.name.replace(/\.hei[cf]$/i,'.jpg'):file.name,createdAt:now(),updatedAt:now(),draftUpdatedAt:now(),fields:values});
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
      await refreshPrevious();render();await generateDue('automatic',{explicit:true});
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
    shutDialog({keepFocus:true});await refreshPrevious();render();await generateDue('automatic',{explicit:true});
  });
}
function switchOlderDialog(index) {
  const target=olderBackups[index];
  if(!target||!store?.swapOlder||backupBusy)return;
  const current=snapshotCounts(state),incoming=snapshotCounts(target),revision=state.revision;
  confirmDialog('過去の家計簿に切り替えますか？','今：最後 '+current.latest+'、取引 '+current.records+' 件。切替先：最後 '+incoming.latest+'、取引 '+incoming.records+' 件。現在と他の世代も端末内に残ります。','切り替える',async()=>{
    state=await store.swapOlder(index,{expectedRevision:revision});
    tabChanges?.postMessage({type:'changed',revision:state.revision});
    prepared=null;prepRevision=null;filter=freshFilter();highlight='';backupFailure='';backupNote='過去の家計簿に切り替えました。';
    shutDialog({keepFocus:true});await refreshPrevious();render();await generateDue('automatic',{explicit:true});
  });
}
function askCloseAccount(a) {
  if(!a||a.closed)return;
  const balance=ledger.accountBalance(state,a.id,today());
  if(!balance){closeAccount(a);return;}
  showDialog('残高が '+accountAmount(a,balance)+' あります','<p class="sheet-body">過去の記録は残ります。差額は残高の調整として残し、収支の合計には入りません。</p><p class="form-error" data-modal-error role="alert"></p><div class="sheet-main">'+
    button('残高を0円にして終える','close-account',{id:a.id,className:'btn danger'})+
    button('残高を合わせ直す','adjust-balance',{id:a.id,className:'btn'})+button('やめる','close-dialog')+'</div>');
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
  showDialog('残高を調整','<p class="small">'+e(a.name)+'の表示残高：'+accountAmount(a,ledger.accountBalance(state,id))+'。収入・支出の合計には入りません。</p><form id="adjust-form" data-id="'+e(id)+'">'+
    field('調整後','adjust-amount',input('adjust-amount','調整後の残高',String(a.type==='credit_card'?-ledger.accountBalance(state,id):ledger.accountBalance(state,id)),'inputmode="text" maxlength="12" required autofocus'))+
    field('メモ','adjust-note',input('adjust-note','メモ','','maxlength="200" placeholder="任意"'))+
    '<p class="form-error" data-modal-error role="alert"></p><button type="submit" class="btn primary">残高を調整する</button></form>');
}
const actionHandlers={
  go:(id)=>{requestLeave(()=>{if(id==='records'){filter=freshFilter();showFilters=false;limit=60;}setRoute(id);});},
  'open-add':()=>{if(editorRoute()||['budget','payroll','migration'].includes(route.page))requestLeave(()=>{setRoute('home');addDialog()});else addDialog();},
  'close-dialog':()=>shutDialog(),
  confirm:()=>{const fn=confirmOperation;if(fn)operation(fn,'[data-modal-error]');},
  'month-prev':()=>{const newMonth=shiftMonth(month,-1);if(ledger.validMonth(newMonth)){month=newMonth;expanded.clear();categoryLimit=10;render();}},
  'month-next':()=>{const newMonth=shiftMonth(month,1);if(ledger.validMonth(newMonth)){month=newMonth;expanded.clear();categoryLimit=10;render();}},
  'month-reset':()=>{month=originalMonth();expanded.clear();render();},
  'income-toggle':()=>{const k='income-block';expanded.has(k)?expanded.delete(k):expanded.add(k);render();document.querySelector('[data-action=income-toggle]')?.focus({preventScroll:true});},
  'expand-category':(id)=>{const open=expanded.has(id);for(const key of expanded)if(key.includes('|'))expanded.delete(key);if(!open)expanded.add(id);categoryLimit=10;render();[...main.querySelectorAll('[data-action=expand-category]')].find(x=>x.dataset.id===id)?.focus({preventScroll:true});},
  'category-more':()=>{categoryLimit+=10;render();},
  'category-records':(id)=>{const [kind,categoryId]=id.split('|');filter={...freshFilter(),month,kind,categoryId};showFilters=true;setRoute('records');},
  'month-records':()=>{filter={...freshFilter(),month};showFilters=true;setRoute('records');},
  record:(id)=>{recordReturn=route.page==='home'?'home':'records';setRoute('detail',id);},
  'leave-record':()=>setRoute(recordReturn),
  'toggle-filters':()=>{showFilters=!showFilters;render();},
  'clear-filter':()=>{filter=freshFilter();render();},
  'more-records':()=>{limit+=60;render();},
  'clear-feedback':()=>{feedback('');highlight='';render();},
  undo:()=>{const fn=undoAction;if(fn)operation(fn);},
  'continue-entry':()=>{const next=continuation;if(next){feedback('');if(next.payroll){setRoute('payroll');return;}openEditor(next.kind,{accountId:next.accountId,categoryId:next.categoryId},{receipt:next.receipt});}},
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
    const draft=state.receiptDrafts.find(d=>d.id===t.receiptId||d.transactionId===t.id);
    const hasNativeItems=Boolean(t.kind==='expense'&&draft?.confirmedValue?.items?.length);
    openEditor(t.kind,t,{editId:id,returnTo:'detail',receipt:hasNativeItems,draftId:hasNativeItems?draft.id:''});
  },
  'leave-editor':()=>{
    const from=editor?.returnTo||'records';const id=editor?.editId||'';
    requestLeave(()=>setRoute(from,id));
  },
  'delete-record':deleteRecord,
  'date-today':()=>{const f=$('#date');if(f){f.value=today();formDirty=true;}},
  'date-yesterday':()=>{const f=$('#date');if(f){f.value=dateBackOne(today());formDirty=true;}},
  'add-split':()=>{readEditor();editor.fields.splits.push({id:ledger.newId(),amount:'',categoryId:'',note:'',taxRate:'',categoryExplicit:false});formDirty=true;render();},
  'add-tax-split':()=>{readEditor();editor.fields.splits.push({id:ledger.newId(),amount:'',categoryId:editor.fields.categoryId||'',note:'税額'});formDirty=true;render();},
  'add-discount-split':()=>{readEditor();editor.fields.splits.push({id:ledger.newId(),amount:'-',categoryId:editor.fields.categoryId||'',note:'値引き'});formDirty=true;render();},
  'add-adjustment':()=>{readEditor();editor.fields.adjustments.push({id:ledger.newId(),amount:'-',label:'値引き',targetItemId:''});formDirty=true;render();},
  'remove-adjustment':id=>{readEditor();editor.fields.adjustments.splice(+id,1);formDirty=true;render();},
  'add-tax':()=>{readEditor();editor.fields.taxes.push({rate:'10',base:'',amount:''});formDirty=true;render();},
  'remove-tax':id=>{readEditor();editor.fields.taxes.splice(+id,1);formDirty=true;render();},
  'remove-split':(id)=>{readEditor();if(Number.isInteger(+id)&&+id>=0)editor.fields.splits.splice(+id,1);formDirty=true;render();},
  'new-account-inline':()=>{readEditor();accountDialog('',true);},
  'new-card-inline':()=>accountDialog('','card'),
  'new-account':()=>accountDialog(),
  'manage-account':accountDialog,
  'adjust-balance':adjustmentDialog,
  'ask-close-account':(id)=>askCloseAccount(state.accounts.find(x=>x.id===id)),
  'reopen-account':(id)=>operation(async()=>{
    await changed(s=>{const a=s.accounts.find(a=>a.id===id&&a.closed);if(!a)throw Error('利用終了の支払元がありません。');if(s.accounts.some(b=>b.id!==id&&!b.closed&&b.name===a.name))throw Error('同じ名前の利用中の支払元があります。');a.closed=false;delete a.closedAt;a.updatedAt=now();});
    shutDialog({keepFocus:true});feedback('支払元の利用を再開しました。');render();
  },'[data-modal-error]'),
  'close-account':(id)=>closeAccount(state.accounts.find(x=>x.id===id)),
  'new-category':()=>categoryDialog(),
  'manage-category':categoryDialog,
  'toggle-category-visibility':(id)=>operation(async()=>{
    await changed(s=>{const c=s.categories.find(x=>x.id===id);if(!c)throw Error('カテゴリが見つかりません。');c.hidden=!c.hidden;c.updatedAt=now();});shutDialog({keepFocus:true});feedback('カテゴリの表示を変更しました。');render();
  },'[data-modal-error]'),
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
  'match-reject':id=>resolveReview('different',id),
  'match-ignore':()=>resolveReview('ignore'),
  'match-register':()=>{
    const s=state.statements.find(x=>x.id===route.id);
    if(s){openEditor('expense',{accountId:s.accountId||'',payee:s.payee||'',amount:s.amount,date:s.date},{returnTo:'check',statementId:s.id});const category=extras.suggestCategory(state,{payee:s.payee,kind:'expense'});const el=document.getElementById('categoryId'),n=document.getElementById('entry-rule-note');if(category&&el&&[...el.options].some(x=>x.value===category)){el.value=category;if(n)n.textContent='分類ルールの候補：'+categoryLabel(state,category);}}
  },
  'export-backup':()=>{if(!backupBusy)operation(exportFile);},
  'export-previous':()=>{if(!backupBusy)operation(()=>exportFile(true));},
  'export-older':(id)=>{if(!backupBusy&&/^\d+$/.test(id))operation(()=>exportFile(+id));},
  'cancel-backup':()=>{prepared=null;prepRevision=null;backupFailure='';render();reloadFromDisk().catch(()=>{});},
  'restore-backup':restoreDialog,
  'swap-backup':switchPreviousDialog,
  'swap-older':id=>switchOlderDialog(Number(id)),
  'edit-schedule':editSchedule,
  'new-schedule':()=>editSchedule(),
  'schedule-detail':id=>setRoute('schedule-detail',id),
  'schedule-catchup':id=>operation(()=>completeScheduleSave(id==='month'?'currentMonth':id==='today'?false:true),'[data-modal-error]'),
  'schedule-cancel-catchup':()=>{const draft=pendingSchedule;pendingSchedule=null;if(draft)editSchedule(draft.old?.id||'',draft.values);else shutDialog();},
  'undo-recurring':id=>confirmDialog('この起票を取り消しますか？','未編集で他の記録と関連していない生成分だけを削除します。編集済みのものは残り、削除した日も再起票しません。','取り消す',async()=>{
    let res;await changed(s=>{res=extras.undoRecurringGeneration(s,id,{now:now()});});shutDialog({keepFocus:true});
    feedback('取消：削除 '+(res?.removed??0)+'件、保持 '+(res?.retained??0)+'件。');render();
  },{danger:true}),
  'stop-schedule':id=>confirmDialog('自動登録を終了しますか？','すでに作成済みの記録と生成履歴は残ります。','利用を終了する',async()=>{
    await changed(s=>{const v=s.schedules.find(x=>x.id===id);if(!v)throw Error('定期登録がありません。');extras.recordScheduleChange(s,v,'delete',{now:now()});v.completed=true;v.postsTransaction=false;v.updatedAt=now();});shutDialog({keepFocus:true});feedback('定期登録を終了しました。');render();
  }),
  'recurring-past':id=>confirmDialog('過去分を記録しますか？',id==='month'?'当月の未処理日を記録し、以前の分は再起票しません。':'既に記録した日や削除済みの日は重ねません。','記録する',async()=>{
    shutDialog({keepFocus:true});await generateDue(id==='month'?'currentMonth':true,{explicit:true});
  }),
  'recurring-today':()=>operation(()=>generateDue(false,{explicit:true})),
  'new-rule':()=>ruleDialog(),
  'edit-rule':ruleDialog,
  'delete-rule':id=>confirmDialog('分類ルールを削除しますか？','学習履歴や取引は残り、このルールは適用しなくなります。','削除する',async()=>{
    await changed(s=>{const r=s.rules.find(x=>x.id===id);if(!r)throw Error('分類ルールがありません。');extras.saveCategoryRule(s,{...r,enabled:false,deleted:true});});shutDialog({keepFocus:true});render();
  },{danger:true}),
  'undo-rule':id=>operation(async()=>{
    await changed(s=>{const r=s.rules.find(x=>x.id===id);if(!r)throw Error('分類ルールがありません。');extras.saveCategoryRule(s,{...r,enabled:true,deleted:false});});shutDialog({keepFocus:true});render();
  },'[data-modal-error]'),
  'mf-reset':()=>{mf=null;mfError='';mfResult='';formDirty=false;render();},
  'mf-back':()=>{if(mf)mf.phase='mapping';mfError='';render();},
  'mf-more':()=>{mfLimit+=40;render();},
  'mf-undo':undoMF,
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
  if (event.target.closest?.('#entry-form,#budget-form,#mf-map-form,#mf-apply-form')) formDirty=true;
  const el=event.target;
  if(mf&&el.dataset.mfName){
    const group=el.dataset.mfName,entry=mfGroupList()[group]?.[Number(el.dataset.mfIndex)];
    if(entry)mf.mappings[group][entry[0]]={new:{name:el.value}};
  }
});
document.addEventListener('change',event=>{
  const target=event.target;
  if (target.id==='categoryId'&&editor) {editor.categoryExplicit=true;const n=document.getElementById('entry-rule-note');if(n)n.textContent='';}
  if(target.id==='payee'&&editor&&!editor.categoryExplicit){
    const cat=document.getElementById('categoryId');
    if(cat&&typeof extras.suggestCategory==='function'){
      const suggestion=extras.suggestCategory(state,{payee:target.value,kind:editor.kind});
      cat.value=suggestion&&[...cat.options].some(x=>x.value===suggestion)?suggestion:(editor.fallbackCategory||'');
      const n=document.getElementById('entry-rule-note');if(n)n.textContent=suggestion&&cat.value===suggestion?'分類ルールの候補：'+categoryLabel(state,cat.value):cat.value?'前回と同じ':'';
    }
  }
  if(target.dataset.split==='note'&&editor){
    const row=target.closest('[data-split-index]'),cat=row?.querySelector('[data-split=category]');
    if(cat&&!cat.value&&!cat.dataset.explicit){
      const suggestion=extras.suggestItemCategory(state,target.value,'expense');
      if(suggestion&&[...cat.options].some(x=>x.value===suggestion)){cat.value=suggestion;cat.title='分類ルールの候補';}
    }
  }
  if(target.dataset.split==='category')target.dataset.explicit='true';
  if(target.dataset.input==='mf-file'){operation(()=>readMoneyForwardFile(target.files?.[0]));return;}
  if(target.dataset.mfMap&&mf){chooseMFMap(target);return;}
  if(target.dataset.mfChoice&&mf){
    const v=target.value,id=target.dataset.mfChoice;
    if(v==='separate')mf.choices[id]={separate:{}};else if(v.startsWith('keep:'))mf.choices[id]={keep:{transactionId:v.slice(5)}};else delete mf.choices[id];
    render();return;
  }
  if(target.name==='remember-mappings'&&mf){mf.remember=target.checked;return;}
  if(target.id==='schedule-kind'){
    const form=target.closest('form'),v=scheduleFormValues(form);v.categoryId='';editSchedule(form.dataset.id,v);return;
  }
  if(target.dataset.input==='same-payment-source'){
    const value=target.checked;target.checked=!value;
    if(!working)operation(async()=>{await changed(s=>{s.settings={...s.settings,requireSamePaymentSourceForAutoMatch:value,requireSamePaymentSourceForAutoMatchDefaultMigrated:true};});feedback('照合設定を保存しました。');render();});
    return;
  }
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
    const id=form.dataset.id||ledger.newId(),name=String(v.get('a-name')||'').trim(),type=String(v.get('a-type')||''),provider=String(v.get('a-provider')||'');
    if(!name) throw Error('支払元の名前を入力してください。');
    await changed(s=>{
      const existing=s.accounts.find(a=>a.id===id);
      if (s.accounts.some(a=>a.id!==id&&a.name===name&&!a.closed)) throw Error('同じ名前の支払元があります。');
      if(existing){existing.name=name;existing.type=type;existing.statementProvider=type==='credit_card'&&provider?provider:null;existing.updatedAt=now();}
      else {
        const entered=parseYen(v.get('a-balance'),{zero:true,signed:true}),initialBalance=entered===0?0:type==='credit_card'?-entered:entered;
        s.accounts.push({id,name,type,initialBalance,statementProvider:type==='credit_card'&&provider?provider:null,closed:false,createdAt:now(),updatedAt:now()});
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
    const id=form.dataset.id,entered=parseYen(v.get('adjust-amount'),{signed:true,zero:true});
    await changed(s=>{
      if(!s.accounts.some(a=>a.id===id&&!a.closed))throw Error('この支払元は利用できません。');
      const balance=ledger.accountBalance(s,id,today());
      const target=entered===0?0:s.accounts.find(a=>a.id===id).type==='credit_card'?-entered:entered;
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
  else if(form.id==='schedule-form') {try{requestScheduleSave(form);}catch(err){showError(err,'[data-modal-error]');}}
  else if(form.id==='rule-form') operation(async()=>{
    const old=state.rules.find(r=>r.id===form.dataset.id),name=old?.normalizedName||String(v.get('rule-name')||'').trim();
    const categoryId=String(v.get('rule-category')||'');
    if(!name||!categoryId)throw Error('名前とカテゴリを選んでください。');
    await changed(s=>extras.saveCategoryRule(s,{targetType:old?.targetType||String(v.get('rule-target')||''),name,categoryId,enabled:v.has('rule-enabled'),deleted:false}));
    shutDialog({keepFocus:true});feedback('分類ルールを保存しました。');render();
  },'[data-modal-error]');
  else if(form.id==='mf-map-form') {
    mfError='';if(mf){mf.phase='preview';mfLimit=40;}render();
  }
  else if(form.id==='mf-apply-form') operation(async()=>{
    if(!mf)return;
    let result;
    const staged=mf;
    try {
      await changed(s=>{result=extras.applyMoneyForward(s,staged.parsed.transactions,staged.mappings,staged.choices,{today:today(),now:now(),rememberMappings:staged.remember});});
      mf=null;formDirty=false;mfError='';mfResult='取り込みました。'+(result?.rows?.filter(x=>x.status==='created').length??0)+'件を追加。';render();
    }catch(err){mfError=message(err);render();}
  },'#mf-error');
});
modal.addEventListener('cancel',event=>{event.preventDefault();if(!working)shutDialog();});
modal.addEventListener('close',()=>{const fn=dialogCloseHandler;dialogCloseHandler=null;fn?.();});
window.addEventListener('pagehide',()=>{clearPayroll();mf=null;if(route.page==='payroll'||route.page==='migration'){main.replaceChildren();formDirty=false;}});
window.addEventListener('pageshow',event=>{if(event.persisted&&state&&['payroll','migration'].includes(route.page)){render();}});
window.addEventListener('beforeunload',event=>{ if(formDirty){event.preventDefault();event.returnValue='';}});
tabChanges?.addEventListener('message',event=>{
  if (event.data?.type==='changed') reloadFromDisk().catch(()=>{});
});
document.addEventListener('visibilitychange',async()=>{
  if(document.visibilityState!=='visible'||!store||blockedStorage)return;
  if(refreshPending||!working)await reloadFromDisk().catch(()=>{});
  await checkPhotoExpiry();
  await generateDue('automatic');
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
    await generateDue('automatic');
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
