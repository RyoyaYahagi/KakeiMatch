import {validDay} from './ledger.mjs';
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8',{fatal:true});
export const utf8 = s => encoder.encode(s);
export const fromUTF8 = b => decoder.decode(b);
export const MAX_ENTRY = 128 * 1024 * 1024;
export const MAX_PAYLOAD = 256 * 1024 * 1024;
export const MAX_MANIFEST = 2 * 1024 * 1024;
export const MAX_ENTRIES = 10000;
export const MAX_BACKUP = MAX_PAYLOAD + MAX_MANIFEST + (MAX_ENTRIES+1)*(30+46+512)+34;
const FORMAT = 'kakeimatch-ios-native-backup';
const SIG = {local:0x04034b50, central:0x02014b50, end:0x06054b50};
const err = (msg='バックアップの形式が不正です。')=>Error(msg+' 現在のデータは変更されていません。');
const invalid = test=>{ if(!test) throw err(); };
export const hex = bytes=>Array.from(bytes,b=>b.toString(16).padStart(2,'0')).join('');
export async function sha256(bytes) { return hex(new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256',bytes))); }
export const sameBytes=(a,b)=>a.length===b.length&&a.every((x,i)=>x===b[i]);
export const artifactPath=id=>'artifacts/'+hex(utf8(id));
const safePath=x=>typeof x==='string'&&x.length<=256&&/^[a-z0-9._/-]+$/.test(x)&&x.split('/').every(p=>p&&p!=='.'&&p!=='..');
export function artifactId(path) {
  invalid(/^artifacts\/(?:[0-9a-f]{2})+$/.test(path));
  const pairs=path.slice(10).match(/../g);
  const id=fromUTF8(Uint8Array.from(pairs,p=>parseInt(p,16)));
  invalid(id.length>0&&!id.includes('\0')&&artifactPath(id)===path);
  return id;
}
const table=Uint32Array.from({length:256},(_,i)=>{
  let c=i; for(let j=0;j<8;j++)c=(c&1)?(0xedb88320^(c>>>1)):c>>>1; return c>>>0;
});
function crc32(b) {
  let c=0xffffffff;
  for (const x of b) c=table[(c^x)&255]^(c>>>8);
  return (c^0xffffffff)>>>0;
}
const dv=b=>new DataView(b.buffer,b.byteOffset,b.byteLength);
const le16=(v,i)=>v.getUint16(i,true),le32=(v,i)=>v.getUint32(i,true);
const checkTimestamp=x=>typeof x==='string'&&validDay(x.slice(0,10))&&/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(x)&&Number.isFinite(Date.parse(x));
const object=x=>x!==null&&typeof x==='object'&&!Array.isArray(x);
const exactKeys=(o,keys)=>object(o)&&Object.keys(o).length===keys.length&&keys.every(k=>Object.hasOwn(o,k));
function parseManifest(bytes,versions) {
  invalid(bytes.length>0&&bytes.length<=MAX_MANIFEST);
  const m=JSON.parse(fromUTF8(bytes));
  if(!exactKeys(m,['format','formatVersion','schemaVersion','exportedAt','entries'])||m.format!==FORMAT||!versions.includes(m.formatVersion)||m.schemaVersion!==1)
    throw err('このiOSバックアップ形式は未対応です。');
  invalid(checkTimestamp(m.exportedAt)&&Array.isArray(m.entries)&&m.entries.length>0&&m.entries.length<=MAX_ENTRIES);
  let total=0;const seen=new Set();
  for(const r of m.entries) {
    invalid(exactKeys(r,['path','size','sha256'])&&safePath(r.path)&&!seen.has(r.path)
      &&Number.isSafeInteger(r.size)&&r.size>=0&&r.size<=MAX_ENTRY&&/^[0-9a-f]{64}$/.test(r.sha256));
    if(r.path!=='household.sqlite') artifactId(r.path);
    seen.add(r.path);
    total+=r.size;invalid(total<=MAX_PAYLOAD);
  }
  invalid(seen.has('household.sqlite'));
  return m;
}
export function readStoredZip(bytes) {
  const end=bytes.length-22,v=dv(bytes);
  invalid(end>=0&&le32(v,end)===SIG.end&&le16(v,end+4)===0&&le16(v,end+6)===0&&le16(v,end+20)===0);
  const n=le16(v,end+8),size=le32(v,end+12),central=le32(v,end+16);
  invalid(n>0&&n<=MAX_ENTRIES+1&&n===le16(v,end+10)&&central+size===end);
  const files=new Map(),ranges=[];
  let at=central,total=0;
  for(let i=0;i<n;i++) {
    invalid(at+46<=end&&le32(v,at)===SIG.central);
    const flag=le16(v,at+8),method=le16(v,at+10),crc=le32(v,at+16),c=le32(v,at+20),s=le32(v,at+24);
    const nameLen=le16(v,at+28),extra=le16(v,at+30),comment=le16(v,at+32),local=le32(v,at+42);
    const ns=at+46;invalid(ns+nameLen+extra+comment<=end&&le16(v,at+34)===0&&(flag&~0x0800)===0&&method===0&&s===c&&s<=MAX_ENTRY);
    const nameBytes=bytes.subarray(ns,ns+nameLen),name=fromUTF8(nameBytes);
    invalid(safePath(name)&&!files.has(name));
    invalid(local+30+nameLen<=central&&le32(v,local)===SIG.local&&le16(v,local+26)===nameLen&&sameBytes(nameBytes,bytes.subarray(local+30,local+30+nameLen)));
    invalid(le16(v,local+6)===flag&&le16(v,local+8)===method&&le32(v,local+14)===crc&&le32(v,local+18)===s&&le32(v,local+22)===s);
    const start=local+30+nameLen+le16(v,local+28);
    invalid(start+s<=central);
    total+=s;invalid(total<=MAX_PAYLOAD+MAX_MANIFEST);
    const raw=bytes.subarray(start,start+s);
    if(crc32(raw)!==crc) throw err('バックアップのチェックサムが一致しません。');
    files.set(name,raw); ranges.push([local,start+s]);
    at=ns+nameLen+extra+comment;
  }
  invalid(at===end);
  ranges.sort((a,b)=>a[0]-b[0]); let last=0;
  for(const range of ranges){invalid(range[0]===last);last=range[1];}
  invalid(last===central);
  return files;
}
export function writeStoredZip(entries) {
  const parts=[],central=[],seen=new Set();
  let offset=0,cs=0;
  invalid(entries.length>0&&entries.length<=MAX_ENTRIES+1);
  for(const [path,b]of entries) {
    invalid(safePath(path)&&!seen.has(path)&&b.length<=MAX_ENTRY);
    seen.add(path);
    const name=utf8(path), l=new Uint8Array(30+name.length),c=new Uint8Array(46+name.length),lv=dv(l),cv=dv(c),crc=crc32(b);
    lv.setUint32(0,SIG.local,true);lv.setUint16(4,20,true);lv.setUint16(6,0x800,true);
    lv.setUint16(12,33,true);lv.setUint32(14,crc,true);lv.setUint32(18,b.length,true);lv.setUint32(22,b.length,true);lv.setUint16(26,name.length,true);l.set(name,30);
    cv.setUint32(0,SIG.central,true);cv.setUint16(4,0x314,true);cv.setUint16(6,20,true);cv.setUint16(8,0x800,true);
    cv.setUint16(14,33,true);cv.setUint32(16,crc,true);cv.setUint32(20,b.length,true);cv.setUint32(24,b.length,true);cv.setUint16(28,name.length,true);
    cv.setUint32(38,0x81a40000,true);cv.setUint32(42,offset,true);c.set(name,46);
    parts.push(l,b);central.push(c);offset+=l.length+b.length;cs+=c.length;
  }
  invalid(offset+cs+22<=MAX_BACKUP);
  const e=new Uint8Array(22),v=dv(e);
  v.setUint32(0,SIG.end,true);v.setUint16(8,entries.length,true);v.setUint16(10,entries.length,true);v.setUint32(12,cs,true);v.setUint32(16,offset,true);
  return new Blob([...parts,...central,e],{type:'application/octet-stream'});
}
export async function readNativeArchive(blob) {
  invalid(blob instanceof Blob&&blob.size>=12&&blob.size<=MAX_BACKUP);
  const bytes=new Uint8Array(await blob.arrayBuffer()),view=dv(bytes);
  let manifest,files;
  const magic=utf8('KMIOB001');
  if(sameBytes(bytes.subarray(0,8),magic)) {
    const s=view.getUint32(8,false);
    invalid(s>0&&s<=MAX_MANIFEST&&s+12<=bytes.length);
    manifest=parseManifest(bytes.subarray(12,12+s),[1]);
    let start=12+s;files=new Map();
    for(const r of manifest.entries) {
      invalid(start+r.size<=bytes.length);
      files.set(r.path,bytes.subarray(start,start+r.size));start+=r.size;
    }
    invalid(start===bytes.length);
  } else if(le32(view,0)===SIG.local) {
    files=readStoredZip(bytes);
    invalid(files.has('manifest.json'));
    manifest=parseManifest(files.get('manifest.json'),[2,3]);
    files.delete('manifest.json');
  } else throw err('iOSの .kmib バックアップを選択してください。');
  invalid(files.size===manifest.entries.length);
  for(const r of manifest.entries) {
    const b=files.get(r.path);
    invalid(b?.length===r.size);
    if(await sha256(b)!==r.sha256)throw err('バックアップのチェックサムが一致しません。');
  }
  const database=files.get('household.sqlite'),artifacts=new Map();
  for(const [p,b]of files) if(p!=='household.sqlite') artifacts.set(artifactId(p),b);
  return {manifest,database,artifacts};
}
export async function createNativeArchive(database,artifacts,exportedAt,formatVersion=3) {
  invalid([2,3].includes(formatVersion)&&checkTimestamp(exportedAt));
  const files=[['household.sqlite',database],...Array.from(artifacts,([id,bytes])=>[artifactPath(id),bytes])];
  const manifest={format:FORMAT,formatVersion,schemaVersion:1,exportedAt,entries:[]};
  let total=0;
  invalid(files.length<=MAX_ENTRIES);
  for(const [path,b]of files) {
    invalid(b instanceof Uint8Array&&b.length<=MAX_ENTRY);total+=b.length;invalid(total<=MAX_PAYLOAD);
    manifest.entries.push({path,size:b.length,sha256:await sha256(b)});
  }
  const m=utf8(JSON.stringify(manifest));invalid(m.length<=MAX_MANIFEST);
  return writeStoredZip([['manifest.json',m],...files]);
}
