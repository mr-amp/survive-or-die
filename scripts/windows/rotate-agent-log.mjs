import { lstatSync, renameSync, unlinkSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// Called before launching the agent, never while its log writer is active.
export function rotateAgentLog(file, maxBytes = 10 * 1024 * 1024, keep = 3) {
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 1 || !Number.isSafeInteger(keep) || keep < 1 || keep > 10) {
    throw new Error('Invalid log retention settings');
  }
  function inspect(path) {
    try {
      const stat = lstatSync(path);
      if (!stat.isFile() || stat.isSymbolicLink()) throw new Error('Unexpected log file type');
      return stat;
    } catch (error) {
      if (error.code === 'ENOENT') return null;
      throw error;
    }
  }
  const paths = [file, ...Array.from({ length: keep }, (_, i) => `${file}.${i + 1}`)];
  const stats = paths.map(inspect);
  if (!stats[0] || stats[0].size < maxBytes) return false;
  if (stats[keep]) unlinkSync(paths[keep]);
  for (let i = keep - 1; i >= 0; i--) {
    if (stats[i]) renameSync(paths[i], paths[i + 1]);
  }
  return true;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  if (process.argv.length !== 3) throw new Error('Expected one agent log path');
  rotateAgentLog(process.argv[2]);
}
