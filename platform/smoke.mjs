import { spawn } from 'node:child_process';
import assert from 'node:assert/strict';
const version = process.env.APP_VERSION;
assert.ok(['v1', 'v2'].includes(version));
const child = spawn(process.execPath, ['server.mjs'], {stdio: 'inherit'});
try {
  let ready = false;
  for (let i=0; i<30; i++) {
    try { if ((await fetch('http://127.0.0.1:8080/healthz')).status === 200) { ready=true; break; } }
    catch {}
    await new Promise(resolve => setTimeout(resolve, 200));
  }
  assert.ok(ready);
  const response = await fetch('http://127.0.0.1:8080/version');
  assert.equal(await response.text(), 'node:' + version);
  assert.equal((await fetch('http://127.0.0.1:8080/absent')).status, 404);
  console.log('PASS: image HTTP test');
} finally {
  child.kill();
}
