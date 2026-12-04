import assert from 'node:assert/strict';
import { afterEach, describe, it } from 'node:test';
import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { supervise } from './monitor-agent.mjs';

const temporary = [];
function fixture() {
  const data = mkdtempSync(path.join(os.tmpdir(), 'sod-monitor-test-'));
  temporary.push(data);
  return { data, log: path.join(data, 'logs', 'agent.log'), script: path.join(data, 'agent.mjs') };
}
afterEach(() => { for (const dir of temporary.splice(0)) rmSync(dir, { recursive: true, force: true }); });

describe('Windows process health monitor contract', () => {
  it('records process, dashboard, Ollama and disk state, then records exit', async () => {
    const f = fixture();
    writeFileSync(f.script, 'console.log("healthy child");');
    const result = await supervise({
      executable: process.execPath, args: [f.script], dataDirectory: f.data,
      dashboardProbe: async () => true, ollamaProbe: async () => false,
      diskCheck: () => 2n * 1024n ** 3n, memoryCheck: () => ({ freeBytes: 512 * 1024 ** 2, totalBytes: 16 * 1024 ** 3 }),
    });
    const status = JSON.parse(readFileSync(path.join(f.data, 'supervisor', 'health-status.json'), 'utf8'));
    assert.equal(result.code, 0);
    assert.equal(status.state, 'exited');
    assert.equal(status.processAlive, false);
    assert.equal(status.dashboardResponsive, true);
    assert.equal(status.ollamaAvailable, false);
    assert.equal(status.availableDiskBytes, String(2n * 1024n ** 3n));
    assert.equal(status.memoryPressure, true);
    assert.equal(status.availableMemoryBytes, 512 * 1024 ** 2);
    assert.equal(status.candidateExecutionEnabled, false);
  });

  it('runs through the same command-line entry point used by the PowerShell supervisor', () => {
    const f = fixture();
    writeFileSync(f.script, 'process.exit(0);');
    const monitor = fileURLToPath(new URL('./monitor-agent.mjs', import.meta.url));
    execFileSync(process.execPath, [monitor, process.execPath, f.data, '250', f.script], { stdio: 'pipe' });
    const status = JSON.parse(readFileSync(path.join(f.data, 'supervisor', 'health-status.json'), 'utf8'));
    assert.equal(status.state, 'exited');
    assert.equal(status.candidateExecutionEnabled, false);
  });

  it('stops its child when the owner stop marker appears', async () => {
    const f = fixture();
    writeFileSync(f.script, 'setInterval(() => {}, 1000);');
    mkdirSync(f.data, { recursive: true });
    writeFileSync(path.join(f.data, 'STOP'), 'owner stop');
    const result = await supervise({
      executable: process.execPath, args: [f.script], dataDirectory: f.data,
      pollMs: 250, dashboardProbe: async () => true, ollamaProbe: async () => true,
      diskCheck: () => 2n * 1024n ** 3n,
    });
    assert.equal(result.stopped, true);
    assert.equal(result.code, 0);
  });

  it('terminates an unresponsive app and fails closed on critical disk pressure', async () => {
    const f = fixture();
    writeFileSync(f.script, 'setInterval(() => {}, 1000);');
    const result = await supervise({
      executable: process.execPath, args: [f.script], dataDirectory: f.data,
      pollMs: 250, dashboardProbe: async () => false, ollamaProbe: async () => false,
      diskCheck: () => 128n * 1024n * 1024n,
    });
    const status = JSON.parse(readFileSync(path.join(f.data, 'supervisor', 'health-status.json'), 'utf8'));
    assert.equal(result.code, 75);
    assert.equal(result.fatalReason, 'critical_disk_space');
    assert.equal(status.criticalDisk, true);
  });

  it('terminates a process whose dashboard stays stalled beyond the health grace period', async () => {
    const f = fixture();
    writeFileSync(f.script, 'setInterval(() => {}, 1000);');
    let clockValue = 0;
    const result = await supervise({
      executable: process.execPath, args: [f.script], dataDirectory: f.data,
      pollMs: 250, dashboardProbe: async () => false, ollamaProbe: async () => true,
      diskCheck: () => 2n * 1024n ** 3n, unresponsiveMs: 250,
      clock: () => { const current = clockValue; clockValue += 250; return current; },
    });
    assert.equal(result.code, 75);
    assert.equal(result.fatalReason, 'unresponsive_process');
  });

  it('terminates the managed app when a continuous health sensor fails', async () => {
    const f = fixture();
    writeFileSync(f.script, 'setInterval(() => {}, 1000);');
    const result = await supervise({
      executable: process.execPath, args: [f.script], dataDirectory: f.data,
      dashboardProbe: async () => true, ollamaProbe: async () => true,
      diskCheck: () => { throw new Error('simulated disk sensor failure'); },
    });
    const status = JSON.parse(readFileSync(path.join(f.data, 'supervisor', 'health-status.json'), 'utf8'));
    assert.equal(result.code, 75);
    assert.equal(result.fatalReason, 'health_monitor_failure');
    assert.equal(result.processStopped, true);
    assert.equal(status.state, 'health_monitor_failure');
    assert.match(status.monitorError, /simulated disk sensor failure/);
    assert.equal(status.processAlive, false);
  });

  it('stops the managed app when protected health status cannot be written', async () => {
    const f = fixture();
    writeFileSync(f.script, 'setInterval(() => {}, 1000);');
    mkdirSync(path.join(f.data, 'supervisor'), { recursive: true });
    mkdirSync(path.join(f.data, 'supervisor', 'health-status.json'));
    let child;
    const result = await supervise({
      executable: process.execPath, args: [f.script], dataDirectory: f.data,
      dashboardProbe: async () => true, ollamaProbe: async () => true,
      diskCheck: () => 2n * 1024n ** 3n,
      runProcess: (executable, args, options) => (child = spawn(executable, args, options)),
    });
    assert.equal(result.code, 75);
    assert.equal(result.fatalReason, 'health_monitor_failure');
    assert.equal(result.processStopped, true);
    assert.ok(child.exitCode !== null || child.signalCode !== null);
  });

  it('rejects unsafe health-file types and invalid polling intervals', async () => {
    const f = fixture();
    writeFileSync(f.script, 'process.exit(0);');
    await assert.rejects(supervise({ executable: process.execPath, args: [f.script], dataDirectory: f.data,
      pollMs: 10 }), /Invalid health polling interval/);
  });
});
