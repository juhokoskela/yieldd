const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { watch } = require('node:fs');
const { mkdtemp, mkdir, writeFile, readFile, stat, rm, chmod, symlink, open, rename } = require('node:fs/promises');
const { createHash } = require('node:crypto');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { createInterface } = require('node:readline');
const { test } = require('node:test');
const { validateConfiguration, runnerEnvironment, runProcess, runListener, verifyArchive, removePrivateDirectory, writableDirectories } = require('./index.cjs');

const name = 'yieldd-bootstrap-test';
const tmp = async (t, prefix = 'yieldd-bootstrap-test-', cleanup = removePrivateDirectory) => {
    const dir = await mkdtemp(join(tmpdir(), prefix));
    if (t) t.after(() => cleanup(dir));
    return dir;
};
const encodeConfig = (settings, files = {}) => Buffer.from(JSON.stringify({
    '.runner': Buffer.from(JSON.stringify(settings)).toString('base64'),
    '.credentials': Buffer.from('{}').toString('base64'),
    ...files,
})).toString('base64');
const configuration = (settings = {}, files = {}) => encodeConfig({ agentName: name, ephemeral: true, workFolder: '_work', ...settings }, files);

function waitForPID(dir, ready, running, signal) {
    return new Promise((resolve, reject) => {
        const finish = (err, val) => {
            watcher.close();
            signal?.removeEventListener('abort', abort);
            err ? reject(err) : resolve(val);
        };
        const check = () => readFile(ready, 'utf8').then(v => {
            if (/^[0-9]+$/u.test(v) && Number(v) > 1) finish(null, Number(v));
        }, () => {});
        const watcher = watch(dir, check);
        watcher.once('error', finish);
        const abort = () => finish(signal.reason);
        signal?.addEventListener('abort', abort, { once: true });
        check();
        running.then(() => finish(new Error('Process exited before readiness')), finish);
    });
}

test('cleanup removes read-only module caches without following symlinks', async t => {
    const fixture = await tmp(t, 'yieldd-cleanup-test-');
    const dir = join(fixture, 'bootstrap'), cache = join(dir, 'home/go/pkg/mod/example@v1'), outside = join(fixture, 'outside');
    await mkdir(cache, { recursive: true });
    await mkdir(outside);
    await writeFile(join(cache, 'LICENSE'), 'read-only module', { mode: 0o444 });
    await writeFile(join(outside, 'sentinel'), 'untouched');
    await symlink(outside, join(cache, 'outside'));
    await chmod(cache, 0o555);
    await chmod(outside, 0o555);
    await removePrivateDirectory(dir);
    await assert.rejects(stat(dir), { code: 'ENOENT' });
    assert.equal(await readFile(join(outside, 'sentinel'), 'utf8'), 'untouched');
    assert.equal((await stat(outside)).mode & 0o777, 0o555);
    await removePrivateDirectory(dir);
});

test('permission repair refuses a final-component symlink', async t => {
    const fixture = await tmp(t, 'yieldd-permissions-test-');
    const outside = join(fixture, 'outside'), link = join(fixture, 'link');
    await mkdir(outside);
    await writeFile(join(outside, 'sentinel'), 'untouched');
    await chmod(outside, 0o555);
    await symlink(outside, link);
    await writableDirectories(link);
    assert.equal((await stat(outside)).mode & 0o777, 0o555);
    assert.equal(await readFile(join(outside, 'sentinel'), 'utf8'), 'untouched');
});

test('permission repair refuses a directory replaced after opening it', async t => {
    const fixture = await tmp(t, 'yieldd-permissions-swap-test-');
    const dir = join(fixture, 'bootstrap'), outside = join(fixture, 'outside'), child = join(outside, 'child');
    await mkdir(dir);
    await mkdir(child, { recursive: true });
    await writeFile(join(child, 'sentinel'), 'untouched');
    await chmod(child, 0o555);
    const handle = await open(dir, 'r'), proto = Object.getPrototypeOf(handle), chmodHandle = proto.chmod;
    await handle.close();
    let swapped = false;
    t.mock.method(proto, 'chmod', async function (mode) {
        await chmodHandle.call(this, mode);
        if (!swapped) { swapped = true; await rename(dir, join(fixture, 'original')); await symlink(outside, dir); }
    });
    await assert.rejects(writableDirectories(dir), /directory changed/u);
    assert.equal((await stat(child)).mode & 0o777, 0o555);
    assert.equal(await readFile(join(child, 'sentinel'), 'utf8'), 'untouched');
});

