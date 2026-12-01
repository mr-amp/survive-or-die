// Bounded crash recovery; successful exits and operator stops are terminal.
export function recoveryDelay({ code, signal, stopped, failures, uptimeMs }) {
  if (stopped || signal || code === 0 || !Number.isInteger(code)) return null;
  if (!Number.isSafeInteger(failures) || failures < 0 || !Number.isFinite(uptimeMs) || uptimeMs < 0) throw new Error('Invalid recovery state');
  const count = uptimeMs >= 30 * 60_000 ? 0 : failures;
  if (count >= 5) return null;
  return { failures: count + 1, delayMs: Math.min(60_000 * 2 ** count, 15 * 60_000) };
}
