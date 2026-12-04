import fs from 'node:fs';
const file = process.env.SOD_TEST_COUNTER;
if (!file) throw new Error('Test counter path is required.');
let n = 0;
try { n = Number(fs.readFileSync(file, 'utf8')); } catch {}
n += 1;
fs.writeFileSync(file, String(n));
process.exit(n === 1 ? 17 : 0);