test('accepts upstream JIT settings while enforcing runner identity and isolation', () => {
    const settings = require('./fixtures/jit-runner-settings.json');
    validateConfiguration(encodeConfig(settings), name);
    for (const Ephemeral of [true, 'True', 'true', 'TRUE', ' True ']) validateConfiguration(encodeConfig({ ...settings, Ephemeral }), name);
    for (const changed of [
        { AgentName: 'other' }, { WorkFolder: '/tmp/shared' },
        ...[false, 'False', 'false', '', null, 'yes'].map(Ephemeral => ({ Ephemeral })),
        { agentName: 'other' }, { ephemeral: false }, { workFolder: '/tmp/shared' },
    ]) assert.throws(() => validateConfiguration(encodeConfig({ ...settings, ...changed }), name), /JIT configuration/);
});

test('accepts only the expected ephemeral runner in a private work directory', () => {
    validateConfiguration(configuration(), name);
    for (const s of [{ agentName: 'other' }, { ephemeral: false }, { workFolder: '/tmp/shared' }]) {
        assert.throws(() => validateConfiguration(configuration(s), name), /JIT configuration/);
    }
    for (const secret of [undefined, '', 'not-config', configuration({}, { '../escape': 'AA==' })]) {
        assert.throws(() => validateConfiguration(secret, name), /JIT configuration/);
    }
    assert.throws(() => validateConfiguration(configuration(), `${name}\n`), /runner-name/);
});

test('child environment is an allowlist, not a copy of bootstrap credentials or contexts', () => {
    const env = runnerEnvironment('/private/home', '/private/tmp');
    assert.deepEqual(Object.keys(env).sort(), ['HOME', 'LANG', 'PATH', 'TEMP', 'TMP', 'TMPDIR']);
    assert.equal(env.HOME, '/private/home');
    assert.equal(env.TMPDIR, '/private/tmp');
});

test('JIT accepts only the expected files with canonical nonempty base64 contents', () => {
    validateConfiguration(configuration({}, { '.credentials_rsaparams': 'e30=' }), name);
    for (const key of ['.env', '.path', '.runner_migrated', '../outside']) {
        assert.throws(() => validateConfiguration(configuration({}, { [key]: 'e30=' }), name), /JIT configuration/);
    }
    for (const val of [undefined, '', 'not-base64', 'e30=!']) {
        assert.throws(() => validateConfiguration(configuration({}, { '.credentials': val }), name), /JIT configuration/);
    }
});

test('archive contents must match the pinned checksum', async t => {
    const path = join(await tmp(t, 'yieldd-bootstrap-test-', d => rm(d, { recursive: true, force: true })), 'archive');
    await writeFile(path, 'runner archive');
    await verifyArchive(path, createHash('sha256').update('runner archive').digest('hex'));
    await assert.rejects(verifyArchive(path, '0'.repeat(64)), /checksum mismatch/);
});

test('supervisor preserves process success and failure without exposing arguments', async () => {
    const options = { env: runnerEnvironment('/tmp', '/tmp'), signal: new AbortController().signal };
    await runProcess(process.execPath, ['-e', `
        const assert = require('node:assert/strict');
        for (const k of ['GITHUB_OUTPUT', 'GITHUB_ENV', 'GITHUB_RUN_ID', 'GITHUB_TOKEN', 'INPUT_JIT-CONFIG']) assert.equal(process.env[k], undefined);
    `], options);
    await assert.rejects(runProcess(process.execPath, ['-e', 'process.exit(7)'], options), /status 7/);
    await assert.rejects(runProcess('/nonexistent-yieldd-test', ['secret'], options), /Failed to launch/);
});

test('an already cancelled request never launches a process', () => {
    const controller = new AbortController(), reason = new Error('cancelled');
    controller.abort(reason);
    assert.throws(() => runProcess('/nonexistent-yieldd-test', [], { env: {}, signal: controller.signal }), err => err === reason);
});

