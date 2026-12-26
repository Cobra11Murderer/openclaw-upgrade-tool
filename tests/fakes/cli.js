// A stand-in for the openclaw command: the parts the tool uses, with the real one's output shapes.
// FAKE_DOCTOR=migrate: doctor gives the agent's database the format the installed version knows.
// FAKE_MODE makes "backup create" fail ("fail") or write a damaged backup (see make-backup.js).
const fs = require('fs'), path = require('path'), { spawnSync } = require('child_process');
const installed = () => { try { return JSON.parse(fs.readFileSync(path.join(process.env.APPDATA, 'npm', 'node_modules', 'openclaw', 'package.json'), 'utf8')); } catch { return {}; } };
const a = process.argv.slice(2), mode = process.env.FAKE_MODE || '', mode2 = process.env.FAKE_DOCTOR || '';
if (a[0] === 'backup' && a[1] === 'create') {
  fs.writeFileSync(path.join(process.env.USERPROFILE, 'backup-args.txt'), a.join(' '));
  process.stderr.write('openclaw: Retrying with "node" (managed Gateway service).\nBackup progress: stage=plan phase=start\n');
  // With a slow doctor the backup takes its time too: steps under a second aren't listed in the tool's summary.
  if (mode2 === 'slow') Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 1500);
  if (mode === 'fail') { console.log(JSON.stringify({ ok: false, error: { type: 'cli_error', message: 'Invalid config at C:\\x\\openclaw.json: "unexpected" token' } }, null, 2)); process.exit(1); }
  const p2 = n => String(n).padStart(2, '0'), d = new Date();
  const stamp = `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())}T${p2(d.getHours())}-${p2(d.getMinutes())}-${p2(d.getSeconds())}.${String(d.getMilliseconds()).padStart(3, '0')}-06-00`;
  const r = spawnSync(process.execPath, ['--no-warnings', path.join(__dirname, 'make-backup.js'), process.env.USERPROFILE, a[a.indexOf('--output') + 1], stamp, installed().version || '2026.12.16', mode], { encoding: 'utf8' });
  if (r.status) { process.stderr.write(r.stderr); process.exit(1); }
  console.log(JSON.stringify({ createdAt: d.toISOString(), archivePath: r.stdout.trim(), verified: true }, null, 2));
} else if (a[0] === 'gateway' && a[1] === 'stop') {
  const f = process.env.FAKE_GATEWAY_PID;   // written by the stand-in gateway once it listens
  if (f && fs.existsSync(f)) { try { process.kill(+fs.readFileSync(f, 'utf8').replace(/\D/g, '')); } catch {} fs.rmSync(f); }
  console.log('Gateway stopped.');
} else if (a[0] === 'channels' && a[1] === 'status') {
  // FAKE_CHANNELS: "discord=ok;telegram=busy;slack=The token was refused", "down" (no gateway) or "starting".
  const f = process.env.FAKE_CHANNELS || '', acc = {}, labels = {};
  if (f === 'down') console.log(JSON.stringify({ gatewayReachable: false, configOnly: true, configuredChannels: ['discord'] }, null, 2));
  else if (f === 'starting') console.log(JSON.stringify({ status: 'starting', startupPhase: 'plugins' }));
  else {
    for (const m of f.matchAll(/(\w+)=([^;]*)/g)) {
      const up = /^(ok|busy)$/.test(m[2]); labels[m[1]] = m[1][0].toUpperCase() + m[1].slice(1);
      acc[m[1]] = [{ accountId: 'default', enabled: m[2] !== 'off', configured: true, running: up, connected: up, lifecycle: up ? 'ready' : 'blocked', busy: m[2] === 'busy', lastError: up ? null : m[2] }];
    }
    console.log(JSON.stringify({ ts: 1, channelLabels: labels, channelAccounts: acc }, null, 2));
  }
} else if (a[0] === 'cron' && a[1] === 'list') {
  // FAKE_JOBS: "Morning brief=ok;Backup=fail 3 The model is gone;Old=blocked;Clock=stopped;Paused=off;Long=running", or "down".
  const jobs = [...(process.env.FAKE_JOBS || '').matchAll(/([^;=]+)=([^;]*)/g)].map((m, i) => {
    const f = m[2].match(/^fail (\d+) (.*)$/), off = /^(off|stopped)$/.test(m[2]);
    return { id: 'job-' + m[1].replace(/\W/g, ''), displayName: i % 2 ? '' : m[1], name: i % 2 ? m[1] : 'internal-' + i, enabled: !off, reauthorizationRequired: m[2] === 'blocked', status: off ? 'disabled' : m[2] === 'running' ? 'running' : f ? 'error' : 'ok',
      state: { lastRunStatus: f ? 'error' : 'ok', consecutiveErrors: f ? +f[1] : 0, ...(f && { lastError: f[2] }), ...(m[2] === 'stopped' && { autoDisabled: { reason: 'schedule-errors' } }) } };
  });
  console.log(process.env.FAKE_JOBS === 'down' ? JSON.stringify({ ok: false, error: { message: 'gateway not reachable' } }) : JSON.stringify({ jobs, total: jobs.length, hasMore: false }, null, 2));
} else if (a[0] === 'security' && a[1] === 'audit') {
  // FAKE_AUDIT: "gateway.bind_no_auth=critical;something.new=warn", "down", or "slow" (a minute, and no answer). It writes to stderr too, like the real one.
  console.error('[plugins] a line that is no part of the answer');
  const findings = [...(process.env.FAKE_AUDIT || '').matchAll(/([^;=]+)=([^;]*)/g)].map(m => ({ checkId: m[1], severity: m[2], title: `Title of ${m[1]}`, detail: `Detail of ${m[1]}, seen ${process.pid} times.`, ...(m[2] !== 'info' && { remediation: `Do something about ${m[1]}.` }) }));
  if (process.env.FAKE_AUDIT === 'slow') setTimeout(() => {}, 60000);
  else if (process.env.FAKE_AUDIT !== 'down') console.log(JSON.stringify({ ts: 1, summary: { critical: 0, warn: 0, info: 0 }, findings }, null, 2));
} else if (a[0] === 'plugins' && a[1] === 'update') {
  // FAKE_PLUGINS: "fail", or it gets the release that goes with the installed version, as the real one does: into
  // a folder of its own, with a marker next to the one before. It refuses while the gateway runs.
  fs.appendFileSync(path.join(process.env.USERPROFILE, 'plugins-args.txt'), a.join(' ') + '\n');
  const g = process.env.FAKE_GATEWAY_PID, dir = path.join(process.env.USERPROFILE, '.openclaw', 'npm', 'projects'), v = installed().version;
  if (g && fs.existsSync(g)) { console.error('plugins update requires exclusive offline state ownership'); process.exit(1); }
  console.log('Plugin runtime compatibility: [host-patch] x@1.0.0 index.js:1:1: Changes process-wide behavior.');
  if (process.env.FAKE_PLUGINS === 'fail') { console.error('npm error code E404'); process.exit(1); }
  for (const d of fs.readdirSync(dir)) if (!fs.existsSync(path.join(dir, d, '.openclaw-retained-npm-installs'))) {
    const to = path.join(dir, d.split('__')[0] + '__openclaw-generation__g-' + v); if (to === path.join(dir, d)) continue;
    fs.cpSync(path.join(dir, d), to, { recursive: true }); fs.mkdirSync(path.join(dir, d, '.openclaw-retained-npm-installs'));
    const f = path.join(to, 'node_modules', '@openclaw', 'discord', 'package.json'), j = JSON.parse(fs.readFileSync(f, 'utf8').replace(/^\uFEFF/, ''));
    j.version = v; j.openclaw.compat.pluginApi = '>=' + v; fs.writeFileSync(f, JSON.stringify(j)); console.log(`Updated discord to ${v}.`);
  }
} else if (a[0] === 'config' && a[1] === 'validate' && process.env.FAKE_CONFIG) {
  console.error(process.env.FAKE_CONFIG); process.exit(1);
} else if (a[0] === 'doctor') {
  // What the tool tells the watchdog while it's at work.
  const w = path.join(process.env.USERPROFILE, '.openclaw', 'upgrade-tool-at-work.json'); fs.writeFileSync(path.join(process.env.USERPROFILE, 'at-work.txt'), fs.existsSync(w) ? fs.readFileSync(w, 'utf8') : 'nothing');
  // FAKE_DOCTOR=slow: like the real one, minutes of nothing between two lines (here: 12 seconds).
  const db = path.join(process.env.USERPROFILE, '.openclaw', 'agents', 'main', 'agent', 'openclaw-agent.sqlite'), knows = ((installed().openclaw || {}).schemaVersions || {}).agent;
  if (mode2 === 'migrate' && knows && fs.existsSync(db)) { const { DatabaseSync } = require('node:sqlite'), d = new DatabaseSync(db); if (d.prepare('pragma user_version').get().user_version < knows) { d.exec('pragma user_version=' + knows); console.log(`|  Moved the database to format ${knows}.  |`); } d.close(); }
  // FAKE_DOCTOR=starts: the real one can start the gateway again before the tool does.
  if (mode2 === 'starts') {
    spawnSync(process.execPath, [path.join(process.env.USERPROFILE, 'start-gateway.js')]);
    for (let i = 0; i < 200 && !fs.existsSync(process.env.FAKE_GATEWAY_PID); i++) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 100);   // and waits until it answers
  }
  // FAKE_DOCTOR=steps: 2026.12.20 names its steps, and says every 10 seconds how long the one it's in has taken.
  if (mode2 === 'steps') { console.log('  Doctor: startup\nDoctor: Config repairs'); setTimeout(() => console.log('Doctor: Config repairs (6s elapsed)\nDoctor: config flow (6s elapsed)'), 6000); setTimeout(() => console.log('Doctor: something new\nDoctor: Skills'), 12000); }
  else if (mode2 !== 'slow') console.log('Doctor: nothing to do.');
  else { console.log('o  First look -----+'); setTimeout(() => { console.log('o  Doctor changes -----+\n|  Moved the database.  |'); }, 12000); }
} else {
  console.log(process.env.FAKE_VERSION_SAYS || `OpenClaw ${installed().version || '2026.12.16'} (fake)`);
}
