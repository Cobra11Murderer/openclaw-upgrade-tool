// A stand-in for the openclaw command: the parts the tool uses, with the real one's output shapes.
// FAKE_MODE makes "backup create" fail ("fail") or write a damaged backup (see make-backup.js).
const fs = require('fs'), path = require('path'), { spawnSync } = require('child_process');
const a = process.argv.slice(2), mode = process.env.FAKE_MODE || '';
if (a[0] === 'backup' && a[1] === 'create') {
  process.stderr.write('openclaw: Retrying with "node" (managed Gateway service).\nBackup progress: stage=plan phase=start\n');
  if (mode === 'fail') { console.log(JSON.stringify({ ok: false, error: { type: 'cli_error', message: 'Invalid config at C:\\x\\openclaw.json: "unexpected" token' } }, null, 2)); process.exit(1); }
  const p2 = n => String(n).padStart(2, '0'), d = new Date();
  const stamp = `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())}T${p2(d.getHours())}-${p2(d.getMinutes())}-${p2(d.getSeconds())}.${String(d.getMilliseconds()).padStart(3, '0')}-06-00`;
  const r = spawnSync(process.execPath, ['--no-warnings', path.join(__dirname, 'make-backup.js'), process.env.USERPROFILE, a[a.indexOf('--output') + 1], stamp, '2026.12.16', mode], { encoding: 'utf8' });
  if (r.status) { process.stderr.write(r.stderr); process.exit(1); }
  console.log(JSON.stringify({ createdAt: d.toISOString(), archivePath: r.stdout.trim(), verified: true }, null, 2));
} else if (a[0] === 'gateway' && a[1] === 'stop') {
  const f = process.env.FAKE_GATEWAY_PID;   // written by the stand-in gateway once it listens
  if (f && fs.existsSync(f)) { try { process.kill(+fs.readFileSync(f, 'utf8').replace(/\D/g, '')); } catch {} fs.rmSync(f); }
  console.log('Gateway stopped.');
} else if (a[0] === 'doctor') console.log('Doctor: nothing to do.');
else console.log('OpenClaw 2026.12.16 (fake)');
