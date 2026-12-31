import {makeTransaction,newId,todayISO,validDay,validId,yen} from './ledger.mjs';
const DAY=86400000, LIMIT=5000;
const check=(x,msg='定期登録の名前・金額・日付・支払元・カテゴリを確認してください。')=>{if(!x)throw Error(msg);};
const toDate=(y,m,d)=>String(y).padStart(4,'0')+'-'+String(m).padStart(2,'0')+'-'+String(d).padStart(2,'0');
const ms=d=>Date.parse(d+'T00:00:00Z');
const shift=(d,days)=>new Date(ms(d)+days*DAY).toISOString().slice(0,10);
const freqOK=f=>['weekly','monthly','yearly'].includes(f);
export const scheduleImportedId=(id,date)=>'kakeimatch:schedule:'+id+':'+date;
function maxDate(a,b){return a>b?a:b;}
function parseDay(s){return s.split('-').map(Number);}
function iso(value=new Date()) {
  const d=value instanceof Date?value:new Date(value);
  if(!Number.isFinite(+d))throw Error('定期登録の実行日時が不正です。');
  return d.toISOString();
}
export function scheduleNextDate(startDate,frequency,onOrAfter) {
  check(validDay(startDate)&&validDay(onOrAfter)&&freqOK(frequency));
  const target=maxDate(startDate,onOrAfter);
  const [y,m,d]=parseDay(startDate),[ty,tm]=parseDay(target);
  if(frequency==='weekly'){
    const diff=Math.round((ms(target)-ms(startDate))/DAY),candidate=shift(startDate,Math.ceil(diff/7)*7);
    return validDay(candidate)?candidate:null;
  }
  const ceiling=Math.min(ty+8,9999);
  if(frequency==='monthly'){
    for(let n=Math.max(y*12+m-1,ty*12+tm-1);n<=ceiling*12+11;n++){
      const value=toDate(Math.floor(n/12),n%12+1,d);
      if(validDay(value)&&value>=target)return value;
    }
  }else{
    for(let yy=Math.max(y,ty);yy<=ceiling;yy++){
      const value=toDate(yy,m,d);
      if(validDay(value)&&value>=target)return value;
    }
  }
  return null;
}
export function scheduleOccurrenceDates(startDate,frequency,from,through) {
  check(validDay(startDate)&&validDay(from)&&validDay(through)&&freqOK(frequency));
  if(from>through||startDate>through)return [];
  const dates=[];let next=scheduleNextDate(startDate,frequency,from);
  while(next&&next<=through){
    if(dates.length>=LIMIT)throw Error('定期登録が5,000日分を超えます。小さい期間に分けてください。');
    dates.push(next);
    if(next==='9999-12-31')break;
    const later=shift(next,1);if(!validDay(later))break;
    next=scheduleNextDate(startDate,frequency,later);
  }
  return dates;
}
function scheduleInput(state,schedule) {
  const name=String(schedule.name??schedule.payee??'').trim();
  const input={name,kind:schedule.kind,amountYen:yen(schedule.amount??schedule.amountYen,{negative:false,zero:false}),
    accountId:schedule.accountId,categoryId:schedule.categoryId,frequency:schedule.frequency,
    startDate:schedule.startDate??schedule.date,postsTransaction:schedule.postsTransaction===true,
    excludedFromSpending:schedule.kind==='expense'&&Boolean(schedule.excluded??schedule.excludedFromSpending)};
  check(validId(schedule.id)&&/^[A-Za-z0-9_-]{1,128}$/.test(schedule.id)&&name&&name.length<=200&&['expense','income'].includes(input.kind)&&
      validId(input.accountId)&&validId(input.categoryId)&&validDay(input.startDate)&&freqOK(input.frequency));
  check(state.accounts.some(a=>a.id===input.accountId&&!a.closed),'利用中の支払元を選んでください。');
  check(state.categories.some(c=>c.id===input.categoryId&&!c.hidden&&c.kind===input.kind),'種類に合う利用中のカテゴリを選んでください。');
  check(!state.schedules.some(s=>s.id!==schedule.id&&String(s.name??s.payee??'').trim()===name),'同じ名前の定期登録があります。確認してください。');
  return input;
}
const importedId=t=>t.importedId??t._native?.importedId;
function occurrenceState(s){
  const consumed=new Set((s.recurringHistory??[]).map(o=>scheduleImportedId(o.scheduleId,o.date)));
  for(const g of s.recurringGenerations??[])for(const x of g.occurrences??[])consumed.add(scheduleImportedId(g.scheduleId,x.date));
  for(const t of s.transactions){const id=importedId(t);if(id)consumed.add(id);}
  return consumed;
}
function optionsFrom(options) {
  const now=iso(options.now), actual=todayISO(0,new Date(now)), selected=options.today??actual;
  check(validDay(selected),'定期登録の対象日が不正です。');
  const today=selected<=actual?selected:actual;
  const chosen=options.scheduleIds??(options.scheduleId?[options.scheduleId]:null);
  check(chosen===null||(Array.isArray(chosen)&&chosen.every(validId)),'定期登録を選んでください。');
  const filter=chosen===null?null:new Set(chosen);
  return {now,today,filter,includePast:options.includePast??false};
}
function planOne(state,schedule,today,mode,consumed) {
  if(schedule.nextDate!=null)check(validDay(schedule.nextDate),'定期登録の次回日付を確認してください。');
  const input=scheduleInput(state,schedule);
  const next=scheduleNextDate(input.startDate,input.frequency,today);
  if(!input.postsTransaction)return {input,dates:[],next};
  // Automatic start/foreground posts from the persisted overdue date (native behavior).
  // An explicit new-schedule decision may elect today-only, this month, or full catch-up.
  const lower=mode===true||mode==='all'?input.startDate:mode==='currentMonth'?today.slice(0,7)+'-01':
    mode==='automatic'?(schedule.nextDate??next??today):today;
  const dates=scheduleOccurrenceDates(input.startDate,input.frequency,lower,today)
    .filter(date=>!consumed.has(scheduleImportedId(schedule.id,date)));
  return {input,dates,next};
}
export function previewRecurring(state,options={}) {
  const {today,filter,includePast}=optionsFrom(options), consumed=occurrenceState(state),out=[];
  for(const s of state.schedules){
    if(filter&&!filter.has(s.id)||s.completed||s.editable===false)continue;
    try{
      const p=planOne(state,s,today,includePast,consumed);
      out.push({scheduleId:s.id,dates:p.dates,totalAmountYen:(BigInt(p.input.amountYen)*BigInt(p.dates.length)).toString(),nextDate:p.next});
    }catch(e){out.push({scheduleId:s.id,dates:[],totalAmountYen:'0',blocked:e.message});}
  }
  return out;
}
export function recordScheduleChange(state,schedule,operation,{now}={}) {
  check(['create','update','delete'].includes(operation)&&validId(schedule.id));
  const timestamp=iso(now),input=operation==='delete'?null:scheduleInput(state,schedule);
  const audit={targetType:'schedule',operationId:newId(),operation,scheduleId:schedule.id,input,status:'applied',createdAt:timestamp,appliedAt:timestamp};
  (state.scheduleAudits??=[]).push(audit);return audit;
}
export function generateRecurring(state,options={}) {
  const {now,today,filter,includePast}=optionsFrom(options), consumed=occurrenceState(state);
  const created=[],blocked=[],generations=[];let changed=false;
  for(const s of state.schedules){
    if(filter&&!filter.has(s.id)||s.completed||s.editable===false)continue;
    try{
      const p=planOne(state,s,today,includePast,consumed);
      const staged=p.dates.map(date=>makeTransaction({
        id:newId(),kind:p.input.kind,accountId:p.input.accountId,categoryId:p.input.categoryId,date,amount:p.input.amountYen,payee:p.input.name,note:'',
        importedId:scheduleImportedId(s.id,date),scheduleId:s.id,createdAt:now,updatedAt:now,excluded:p.input.excludedFromSpending}));
      if(staged.length){
        state.transactions.push(...staged);
        const batch={id:newId(),scheduleId:s.id,input:p.input,occurrences:staged.map(tx=>({date:tx.date,transaction:structuredClone(tx),status:'created'})),createdAt:now};
        (state.recurringGenerations??=[]).push(batch);generations.push(batch);
        for(const tx of staged){
          (state.recurringHistory??=[]).push({scheduleId:s.id,date:tx.date,importedId:tx.importedId,processedAt:now});
          consumed.add(tx.importedId);created.push(tx);
        }
        changed=true;
      }
      if(s.nextDate!==p.next){s.nextDate=p.next;changed=true;}
    }catch(e){
      // failed schedule remains unchanged and the same dates can be retried.
      blocked.push({scheduleId:s.id,name:s.name??s.payee,reason:e.message});
    }
  }
  return {created,blocked,generations,changed};
}
const sameMoney=(x,y)=>{
  if(!x||!y)return false;
  const digest=t=>JSON.stringify({
    kind:t.kind,date:t.date,amount:t.amount,signedAmount:t.signedAmount??(t.kind==='expense'?-t.amount:t.amount),
    accountId:t.accountId,categoryId:t.categoryId??null,payee:t.payee??'',note:t.note??'',excluded:Boolean(t.excluded),
    importedId:importedId(t)??null,updatedAt:t.updatedAt??null,cleared:Boolean(t.cleared),reconciled:Boolean(t.reconciled),
    payeeId:t._native?.payeeId??null,categoryName:t._native?.categoryName??null,
    splits:t.splits??[]});
  return digest(x)===digest(y);
};
export {sameMoney as sameGeneratedTransaction};
export function linkedLedgerRecord(state,id) {
  return state.matches.some(m=>m.transactionId===id&&m.status==='matched')||
    state.receiptDrafts.some(r=>r.transactionId===id)||
    (state.payroll??[]).some(r=>r.actualTransactionId===id)||
    (state.editHistory??[]).some(h=>(h.after??[]).some(t=>t.id===id));
}
export function undoRecurringGeneration(state,generationId,{dates,now}={}) {
  const batch=(state.recurringGenerations??[]).find(x=>x.id===generationId);
  check(batch,'定期登録の生成履歴が見つかりません。');
  if(batch.undoneAt)return {removed:0,retained:0,alreadyUndone:true};
  const candidates=batch.occurrences.filter(o=>o.status==='created'), selected=dates?new Set(dates):null;
  if(selected)check(dates.length===selected.size&&dates.length&&dates.every(d=>candidates.some(x=>x.date===d)),'削除する生成日を確認してください。');
  const chosen=candidates.filter(o=>!selected||selected.has(o.date));
  if(selected)for(const o of chosen){
    const tx=state.transactions.find(t=>t.id===o.transaction.id);
    check(sameMoney(tx,o.transaction)&&!linkedLedgerRecord(state,o.transaction.id),'編集済みまたは関連する取引があるため、選択し直してください。');
  }
  let removed=0,retained=0;
  for(const o of chosen){
    const i=state.transactions.findIndex(t=>t.id===o.transaction.id);
    if(i<0){o.status='deleted';continue;}
    if(!sameMoney(state.transactions[i],o.transaction)||linkedLedgerRecord(state,o.transaction.id)){o.status='retained';retained++;continue;}
    state.transactions.splice(i,1);o.status='deleted';removed++;
  }
  if(!selected)batch.undoneAt=iso(now);
  // recurringHistory is deliberately not touched (deleting today's row must not post it again).
  return {removed,retained,alreadyUndone:false};
}
