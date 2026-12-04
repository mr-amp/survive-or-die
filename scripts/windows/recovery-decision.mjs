import { recoveryDelay } from './recovery-policy.mjs';

const [codeText, failuresText, uptimeText, stoppedText] = process.argv.slice(2);
if (!/^-?\d{1,5}$/.test(codeText ?? '') || !/^\d{1,2}$/.test(failuresText ?? '') ||
    !/^\d{1,15}(?:\.\d+)?$/.test(uptimeText ?? '') || !/^(?:true|false)$/.test(stoppedText ?? '')) {
  throw new Error('Expected numeric exit code, failure count, uptime milliseconds and a boolean stop state.');
}
const result = recoveryDelay({
  code: Number(codeText), signal: null, stopped: stoppedText === 'true',
  failures: Number(failuresText), uptimeMs: Number(uptimeText),
});
process.stdout.write(JSON.stringify(result));
