const { spawn } = require('node:child_process');
const { createHash, randomBytes } = require('node:crypto');
const { createReadStream, constants } = require('node:fs');
const { createServer } = require('node:http');
const { mkdtemp, mkdir, writeFile, access, rm, open, readdir, lstat } = require('node:fs/promises');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

const version = '2.337.0';
const packages = {
    'darwin-x64': ['osx-x64', 'd383f505d7ed041b1873ab68c35dd766fc093f2252330f95bb427be8f2c6dcfc'],
    'darwin-arm64': ['osx-arm64', '5a2cd92908a93d7276a194e1de6008099f3e7946f3f8e14aa7a1a7b4a31fdec2'],
    'linux-x64': ['linux-x64', '70920811a4f8ad4328818682bca5c6469c1c942fab52448868071d0063816613'],
    'linux-arm64': ['linux-arm64', '9b1dc70626422526e3c94767cf024896beb15da5342a3f4819bf2feac13e0393'],
};

function validateConfiguration(encoded, name) {
    if (typeof name !== 'string' || !/^yieldd-bootstrap-[a-z0-9-]+$/u.test(name) ||
        /[^a-z0-9-]/u.test(name) || name.length > 64) {
        throw new Error('runner-name must be a unique yieldd-bootstrap- identifier, at most 64 characters.');
    }
    try {
        const files = JSON.parse(Buffer.from(encoded, 'base64').toString('utf8'));
        const allowed = new Set(['.runner', '.credentials', '.credentials_rsaparams']);
        if (!files || Array.isArray(files) || !Object.hasOwn(files, '.credentials') ||
            Object.entries(files).some(([key, value]) => !allowed.has(key) || typeof value !== 'string' ||
                !value.length || Buffer.from(value, 'base64').toString('base64') !== value)) {
            throw new Error();
        }
        const decoded = JSON.parse(Buffer.from(files['.runner'], 'base64').toString('utf8'));
        const settings = new Map();
        for (const [key, value] of Object.entries(decoded)) {
            // Runner settings are case-insensitive; reject ambiguous aliases before passing the original payload on.
            const property = key.toLowerCase();
            if (settings.has(property)) throw new Error();
            settings.set(property, value);
        }
        const ephemeral = settings.get('ephemeral');
        if (settings.get('agentname') !== name || settings.get('workfolder') !== '_work' ||
            !(ephemeral === true || (typeof ephemeral === 'string' && ephemeral.trim().toLowerCase() === 'true'))) {
            throw new Error();
        }
    } catch {
        throw new Error('JIT configuration must describe the expected ephemeral runner with work folder _work.');
    }
}

function runnerEnvironment(home, temporary) {
    return {
        HOME: home, TMPDIR: temporary, TMP: temporary, TEMP: temporary,
        PATH: '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin',
        LANG: 'en_US.UTF-8',
    };
}

function signalGroup(pid, signal) {
    if (!pid) return;
    try { process.kill(-pid, signal); } catch (error) {
        if (error.code !== 'ESRCH') throw error;
    }
}

function runProcess(executable, args, { cwd, env, signal, graceMilliseconds = 5000 }) {
    signal.throwIfAborted();
    return new Promise((resolve, reject) => {
        const child = spawn(executable, args, { cwd, env, detached: true, stdio: 'inherit' });
        let escalation;
        const stop = () => {
            signalGroup(child.pid, 'SIGINT');
            escalation = setTimeout(() => signalGroup(child.pid, 'SIGKILL'), graceMilliseconds);
        };
        signal.addEventListener('abort', stop, { once: true });
        const finish = error => {
            clearTimeout(escalation);
            signal.removeEventListener('abort', stop);
            if (signal.aborted) reject(signal.reason);
            else if (error) reject(error);
            else resolve();
        };
        child.once('error', () => finish(new Error('Failed to launch a bootstrap process.')));
        child.once('exit', (code, exitSignal) => {
            // The listener can exit while descendants remain; never leave its group running.
            signalGroup(child.pid, 'SIGKILL');
            finish(code === 0 ? null : Object.assign(
                new Error(`Bootstrap process exited with ${exitSignal || `status ${code}`}.`),
                { exitCode: code },
            ));
        });
    });
}

async function verifyArchive(path, expected) {
    const hash = createHash('sha256');
    for await (const chunk of createReadStream(path)) hash.update(chunk);
    if (hash.digest('hex') !== expected) throw new Error('Runner archive checksum mismatch.');
}

