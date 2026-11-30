import assert from 'node:assert/strict';
import test from 'node:test';
import { checkSwiftSource } from './check-personal-guards.mjs';

test('allows all guarded tokens inside #if KM_PERSONAL', () => {
  const source = `
#if KM_PERSONAL
enum KMReconciliationAnalytics {}
func runTestReconciliation(testMode: Bool) {
    run.analysis = nil
    working.runValues[0].analysis?.events.append(event)
}
#endif
`;
  assert.deepEqual(checkSwiftSource(source, 'Sample.swift'), []);
});

test('flags all five patterns when outside #if KM_PERSONAL', () => {
  const source = `
enum KMReconciliationAnalytics {}
func runTestReconciliation() {}
func run(testMode: Bool = false) {}
run.analysis = value
working.runValues[0].analysis?.events.append(event)
`;
  const violations = checkSwiftSource(source, 'Sample.swift');
  assert.deepEqual(
    violations.map(v => [v.line, v.pattern]),
    [
      [2, 'KMReconciliationAnalytics'],
      [3, 'runTestReconciliation'],
      [4, 'testMode'],
      [5, 'run.analysis ='],
      [6, 'analysis?.events.append'],
    ],
  );
});

test('flags tokens in the #else branch of #if KM_PERSONAL', () => {
  const source = `
#if KM_PERSONAL
let ok = KMReconciliationAnalytics.self
#else
let leak = KMReconciliationAnalytics.self
#endif
`;
  const violations = checkSwiftSource(source, 'Sample.swift');
  assert.equal(violations.length, 1);
  assert.equal(violations[0].line, 5);
  assert.equal(violations[0].pattern, 'KMReconciliationAnalytics');
});

test('handles nested #if blocks inside #if KM_PERSONAL', () => {
  const source = `
#if KM_PERSONAL
#if DEBUG
let preview = KMReconciliationAnalytics.self
#else
let personal = KMReconciliationAnalytics.self
#endif
#endif
let outside = KMReconciliationAnalytics.self
`;
  const violations = checkSwiftSource(source, 'Sample.swift');
  assert.equal(violations.length, 1);
  assert.equal(violations[0].line, 9);
});

test('ignores occurrences in comments and rejects negated or OR conditions', () => {
  const source = `
// KMReconciliationAnalytics in comment is ignored
/* testMode in block comment */
#if !KM_PERSONAL
let a = testMode
#endif
#if KM_PERSONAL || DEBUG
let b = runTestReconciliation
#endif
`;
  const violations = checkSwiftSource(source, 'Sample.swift');
  assert.deepEqual(
    violations.map(v => [v.line, v.pattern]),
    [
      [5, 'testMode'],
      [8, 'runTestReconciliation'],
    ],
  );
});

test('flags the per-card count type outside #if KM_PERSONAL and allows it inside', () => {
  const source = `
#if KM_PERSONAL
let ok: [KMStatementCardCount] = []
#endif
let leak: [KMStatementCardCount] = []
`;
  const violations = checkSwiftSource(source, 'Sample.swift');
  assert.deepEqual(violations.map(v => [v.line, v.pattern]), [[5, 'KMStatementCardCount']]);
});
