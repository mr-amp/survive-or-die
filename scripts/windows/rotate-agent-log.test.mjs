import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { rotateAgentLog } from './rotate-agent-log.mjs';
function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'sod-log-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return join(dir, 'agent.log');
}
test('missing and small logs are unchanged', t => {
  const file = fixture(t);
  assert.equal(rotateAgentLog(file, 4), false);
  writeFileSync(file, 'abc');
  assert.equal(rotateAgentLog(file, 4), false);
  assert.equal(readFileSync(file, 'utf8'), 'abc');
});
test('rotation preserves newest three generations', t => {
  const file = fixture(t);
  for (const value of ['aaaa', 'bbbb', 'cccc', 'dddd']) {
    writeFileSync(file, value);
    assert.equal(rotateAgentLog(file, 4), true);
  }
  assert.equal(existsSync(file), false);
  assert.deepEqual([1,2,3].map(i => readFileSync(`${file}.${i}`, 'utf8')), ['dddd','cccc','bbbb']);
  assert.equal(existsSync(`${file}.4`), false);
});
test('unexpected archive type fails before deleting anything', t => {
  const file = fixture(t);
  writeFileSync(file, 'aaaa');
  mkdirSync(`${file}.2`);
  assert.throws(() => rotateAgentLog(file, 4), /Unexpected/);
  assert.equal(readFileSync(file, 'utf8'), 'aaaa');
});
test('invalid retention is rejected', t => {
  assert.throws(() => rotateAgentLog(fixture(t), 0), /Invalid/);
});