async function writableDirectories(path) {
    let directory;
    let entries;
    try {
        // O_NOFOLLOW protects the final component; escaped-process races are out of scope.
        directory = await open(path, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    } catch (error) {
        if (['ENOENT', 'ENOTDIR', 'ELOOP'].includes(error.code)) return;
        throw error;
    }
    try {
        const opened = await directory.stat({ bigint: true });
        await directory.chmod(0o700);
        entries = await readdir(path, { withFileTypes: true });
        const current = await lstat(path, { bigint: true });
        if (current.dev !== opened.dev || current.ino !== opened.ino || !current.isDirectory()) {
            throw new Error('Bootstrap cleanup directory changed; refusing permission repair.');
        }
    } finally {
        await directory.close();
    }
    for (const entry of entries) {
        if (entry.isDirectory()) await writableDirectories(join(path, entry.name));
    }
}

async function removePrivateDirectory(directory) {
    try {
        await rm(directory, { recursive: true, force: true });
    } catch (error) {
        if (!['EACCES', 'EPERM'].includes(error.code)) throw error;
        // Go's module cache deliberately makes its directories read-only.
        await writableDirectories(directory);
        await rm(directory, { recursive: true, force: true });
    }
}

async function runListener(runner, options) {
    options.signal.throwIfAborted();
    const pickup = new AbortController();
    const signal = AbortSignal.any([options.signal, pickup.signal]);
    const path = '/' + randomBytes(32).toString('hex');
    let timer;
    let jobStarted = false;
    const server = createServer({ requestTimeout: 10000, headersTimeout: 5000 }, (request, response) => {
        response.setHeader('Connection', 'close');
        request.resume();
        if (request.method !== 'POST' || request.url !== path) {
            response.writeHead(404).end();
            return;
        }
        if (signal.aborted) {
            response.writeHead(409).end();
            return;
        }
        // Acknowledge only after latching pickup in supervisor state, before job steps can run.
        jobStarted = true;
        clearTimeout(timer);
        response.writeHead(204).end();
    });
    server.on('error', error => pickup.abort(error));
    try {
        await new Promise((resolve, reject) => {
            server.once('error', reject);
            server.listen(0, '127.0.0.1', resolve);
        });
        const hook = join(runner, 'yieldd-job-started.sh');
        await writeFile(hook, `#!/bin/sh
exec /usr/bin/curl --fail --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 10 --request POST 'http://127.0.0.1:${server.address().port}${path}'
`, { mode: 0o700 });
        timer = setTimeout(() => pickup.abort(new Error('No job start was observed within five minutes. This does not prove that the job never started.')), 5 * 60 * 1000);
        await retryListener(runner, {
            ...options, signal,
            env: { ...options.env, ACTIONS_RUNNER_HOOK_JOB_STARTED: hook },
        }, () => jobStarted);
    } finally {
        clearTimeout(timer);
        await new Promise(resolve => {
            server.close(resolve);
            server.closeAllConnections();
        });
    }
}

async function retryListener(runner, options, jobStarted) {
    while (true) {
        try {
            await runProcess(join(runner, 'bin/Runner.Listener'), ['run'], options);
            return;
        } catch (error) {
            if (options.signal.aborted || error.exitCode !== 2 || jobStarted()) throw error;
            console.log('Runner listener exited with status 2; retrying in five seconds.');
            try {
                await delay(5000, undefined, { signal: options.signal });
            } catch (delayError) {
                options.signal.throwIfAborted();
                throw delayError;
            }
            if (jobStarted()) throw error;
        }
    }
}

async function bootstrap(encoded, name, signal) {
    validateConfiguration(encoded, name);
    const selected = packages[`${process.platform}-${process.arch}`];
    if (!selected) throw new Error('This prototype supports Linux and macOS on x64 or ARM64.');
    const directory = await mkdtemp(join(tmpdir(), 'yieldd-bootstrap-'));
    try {
        const home = join(directory, 'home');
        const temporary = join(directory, 'tmp');
        const runner = join(directory, 'runner');
        for (const path of [home, temporary, runner]) await mkdir(path, { mode: 0o700 });
        const env = runnerEnvironment(home, temporary);
        const options = { cwd: runner, env, signal };
        const archive = join(directory, 'runner.tar.gz');
        const [platform, checksum] = selected;
        await runProcess('/usr/bin/curl', [
            '--fail', '--location', '--silent', '--show-error', '--proto', '=https',
            '--connect-timeout', '15', '--max-time', '180', '--output', archive,
            `https://github.com/actions/runner/releases/download/v${version}/actions-runner-${platform}-${version}.tar.gz`,
        ], options);
        await verifyArchive(archive, checksum);
        signal.throwIfAborted();
        await runProcess('/usr/bin/tar', ['-xzf', archive, '-C', runner], options);
        const completedHook = join(directory, 'completed.sh');
        await writeFile(completedHook, '#!/bin/sh\n: > "${0%/*}/job-completed"\n', { mode: 0o700 });
        console.log('Starting one nested runner. The original workflow owns its job logs and conclusion.');
        await runListener(runner, {
            ...options,
            env: {
                ...env,
                // Runner 2.337.0 consumes and removes this variable before executing jobs.
                ACTIONS_RUNNER_INPUT_JITCONFIG: encoded,
                ACTIONS_RUNNER_HOOK_JOB_COMPLETED: completedHook,
            },
        });
        await access(join(directory, 'job-completed'));
        console.log('Nested runner exited after a job. Check the original workflow for its result.');
    } finally {
        await removePrivateDirectory(directory);
    }
}

if (require.main === module) {
    const encoded = process.env['INPUT_JIT-CONFIG'];
    const name = process.env['INPUT_RUNNER-NAME'];
    delete process.env['INPUT_JIT-CONFIG'];
    const controller = new AbortController();
    const interrupt = () => controller.abort(new Error('Bootstrap interrupted.'));
    for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, interrupt);
    bootstrap(encoded, name, controller.signal).catch(error => {
        console.error(error.message);
        process.exitCode = 1;
    }).finally(() => {
        for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.off(signal, interrupt);
    });
}

module.exports = { validateConfiguration, runnerEnvironment, runProcess, runListener, verifyArchive, removePrivateDirectory, writableDirectories };
