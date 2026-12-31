import { dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { FlatCompat } from "@eslint/eslintrc";
import js from "@eslint/js";
import globals from "globals";

const compat = new FlatCompat({ baseDirectory: dirname(fileURLToPath(import.meta.url)) });

const nextCoreWebVitals = compat.extends("next/core-web-vitals").map(config => ({
  ...config,
  // Scope React and Next.js rules to the legacy Next.js app so non-React code does not pay their lint cost.
  files: ["src/app/**/*.{js,jsx,ts,tsx}"],
}));

const nextTypeScript = compat.extends("next/typescript").map(config => ({
  ...config,
  files: ["**/*.{ts,tsx,mts,cts}"],
}));

const eslintConfig = [
  {
    ignores: [
      ".worktrees/**",
      ".claude/**",
      ".next/**",
      ".beta-runs/**",
      ".investigation/**",
      "tmp/**",
      "**/node_modules/**",
      "**/.cloudflare/**",
      "next-env.d.ts",
      "spikes/actual-browser/dist/**",
      "workers/ai-gateway/dist/**",
      "apps/ios/.build/**",
      "apps/ios/DerivedData/**",
      // Frozen historical snapshot kept byte-for-byte for baseline comparisons.
      "eval/frozen/**",
      // Pinned upstream sql.js generated loader. Do not rewrite third-party bytes.
      "web-app/lib/vendor/sql-wasm.mjs",
    ],
  },
  // Apply ESLint recommended checks to all JS/MJS/TS files so scripts and tools outside tsconfig are still checked.
  js.configs.recommended,
  {
    files: ["**/*.{js,mjs,cjs}"],
    languageOptions: {
      ecmaVersion: "latest",
      sourceType: "module",
      globals: {
        ...globals.node,
      },
    },
  },
  {
    files: ["spikes/actual-browser/public/sw.js"],
    languageOptions: {
      globals: {
        ...globals.serviceworker,
      },
    },
  },
  {
    files: ["workers/ai-gateway/public/**/*.{js,mjs}", "workers/ai-gateway/src/admin/**/*.{ts,tsx,js,mjs}"],
    languageOptions: {
      globals: {
        ...globals.browser,
      },
    },
  },
  {
    files: ["workers/ai-gateway/test/**/*.{js,mjs}"],
    languageOptions: {
      globals: {
        ...globals.node,
        ...globals.browser,
      },
    },
  },
  {
    files: ["web-app/app.mjs", "web-app/presentation.mjs", "web-app/lib/*.mjs", "web-app/features/*.mjs"],
    languageOptions: { globals: { ...globals.browser } },
  },
  ...nextCoreWebVitals,
  ...nextTypeScript,
  {
    files: ["**/*.{ts,tsx,mts,cts}"],
    rules: {
      // TypeScript checks undefined identifiers more accurately than no-undef across DOM/Worker/Node ambient types.
      "no-undef": "off",
      // Delegate unused-var checks solely to @typescript-eslint/no-unused-vars and make it a hard error.
      "no-unused-vars": "off",
      "@typescript-eslint/no-unused-vars": ["error", { argsIgnorePattern: "^_", varsIgnorePattern: "^_", caughtErrorsIgnorePattern: "^_" }],
    },
  },
  {
    files: ["**/*.{js,mjs,cjs}"],
    rules: {
      "no-unused-vars": ["error", { argsIgnorePattern: "^_", varsIgnorePattern: "^_", caughtErrorsIgnorePattern: "^_" }],
    },
  },
];

export default eslintConfig;
