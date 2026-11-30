import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { generateKeyPairSync, verify } from 'node:crypto';
import { createServer } from 'node:http';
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
  stub(join(root, 'bin/xcrun'), 'echo "${KM_TEST_UPLOAD_RESULT:-UPLOAD SUCCEEDED}"');
  // The bundle ID of the archived app.
  stub(join(root, 'bin/plutil'), 'echo jp.kakeimatch.ios.test');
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
  const state = join(root, 'state/last-commit');
  const options = ({ cwd = root, env = {} }) => ({
    cwd, encoding: 'utf8',
    // The API address never points at the real App Store Connect: a test that wants the API starts a server.
    env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, HOME: join(root, 'home'), TMPDIR: join(root, 'tmp'),
      KM_DEVELOPMENT_TEAM: 'TEAM', ASC_KEY_ID: 'KEY', ASC_ISSUER_ID: 'ISSUER', KM_TEST_MARKER: marker,
      KM_TESTFLIGHT_STATE: state, KM_ASC_API_BASE: 'http://127.0.0.1:1', KM_WHATS_NEW_INTERVAL: '0', KM_WHATS_NEW_TIMEOUT: '5', ...env },
  });
  const run = (args, { cwd = root, command = 'apps/ios/scripts/testflight.sh', env = {} } = {}) =>
    spawnSync('bash', [command, ...args], options({ cwd, env }));
  // spawnSync would block the test process, and with it the fake App Store Connect server.
  const runAsync = (args, { env = {} } = {}) => new Promise((resolve, reject) => {
    const child = spawn('bash', ['apps/ios/scripts/testflight.sh', ...args], options({ env }));
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', chunk => { stdout += chunk; });
    child.stderr.on('data', chunk => { stderr += chunk; });
    child.on('error', reject);
    child.on('close', status => resolve({ status, stdout, stderr }));
  });
  return { root, marker, run, runAsync, state, calls: () => readFileSync(marker, 'utf8').trim().split('\n').filter(Boolean), cleanup: () => rmSync(root, { recursive: true, force: true }) };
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

// What to Test. The functions are sourced from the part of the script before the credential check and run
// against throwaway git repositories, the same way the build number is tested above.
const git = (cwd, ...args) => execFileSync('git', ['-c', 'core.hooksPath=/dev/null', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', ...args],
  { cwd, encoding: 'utf8' }).trim();

// A repository with one commit per subject, oldest first; returns the commit of each.
function repo(subjects) {
  const dir = mkdtempSync(join(tmpdir(), 'testflight-repo-'));
  git(dir, 'init', '-q');
  const commits = subjects.map(subject => {
    git(dir, 'commit', '-q', '--allow-empty', '-m', subject);
    return git(dir, 'rev-parse', 'HEAD');
  });
  return { dir, commits, cleanup: () => rmSync(dir, { recursive: true, force: true }) };
}

function withRepo(subjects, fn) {
  const r = repo(subjects);
  try { return fn(r); } finally { r.cleanup(); }
}

function inScript(code, { cwd, env = {} } = {}) {
  return execFileSync('bash', ['-c', `${setup}\n${code}`, 'testflight.sh'], { cwd, encoding: 'utf8', env: { ...process.env, ...env } });
}

test('the text lists the titles of the pull requests merged since the previous build, newest first, as written', () => withRepo([
  'chore: before the previous build (#1)',
  'feat(ios): ホームを直す (#2)',
  'fix: 家計簿の合計 (#3)',
], ({ dir, commits }) => {
  assert.equal(inScript(`whats_new_text ${commits[0]} ${commits[2]}`, { cwd: dir }),
    '前回のビルドからの変更:\n- fix: 家計簿の合計 (#3)\n- feat(ios): ホームを直す (#2)');
}));

test('the text skips commits that are not pull requests and reads old-style merge commits', () => withRepo([
  'previous build (#1)',
  'a direct push without a pull request',
  'Merge pull request #7 from someone/branch',
], ({ dir, commits }) => {
  git(dir, 'commit', '-q', '--amend', '--allow-empty', '-m', 'Merge pull request #7 from someone/branch', '-m', 'ホームのタイトル');
  const head = git(dir, 'rev-parse', 'HEAD');
  assert.equal(inScript(`whats_new_text ${commits[0]} ${head}`, { cwd: dir }), '前回のビルドからの変更:\n- ホームのタイトル (#7)');
}));

test('the text says so when nothing was merged since the previous build', () => withRepo(['one (#1)'], ({ dir, commits }) => {
  assert.equal(inScript(`whats_new_text ${commits[0]} ${commits[0]}`, { cwd: dir }), '前回のビルドからマージされた変更はありません。');
}));

test('the text fails when the previous build commit is not in the checkout', () => withRepo(['one (#1)'], ({ dir, commits }) => {
  const result = spawnSync('bash', ['-c', `${setup}\nwhats_new_text 0123456789abcdef0123456789abcdef01234567 ${commits[0]}`, 'testflight.sh'], { cwd: dir, encoding: 'utf8' });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /not in this checkout/);
}));

