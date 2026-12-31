// Run from repository checkout after pnpm install --frozen-lockfile; uses the pinned transitive esbuild.
import {readFileSync,writeFileSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import {createRequire} from 'node:module';
const root=new URL('../../',import.meta.url);
const source=new URL('src/lib/reconciliation-engine.ts',root);
const esbuild=createRequire(import.meta.url)(fileURLToPath(new URL('node_modules/.pnpm/esbuild@0.25.12/node_modules/esbuild',root)));
const original=readFileSync(source,'utf-8');
let code=original;
const patch=(old,next)=>{
  if(code.split(old).length!==2)throw Error('Reconciliation source drift: review against current Swift before regenerating.');
  code=code.replace(old,next);
};
// The current iOS and repository TS engines are rule 1.2.5. Incorporate the native
// uniquely-selected payment-source guard, and require genuine merchant evidence for Web
// auto-decision even when the native unique amount/date/source shortcut promotes the score.
patch('manualStatementIds?: ReadonlySet<string>;','manualStatementIds?: ReadonlySet<string>;\n  requireSamePaymentSourceForAutoMatch?: boolean;');
patch('autoMerchantSimilarity: number };','autoMerchantSimilarity: number; directMerchantSimilarity: number };');
patch('const aliasMatch = input.aliases?.has(merchantAliasKey(statement.merchant, receipt.merchant)) ?? false;',
      'const aliasMatch = !!statementMerchant && !!normalizeReconciliationMerchant(receipt.merchant) && (input.aliases?.has(merchantAliasKey(statement.merchant, receipt.merchant)) ?? false);');
patch('samePaymentSource && uniqueExactAmountPair ? 1 : merchantAutoSimilarity',
      'samePaymentSource && statement.preferredAccountIds?.length === 1 && uniqueExactAmountPair ? 1 : merchantAutoSimilarity');
patch('          autoMerchantSimilarity,\n          reasons,','          autoMerchantSimilarity,\n          directMerchantSimilarity: merchantAutoSimilarity,\n          reasons,');
patch('&& top.autoScore >= RECONCILIATION_RULES.autoMatchScore;',
      '&& top.autoScore >= RECONCILIATION_RULES.autoMatchScore\n      && (top.directMerchantSimilarity >= RECONCILIATION_RULES.autoMatchMerchantSimilarity || top.aliasMatch)\n      && (!input.requireSamePaymentSourceForAutoMatch || (statement.preferredAccountIds?.length === 1 && top.reasons.includes("payment_source_match")));');
const result=esbuild.buildSync({stdin:{contents:code,sourcefile:'reconciliation-engine.ts',loader:'ts',resolveDir:fileURLToPath(new URL('src/lib/',root))},
  bundle:true,platform:'browser',format:'esm',target:'es2022',write:false,
  banner:{js:'// Generated from repository src/lib/reconciliation-engine.ts and assignment.ts (rule 1.2.5); see test/data-build-reconciliation.mjs. Direct merchant evidence is an intentional stronger Web gate.'},legalComments:'inline'});
writeFileSync(new URL('web-app/lib/reconciliation-engine-ios-port.mjs',root),result.outputFiles[0].contents);
