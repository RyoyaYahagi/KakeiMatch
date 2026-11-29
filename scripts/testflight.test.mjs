import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

const script = readFileSync(new URL('../apps/ios/scripts/testflight.sh', import.meta.url), 'utf8');
// Run initialization, option parsing and validation, but never signing/build/upload.
const boundary = '\nrequire_env KM_DEVELOPMENT_TEAM';
assert.ok(script.includes(boundary), 'credential-check boundary must exist');
const setup = script.slice(0, script.indexOf(boundary));

function buildNumber({ instant = '2026-11-04T09:17:00Z', timezone = 'UTC', args = [], print = '$build_number' } = {}) {
  const epoch = Date.parse(instant) / 1000;
  // Freeze the instant using the real platform date command so TZ conversion is tested.
  const fixedDate = process.platform === 'darwin' ? `-r ${epoch}` : `-d @${epoch}`;
  return execFileSync('bash', ['-c', `
    date() { command date ${fixedDate} "$@"; }
    ${setup}
    printf '%s' "${print}"
  `, 'testflight.sh', ...args], {
    encoding: 'utf8',
    env: { ...process.env, TZ: timezone },
  });
}

for (const timezone of ['UTC', 'America/Los_Angeles', 'Asia/Tokyo']) {
  test(`default build number uses Japan time when host TZ=${timezone}`, () => {
    assert.equal(buildNumber({ timezone }), '202611041817');
  });
}

test('Japan time rolls over to the next year before UTC', () => {
  assert.equal(buildNumber({ instant: '2026-12-31T15:05:00Z' }), '202701010005');
});

test('explicit build number still overrides the generated default', () => {
  assert.equal(buildNumber({ args: ['--build-number', '123.4.5'] }), '123.4.5');
});

test('help describes the Japan time default', () => {
  const help = buildNumber({ args: ['--help'] });
  assert.match(help, /Default: Japan time \(Asia\/Tokyo\) as YYYYMMDDHHMM\./);
  assert.doesNotMatch(help, /UTC time/);
});

// --flavor: release is the build submitted to App Review; personal is the owner's own build with the Muse export.
test('release is the default flavor and keeps the plain build number', () => {
  assert.equal(buildNumber({ print: '$flavor $configuration' }), 'release Release');
  assert.equal(buildNumber(), '202611041817');
});

test('personal archives the Personal configuration and ends the build number with .9', () => {
  const args = ['--flavor', 'personal'];
  assert.equal(buildNumber({ args, print: '$flavor $configuration' }), 'personal Personal');
  assert.equal(buildNumber({ args }), '202611041817.9');
});

test('personal adds .9 to an explicit build number only once', () => {
  assert.equal(buildNumber({ args: ['--flavor', 'personal', '--build-number', '123.4'] }), '123.4.9');
  assert.equal(buildNumber({ args: ['--flavor', 'personal', '--build-number', '123.9'] }), '123.9');
  assert.equal(buildNumber({ args: ['--flavor', 'release', '--build-number', '123.4'] }), '123.4');
});

test('an unknown flavor is rejected before anything is built', () => {
  assert.throws(() => buildNumber({ args: ['--flavor', 'debug'] }), /--flavor must be release or personal/);
  assert.throws(() => buildNumber({ args: ['--flavor'] }), /--flavor requires release or personal/);
});

test('help describes the flavors and the .9 suffix', () => {
  const help = buildNumber({ args: ['--help'] });
  assert.match(help, /--flavor <release\|personal>/);
  assert.match(help, /YYYYMMDDHHMM\.9/);
});

