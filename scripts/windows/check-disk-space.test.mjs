import { test } from 'node:test';
import assert from 'node:assert/strict';
import { tmpdir } from 'node:os';
import { checkDiskSpace } from './check-disk-space.mjs';
const capacity = (bavail, bsize) => () => ({ bavail, bsize });
test('uses available blocks and permits exact threshold', () => {
  assert.equal(checkDiskSpace('.', 4096n, capacity(1n, 4096n)), 4096n);
});
test('rejects low space', () => {
  assert.throws(() => checkDiskSpace('.', 4097n, capacity(1n, 4096n)), /Insufficient/);
});
test('rejects invalid threshold and capacity', () => {
  assert.throws(() => checkDiskSpace('.', 0n), /Invalid/);
  assert.throws(() => checkDiskSpace('.', 1n, capacity(-1n, 4096n)), /Invalid/);
  assert.throws(() => checkDiskSpace('.', 1n, capacity(1n, 0n)), /Invalid/);
});
test('propagates filesystem errors', () => {
  assert.throws(() => checkDiskSpace('.', 1n, () => { throw new Error('unavailable'); }), /unavailable/);
});
test('reads real temporary filesystem capacity', () => {
  assert.ok(checkDiskSpace(tmpdir(), 1n) >= 1n);
});
