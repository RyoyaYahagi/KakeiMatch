import {newId, todayISO} from '../lib/ledger.mjs';
import {
  deductionFields, payrollTotals, payTypes, payrollAccounts, payrollCategories, savePayroll,
} from '../lib/payroll.mjs';
import {e,yen} from '../presentation.mjs';

export const payrollPhotoAccept='image/jpeg,image/png,image/webp,image/heic,image/heif,.heic,.heif';
export const heicAlternative='HEIC／HEIFをこのブラウザーで開けない場合は、端末でJPEG・PNGに変換してから選んでください。iPhoneで今後の撮影をJPEGにするには、設定 → カメラ → フォーマット → 互換性優先を選べます。';
const photoLimit=20*1024*1024;
const maskLimit=64;
let draft=null;
let ledger=null;

// HEIF is a container family, not a guarantee that a decoder exists on this device.
export async function selectedPhotoType(file) {
  if(!(file instanceof Blob)||file.size<12||file.size>photoLimit)throw Error('写真は20 MB以下で選んでください。');
  const b=new Uint8Array(await file.slice(0,256).arrayBuffer());
  const ascii=(from,to)=>String.fromCharCode(...b.subarray(from,to));
  if(b[0]===0xff&&b[1]===0xd8&&b[2]===0xff)return 'image/jpeg';
  if([137,80,78,71,13,10,26,10].every((x,i)=>b[i]===x))return 'image/png';
  if(ascii(0,4)==='RIFF'&&ascii(8,12)==='WEBP')return 'image/webp';
  if(ascii(4,8)==='ftyp') {
    const size=new DataView(b.buffer).getUint32(0);
    const heif=new Set(['heic','heix','hevc','hevx','heim','heis','hevm','hevs','mif1','msf1']);
    const other=new Set(['avif','avis','jpeg','j2ki','j2is','vvi1','vvis']);
    const brands=[ascii(8,12)];
    for(let i=16;i+4<=Math.min(size,b.length);i+=4)brands.push(ascii(i,i+4));
    if(size>=16&&!brands.some(x=>other.has(x))&&brands.some(x=>heif.has(x)))return 'image/heic';
  }
  throw Error('JPEG・PNG・WebP、またはこの端末で開けるHEIC／HEIFを選んでください。'+heicAlternative);
}
function releaseCanvas(canvas) {
  if(canvas){canvas.width=0;canvas.height=0;}
}
async function canvasFromPhoto(file,type) {
  const source=file.type===type?file:file.slice(0,file.size,type);
  let bitmap, img, url;
  try {
    if(typeof globalThis.createImageBitmap==='function') {
      try {bitmap=await globalThis.createImageBitmap(source,{imageOrientation:'from-image'});}catch{/* Some platforms only support Image decoding. */}
    }
    if(!bitmap) {
      url=URL.createObjectURL(source);
      img=new Image();
      await new Promise((resolve,reject)=>{
        img.onload=resolve;
        img.onerror=reject;
        img.src=url;
      });
    }
    const w=bitmap?.width??img?.naturalWidth;
    const h=bitmap?.height??img?.naturalHeight;
    if(!Number.isInteger(w)||!Number.isInteger(h)||w<=0||h<=0||w*h>80_000_000)
      throw Error('画像サイズを確認してください。');
    const scale=Math.min(1,1800/Math.max(w,h));
    const canvas=document.createElement('canvas');
    canvas.width=Math.max(1,Math.round(w*scale));canvas.height=Math.max(1,Math.round(h*scale));
    const ctx=canvas.getContext('2d',{alpha:false});
    if(!ctx)throw Error('画像を表示できません。');
    ctx.fillStyle='#fff';ctx.fillRect(0,0,canvas.width,canvas.height);
    ctx.drawImage(bitmap??img,0,0,canvas.width,canvas.height);
    return canvas;
  } catch {
    throw Error(type==='image/heic'?heicAlternative:'写真を開けませんでした。JPEG・PNG・WebPの写真を選び直してください。');
  } finally {
    bitmap?.close();
    if(img){img.onload=null;img.onerror=null;img.removeAttribute('src');}
    if(url)URL.revokeObjectURL(url);
  }
}
// Receipt may persist JPEG, never HEIC bytes. Payroll does not use this export.
export async function convertHeicForReceipt(file) {
  // Non-HEIC handling (including size/headers) stays in the existing receipt path.
  const name=String(file?.name??'');
  if(!/image\/hei[cf]/i.test(file?.type??'')&&!/\.hei[cf]$/i.test(name))return file;
  const type=await selectedPhotoType(file);
  if(type!=='image/heic')throw Error('HEIC／HEIFの画像形式を確認できません。'+heicAlternative);
  const c=await canvasFromPhoto(file,type);
  try {
    const normalized=await new Promise(resolve=>c.toBlob(resolve,'image/jpeg',.92));
    if(!normalized||normalized.type!=='image/jpeg')throw Error(heicAlternative);
    return normalized;
  } finally {releaseCanvas(c);}
}