async function fakeListener(t, statuses, { startJob = false } = {}) {
    const runner = await tmp(t, 'yieldd-bootstrap-test-', d => rm(d, { recursive: true, force: true }));
    await mkdir(join(runner, 'bin'));
    await writeFile(join(runner, 'bin/Runner.Listener'), `#!${process.execPath}
        const fs = require('node:fs'), assert = require('node:assert/strict');
        assert.equal(process.argv[2], 'run');
        assert.equal(process.env.ACTIONS_RUNNER_INPUT_JITCONFIG, 'test-only-config');
        const attempts = fs.existsSync('attempts') ? JSON.parse(fs.readFileSync('attempts', 'utf8')) : [];
        attempts.push(Date.now());
        fs.writeFileSync('attempts', JSON.stringify(attempts));
        if (${startJob} && attempts.length === 1) require('node:child_process').execFileSync(process.env.ACTIONS_RUNNER_HOOK_JOB_STARTED);
        process.exit(${JSON.stringify(statuses)}[attempts.length - 1] ?? 7);
    `, { mode: 0o700 });
    return {
        runner, options: { cwd: runner, env: { ACTIONS_RUNNER_INPUT_JITCONFIG: 'test-only-config' } },
        attempts: async () => JSON.parse(await readFile(join(runner, 'attempts'), 'utf8')),
    };
}

test('listener retries status 2 after five seconds using the same runner directory', async t => {
    const { runner, options, attempts } = await fakeListener(t, [2, 0]);
    await runListener(runner, { ...options, signal: AbortSignal.timeout(15000) });
    const started = await attempts();
    assert.equal(started.length, 2);
    assert.ok(started[1] - started[0] >= 5000);
});

test('listener preserves status 2 after picking up its one job', async t => {
    const { runner, options, attempts } = await fakeListener(t, [2, 0], { startJob: true });
    await assert.rejects(runListener(runner, { ...options, signal: AbortSignal.timeout(15000) }), { exitCode: 2 });
    assert.equal((await attempts()).length, 1);
});

test('listener terminal failures do not retry', async t => {
    for (const code of [1, 5, 7]) {
        const { runner, options, attempts } = await fakeListener(t, [code, 0]);
        await assert.rejects(runListener(runner, { ...options, signal: AbortSignal.timeout(15000) }), new RegExp(`status ${code}`));
        assert.equal((await attempts()).length, 1);
    }
});

test('cancellation during listener retry delay preserves its reason and prevents restart', async t => {
    const { runner, options, attempts } = await fakeListener(t, [2, 0]);
    const controller = new AbortController(), reason = new Error('bootstrap deadline reached');
    t.mock.method(console, 'log', msg => { if (msg === 'Runner listener exited with status 2; retrying in five seconds.') setImmediate(() => controller.abort(reason)); });
    const deadline = setTimeout(() => controller.abort(new Error('Retry was not reported')), 10000);
    try {
        await assert.rejects(runListener(runner, { ...options, signal: controller.signal }), err => err === reason);
        assert.equal((await attempts()).length, 1);
    } finally { clearTimeout(deadline); }
});

test('listener retries do not reset the pickup deadline', { timeout: 10000 }, async t => {
    const { runner, options, attempts } = await fakeListener(t, [2, 0]);
    const controller = new AbortController();
    t.mock.timers.enable({ apis: ['setTimeout'] });
    t.mock.method(console, 'log', msg => { if (msg === 'Runner listener exited with status 2; retrying in five seconds.') t.mock.timers.tick(5 * 60 * 1000); });
    try {
        await assert.rejects(runListener(runner, { ...options, signal: controller.signal }), /No job start was observed within five minutes/u);
        assert.equal((await attempts()).length, 1);
    } finally { controller.abort(); }
});

for (const mode of ['idle', 'started', 'marker-removed', 'home-recreated']) {
    const started = mode !== 'idle';
    test(started ? `picked-up job survives an hour and remains cancellable: ${mode}` : 'idle listener stops after five minutes without pickup',
        { timeout: 10000 }, async t => {
        const runner = await mkdtemp(join(tmpdir(), 'yieldd-bootstrap-test-'));
        const controller = new AbortController(), reason = new Error('cancelled by test'), home = join(runner, 'home');
        let running;
        try {
            await mkdir(join(runner, 'bin'));
            await mkdir(home);
            await writeFile(join(runner, 'bin/Runner.Listener'), `#!${process.execPath}
                const fs = require('node:fs');
                process.on('SIGINT', () => process.exit(0));
                if (${started}) require('node:child_process').execFileSync(process.env.ACTIONS_RUNNER_HOOK_JOB_STARTED);
                if (${mode === 'marker-removed'}) fs.rmSync(${JSON.stringify(join(home, 'job-started'))}, { force: true });
                if (${mode === 'home-recreated'}) { fs.rmSync(${JSON.stringify(home)}, { recursive: true }); fs.mkdirSync(${JSON.stringify(home)}); }
                fs.writeFileSync('ready', String(process.pid));
                setInterval(() => {}, 1000);
            `, { mode: 0o700 });
            t.mock.timers.enable({ apis: ['setTimeout'] });
            running = runListener(runner, { cwd: runner, env: { HOME: home }, signal: controller.signal });
            const pid = await waitForPID(runner, join(runner, 'ready'), running);
            const url = (await readFile(join(runner, 'yieldd-job-started.sh'), 'utf8')).match(/http:\/\/127\.0\.0\.1:[0-9]+\/[a-f0-9]+/u)[0];
            assert.equal((await fetch(url + '/invalid', { method: 'POST' })).status, 404);
            assert.equal((await fetch(url)).status, 404);
            t.mock.timers.tick(5 * 60 * 1000 - 1);
            assert.doesNotThrow(() => process.kill(pid, 0));
            t.mock.timers.tick(1);
            if (started) {
                t.mock.timers.tick(60 * 60 * 1000);
                assert.doesNotThrow(() => process.kill(pid, 0));
                controller.abort(reason);
                await assert.rejects(running, err => err === reason);
            } else {
                await assert.rejects(running, /No job start was observed within five minutes/u);
            }
            assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
            await assert.rejects(fetch(url, { method: 'POST', signal: AbortSignal.timeout(1000) }), /fetch failed/u);
        } finally {
            controller.abort(reason);
            t.mock.timers.tick(5000);
            t.mock.timers.reset();
            await running?.catch(() => {});
            await rm(runner, { recursive: true, force: true });
        }
    });
}

