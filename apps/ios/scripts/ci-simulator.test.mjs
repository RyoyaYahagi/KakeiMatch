import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmod, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const script = join(dirname(fileURLToPath(import.meta.url)), 'ci-simulator.sh');
const udid = '11111111-2222-3333-4444-555555555555';

// A stand-in for xcrun that behaves like CoreSimulator in the one way that matters here:
// `bootstatus -b` fails with SimError 405 while another `boot` of the same device is still running.
const fakeXcrun = `#!/usr/bin/env bash
echo "$*" >> "$FAKE_DIR/calls"
case "$2" in
  list)
    printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-2":[{"name":"iPhone 17","udid":"${udid}","state":"%s"}]}}\\n' "$FAKE_STATE" ;;
  boot)
    touch "$FAKE_DIR/booting"
    sleep "$FAKE_BOOT_SLEEP"
    rm -f "$FAKE_DIR/booting"
    if [[ "$FAKE_BOOT_RC" != 0 ]]; then echo "Unable to boot device" >&2; fi
    exit "$FAKE_BOOT_RC" ;;
  bootstatus)
    if [[ -e "$FAKE_DIR/booting" ]]; then
      echo "Device boot failed (domain=com.apple.CoreSimulator.SimError, code=405)" >&2
      exit 149
    fi ;;
esac
`;

async function setup(env = {}) {
  const dir = await mkdtemp(join(tmpdir(), 'ci-simulator-'));
  await writeFile(join(dir, 'xcrun'), fakeXcrun);
  await writeFile(join(dir, 'sudo'), '#!/usr/bin/env bash\n');
  await writeFile(join(dir, 'xcodebuild'), '#!/usr/bin/env bash\n');
  for (const name of ['xcrun', 'sudo', 'xcodebuild']) await chmod(join(dir, name), 0o755);
  const full = {
    ...process.env, PATH: `${dir}:${process.env.PATH}`, FAKE_DIR: dir, RUNNER_TEMP: dir,
    GITHUB_ENV: join(dir, 'github-env'), SIMULATOR_ID: udid,
    FAKE_BOOT_SLEEP: '2', FAKE_BOOT_RC: '0', FAKE_STATE: 'Booted', ...env,
  };
  const run = (command) => spawnSync('bash', [script, command], { env: full, encoding: 'utf8' });
  const calls = async () => (await readFile(join(dir, 'calls'), 'utf8').catch(() => '')).trim().split('\n').filter(Boolean);
  return { dir, run, calls, cleanup: () => rm(dir, { recursive: true, force: true }) };
}

test('wait right after start does not boot a second time (SimError 405)', async () => {
  const sim = await setup();
  try {
    assert.equal(sim.run('start').status, 0);
    // Let the boot get going, as it has in CI by the time the wait step starts.
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 300);
    const wait = sim.run('wait');
    assert.equal(wait.status, 0, wait.stderr);
    const calls = await sim.calls();
    assert.equal(calls.filter((call) => call.startsWith('simctl boot ')).length, 1);
    assert.ok(calls.indexOf(`simctl bootstatus ${udid} -b`) > calls.findIndex((call) => call.startsWith('simctl boot ')));
  } finally { await sim.cleanup(); }
});

test('a boot that failed on a device that is not booted still fails the wait', async () => {
  const sim = await setup({ FAKE_BOOT_RC: '149', FAKE_BOOT_SLEEP: '0', FAKE_STATE: 'Shutdown' });
  try {
    assert.equal(sim.run('start').status, 0);
    const wait = sim.run('wait');
    assert.equal(wait.status, 149);
    assert.match(wait.stderr, /Unable to boot device/);
    assert.ok(!(await sim.calls()).some((call) => call.startsWith('simctl bootstatus')));
  } finally { await sim.cleanup(); }
});

test('a boot request that failed but left the device Booted continues to bootstatus', async () => {
  const sim = await setup({ FAKE_BOOT_RC: '149', FAKE_BOOT_SLEEP: '0', FAKE_STATE: 'Booted' });
  try {
    assert.equal(sim.run('start').status, 0);
    const wait = sim.run('wait');
    assert.equal(wait.status, 0, wait.stderr);
    assert.ok((await sim.calls()).includes(`simctl bootstatus ${udid} -b`));
  } finally { await sim.cleanup(); }
});

test('a boot that never finishes fails the wait instead of hanging', async () => {
  const sim = await setup({ FAKE_BOOT_SLEEP: '5', SIMULATOR_BOOT_TIMEOUT: '1' });
  try {
    assert.equal(sim.run('start').status, 0);
    const wait = sim.run('wait');
    assert.equal(wait.status, 1);
    assert.match(wait.stderr, /did not finish within 1 seconds/);
  } finally { await sim.cleanup(); }
});

test('wait without start boots through bootstatus -b as before', async () => {
  const sim = await setup();
  try {
    assert.equal(sim.run('wait').status, 0);
    assert.deepEqual((await sim.calls()).filter((call) => call.startsWith('simctl bootstatus')), [`simctl bootstatus ${udid} -b`]);
  } finally { await sim.cleanup(); }
});