// Minimum nontrivial drag, clipped to the photo and rounded outward when burned in.
export function payrollMaskRectangle(a,b) {
  const clamp=x=>Math.max(0,Math.min(1,Number(x)));
  const x1=clamp(a?.x),y1=clamp(a?.y),x2=clamp(b?.x),y2=clamp(b?.y);
  if(![x1,y1,x2,y2].every(Number.isFinite)||Math.abs(x2-x1)<.002||Math.abs(y2-y1)<.002)return null;
  return {x1:Math.min(x1,x2),x2:Math.max(x1,x2),y1:Math.min(y1,y2),y2:Math.max(y1,y2)};
}
function burn(canvas,photo,rectangles) {
  if(canvas.width!==photo.width)canvas.width=photo.width;
  if(canvas.height!==photo.height)canvas.height=photo.height;
  const ctx=canvas.getContext('2d',{alpha:false});
  if(!ctx)throw Error('黒塗りの写真を表示できませんでした。');
  ctx.drawImage(photo,0,0);
  ctx.fillStyle='#000';
  for(const box of rectangles) {
    const x=Math.floor(box.x1*canvas.width),y=Math.floor(box.y1*canvas.height);
    ctx.fillRect(x,y,Math.ceil(box.x2*canvas.width)-x,Math.ceil(box.y2*canvas.height)-y);
  }
}
function discardPictures(d) {
  if(!d)return;
  releaseCanvas(d.raw); releaseCanvas(d.masked); releaseCanvas(d.drawn);
  d.raw=null;d.masked=null;d.drawn=null;d.masks=[];d.maskReviewed=false;d.maskCount=0;
}
export function clearPayroll() {
  discardPictures(draft);
  draft=null;ledger=null;
}
function checkout(state) {
  if(draft&&draft.householdId!==state.householdId)clearPayroll();
  ledger=state;
  if(!draft) {
    const accounts=payrollAccounts(state);
    draft={householdId:state.householdId,id:newId(),stage:'pick',details:false,busy:false,
      fields:{employerName:'',paymentDate:todayISO(),netPay:'',grossPay:'',payType:'salary',payPeriod:'',deductions:{},allowances:[],
        accountId:accounts.length===1?accounts[0].id:'',categoryId:payrollCategories(state).find(c=>c.name==='給与')?.id??'',reviewed:false},
      raw:null,masked:null,masks:[],maskReviewed:false,maskCount:0,addBank:false,bankName:'',balance:'0',error:'',errorScope:'general',duplicate:false};
  }
  return draft;
}
const btn=(label,action,{cls='btn',falseFlag=false}={})=>
  '<button type="button" class="'+cls+'" data-payroll-action="'+action+'"'+(falseFlag?' disabled':'')+'>'+e(label)+'</button>';
const fill=(id,label,value,extras='')=>'<input id="payroll-'+id+'" data-payroll-field="'+id+'" value="'+e(value??'')+'" autocomplete="off" '+extras+' aria-label="'+e(label)+'">';
const select=(id,label,value,options,placeholder='')=>
  '<select id="payroll-'+id+'" data-payroll-field="'+id+'" aria-label="'+e(label)+'">'+
  (placeholder?'<option value="">'+e(placeholder)+'</option>':'')+
  options.map(([key,name])=>'<option value="'+e(key)+'"'+(value===key?' selected':'')+'>'+e(name)+'</option>').join('')+'</select>';
