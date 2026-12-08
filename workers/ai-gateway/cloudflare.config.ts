import { bindings, defineConfig } from 'cf/config';
import process from 'node:process';

// Ordinary builds and previews never select the canonical production Worker.
export default defineConfig(({ mode, isPreview }) => {
  const production = mode === 'production-deploy' && !isPreview;
  const databaseId = production ? process.env.ACCOUNT_D1_ID : '25111b8d-a7ec-4765-b53e-5b5d0ad6fd39';
  const databaseName = production ? process.env.ACCOUNT_D1_NAME : 'kakeimatch-issue-35-preview';
  if (!databaseId || !databaseName) {
    throw new Error('Production requires explicit ACCOUNT_D1_ID and ACCOUNT_D1_NAME for the account-only D1 database.');
  }
  // Native auth stays disabled until an operator supplies all explicit values.
  // Preview build variables never inherit the production identity/origin.
  const nativeVariable = (name: string) => bindings.text(process.env[`${production ? '' : 'PREVIEW_'}${name}`] ?? '');
  return {
    worker: {
      name: production ? 'kakeimatch' : 'kakeimatch-issue-39-preview',
      compatibilityDate: '2026-09-29',
      compatibilityFlags: ['nodejs_compat'],
      entrypoint: './src/hosting.ts',
      triggers: [{ type: 'scheduled', schedule: '0 18 * * *' }],
      assets: { runWorkerFirst: true },
      env: {
        ASSETS: bindings.assets(),
        ACCOUNT_DB: bindings.d1({ name: databaseName, id: databaseId }),
        CLOUD_ACCOUNT_ORIGIN: production ? bindings.text('https://kakeimatch.yhgry.workers.dev') : bindings.secret(),
        AI_GATEWAY_AUTH_SECRET: bindings.secret(),
        NATIVE_APP_TEAM_ID: nativeVariable('NATIVE_APP_TEAM_ID'),
        NATIVE_APP_ID: nativeVariable('NATIVE_APP_ID'),
        NATIVE_APP_ORIGIN: nativeVariable('NATIVE_APP_ORIGIN'),
        NATIVE_APP_RP_ID: nativeVariable('NATIVE_APP_RP_ID'),
        NATIVE_APP_ATTEST_ENVIRONMENT: nativeVariable('NATIVE_APP_ATTEST_ENVIRONMENT'),
        // S9 allows Sandbox only. Adding Production requires an S10 decision on CRL / OCSP.
        STOREKIT_ALLOWED_ENVIRONMENTS: bindings.text('Sandbox'),
        // Product IDs are configured outside code; empty/unset fails closed.
        STOREKIT_PRODUCT_PLANS_JSON: bindings.secret(),
        // App Store Server API credentials for daily subscription reconciliation (no real secrets in code).
        APP_STORE_SERVER_API_PRIVATE_KEY: bindings.secret(),
        APP_STORE_SERVER_API_ISSUER_ID: bindings.secret(),
        APP_STORE_SERVER_API_KEY_ID: bindings.secret(),
        AI_EMERGENCY_STOP: bindings.secret(),
        AI_GUARDRAILS_JSON: bindings.secret(),
        AI_GUEST_DAILY_LIMIT: bindings.text('3'),
        AI_CATEGORY_SUGGESTION_DAILY_LIMIT: bindings.text('20'),
        GEMINI_API_KEY: bindings.secret(),
        GITHUB_ISSUES_TOKEN: bindings.secret(),
        GITHUB_ISSUES_REPOSITORY: bindings.text('RyoyaYahagi/KakeiMatch'),
        ADMIN_ACCESS_EMAILS: bindings.secret(),
        CF_ACCESS_TEAM_DOMAIN: bindings.secret(),
        CF_ACCESS_AUD: bindings.secret(),
        FEEDBACK_ENCRYPTION_KEY: bindings.secret(),
        AI_USER_RATE_LIMIT: bindings.rateLimit({ namespace: production ? '600039' : '600035', simple: { limit: 20, period: 60 } }),
        // Contact AI is not counted against a plan, so it gets its own tighter limit per identity and per address.
        CONTACT_RATE_LIMIT: bindings.rateLimit({ namespace: production ? '600146' : '600147', simple: { limit: 5, period: 60 } }),
        GEMINI_MODEL: bindings.text('gemini-3.5-flash-lite'),
      },
    },
  };
});
