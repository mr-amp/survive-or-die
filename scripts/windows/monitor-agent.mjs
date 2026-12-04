import { execFile as execFileCallback, spawn } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, readFileSync, renameSync, statfsSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { freemem, totalmem } from 'node:os';
import { promisify } from 'node:util';

const MAX_LINE = 16_000;
const MIN_FREE_BYTES = 512n * 1024n * 1024n;
const WARNING_FREE_BYTES = 1024n * 1024n * 1024n;
const WARNING_FREE_MEMORY_BYTES = 1024 * 1024 * 1024;
const execFile = promisify(execFileCallback);

async function terminateProcessTree(child) {
  if (!child.pid || child.exitCode !== null || child.signalCode !== null) return;
  if (process.platform === 'win32') {
    try {
      const systemRoot = process.env.SystemRoot || process.env.WINDIR;
      if (!systemRoot) throw new Error('Windows system directory is unavailable.');
      const taskkillPath = resolve(systemRoot, 'System32', 'taskkill.exe');
      if (!existsSync(taskkillPath)) throw new Error('Windows taskkill utility is unavailable in System32.');
      await execFile(taskkillPath, ['/PID', String(child.pid), '/T', '/F'], { windowsHide: true, timeout: 5000 });
      return;
    } catch { /* fall back to terminating the direct child */ }
  }
  child.kill();
}

function waitForChildClose(child, timeoutMs) {
  return new Promise(resolveWait => {
    if (child.exitCode !== null || child.signalCode !== null) {
      resolveWait({ code: child.exitCode ?? 1, signal: child.signalCode ?? null });
      return;
    }
    const timer = setTimeout(() => finish(null), timeoutMs);
    function finish(value) { clearTimeout(timer); child.off('close', onClose); resolveWait(value); }
    function onClose(code, signal) { finish({ code: Number.isInteger(code) ? code : 1, signal: signal ?? null }); }
    child.once('close', onClose);
    if (child.exitCode !== null || child.signalCode !== null) onClose(child.exitCode, child.signalCode);
  });
}

function safeFile(file) {
  try {
    const stat = lstatSync(file);
    if (!stat.isFile() || stat.isSymbolicLink()) throw new Error(`Unsafe health/log path: ${file}`);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
}

function writeStatus(file, status) {
  safeFile(file);
  const temporary = `${file}.tmp-${process.pid}-${Date.now()}`;
  writeFileSync(temporary, JSON.stringify(status), { flag: 'wx', mode: 0o600 });
  if (existsSync(file)) { safeFile(file); unlinkSync(file); }
  renameSync(temporary, file);
}

function diskAvailable(directory, statfs = statfsSync) {
  const value = statfs(directory, { bigint: true });
  return value.bavail * value.bsize;
}

function emitLine(source, value) {
  const line = String(value).slice(0, MAX_LINE) + (String(value).length > MAX_LINE ? ' [line truncated]' : '');
  const record = `[${new Date().toISOString()}] [${source}] ${line}`;
  process.stdout.write(record + '\n');
}

async function probe(url, timeoutMs = 1800, acceptedStatuses = [200, 401]) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const response = await fetch(url, { signal: controller.signal, redirect: 'manual' });
    return acceptedStatuses.includes(response.status);
  } catch { return false; }
  finally { clearTimeout(timer); }
}