const row=(id,label,value)=>'<div class="field"><label for="payroll-'+id+'">'+e(label)+'</label><div class="entry-value">'+value+'</div></div>';
const amount=(id,label,value,placeholder='任意')=>row(id,label,fill(id,label,value,'inputmode="numeric" maxlength="22" placeholder="'+placeholder+'"'));
const formatValue=n=>!Number.isSafeInteger(n)?'未記載':n<0?'¥-'+yen(-n).slice(1):yen(n);
function feePreview(fields) {
  const parse=v=>{
    const clean=String(v??'').trim().normalize('NFKC');
    if(!/^(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)$/.test(clean))return undefined;
    const n=Number(clean.replaceAll(',',''));
    return Number.isSafeInteger(n)?n:undefined;
  };
  const grossPayYen=parse(fields.grossPay),netPayYen=parse(fields.netPay);
  const deductions=Object.fromEntries(deductionFields.map(([k])=>[k,parse(fields.deductions[k])]));
  const totals=payrollTotals({grossPayYen,netPayYen,deductions,allowances:fields.allowances.map(a=>({amountYen:parse(a.amount)}))});
  return {...totals,hasNet:netPayYen!=null};
}
function totalsMarkup(fields) {
  try {
    const t=feePreview(fields);
    const seg=[];
    if(t.componentAllowance!=null)seg.push('入力した支給項目の計 '+formatValue(t.componentAllowance));
    if(t.componentDeduction!=null)seg.push('入力した控除項目の計 '+formatValue(t.componentDeduction));
    if(t.calculatedNet!=null)seg.push('総支給額 − 控除合計 ＝ '+formatValue(t.calculatedNet));
    const warn=t.unequalNet?'総支給額・控除合計・手取りが一致しません。':t.excessDeduction?'入力した控除が控除合計を超えています。':t.excessAllowance?'入力した支給項目が総支給額を超えています。':'';
    return (seg.length?'<p>'+e(seg.join('／'))+'</p>':'')+
      (warn?'<p class="danger"><strong>'+e(warn)+'</strong></p>':
        t.calculatedNet!=null&&t.hasNet?'<p>入力した手取りと一致しています。</p>':'');
  } catch {return '<p class="danger">内訳の金額を安全に計算できません。</p>';}
}
function maskedStage(d) {
  const count=d.masks.length;
  return '<section class="payroll-photo-section" aria-label="給与明細の黒塗り">'+
    '<p class="small">写真の隠す所を指またはマウスで囲んでください。</p>'+
    '<canvas data-payroll-picture class="payroll-picture masking" role="img" aria-label="給与明細の写真。隠す範囲をドラッグできます"></canvas>'+
    '<details class="payroll-mask-alternative"><summary>位置を数字で指定する</summary>'+
    '<div class="payroll-mask-coords">'+[['left','左'],['top','上'],['right','右'],['bottom','下']].map(([k,v])=>
      '<label>'+v+'（%）<input class="input-box" aria-label="'+v+'の位置（パーセント）" data-payroll-coord="'+k+'" type="number" min="0" max="100" step="0.1" inputmode="decimal"></label>').join('')+
    '</div>'+btn('指定した範囲を隠す','add-coordinates',{cls:'btn small'})+'</details>'+
    '<p class="small" data-payroll-mask-count aria-live="polite">'+e(count?count+'か所を隠しています。':'まだ隠していません。')+'</p>'+
    '<div class="button-row">'+btn('1つ戻す','undo-mask',{falseFlag:!count})+btn('すべて消す','clear-masks',{falseFlag:!count})+'</div>'+
    '<label class="check-line"><input type="checkbox" data-payroll-field="maskReviewed"'+(d.maskReviewed?' checked':'')+
    '>氏名・口座番号など、不要な個人情報を隠しました。写真は送信しません。</label>'+
    '<div class="button-row">'+btn('黒塗りした写真を見ながら入力','apply-mask',{cls:'btn primary',falseFlag:!count||!d.maskReviewed})+
      btn('写真を選び直す','pick-again')+btn('写真を破棄して手で入力','manual',{cls:'btn text'})+'</div></section>';
}
function errorLine(d,scope) {
  return '<p class="form-error" role="alert" data-payroll-error="'+scope+'">'+e(d.errorScope===scope?d.error:'')+'</p>';
}
function bankMarkup(d) {
  if(!d.addBank)return '';
  return '<form class="payroll-bank" data-payroll-bank novalidate>'+
    '<h2>銀行口座を追加</h2><p class="small">口座番号ではなく、見分け用の名前を入力してください。</p>'+
    row('bankName','入金先の名前',fill('bankName','入金先の名前',d.bankName,'maxlength="160"'))+
    row('balance','初期残高（円）',fill('balance','初期残高（円）',d.balance,'inputmode="text" maxlength="22"'))+
    errorLine(d,'bank')+'<div class="button-row"><button type="submit" class="btn primary">追加する</button>'+btn('閉じる','close-bank')+'</div></form>';
}
function financeFields(d) {
  const f=d.fields;
  const rows=f.allowances.map((a,i)=>
    '<div class="payroll-allowance">'+row('allowance-name-'+i,'支給項目 '+(i+1),fill('allowance-name-'+i,'支給項目 '+(i+1),a.name,'maxlength="120"'))+
    amount('allowance-amount-'+i,'支給額 '+(i+1)+'（円）',a.amount)+
    btn('支給項目 '+(i+1)+' を外す','remove-allowance-'+i,{cls:'btn text small'})+'</div>').join('');
  return '<details class="payroll-details" data-payroll-details'+(d.details?' open':'')+'><summary>内訳</summary>'+
    row('payType','種類',select('payType','給与の種類',f.payType,payTypes))+
    row('payPeriod','対象期間',fill('payPeriod','対象期間',f.payPeriod,'maxlength="120" placeholder="任意"'))+
    amount('grossPay','総支給（円）',f.grossPay)+
    '<h2>控除</h2>'+deductionFields.map(([k,label])=>amount('deduction-'+k,label+'（円）',f.deductions[k])).join('')+
    '<h2>支給項目</h2>'+rows+btn('＋ 支給項目を追加','add-allowance',{falseFlag:f.allowances.length>=30})+
    '<p class="small">記載のある項目だけ入力できます。内訳の一部は強制で合計しません。</p>'+
    '<div class="small payroll-totals" data-payroll-totals aria-live="polite">'+totalsMarkup(f)+'</div></details>';
}
function formStage(d) {
  const f=d.fields;
  const accounts=payrollAccounts(ledger).map(a=>[a.id,a.name]);
  const categories=payrollCategories(ledger).map(c=>[c.id,c.name]);
  return (d.masked?'<section class="payroll-photo-section" aria-label="黒塗りした給与明細の写真">'+
    '<p class="small">黒塗りした写真だけを表示しています。黒塗り前の写真はこの画面から破棄しました。</p>'+
    '<canvas class="payroll-picture" data-payroll-picture role="img" aria-label="黒塗りした給与明細の写真"></canvas>'+
    '<div class="button-row">'+btn('写真を選び直す','pick-again')+btn('写真を破棄','discard-masked',{cls:'btn text'})+'</div></section>':'')+
    bankMarkup(d)+
    '<form data-payroll-form class="entry" novalidate>'+
      row('employerName','勤務先',fill('employerName','勤務先',f.employerName,'maxlength="120" required'))+
      row('paymentDate','支給日',fill('paymentDate','支給日',f.paymentDate,'type="date" required'))+
      amount('netPay','手取り（円）',f.netPay,'必須')+
      row('categoryId','カテゴリ',select('categoryId','収入カテゴリ',f.categoryId,categories,'選択してください'))+
      row('accountId','入金先',select('accountId','入金先',f.accountId,accounts,'銀行口座を選んでください'))+
      btn('＋ 入金先を追加','add-bank',{cls:'btn text'})+
      (categories.length?'':'<p class="small">収入カテゴリがない場合は、設定 → カテゴリで追加してください。</p>')+
      financeFields(d)+
      '<p class="small">手取りだけを収入に登録します。控除から支出は作りません。'+(d.masked?'写真と照らし合わせて、違うところを直してください。':'')+'</p>'+
      '<label class="check-line"><input type="checkbox" data-payroll-field="reviewed"'+(f.reviewed?' checked':'')+'>勤務先・支給日・手取りと内訳を確認しました</label>'+
      (d.duplicate?'<div class="notice warning" role="alert"><strong>同じ月の給与・定期給与を確認してください。</strong><p class="small">この給与はすでに登録されている可能性があります。</p>'+
         '<div class="button-row">'+btn('それでも登録','allow-duplicate',{cls:'btn danger'})+btn('キャンセル','cancel-duplicate')+'</div></div>':'')+
      errorLine(d,'save')+'<div class="save-strip"><button type="submit" class="btn primary block"'+(!f.reviewed||d.busy?' disabled':'')+'>登録する</button></div></form>';
}
function body(d) {
  const heading=d.stage==='mask'?'見せたくない所を隠す':d.masked?'写真と見比べてください':d.stage==='form'?'給与を入力':'給与明細から入力';
  const field=d.stage==='mask'?maskedStage(d):d.stage==='form'?formStage(d):
    '<div class="files"><label class="btn file-button">給与明細を撮る<input type="file" accept="'+payrollPhotoAccept+'" capture="environment" data-payroll-file aria-label="給与明細を撮る"></label>'+
    '<label class="btn file-button">写真を選ぶ<input type="file" accept="'+payrollPhotoAccept+'" data-payroll-file aria-label="給与明細の写真を選ぶ"></label></div>'+
    '<p class="small">'+e(heicAlternative)+'</p>'+btn('写真を使わず入力する','manual',{cls:'btn text'});
  return '<header class="page-head"><div>'+btn('‹ 戻る','cancel',{cls:'btn text small'})+'<h1>'+e(heading)+'</h1></div></header>'+
    '<p class="small">写真は保存・送信しません。氏名・社員番号・マイナンバー・住所・生年月日・口座番号・支店番号・QRコードは入力しないでください。</p>'+
    '<div class="notice warning"><strong>Web版のAI読み取りは利用できません。</strong><p class="small">写真は端末内だけで扱い、手で入力できます。</p></div>'+
    errorLine(d,'general')+field;
}
export function payrollPage(state) {
  const d=checkout(state);
  return '<div class="payroll-page" data-payroll-root>'+body(d)+'</div>';
}
export function payrollBreakdown(state,transactionId) {
  const c=(state.payroll??[]).find(p=>p.status==='applied'&&p.actualTransactionId===transactionId)?.confirmed;
  if(!c)return '';
  const allowances=Array.isArray(c.allowances)?c.allowances.filter(a=>a&&typeof a.name==='string'):[];
  const lines=[['総支給額',formatValue(c.grossPayYen)],...deductionFields.map(([k,label])=>[label,formatValue(c.deductions?.[k])]),
    ['対象期間',(typeof c.payPeriod==='string'?c.payPeriod:'未記載')+' / '+(payTypes.find(([k])=>k===c.payType)?.[1]??'その他')],
    ...allowances.map(a=>[a.name,formatValue(a.amountYen)])];
  return '<details class="payroll-breakdown"><summary aria-label="給与明細の内訳（登録時）">給与明細 <span>内訳（登録時）</span></summary>'+
    '<p class="small">登録時に確認した内訳です。取引の編集後も元の内訳を保持し、削除の取り消しに備えて残します。</p>'+
    '<dl class="ledger-detail">'+lines.map(([label,value])=>'<div><dt>'+e(label)+'</dt><dd>'+e(value)+'</dd></div>').join('')+'</dl></details>';
}

