import test from 'node:test';
import assert from 'node:assert/strict';
import { amountLabel, categoryContribution, categoryRank, categoryTone, dateTimeLabel, dayLabel, e, filteredRecords, monthLabel, parseYen, shiftMonth, signed } from '../presentation.mjs';

test('escape imported HTML and attribute content', () => assert.equal(e('"><img onerror="x"> & \''), '&quot;&gt;&lt;img onerror=&quot;x&quot;&gt; &amp; &#39;'));
test('only safe integral amounts; Japanese full-width digits accepted', () => {
  assert.equal(parseYen(' １２０ '),120);
  assert.equal(parseYen('−50'.replace('−','-'),{signed:true}),-50);
  assert.equal(parseYen('0',{zero:true}),0);
  for(const invalid of ['1.1','1e5','1,200','NaN','-1','','0','9007199254740992']) assert.throws(()=>parseYen(invalid));
});
test('signed amounts, including native refunds and adjustments', () => {
  assert.equal(amountLabel({kind:'expense',amount:150}), '−¥150');
  assert.equal(amountLabel({kind:'income',amount:8000}), '+¥8,000');
  assert.equal(amountLabel({kind:'expense',amount:580,signedAmount:580}), '+¥580');
  assert.equal(amountLabel({kind:'adjustment',amount:150,delta:-150}), '−¥150');
  assert.equal(amountLabel({kind:'transfer',amount:700}), '¥700');
  assert.equal(signed(0),'¥0');
});
test('month navigation carries year boundary; dates are labeled without locale drift',()=>{
  assert.equal(shiftMonth('2026-12',1),'2027-01');
  assert.equal(shiftMonth('2026-01',-1),'2025-12');
  assert.equal(monthLabel('2026-04'),'2026年4月');
  assert.match(dayLabel('2026-01-02'),/1\/2/);
  assert.equal(dateTimeLabel(null),'なし');
});
test('record filtering searches typed text, split category, account and month, consistently orders ties',()=>{
  const s={
    accounts:[{id:'card',name:'クレジット'}],categories:[{id:'food',name:'食費'}],
    transactions:[
      {id:'1',date:'2026-04-01',kind:'expense',payee:'カフェA',amount:150,accountId:'card',categoryId:'food'},
      {id:'2',date:'2026-04-03',kind:'income',payee:'給与',amount:185000,accountId:'card'},
      {id:'3',date:'2026-04-01',kind:'expense',payee:'食堂',note:'テスト',amount:250,accountId:'card',splits:[{categoryId:'food',note:'パン'}]},
      {id:'4',date:'2026-05-01',kind:'transfer',amount:700,accountId:'cash',toAccountId:'card'},
    ],
  };
  const get=c=>filteredRecords(s,c).map(t=>t.id);
  assert.deepEqual(get({q:'ｶﾌｪａ'}),['1']);
  assert.deepEqual(get({q:'パン'}),['3']);
  assert.deepEqual(get({categoryId:'food',month:'2026-04'}),['3','1']);
  assert.deepEqual(get({accountId:'card',kind:'transfer'}),['4']);
  assert.deepEqual(get({q:'185000'}),['2']);
});
test('category tones are deterministic safe indexed design tokens',()=>{
  assert.equal(categoryTone('食費'),0);
  assert.equal(categoryTone('交通'),2);
  assert.equal(categoryTone('未知',8),1);
});

test('home split contribution retains signed category totals rather than the parent total',()=>{
  const t={kind:'expense',categoryId:'food',amount:900,signedAmount:-900,splits:[
    {categoryId:'food',amount:600,signedAmount:-600},
    {categoryId:'food',amount:400,signedAmount:-400},
    {categoryId:'daily',amount:100,signedAmount:100},
  ]};
  assert.equal(categoryContribution(t,'food'),1000);
  assert.equal(categoryContribution(t,'daily'),-100);
  assert.equal(categoryContribution(t,'other'),0);
  assert.equal(categoryContribution({kind:'income',amount:300,categoryId:null},null),300);
  assert.equal(categoryContribution({kind:'expense',amount:20,categoryId:'food'},'other'),0);
});

test('native category ordering uses first matching term and keeps unknown categories last',()=>{
  assert.equal(categoryRank('食品'),0);
  assert.equal(categoryRank('カフェ'),1);
  assert.equal(categoryRank('生活用品'),2);
  assert.equal(categoryRank('AI・通信'),8);
  assert.equal(categoryRank('未分類'),999);
});