export async function supervise({ executable, args, dataDirectory, pollMs = 30_000,
  dashboardUrl, ollamaUrl = 'http://127.0.0.1:11434/api/tags',
  diskCheck = diskAvailable, dashboardProbe = probe, ollamaProbe = probe, runProcess = spawn,
  terminate = terminateProcessTree,
  memoryCheck = () => ({ freeBytes: freemem(), totalBytes: totalmem() }),
  clock = Date.now, unresponsiveMs = 5 * 60_000 }) {
  if (!Number.isSafeInteger(pollMs) || pollMs < 250 || pollMs > 300_000) throw new Error('Invalid health polling interval.');
  const data = resolve(dataDirectory);
  if (!dashboardUrl) {
    let port = 41555;
    try {
      const config = JSON.parse(readFileSync(resolve(data, 'automaton.json'), 'utf8'));
      if (Number.isInteger(config.dashboardPort) && config.dashboardPort >= 1024 && config.dashboardPort <= 65535) port = config.dashboardPort;
    } catch (error) { if (error.code !== 'ENOENT') throw new Error('Dashboard configuration is invalid; health monitor will not guess a port.'); }
    dashboardUrl = `http://127.0.0.1:${port}/api/status`;
  }
  const statusFile = resolve(data, 'supervisor', 'health-status.json');
  mkdirSync(dirname(statusFile), { recursive: true });
  const child = runProcess(executable, args, { cwd: process.cwd(), windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
  let exit = null;
  let lastDashboard = null;
  let lastOllama = null;
  let lastMemoryPressure = null;
  let dashboardUnhealthySince = null;
  let stoppedByOwner = false;
  let fatalReason = null;
  let stdout = '';
  let stderr = '';
  const consume = (source, chunk) => {
    const key = source === 'stdout' ? 'stdout' : 'stderr';
    const value = (key === 'stdout' ? stdout : stderr) + String(chunk);
    const lines = value.split(/\r?\n/);
    const remainder = lines.pop() ?? '';
    if (key === 'stdout') stdout = remainder.slice(-MAX_LINE); else stderr = remainder.slice(-MAX_LINE);
    for (const line of lines) if (line) emitLine(source, line);
  };
  child.stdout?.on('data', chunk => consume('stdout', chunk));
  child.stderr?.on('data', chunk => consume('stderr', chunk));
  const closed = new Promise((resolveClose, rejectClose) => {
    child.once('error', rejectClose);
    child.once('close', (code, signal) => {
      if (stdout) emitLine('stdout', stdout);
      if (stderr) emitLine('stderr', stderr);
      resolveClose({ code: Number.isInteger(code) ? code : 1, signal: signal ?? null });
    });
  });
  let processAlive = true;
  closed.then(() => { processAlive = false; }).catch(() => { processAlive = false; });
  const startedAt = new Date().toISOString();
  let monitorFailure = null;
  while (processAlive) {
    try {
      const freeBytes = diskCheck(data);
      let ownerStopped = false;
      try { const stop = lstatSync(resolve(data, 'STOP')); ownerStopped = stop.isFile() && !stop.isSymbolicLink(); }
      catch (error) { if (error.code !== 'ENOENT') throw error; }
      const [dashboard, ollama] = await Promise.all([
        dashboardProbe(dashboardUrl, 1800, [200, 401]),
        ollamaProbe(ollamaUrl, 1800, [200]),
      ]);
      const memory = memoryCheck();
      const memoryPressure = !Number.isSafeInteger(memory.freeBytes) || memory.freeBytes < WARNING_FREE_MEMORY_BYTES;
      if (dashboard !== lastDashboard) {
        emitLine('health', dashboard ? 'Dashboard endpoint is responsive.' : 'Dashboard endpoint is not responding.');
        lastDashboard = dashboard;
      }
      if (dashboard) dashboardUnhealthySince = null;
      else if (!dashboardUnhealthySince) dashboardUnhealthySince = clock();
      if (ollama !== lastOllama) {
        emitLine('health', ollama ? 'Local Ollama endpoint is available.' : 'Local Ollama endpoint is unavailable; inference may fail until it recovers.');
        lastOllama = ollama;
      }
      if (memoryPressure !== lastMemoryPressure) {
        if (memoryPressure) emitLine('health', `Low system memory warning: ${memory.freeBytes} bytes are available.`);
        lastMemoryPressure = memoryPressure;
      }
      if (freeBytes < WARNING_FREE_BYTES) emitLine('health', `Low disk warning: ${freeBytes} bytes are available.`);
      if (freeBytes < MIN_FREE_BYTES) fatalReason = 'critical_disk_space';
      if (ownerStopped) { stoppedByOwner = true; fatalReason = 'owner_stop'; }
      if (dashboardUnhealthySince && clock() - dashboardUnhealthySince >= unresponsiveMs) fatalReason = 'unresponsive_process';
      writeStatus(statusFile, {
        format: 1, updatedAtUtc: new Date().toISOString(), startedAtUtc: startedAt,
        processId: child.pid ?? null, processAlive, dashboardResponsive: dashboard,
        ollamaAvailable: ollama, availableDiskBytes: freeBytes.toString(),
        availableMemoryBytes: memory.freeBytes, totalMemoryBytes: memory.totalBytes, memoryPressure,
        lowDisk: freeBytes < WARNING_FREE_BYTES, criticalDisk: freeBytes < MIN_FREE_BYTES,
        ownerStop: stoppedByOwner, state: fatalReason ?? 'healthy', candidateExecutionEnabled: false,
      });
      if (fatalReason) {
        await terminate(child);
        break;
      }
      await new Promise(resolveWait => {
        const timer = setTimeout(finish, pollMs);
        function finish() { clearTimeout(timer); child.off('close', finish); resolveWait(); }
        child.once('close', finish);
      });
    } catch (error) {
      monitorFailure = error instanceof Error ? error.message.slice(0, 500) : 'Unknown health monitor failure';
      fatalReason = 'health_monitor_failure';
      emitLine('health', `Health monitoring failed; terminating the managed application process. ${monitorFailure}`);
      try { await terminate(child); } catch { child.kill(); }
      break;
    }
  }
  if (fatalReason) {
    let exitResult = await waitForChildClose(child, 5_000);
    if (!exitResult) {
      try { await terminate(child); } catch { /* use the direct-child fallback below */ }
      child.kill();
      exitResult = await waitForChildClose(child, 5_000);
    }
    const processStopped = exitResult !== null || child.exitCode !== null || child.signalCode !== null;
    if (!processStopped) {
      fatalReason = 'process_termination_failed';
      emitLine('health', 'The managed process did not confirm termination after two bounded stop attempts.');
    }
    let finalMemory = { freeBytes: 0, totalBytes: 0 };
    try { finalMemory = memoryCheck(); } catch { /* retain fail-closed telemetry defaults */ }
    let finalDiskBytes = null;
    try { finalDiskBytes = diskCheck(data).toString(); } catch { /* preserve termination even if the disk sensor stays unavailable */ }
    try { writeStatus(statusFile, {
      format: 1, updatedAtUtc: new Date().toISOString(), startedAtUtc: startedAt,
      processId: child.pid ?? null, processAlive: !processStopped, dashboardResponsive: lastDashboard,
      ollamaAvailable: lastOllama, availableDiskBytes: finalDiskBytes,
      availableMemoryBytes: finalMemory.freeBytes, totalMemoryBytes: finalMemory.totalBytes,
      memoryPressure: finalMemory.freeBytes < WARNING_FREE_MEMORY_BYTES,
      lowDisk: false, criticalDisk: fatalReason === 'critical_disk_space',
      ownerStop: stoppedByOwner, state: fatalReason, monitorError: monitorFailure,
      candidateExecutionEnabled: false,
    }); } catch (error) {
      const message = error instanceof Error ? error.message.slice(0, 500) : 'unknown status write failure';
      emitLine('health', `The managed process was stopped, but final health status could not be persisted: ${message}`);
    }
    return { code: stoppedByOwner && processStopped ? 0 : 75, signal: null, stopped: stoppedByOwner, fatalReason, processStopped };
  }
  const result = await closed;
  let finalMemory = { freeBytes: 0, totalBytes: 0 };
  try { finalMemory = memoryCheck(); } catch { /* the child has already exited */ }
  let finalDiskBytes = null;
  try { finalDiskBytes = diskCheck(data).toString(); } catch { /* the child has already exited */ }
  try { writeStatus(statusFile, {
    format: 1, updatedAtUtc: new Date().toISOString(), startedAtUtc: startedAt,
    processId: child.pid ?? null, processAlive: false, dashboardResponsive: lastDashboard,
    ollamaAvailable: lastOllama, availableDiskBytes: finalDiskBytes,
    availableMemoryBytes: finalMemory.freeBytes, totalMemoryBytes: finalMemory.totalBytes,
    memoryPressure: finalMemory.freeBytes < WARNING_FREE_MEMORY_BYTES,
    lowDisk: false, criticalDisk: false, ownerStop: false, state: 'exited',
    exitCode: result.code, candidateExecutionEnabled: false,
  }); } catch (error) {
    const message = error instanceof Error ? error.message.slice(0, 500) : 'unknown status write failure';
    emitLine('health', `Application exited, but final health status could not be persisted: ${message}`);
  }
  return result;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const [executable, dataDirectory, pollText, ...args] = process.argv.slice(2);
  const pollMs = Number(pollText);
  if (!executable || !dataDirectory || !Number.isSafeInteger(pollMs) || !args.length) {
    throw new Error('Usage: monitor-agent.mjs <node-executable> <data-directory> <poll-ms> <agent-script> [args...]');
  }
  const result = await supervise({ executable, args, dataDirectory, pollMs });
  process.exitCode = result.code;
}
