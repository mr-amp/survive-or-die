import test from 'node:test';
import assert from 'node:assert/strict';
import { recoveryDelay } from './recovery-policy.mjs';
const base = {code:1,signal:null,stopped:false,failures:0,uptimeMs:100};
test('backs off and stops after five retries',()=>{
 let failures=0;
 for(const delayMs of [60000,120000,240000,480000,900000]) {
  const result=recoveryDelay({...base,failures}); assert.equal(result.delayMs,delayMs); failures=result.failures;
 }
 assert.equal(recoveryDelay({...base,failures}),null);
});
test('stable run resets crash budget',()=>assert.deepEqual(recoveryDelay({...base,failures:5,uptimeMs:1800000}),{failures:1,delayMs:60000}));
test('clean exit, signal and owner stop never retry',()=>{
 for(const change of [{code:0},{signal:'SIGTERM'},{stopped:true},{code:null}]) assert.equal(recoveryDelay({...base,...change}),null);
});
test('invalid state rejected',()=>assert.throws(()=>recoveryDelay({...base,failures:-1})));
