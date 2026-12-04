import fs from 'node:fs';
const file = process.env.SOD_TEST_COUNTER;
if (!file) throw new Error('Test counter path is required.');
fs.writeFileSync(file, 'started');
setInterval(() => {}, 1000);
