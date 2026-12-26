// A stand-in for npm: "prefix -g", "view openclaw[@extended-stable] version" (and "versions") and "install -g [--prefix <folder>] openclaw@<version>", which puts a tiny
// OpenClaw where npm would. FAKE_NPM: "fail" ends with an error, "broken" installs one that can't start.
// Like the real one, a version says which database formats it knows: agents' 47 up to 2026.12.17, 48 from then on.
// FAKE_NEWEST: what "view openclaw version" says instead of the newest of its own.
// It keeps programs in %APPDATA%\npm, or where "config set prefix" (in ~\.npmrc) or FAKE_NPM_PREFIX says. FAKE_LAUNCHERS=real: launchers that work.
// Every install is noted in %USERPROFILE%\npm.txt, and whether the stand-in gateway was running then.
const fs = require('fs'), path = require('path');
const a = process.argv.slice(2), mode = process.env.FAKE_NPM || '', rc = path.join(process.env.USERPROFILE, '.npmrc');
const set = fs.existsSync(rc) && /^prefix=(.*)$/m.exec(fs.readFileSync(rc, 'utf8')), home = set ? set[1].trim() : (process.env.FAKE_NPM_PREFIX || path.join(process.env.APPDATA, 'npm')).replace(/\\$/, '');
const all = ['2026.12.15', '2026.12.16', '2026.12.17', '2026.12.18', '2026.12.19'];
if (a[0] === '--version') console.log('11.21.3');
else if (a[0] === 'prefix') console.log(home);
else if (a[0] === 'config') fs.writeFileSync(rc, `prefix=${a[3]}\n`);
else if (a[0] === 'view') console.log(a.includes('versions') ? JSON.stringify(all) : a[1] === 'openclaw@extended-stable' ? '2026.11.35' : process.env.FAKE_NEWEST || all[all.length - 1]);
else if (a[0] === 'install') {
  const at = a.indexOf('--prefix'), to = at < 0 ? home : a[at + 1], version = a[a.length - 1].replace('openclaw@', '');
  fs.appendFileSync(path.join(process.env.USERPROFILE, 'npm.txt'), `${version} ${to} ${fs.existsSync(process.env.FAKE_GATEWAY_PID) ? 'running' : 'stopped'}\n`);
  if (mode === 'fail') { console.error('npm error code ENOTFOUND'); process.exit(1); }
  const dir = path.join(to, 'node_modules', 'openclaw');
  fs.rmSync(dir, { recursive: true, force: true }); fs.mkdirSync(path.join(dir, 'node_modules', 'some-part'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify({ name: 'openclaw', version, openclaw: { schemaVersions: { state: 42, agent: +version.split('.')[2] > 17 ? 48 : 47 } } }));
  fs.writeFileSync(path.join(dir, 'node_modules', 'some-part', 'index.js'), `// ${version}\n`);
  fs.writeFileSync(path.join(dir, 'openclaw.mjs'), mode === 'broken' ? "throw new Error('needs another Node.js');\n" : `console.log('OpenClaw ${version} (fake)');\n`);
  for (const x of ['', '.cmd', '.ps1']) fs.writeFileSync(path.join(to, 'openclaw' + x), x === '.cmd' && process.env.FAKE_LAUNCHERS === 'real' ? '@node "%~dp0\\node_modules\\openclaw\\openclaw.mjs" %*\r\n' : `launcher of ${version}\n`);
  console.log('added 1 package');
}