test('cancellation escalates for a child ignoring INT and preserves its identity', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'yieldd-bootstrap-test-')), ready = join(dir, 'ready');
    const controller = new AbortController(), reason = new Error('cancelled by test');
    const deadline = setTimeout(() => controller.abort(new Error('test readiness timed out')), 5000);
    let proc;
    try {
        proc = runProcess(process.execPath, ['-e', `
            process.on('SIGINT', () => {});
            require('node:fs').writeFileSync(process.argv[1], String(process.pid));
            setInterval(() => {}, 1000);
        `, ready], { env: runnerEnvironment(dir, dir), signal: controller.signal, graceMilliseconds: 10 });
        const pid = await waitForPID(dir, ready, proc, controller.signal);
        controller.abort(reason);
        await assert.rejects(proc, err => err === reason);
        assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
    } finally {
        clearTimeout(deadline); controller.abort(reason);
        await proc?.catch(() => {});
        await rm(dir, { recursive: true, force: true });
    }
});

test('default cancellation grace leaves time for supervisor cleanup before the outer kill', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'yieldd-bootstrap-test-'));
    const supervisor = spawn(process.execPath, ['-e', `
        const { runProcess } = require(process.argv[1]), { rm } = require('node:fs/promises');
        const controller = new AbortController();
        for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => controller.abort(new Error('cancelled')));
        runProcess(process.execPath, ['-e', \`
            process.on('SIGINT', () => {}); process.on('SIGTERM', () => {});
            console.log(process.pid); setInterval(() => {}, 1000);
        \`], { env: {}, signal: controller.signal })
            .catch(() => { process.exitCode = 1; })
            .finally(() => rm(process.argv[2], { recursive: true, force: true }));
    `, require.resolve('./index.cjs'), dir], { stdio: ['ignore', 'pipe', 'inherit'] });
    const exited = once(supervisor, 'exit'), lines = createInterface({ input: supervisor.stdout });
    const readinessDeadline = setTimeout(() => supervisor.kill('SIGKILL'), 5000);
    let terminate, killTimer, childPID;
    try {
        const [line] = await Promise.race([once(lines, 'line'), exited.then(() => { throw new Error('Supervisor exited before child readiness'); })]);
        assert.match(line, /^[0-9]+$/u);
        childPID = Number(line);
        assert.ok(childPID > 1);
        clearTimeout(readinessDeadline);
        supervisor.kill('SIGINT');
        terminate = setTimeout(() => supervisor.kill('SIGTERM'), 7500);
        killTimer = setTimeout(() => supervisor.kill('SIGKILL'), 10000);
        assert.deepEqual(await exited, [1, null], 'Supervisor must exit before the outer process kills it');
        await assert.rejects(stat(dir), { code: 'ENOENT' });
        assert.throws(() => process.kill(childPID, 0), { code: 'ESRCH' });
    } finally {
        clearTimeout(readinessDeadline); clearTimeout(terminate); clearTimeout(killTimer);
        lines.close(); supervisor.kill('SIGKILL'); await exited;
        if (childPID) { try { process.kill(-childPID, 'SIGKILL'); } catch (e) { if (e.code !== 'ESRCH') throw e; } }
        await rm(dir, { recursive: true, force: true });
    }
});
