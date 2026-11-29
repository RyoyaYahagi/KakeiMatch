import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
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
