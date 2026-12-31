import test from 'node:test';
import assert from 'node:assert/strict';
import {emptyState, makeTransaction, monthlyOverview, validateState} from '../lib/ledger.mjs';
import {exportBackup, readBackup} from '../lib/backup.mjs';

// Native contract: KMInMemoryStore.budgetSummary passes the registered expense
// categories (including hidden) to KMMonthlyBudgetService.summary. That service
// totals all of those category amounts for an explicit overall budget and only
// the configured category amounts otherwise. Ordinary monthly totals are separate.
const month='2026-12', previous='2026-11', date='2026-12-15', now='2026-12-31T10:00:00.000Z';
const base=()=>{
  const s=emptyState();
  s.accounts.push({id:'bank',name:'合成口座',type:'bank',initialBalance:10000},
    {id:'card',name:'合成カード',type:'credit_card',initialBalance:0},
    {id:'off',name:'集計外',type:'bank',initialBalance:0,offbudget:true});
  s.categories.push({id:'food',name:'食費',kind:'expense'},{id:'travel',name:'交通費',kind:'expense'},
    {id:'hidden',name:'非表示カテゴリ',kind:'expense',hidden:true},{id:'salary',name:'収入',kind:'income'});
  return s;
};
const tx=(id,categoryId,amount,overrides={})=>makeTransaction({id,categoryId,amount,kind:'expense',accountId:'bank',date,payee:'合成',createdAt:now,updatedAt:now,...overrides});
const budget=(categoryId,amount,m=month)=>({id:JSON.stringify([m,categoryId]),categoryId,amount,month:m});
const summary=(s,when=month)=>{
  validateState(s);
  const before=structuredClone(s);
  const result=monthlyOverview(s,when);
  assert.deepEqual(s,before,'a read-only budget calculation must not modify the ledger or settings');
  return result;
};
const totals=({budget:b,expense,income,net})=>({target:b.amount,spent:b.spent,remaining:b.remaining,configured:b.configured,expense,income,net});
const mainCase=()=>{
  const s=base();
  s.transactions.push(tx('meal','food',6000),tx('train','travel',5000));
  s.budgets.push(budget('food',10000));
  return s;
};
test('iOS category-only budget ignores unbudgeted categories but preserves monthly totals (H03 / D13)',()=>{
  const s=mainCase(), actual=summary(s);
  assert.deepEqual(totals(actual),{target:10000,spent:6000,remaining:4000,configured:true,expense:11000,income:0,net:-11000});
  assert.deepEqual(actual.budget.items.map(({categoryId,spent,remaining})=>({categoryId,spent,remaining})),[{categoryId:'food',spent:6000,remaining:4000}]);
  assert.equal(actual.categories.expense.find(c=>c.categoryId==='travel').amount,5000);
});
test('iOS explicit overall budget includes budgetless registered expense categories',()=>{
  const s=mainCase();s.budgets.push(budget('__total__',20000));
  const x=summary(s);
  assert.deepEqual(totals(x),{target:20000,spent:11000,remaining:9000,configured:true,expense:11000,income:0,net:-11000});
  assert.equal(x.budget.items[0].remaining,4000);
});
test('no budget has no budget expenditure; an explicit zero is configured and still counts eligible spending',()=>{
  const s=mainCase();s.budgets.length=0;
  assert.deepEqual(totals(summary(s)),{target:0,spent:0,remaining:0,configured:false,expense:11000,income:0,net:-11000});
  s.budgets.push(budget('__total__',0));
  assert.deepEqual(totals(summary(s)),{target:0,spent:11000,remaining:-11000,configured:true,expense:11000,income:0,net:-11000});
});
const boundary=()=>{
  const s=base();
  s.transactions.push(tx('food-t','food',700),tx('travel-t','travel',100),tx('hidden-t','hidden',90),
    tx('uncat',null,40),tx('orphan','deleted-category',60),tx('wrong-direction','salary',55),
    tx('out-of-budget-account','food',900,{accountId:'off'}),tx('excluded','food',950,{excluded:true}),
    tx('prior','food',120,{date:'2026-11-30'}),
    tx('adjustment',null,40,{kind:'adjustment',delta:40}),
    tx('transfer',null,50,{kind:'transfer',toAccountId:'card'}),
    tx('refund','food',120,{signedAmount:120}),tx('income','salary',1000,{kind:'income'}));
  // A hidden expense and a zero override are both budget categories in native.
  // Invalid/historic allocation references must not change the original ledger
  // nor create a category that the iOS budget calculation does not contain.
  s.budgets.push(budget('food',1000,'default'),budget('hidden',100,'default'),budget('food',600),
    budget('hidden',0),budget('deleted-category',444),budget('salary',333));
  return s;
};
test('effective monthly category budgets, hidden/zero allocation, prior month, signed refund and excluded rows',()=>{
  const s=boundary(), actual=summary(s);
  assert.deepEqual(totals(actual),{target:600,spent:790,remaining:-190,configured:true,expense:1045,income:1120,net:75});
  assert.deepEqual(actual.budget.items.map(({categoryId,amount,spent,remaining})=>({categoryId,amount,spent,remaining})),
    [{categoryId:'food',amount:600,spent:700,remaining:-100},{categoryId:'hidden',amount:0,spent:90,remaining:-90}]);
  assert.equal(actual.categories.expense.find(x=>x.categoryId===null).amount,40);
  assert.equal(actual.categories.expense.find(x=>x.categoryId==='deleted-category').amount,60);
  assert.deepEqual(totals(summary(s,previous)),{target:1100,spent:120,remaining:980,configured:true,expense:120,income:0,net:-120});
});
test('explicit overall budget follows native raw expense-category scope; unclassified/out-of-scope remains in monthly total',()=>{
  const s=boundary();
  s.budgets.push(budget('__total__',2000,'default'),budget('__total__',1800));
  assert.deepEqual(totals(summary(s)),{target:1800,spent:890,remaining:910,configured:true,expense:1045,income:1120,net:75});
  assert.deepEqual(totals(summary(s,previous)),{target:2000,spent:120,remaining:1880,configured:true,expense:120,income:0,net:-120});
});
test('signed split discount can make targeted spending negative; zero allocation is not missing',()=>{
  const s=base();
  s.transactions.push(tx('split',null,1000,{splits:[{id:'discount',categoryId:'food',amount:500,signedAmount:500},
    {id:'purchase',categoryId:'travel',amount:1500,signedAmount:-1500}]}));
  s.budgets.push(budget('food',0));
  assert.deepEqual(totals(summary(s)),{target:0,spent:-500,remaining:500,configured:true,expense:1000,income:0,net:-1000});
  s.budgets.push(budget('__total__',0));
  assert.deepEqual(totals(summary(s)),{target:0,spent:1000,remaining:-1000,configured:true,expense:1000,income:0,net:-1000});
});
test('existing .kmib budget rows are preserved and both total modes still aggregate after restore',async()=>{
  for(const hasOverall of [false,true]){
    const s=mainCase();
    s.budgets.push(budget('food',14000,'default'));
    if(hasOverall)s.budgets.push(budget('__total__',20000));
    const before=summary(s);
    const imported=(await readBackup(await exportBackup(s,{exportedAt:now}))).state;
    assert.deepEqual(totals(summary(imported)),totals(before));
    const byMonth=collection=>collection.map(({month,categoryId,amount})=>[month,categoryId,amount]).sort();
    assert.deepEqual(byMonth(imported.budgets),byMonth(s.budgets));
    assert.equal(summary(imported).budget.remaining,hasOverall?9000:4000);
    assert.equal(summary(imported,previous).budget.remaining,14000);
  }
});
