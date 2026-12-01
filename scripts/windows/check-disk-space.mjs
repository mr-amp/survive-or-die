import { statfsSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// A startup preflight, not a reservation or a continuous disk monitor.
export function checkDiskSpace(directory, minimumBytes = 512n * 1024n * 1024n, statfs = statfsSync) {
  if (typeof minimumBytes !== 'bigint' || minimumBytes <= 0n) throw new Error('Invalid disk threshold');
  const { bavail, bsize } = statfs(directory, { bigint: true });
  if (typeof bavail !== 'bigint' || typeof bsize !== 'bigint' || bavail < 0n || bsize <= 0n) {
    throw new Error('Invalid filesystem capacity');
  }
  const availableBytes = bavail * bsize;
  if (availableBytes < minimumBytes) throw new Error(`Insufficient disk space: ${availableBytes} bytes available; ${minimumBytes} required`);
  return availableBytes;
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  if (process.argv.length !== 3) throw new Error('Expected one data directory');
  checkDiskSpace(process.argv[2]);
}