test('the text stays within the App Store Connect limit and counts the titles it left out', () => {
  const title = n => `feat: ${'あ'.repeat(90)} ${n} (#${n})`;
  const subjects = ['previous build (#1)', ...Array.from({ length: 60 }, (_, i) => title(i + 2))];
  withRepo(subjects, ({ dir, commits }) => {
    const text = inScript(`whats_new_text ${commits[0]} ${commits[commits.length - 1]}`, { cwd: dir, env: { LC_ALL: 'C.UTF-8' } });
    assert.ok([...text].length <= 4000, `${[...text].length} characters`);
    const lines = text.split('\n');
    const shown = lines.filter(line => line.startsWith('- ')).length;
    assert.ok(shown > 0 && shown < 60);
    assert.equal(lines.at(-1), `ほか ${60 - shown} 件`);
    assert.equal(lines[1], `- ${title(61)}`);
  });
});

test('the previous build commit starts at 65b182a and then follows the state file', () => {
  const dir = mkdtempSync(join(tmpdir(), 'testflight-state-'));
  try {
    const env = { KM_TESTFLIGHT_STATE: join(dir, 'nested/last') };
    assert.equal(inScript('whats_new_last_commit', { env }), '65b182a');
    inScript('whats_new_record_commit abc1234 202612011200', { env });
    assert.equal(readFileSync(env.KM_TESTFLIGHT_STATE, 'utf8'), 'abc1234 202612011200\n');
    assert.equal(inScript('whats_new_last_commit', { env }), 'abc1234');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('JSON string literals escape quotes, backslashes and line breaks', () => {
  const text = 'fix: "引用" と \\ と\n2行目\t(#1)';
  const json = inScript('whats_new_json_string "$TEXT"', { env: { TEXT: text } });
  assert.equal(JSON.parse(json), text);
});

test('the API token is an ES256 JWT that the public key verifies', () => {
  const dir = mkdtempSync(join(tmpdir(), 'testflight-jwt-'));
  try {
    const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
    const key = join(dir, 'AuthKey.p8');
    writeFileSync(key, privateKey.export({ type: 'pkcs8', format: 'pem' }));
    // Many signatures, so that the cases where r or s is short or starts with a zero byte are covered.
    for (let i = 0; i < 40; i++) {
      const token = inScript(`whats_new_jwt ${key} KEYID ISSUERID`);
      const [header, payload, signature] = token.split('.');
      assert.deepEqual(JSON.parse(Buffer.from(header, 'base64url')), { alg: 'ES256', kid: 'KEYID', typ: 'JWT' });
      const claims = JSON.parse(Buffer.from(payload, 'base64url'));
      assert.equal(claims.iss, 'ISSUERID');
      assert.equal(claims.aud, 'appstoreconnect-v1');
      assert.equal(claims.exp - claims.iat, 900);
      assert.equal(Buffer.from(signature, 'base64url').length, 64);
      assert.ok(verify('sha256', Buffer.from(`${header}.${payload}`), { key: publicKey, dsaEncoding: 'ieee-p1363' }, Buffer.from(signature, 'base64url')));
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// A fake App Store Connect: answers from a script of responses and records every request.
async function appStoreConnect({ builds = [{ id: 'BUILD1', state: 'VALID' }], localization = null, rejectWrites = 0 } = {}) {
  const requests = [];
  let buildPolls = 0;
  let writes = 0;
  const reply = (res, status, body) => {
    res.writeHead(status, { 'content-type': 'application/json' });
    res.end(JSON.stringify(body, null, 2));
  };
  const server = createServer((req, res) => {
    let body = '';
    req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      const url = new URL(req.url, 'http://localhost');
      requests.push({ method: req.method, path: url.pathname, query: Object.fromEntries(url.searchParams), auth: req.headers.authorization, body: body ? JSON.parse(body) : null });
      if (req.method === 'GET' && url.pathname === '/v1/apps') return reply(res, 200, { data: [{ type: 'apps', id: 'APP1' }] });
      if (req.method === 'GET' && url.pathname === '/v1/builds') {
        const build = builds[Math.min(buildPolls++, builds.length - 1)];
        return reply(res, 200, { data: build ? [{ type: 'builds', id: build.id, attributes: { version: url.searchParams.get('filter[version]'), processingState: build.state } }] : [] });
      }
      if (req.method === 'GET' && url.pathname === '/v1/betaBuildLocalizations') {
        return reply(res, 200, { data: localization ? [{ type: 'betaBuildLocalizations', id: localization }] : [] });
      }
      if (url.pathname.startsWith('/v1/betaBuildLocalizations')) {
        if (writes++ < rejectWrites) return reply(res, 409, { errors: [{ status: '409', code: 'STATE_ERROR' }] });
        return reply(res, req.method === 'POST' ? 201 : 200, { data: {} });
      }
      return reply(res, 404, { errors: [] });
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return { requests, url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise(resolve => server.close(resolve)) };
}

// A real P-256 key in the fixture, so that the script can sign tokens; the fake server does not check them.
function useRealKey(f) {
  const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  writeFileSync(join(f.root, 'home/.appstoreconnect/private_keys/AuthKey_KEY.p8'), privateKey.export({ type: 'pkcs8', format: 'pem' }));
}

// The fixture repository gets a recorded previous build and two pull requests merged after it.
function mergePullRequests(f) {
  const previous = git(f.root, 'rev-parse', 'HEAD');
  for (const subject of ['feat(ios): 一つ目 (#10)', 'fix(ios): 二つ目 (#11)']) {
    git(f.root, 'commit', '-q', '--allow-empty', '-m', subject);
  }
  mkdirSync(join(f.root, 'state'), { recursive: true });
  writeFileSync(f.state, `${previous} 202611292055\n`);
  return git(f.root, 'rev-parse', 'HEAD');
}

const expectedText = '前回のビルドからの変更:\n- fix(ios): 二つ目 (#11)\n- feat(ios): 一つ目 (#10)';

test('an uploaded build gets What to Test created for ja, and the commit is recorded', async () => {
  const f = fixture();
  const asc = await appStoreConnect();
  try {
    useRealKey(f);
    const head = mergePullRequests(f);
    const work = join(f.root, 'work');
    const result = await f.runAsync(['--work-dir', work, '--build-number', '202612011200'], { env: { KM_ASC_API_BASE: asc.url } });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Set What to Test \(ja\) on build 202612011200/);
    assert.equal(readFileSync(join(work, 'whats-new.txt'), 'utf8'), `${expectedText}\n`);
    const [apps, builds, lookup, write] = asc.requests;
    assert.deepEqual(apps.query, { 'filter[bundleId]': 'jp.kakeimatch.ios.test', limit: '1' });
    assert.deepEqual(builds.query, { 'filter[app]': 'APP1', 'filter[version]': '202612011200', limit: '1' });
    assert.deepEqual(lookup.query, { 'filter[build]': 'BUILD1', 'filter[locale]': 'ja', limit: '1' });
    assert.match(apps.auth, /^Bearer [\w-]+\.[\w-]+\.[\w-]+$/);
    assert.equal(write.method, 'POST');
    assert.deepEqual(write.body, { data: { type: 'betaBuildLocalizations', attributes: { locale: 'ja', whatsNew: expectedText },
      relationships: { build: { data: { type: 'builds', id: 'BUILD1' } } } } });
    assert.equal(readFileSync(f.state, 'utf8'), `${head} 202612011200\n`);
  } finally {
    await asc.close();
    f.cleanup();
  }
});

test('an existing ja What to Test is updated, and a build that is still missing is waited for', async () => {
  const f = fixture();
  const asc = await appStoreConnect({ builds: [null, { id: 'BUILD1', state: 'PROCESSING' }, { id: 'BUILD1', state: 'VALID' }], localization: 'LOC1', rejectWrites: 1 });
  try {
    useRealKey(f);
    mergePullRequests(f);
    const result = await f.runAsync(['--work-dir', join(f.root, 'work'), '--build-number', '1'], { env: { KM_ASC_API_BASE: asc.url } });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Waiting for build 1 on App Store Connect \(missing\)/);
    assert.match(result.stdout, /Waiting for build 1 on App Store Connect \(PROCESSING\)/);
    const writes = asc.requests.filter(r => r.method === 'PATCH');
    assert.equal(writes.length, 2);
    assert.deepEqual(writes.at(-1).body, { data: { type: 'betaBuildLocalizations', id: 'LOC1', attributes: { whatsNew: expectedText } } });
    assert.equal(writes.at(-1).path, '/v1/betaBuildLocalizations/LOC1');
  } finally {
    await asc.close();
    f.cleanup();
  }
});

test('a refusal from App Store Connect only warns: the build stays uploaded and the text is kept', async () => {
  const f = fixture();
  const asc = await appStoreConnect({ builds: [{ id: 'BUILD1', state: 'VALID' }], rejectWrites: 1 });
  try {
    useRealKey(f);
    const head = mergePullRequests(f);
    const work = join(f.root, 'work');
    const result = await f.runAsync(['--work-dir', work, '--build-number', '202612011200'], { env: { KM_ASC_API_BASE: asc.url } });
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Uploaded build 202612011200/);
    assert.match(result.stdout, /fix\(ios\): 二つ目 \(#11\)/);
    assert.match(result.stderr, /returned HTTP 409/);
    assert.match(result.stderr, /Warning: What to Test was not set on App Store Connect/);
    assert.equal(readFileSync(join(work, 'whats-new.txt'), 'utf8'), `${expectedText}\n`);
    assert.equal(readFileSync(f.state, 'utf8'), `${head} 202612011200\n`);
  } finally {
    await asc.close();
    f.cleanup();
  }
});

test('a key that cannot sign a token only warns', () => withFixture(f => {
  mergePullRequests(f);
  const result = f.run(['--work-dir', join(f.root, 'work'), '--build-number', '1']);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /Uploaded build 1/);
  assert.match(result.stderr, /Could not sign an App Store Connect API token/);
  assert.match(result.stderr, /Warning: What to Test was not set/);
}));

test('a previous build commit that is not in the checkout skips What to Test but still uploads', () => withFixture(f => {
  mkdirSync(join(f.root, 'state'), { recursive: true });
  writeFileSync(f.state, '0123456789abcdef0123456789abcdef01234567 1\n');
  const result = f.run(['--work-dir', join(f.root, 'work'), '--build-number', '2']);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /Uploaded build 2/);
  assert.match(result.stderr, /is not in this checkout/);
  assert.match(result.stderr, /could not make the What to Test text/);
  assert.equal(existsSync(join(f.root, 'work/whats-new.txt')), false);
  // The build was uploaded, so it is the previous build for the next one.
  assert.equal(readFileSync(f.state, 'utf8').split(' ')[1].trim(), '2');
}));

test('--no-whats-new leaves What to Test alone but still records the build', () => withFixture(f => {
  mergePullRequests(f);
  const result = f.run(['--no-whats-new', '--work-dir', join(f.root, 'work'), '--build-number', '3']);
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(result.stdout, /What to Test/);
  assert.equal(existsSync(join(f.root, 'work/whats-new.txt')), false);
  assert.equal(readFileSync(f.state, 'utf8').split(' ')[1].trim(), '3');
}));

test('--no-upload prints the text but neither calls the API nor records a build', () => withFixture(f => {
  mergePullRequests(f);
  const recorded = readFileSync(f.state, 'utf8');
  const result = f.run(['--no-upload', '--work-dir', join(f.root, 'work'), '--build-number', '4']);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.stdout.includes(expectedText), result.stdout);
  assert.equal(readFileSync(f.state, 'utf8'), recorded);
}));

test('a failed upload does not move the recorded commit or touch What to Test', () => withFixture(f => {
  mergePullRequests(f);
  const recorded = readFileSync(f.state, 'utf8');
  const result = f.run(['--work-dir', join(f.root, 'work'), '--build-number', '5'], { env: { KM_TEST_UPLOAD_RESULT: 'UPLOAD FAILED' } });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Upload failed/);
  assert.doesNotMatch(result.stderr + result.stdout, /Set What to Test|could not be set|was not set/);
  assert.equal(readFileSync(f.state, 'utf8'), recorded);
}));