function saveFailure(err,fallback) {
  if(err?.name==='QuotaExceededError')return 'このブラウザーの保存容量が足りません。元のデータは変更していません。';
  if(err?.name==='AbortError')return '端末内の保存を完了できませんでした。元のデータは変更していません。';
  return typeof err?.message==='string'&&err.message.length<=240?err.message:fallback;
}
export function bindPayroll(main,{commit,onSaved,onDirty,onCancel}) {
  const root=main.querySelector('[data-payroll-root]');
  if(!root||!draft)return;
  const d=draft;
  const isAlive=()=>d===draft&&root.isConnected;
  const button=(key)=>root.querySelector('[data-payroll-action="'+key+'"]');
  const hasChanges=()=>onDirty(true);
  function showError(msg='',scope='general') {
    d.error=msg;d.errorScope=scope;
    for(const p of root.querySelectorAll('[data-payroll-error]'))p.textContent=p.dataset.payrollError===scope?msg:'';
  }
  function draw(extra=null) {
    const picture=root.querySelector('[data-payroll-picture]');
    const source=d.stage==='mask'?d.raw:d.masked;
    if(!picture||!source)return;
    if(d.drawn&&d.drawn!==picture)releaseCanvas(d.drawn);
    d.drawn=picture;
    try {burn(picture,source,d.stage==='mask'?(extra?[...d.masks,extra]:d.masks):[]);}
    catch(err) {showError(String(err.message??err));}
  }
  function flags() {
    for(const action of ['undo-mask','clear-masks','apply-mask']){
      const b=button(action);
      if(b)b.disabled=!d.masks.length||(action==='apply-mask'&&!d.maskReviewed);
    }
    const count=root.querySelector('[data-payroll-mask-count]');
    if(count)count.textContent=d.masks.length?d.masks.length+'か所を隠しています。':'まだ隠していません。';
    const maskEdit=root.querySelector('[data-payroll-field="maskReviewed"]');
    if(maskEdit)maskEdit.checked=d.maskReviewed;
    const reviewed=root.querySelector('[data-payroll-field="reviewed"]');
    if(reviewed)reviewed.checked=d.fields.reviewed;
    const submit=root.querySelector('[data-payroll-form] button[type="submit"]');
    if(submit)submit.disabled=!d.fields.reviewed||d.busy;
    const totals=root.querySelector('[data-payroll-totals]');
    if(totals)totals.innerHTML=totalsMarkup(d.fields);
  }
  function repaint(focusSelector='') {
    if(!isAlive())return;
    releaseCanvas(d.drawn);
    d.drawn=null;
    root.innerHTML=body(d);
    bindPicture();
    observeDetails();
    if(focusSelector) root.querySelector(focusSelector)?.focus();
  }
  function observeDetails() {
    root.querySelector('[data-payroll-details]')?.addEventListener('toggle',event=>{d.details=event.target.open;});
  }
  function invalidateReview() {
    d.fields.reviewed=false;
    d.duplicate=false;
    root.querySelector('[data-payroll-action="allow-duplicate"]')?.closest('.notice')?.remove();
    hasChanges();
    flags();
  }
  function addRect(rect) {
    if(!rect){showError('幅と高さのある範囲を指定してください。');return;}
    if(d.masks.length>=maskLimit){showError('黒塗り範囲は64か所までです。');return;}
    d.masks.push(rect);d.maskReviewed=false;d.fields.reviewed=false;
    hasChanges();showError();flags();draw();
  }
  function bindPicture() {
    draw();
    const canvas=root.querySelector('[data-payroll-picture]');
    if(d.stage!=='mask'||!canvas)return;
    let start=null, activePointer=null;
    const point=ev=>{
      const q=canvas.getBoundingClientRect();
      return {x:(ev.clientX-q.left)/q.width,y:(ev.clientY-q.top)/q.height};
    };
    canvas.addEventListener('pointerdown',ev=>{
      if(ev.button!==0||d.busy||activePointer!==null)return;
      start=point(ev);activePointer=ev.pointerId;
      canvas.setPointerCapture?.(ev.pointerId);
      ev.preventDefault();
    });
    canvas.addEventListener('pointermove',ev=>{
      if(ev.pointerId===activePointer&&start)draw(payrollMaskRectangle(start,point(ev)));
    });
    canvas.addEventListener('pointerup',ev=>{
      if(ev.pointerId!==activePointer||!start)return;
      const next=payrollMaskRectangle(start,point(ev));
      activePointer=null;start=null;
      addRect(next);
    });
    canvas.addEventListener('pointercancel',ev=>{
      if(ev.pointerId===activePointer){activePointer=null;start=null;draw();}
    });
  }
  async function choose(file) {
    if(!file||d.busy)return;
    d.busy=true;
    root.inert=true;root.setAttribute('aria-busy','true');
    hasChanges();showError('写真を開いています。');
    let canvas;
    try {
      const type=await selectedPhotoType(file);
      canvas=await canvasFromPhoto(file,type);
      if(d!==draft||d.stage!=='pick'){releaseCanvas(canvas);return;}
      discardPictures(d);
      d.raw=canvas;d.stage='mask';d.fields.reviewed=false;
      showError();
      repaint();
    } catch(err) {
      if(d===draft)showError(err?.message??'写真を開けませんでした。');
    } finally {
      d.busy=false;
      root.inert=false;root.removeAttribute('aria-busy');
    }
  }
  async function applyRegistration(allowDuplicate) {
    if(d.busy||!d.fields.reviewed)return;
    d.busy=true;root.inert=true;root.setAttribute('aria-busy','true');flags();showError();
    let saved=false;
    try {
      const next=await commit(s=>savePayroll(s,d.fields,{id:d.id,allowDuplicate}));
      const record=next?.payroll?.find(p=>p.id===d.id&&p.status==='applied');
      const id=record?.actualTransactionId;
      if(!id||!next.transactions.some(t=>t.id===id))throw Error('給与の登録結果を読み戻せませんでした。');
      saved=true;
      if(d===draft) {
        clearPayroll();onDirty(false);
        onSaved(id);
      }
    } catch(err) {
      if(d===draft&&!saved) {
        d.duplicate=err?.name==='PayrollDuplicate';
        showError(d.duplicate?'':saveFailure(err,'給与を登録できませんでした。'),'save');
      }
    } finally {
      d.busy=false;root.inert=false;root.removeAttribute('aria-busy');
      if(isAlive()&&!saved) {
        if(d.duplicate)repaint('[data-payroll-action="allow-duplicate"]');
        else flags();
      }
    }
  }
  async function saveBank(){
    if(d.busy)return;
    const name=d.bankName.trim(),raw=d.balance.trim().normalize('NFKC');
    if(!name||name.length>160||/[\p{Cc}]/u.test(name)||/(?:\p{Decimal_Number}[\s-]*){7,}/u.test(name)){
      showError('銀行口座は、口座番号のない見分け用の名前を入力してください。','bank');return;
    }
    const initialBalance=raw===''?0:Number(raw);
    if((raw&&!/^-?[0-9]+$/.test(raw))||!Number.isSafeInteger(initialBalance)){
      showError('初期残高は安全な整数の円で入力してください。','bank');return;
    }
    const id=newId(),timestamp=new Date().toISOString();
    d.busy=true;root.inert=true;root.setAttribute('aria-busy','true');showError();
    try {
      const next=await commit(s=>{
        if(s.accounts.some(a=>!a.closed&&a.type==='bank'&&a.name.trim().normalize('NFKC')===name.normalize('NFKC')))
          throw Error('同じ名前の銀行口座があります。入金先から選んでください。');
        s.accounts.push({id,name,type:'bank',initialBalance,closed:false,offbudget:false,createdAt:timestamp,updatedAt:timestamp});
      });
      if(d!==draft)return;
      if(!next?.accounts?.some(a=>a.id===id))throw Error('追加した銀行口座を読み戻せませんでした。');
      ledger=next;d.fields.accountId=id;d.fields.reviewed=false;d.duplicate=false;
      d.addBank=false;d.bankName='';d.balance='0';
      hasChanges();repaint('#payroll-accountId');
    } catch(err) {if(d===draft)showError(saveFailure(err,'銀行口座を追加できませんでした。'),'bank');}
    finally{d.busy=false;root.inert=false;root.removeAttribute('aria-busy');flags();}
  }
  function changedField(input) {
    const field=input.dataset.payrollField;
    if(!field||d.busy)return;
    if(field==='maskReviewed'){
      d.maskReviewed=input.checked;
      hasChanges();flags();return;
    }
    if(field==='reviewed'){d.fields.reviewed=input.checked;flags();return;}
    if(field==='bankName'||field==='balance'){d[field]=input.value;hasChanges();return;}
    if(field.startsWith('deduction-'))d.fields.deductions[field.slice('deduction-'.length)]=input.value;
    else {
      const m=/^allowance-(name|amount)-([0-9]+)$/.exec(field);
      if(m){if(d.fields.allowances[+m[2]])d.fields.allowances[+m[2]][m[1]]=input.value;}
      else if(Object.hasOwn(d.fields,field))d.fields[field]=input.value;
    }
    d.error='';showError();invalidateReview();
  }
  root.addEventListener('input',event=>{
    if(event.target.matches('[data-payroll-field]'))changedField(event.target);
  });
  root.addEventListener('change',event=>{
    const input=event.target;
    if(!input.matches('[data-payroll-file]'))return;
    const file=input.files?.[0];
    // Do not retain the original in input.files while the caller enters the form.
    input.value='';
    void choose(file);
  });
  root.addEventListener('submit',event=>{
    event.preventDefault();event.stopPropagation();
    if(event.target.matches('[data-payroll-bank]'))void saveBank();
    else if(event.target.matches('[data-payroll-form]'))void applyRegistration(false);
  });
  root.addEventListener('click',event=>{
    const target=event.target.closest?.('[data-payroll-action]');
    if(!target||d.busy)return;
    event.preventDefault();event.stopPropagation();
    const key=target.dataset.payrollAction;
    showError();
    if(key==='cancel'){onCancel();return;}
    if(key==='manual'||key==='pick-again'||key==='discard-masked'){
      discardPictures(d);
      d.stage=key==='pick-again'?'pick':'form';d.fields.reviewed=false;d.duplicate=false;
      hasChanges();repaint();
      return;
    }
    if(key==='add-bank'||key==='close-bank'){
      d.addBank=key==='add-bank';hasChanges();repaint(d.addBank?'#payroll-bankName':'#payroll-accountId');return;
    }
    if(key==='add-allowance'||key.startsWith('remove-allowance-')){
      if(key==='add-allowance'&&d.fields.allowances.length<30)d.fields.allowances.push({name:'',amount:''});
      else if(key.startsWith('remove-allowance-'))d.fields.allowances.splice(Number(key.slice('remove-allowance-'.length)),1);
      invalidateReview();d.details=true;
      repaint(key==='add-allowance'?'#payroll-allowance-name-'+(d.fields.allowances.length-1):'');
      return;
    }
    if(key==='add-coordinates'){
      const coords=['left','top','right','bottom'].map(k=>root.querySelector('[data-payroll-coord="'+k+'"]')?.value);
      if(coords.some(x=>x==null||x.trim()===''||!Number.isFinite(+x)||+x<0||+x>100)){showError('各位置を0〜100で入力してください。');return;}
      addRect(payrollMaskRectangle({x:+coords[0]/100,y:+coords[1]/100},{x:+coords[2]/100,y:+coords[3]/100}));return;
    }
    if(key==='undo-mask'||key==='clear-masks'){
      if(key==='undo-mask')d.masks.pop();else d.masks=[];
      d.maskReviewed=false;d.fields.reviewed=false;
      hasChanges();flags();draw();return;
    }
    if(key==='apply-mask'&&d.maskReviewed&&d.raw&&d.masks.length){
      const out=document.createElement('canvas');
      try {
        burn(out,d.raw,d.masks);
        // From here only pixels with opaque black masks baked in survive. No hidden original layer.
        d.maskCount=d.masks.length;
        releaseCanvas(d.raw);d.raw=null;d.masks=[];d.maskReviewed=false;
        d.masked=out;d.stage='form';d.fields.reviewed=false;
        hasChanges();repaint();
      } catch(err){releaseCanvas(out);showError(String(err.message??err));}
      return;
    }
    if(key==='allow-duplicate'&&d.duplicate)void applyRegistration(true);
    if(key==='cancel-duplicate'){d.duplicate=false;repaint();}
  });
  bindPicture();observeDetails();flags();
}
