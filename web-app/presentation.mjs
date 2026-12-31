const iconPaths = {
  home:'M3 10.5 12 3l9 7.5M5 9.5v11h5v-6h4v6h5v-11',
  records:'M6 3h12a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2Zm2 5h8M8 12h8m-8 4h5',
  plus:'M12 5v14M5 12h14', check:'m5 12 4 4L19 6',
  inbox:'M4 5h16l2 10v5H2v-5L4 5Zm-2 10h6l2 2h4l2-2h6',
  settings:'M10 3h4l.7 2.4 2 .9 2.2-.9 2 3.4-1.7 1.8v2.8l1.7 1.8-2 3.4-2.2-.9-2 .9-.7 2.4h-4l-.7-2.4-2-.9-2.2.9-2-3.4 1.7-1.8v-2.8L3.1 8.8l2-3.4 2.2.9 2-.9L10 3Zm5 9a3 3 0 1 1-6 0 3 3 0 0 1 6 0Z',
  right:'m9 6 6 6-6 6', left:'m15 6-6 6 6 6', down:'m6 9 6 6 6-6',
  search:'M10.5 4a6.5 6.5 0 1 1 0 13 6.5 6.5 0 0 1 0-13ZM16 16l4 4',
  receipt:'M5 3h14v18l-3-2-4 2-4-2-3 2V3Zm4 5h6m-6 4h6m-6 4h3',
  card:'M4 5h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2Zm-2 5h20m-16 5h4',
  camera:'M4 7h4l2-3h4l2 3h4a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V9a2 2 0 0 1 2-2Zm12 6a4 4 0 1 1-8 0 4 4 0 0 1 8 0Z',
  image:'M4 4h16v16H4V4Zm0 12 5-5 4 4 3-3 4 4m-4-7h.01',
  edit:'m4 16 11-11 4 4L8 20H4v-4Zm9-9 4 4',
  income:'M12 4v16m-6-6 6 6 6-6',
  transfer:'M4 7h15m-4-4 4 4-4 4M20 17H5m4-4-4 4 4 4',
  close:'M6 6l12 12M18 6 6 18',
  warning:'M12 3 2.5 20h19L12 3Zm0 6v5m0 3h.01',
  wallet:'M4 6h15v13H4a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2Zm15 4h3v5h-3m-1-3h.01',
  tag:'M3 4h8l9 9-7 7-9-9L3 4Zm5 4h.01',
  upload:'M12 4v11M8 8l4-4 4 4M4 15v5h16v-5',
  download:'M12 3v12m-4-4 4 4 4-4M4 15v5h16v-5',
  retry:'M20 7v5h-5M4 17v-5h5m10.6.1A7.7 7.7 0 0 0 6.2 7.5m-1.8 4.4A7.7 7.7 0 0 0 17.8 16.5',
  info:'M12 3a9 9 0 1 1 0 18 9 9 0 0 1 0-18Zm0 8v5m0-8h.01',
  calendar:'M4 6h16v14H4V6Zm0 4h16M8 4v4m8-4v4',
  folder:'M3 6h6l2 2h10v11H3V6Z',
};
export function icon(name, size=22) {
  const path=iconPaths[name] || iconPaths.tag;
  return '<svg width="'+size+'" height="'+size+'" viewBox="0 0 24 24" aria-hidden="true" focusable="false" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="'+path+'"/></svg>';
}
const escaping={'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'};
export const e=(value='')=>String(value??'').replace(/[&<>"']/g,c=>escaping[c]);
export const yen=(v)=>'¥'+Intl.NumberFormat('ja-JP').format(Math.abs(Number(v)||0));
export const signed=(v)=>((Number(v)||0)<0?'−':(Number(v)||0)>0?'+':'')+yen(v);
export const kindLabel=(k)=>({expense:'支出',income:'収入',transfer:'振替',adjustment:'残高調整'})[k]||'記録';
export const providerLabel=(p)=>({rakuten:'楽天カード',rakuten_card:'楽天カード',smbc:'三井住友カード',smbc_card:'三井住友カード',paypay:'PayPayカード',paypay_card:'PayPayカード',aeon:'イオンカード',aeon_card:'イオンカード'})[p]||'カード';
export function amountLabel(t) {
  if (t.kind==='adjustment') return signed(t.delta??t.amount);
  if (t.signedAmount!==null&&t.signedAmount!==undefined) return signed(t.signedAmount);
  return (t.kind==='expense'?'−':t.kind==='income'?'+':'')+yen(t.amount);
}
export function dayLabel(date) {
  if (typeof date!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(date)) return '日付なし';
  const d=new Date(date+'T12:00:00Z');
  return Number.isFinite(+d)?new Intl.DateTimeFormat('ja-JP',{month:'numeric',day:'numeric',weekday:'short',timeZone:'UTC'}).format(d):'日付なし';
}
export function dateTimeLabel(timestamp) {
  const d=new Date(timestamp??NaN);
  return Number.isFinite(+d)?new Intl.DateTimeFormat('ja-JP',{dateStyle:'medium',timeStyle:'short',timeZone:'Asia/Tokyo'}).format(d):'なし';
}
export function monthLabel(month) {
  return month.slice(0,4)+'年'+Number(month.slice(5))+'月';
}
export function shiftMonth(month, offset) {
  const [y,m]=month.split('-').map(Number);
  const d=new Date(Date.UTC(y,m-1+offset,1));
  return d.toISOString().slice(0,7);
}
export function accountLabel(state,id) { return state.accounts.find(x=>x.id===id)?.name || '支払元なし'; }
export function categoryLabel(state,id) { return state.categories.find(x=>x.id===id)?.name || '未分類'; }
export function categoryTone(label='',fallback=0) {
  const rules=[/食|外食|カフェ/,/日用|生活|現金/,/交通|車/,/服|趣味|娯楽/,/光熱|水道|ガス|電気/,/通信|医療|保険/,/その他|未分類|振替/];
  const first=rules.findIndex(r=>r.test(label));
  return first>=0?first:Math.abs(Number(fallback)||0)%7;
}
export function normalizeSearch(value) { return String(value??'').normalize('NFKC').trim().toLocaleLowerCase('ja-JP'); }
export function filteredRecords(state, criteria) {
  const q=normalizeSearch(criteria.q);
  return state.transactions.filter(t=>
    (!criteria.kind||t.kind===criteria.kind) &&
    (!criteria.month||t.date?.startsWith(criteria.month)) &&
    (!criteria.accountId||t.accountId===criteria.accountId||t.toAccountId===criteria.accountId) &&
    (!criteria.categoryId||t.categoryId===criteria.categoryId||t.splits?.some(x=>x.categoryId===criteria.categoryId)) &&
    (!q||normalizeSearch([t.payee,t.note,t.date,t.amount,accountLabel(state,t.accountId),categoryLabel(state,t.categoryId),...(t.splits??[]).map(x=>x.note)].join(' ')).includes(q))
  ).sort((a,b)=>String(b.date).localeCompare(String(a.date)) || String(b.createdAt??'').localeCompare(String(a.createdAt??'')) || String(b.id).localeCompare(String(a.id)));
}
export function parseYen(value,{zero=false,signed=false}={}) {
  const raw=String(value??'').normalize('NFKC').trim();
  if (!(signed?/^-?\d+$/:/^\d+$/).test(raw)) throw Error('金額は円の整数で入力してください。');
  const n=Number(raw);
  if (!Number.isSafeInteger(n)||Math.abs(n)>99999999999||(!zero&&n===0)) throw Error('金額が入力できる範囲を超えています。');
  return n;
}

// Same signed category contribution as the monthly ledger; a discount can be negative.
export function categoryContribution(t,categoryId){
  const delta=t.signedAmount??(t.kind==='expense'?-t.amount:t.amount);
  if(!t.splits?.length)return (t.categoryId??null)===(categoryId??null)?Math.abs(delta):0;
  const sign=delta<0?-1:1;
  return t.splits.filter(x=>(x.categoryId??null)===(categoryId??null)).reduce((n,x)=>n+(x.signedAmount==null?x.amount:x.signedAmount*sign),0);
}

const categoryOrderTerms=[
  ['食費','食料','食品'],['外食','飲食店','カフェ'],['日用品','生活用品'],
  ['衣服','衣類','被服','美容'],['交通','電車','バス','ガソリン'],['医療','健康','病院','薬'],
  ['家電','デジタル','ガジェット'],['娯楽','趣味','レジャー'],['AI','ソフトウェア','アプリ'],
  ['通信','携帯','スマホ','インターネット'],['教育','学習','教材','資格'],['交際','プレゼント','贈答'],
  ['住居','家賃','住宅'],['光熱','水道','電気','ガス'],
];
export const categoryRank=name=>{const v=categoryOrderTerms.findIndex(words=>words.some(x=>String(name??'').includes(x)));return v<0?999:v;};