// The whole script, run the way it is run for real (from the repository root, by a relative path) with the
// Xcode tools replaced by stubs. The script changes directory to apps/ios before it archives, so anything
// it finds by a path relative to the directory it was started in breaks after that.
function fixture() {
  const root = mkdtempSync(join(tmpdir(), 'testflight-test-'));
  const stub = (path, body) => {
    mkdirSync(join(path, '..'), { recursive: true });
    writeFileSync(path, `#!/usr/bin/env bash\n${body}\n`);
    chmodSync(path, 0o755);
  };
  mkdirSync(join(root, 'apps/ios/scripts'), { recursive: true });
  writeFileSync(join(root, 'apps/ios/scripts/testflight.sh'), script);
  // Records its arguments and the app it was given, then exits with KM_TEST_VERIFY_EXIT.
  stub(join(root, 'apps/ios/scripts/verify-build-flavor.sh'), 'printf "%s\\n" "$*" >> "$KM_TEST_MARKER"\nexit "${KM_TEST_VERIFY_EXIT:-0}"');
  stub(join(root, 'bin/xcodegen'), 'exit 0');
  stub(join(root, 'bin/xcrun'), 'echo "UPLOAD SUCCEEDED"');
  stub(join(root, 'bin/xcodebuild'), `mode=""; archive=""; export_path=""; plist=""
while [ $# -gt 0 ]; do
  case "$1" in
    archive) mode=archive ;;
    -exportArchive) mode=export ;;
    -archivePath) archive="$2"; shift ;;
    -exportPath) export_path="$2"; shift ;;
    -exportOptionsPlist) plist="$2"; shift ;;
  esac
  shift
done
case "$mode" in
  archive) mkdir -p "$archive/Products/Applications/KakeiMatch.app" ;;
  export)
    [ -f "$plist" ] || { echo "error: export options not found: $plist" >&2; exit 1; }
    mkdir -p "$export_path"; : > "$export_path/KakeiMatch.ipa" ;;
esac`);
  mkdirSync(join(root, 'home/.appstoreconnect/private_keys'), { recursive: true });
  writeFileSync(join(root, 'home/.appstoreconnect/private_keys/AuthKey_KEY.p8'), 'not a real key');
  mkdirSync(join(root, 'tmp'));
  execFileSync('git', ['init', '-q'], { cwd: root });
  // No hooks: this throwaway repository only gives the script a commit to print (and a clean tree, so it
  // does not warn about uncommitted changes).
  execFileSync('git', ['add', '-A'], { cwd: root });
  execFileSync('git', ['-c', 'core.hooksPath=/dev/null', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid',
    'commit', '-qm', 't'], { cwd: root });
  const marker = join(root, 'verify-calls.txt');
  writeFileSync(marker, '');
  const run = (args, { cwd = root, command = 'apps/ios/scripts/testflight.sh', env = {} } = {}) => spawnSync('bash', [command, ...args], {
    cwd, encoding: 'utf8',
    env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, HOME: join(root, 'home'), TMPDIR: join(root, 'tmp'),
      KM_DEVELOPMENT_TEAM: 'TEAM', ASC_KEY_ID: 'KEY', ASC_ISSUER_ID: 'ISSUER', KM_TEST_MARKER: marker, ...env },
  });
  return { root, marker, run, calls: () => readFileSync(marker, 'utf8').trim().split('\n').filter(Boolean), cleanup: () => rmSync(root, { recursive: true, force: true }) };
}

function withFixture(fn) {
  const f = fixture();
  try { return fn(f); } finally { f.cleanup(); }
}

test('the flavor check is started from the repository root by a relative script path', () => withFixture(f => {
  const work = join(f.root, 'work');
  const result = f.run(['--no-upload', '--work-dir', work, '--build-number', '1']);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(f.calls(), [`${work}/KakeiMatch.xcarchive/Products/Applications/KakeiMatch.app release`]);
  assert.match(result.stdout, /Verifying the release build/);
  assert.match(result.stdout, /Exported /);
}));

test('the flavor check gets the personal flavor', () => withFixture(f => {
  const work = join(f.root, 'work');
  const result = f.run(['--flavor', 'personal', '--no-upload', '--work-dir', work, '--build-number', '1']);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(f.calls(), [`${work}/KakeiMatch.xcarchive/Products/Applications/KakeiMatch.app personal`]);
}));

test('the flavor check is started when the script is run from its own directory', () => withFixture(f => {
  const result = f.run(['--no-upload', '--work-dir', join(f.root, 'work'), '--build-number', '1'],
    { cwd: join(f.root, 'apps/ios/scripts'), command: './testflight.sh' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(f.calls().length, 1);
}));

test('a failed flavor check stops the build before anything is exported or uploaded', () => withFixture(f => {
  const work = join(f.root, 'work');
  const result = f.run(['--work-dir', work, '--build-number', '1'], { env: { KM_TEST_VERIFY_EXIT: '1' } });
  assert.equal(result.status, 1);
  // The check really ran (it was not just unable to start) and its verdict stopped the build.
  assert.equal(f.calls().length, 1);
  assert.match(result.stderr, /Nothing was exported or uploaded/);
  assert.doesNotMatch(result.stdout, /Exporting|Uploading/);
  assert.equal(existsSync(join(work, 'export')), false);
}));

test('a relative --work-dir keeps working after the script changes directory', () => withFixture(f => {
  const result = f.run(['--no-upload', '--work-dir', 'out', '--build-number', '1']);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(f.calls().length, 1);
  assert.match(result.stdout, /Exported /);
}));
