// node make-backup.js <home> <folder> <stamp> [version] [mode]: a small backup laid out like OpenClaw's
// (2026.12.16), with awkward file names, two databases, linked skill folders and a very deep path.
// Modes: baddb (damaged database), cut (cut short), noconfig, pg (PostgreSQL inside), flip (one bad byte).
const fs = require('fs'), path = require('path'), zlib = require('zlib'), os = require('os'), { DatabaseSync } = require('node:sqlite');
const [home, out, stamp, version = '2026.12.16', mode = ''] = process.argv.slice(2);
const root = `${stamp}-openclaw-backup`, st = home + '\\.openclaw', arc = p => `${root}/payload/windows/${p[0]}/${p.slice(3)}`.replace(/\\/g, '/');
// The live agent database's format (SQLite's user_version, in the file's header) is the backup's too.
let format = 0; try { format = fs.readFileSync(path.join(st, 'agents', 'main', 'agent', 'openclaw-agent.sqlite')).readUInt32BE(60); } catch {}
function db(rows) {
  const f = path.join(os.tmpdir(), `ocut-${process.pid}-${rows}.sqlite`); fs.rmSync(f, { force: true });
  const d = new DatabaseSync(f); d.exec(`create table sessions(id integer primary key, title text); pragma user_version=${rows === 50 ? format : 0}`);
  const s = d.prepare('insert into sessions(title) values(?)'); for (let i = 0; i < rows; i++) s.run(`chat ${i} of ${stamp} ` + 'x'.repeat(400));
  d.close(); const b = fs.readFileSync(f); fs.rmSync(f); return b;
}
const main = db(300); if (mode === 'baddb') main.fill(0xA7, 8192, 20192);
const files = {
  'openclaw.json': JSON.stringify({ made: stamp }), 'state\\openclaw.sqlite': main, 'agents\\main\\agent\\openclaw-agent.sqlite': db(50),
  'gateway.cmd': '@echo off\r\n"C:\\old\\node.exe" gateway', 'gateway-watchdog.ps1': '# old watchdog', 'scripts\\upgrade-gui.ps1': '# old tool', 'logs\\old.log': 'old',
  'credentials\\x.json': '{"token":"FAKE"}', 'workspace\\notes [draft] (1).md': 'draft ' + stamp, 'workspace\\r\u00e9sum\u00e9 \u00f1 \u65e5\u672c.md': 'unicode',
  ['workspace\\deep\\' + Array.from({ length: 7 }, (_, i) => `folder-with-a-long-name-0${i}`).join('\\') + '\\f.txt']: 'deep', 'workspace\\100%\\a&b ^c.txt': 'odd', 'skills\\local\\SKILL.md': 'local skill',
};
if (mode === 'noconfig') delete files['openclaw.json'];
const links = ['animate', 'odd [x] name'].map(n => ({ entryPath: arc(`${st}\\skills\\${n}`), linkpath: `${home}\\.agents\\skills\\${n}`.replace(/\\/g, '/') }));
const manifest = {
  schemaVersion: 1, createdAt: '2026-12-22T10:00:00.000Z', archiveRoot: root, runtimeVersion: version, platform: 'win32', nodeVersion: process.version, options: { includeWorkspace: true, onlyConfig: false },
  paths: { stateDir: st, configPath: st + '\\openclaw.json', workspaceDirs: [st + '\\workspace'] },
  assets: [{ kind: 'state', sourcePath: st, archivePath: arc(st) }, { kind: 'managed skill', sourcePath: `${home}\\.agents\\skills\\animate`, archivePath: arc(`${home}\\.agents\\skills\\animate`) }],
  externalSymbolicLinks: links,
  sqliteSnapshots: [{ sourcePath: st + '\\state\\openclaw.sqlite', role: 'global' }, { sourcePath: st + '\\agents\\main\\agent\\openclaw-agent.sqlite', role: 'agent', agentId: 'main' }],
  postgresSnapshots: mode === 'pg' ? [{ x: 1 }] : [],
};
const parts = [];
function header(name, size, type) {
  const h = Buffer.alloc(512); h.write(name.slice(0, 100), 0, 'latin1'); h.write('0000644\0', 100); h.write('0000000\0', 108); h.write('0000000\0', 116);
  h.write(size.toString(8).padStart(11, '0') + '\0', 124); h.write((1766400000).toString(8).padStart(11, '0') + '\0', 136); h.write(' '.repeat(8), 148); h.write(type, 156); h.write('ustar\x0000', 257, 'latin1');
  let s = 0; for (const b of h) s += b; h.write(s.toString(8).padStart(6, '0') + '\0 ', 148); return h;
}
const pad = b => Buffer.concat([b, Buffer.alloc((512 - b.length % 512) % 512)]);
function pax(values) { // each record is "<its own length> key=value\n"
  const recs = Object.entries(values).map(([k, v]) => { const body = ` ${k}=${v}\n`; let n = Buffer.byteLength(body); n += String(n + String(n).length).length; return n + body; });
  const b = Buffer.from(recs.join('')); parts.push(header('PaxHeader', b.length, 'x'), pad(b));
}
function add(name, body, type = '0', link = '') {
  if (link || name.length > 100 || /[^\x00-\x7F]/.test(name)) pax(link ? { path: name, linkpath: link } : { path: name });
  const b = Buffer.from(body); parts.push(header('entry', b.length, type)); if (b.length) parts.push(pad(b));
  if (name.length <= 100 && !link && !/[^\x00-\x7F]/.test(name)) { parts[parts.length - (b.length ? 2 : 1)] = header(name, b.length, type); }
}
for (const [k, v] of Object.entries(files)) add(arc(`${st}\\${k}`), v);
add(arc(`${home}\\.agents\\skills\\animate\\SKILL.md`), 'skill');
for (const l of links) add(l.entryPath, '', '2', l.linkpath);
add(root + '/manifest.json', JSON.stringify(manifest));
parts.push(Buffer.alloc(1024));
let gz = zlib.gzipSync(Buffer.concat(parts));
if (mode === 'cut') gz = gz.subarray(0, Math.floor(gz.length * 2 / 3));
if (mode === 'flip') gz[gz.length - 6] ^= 0xFF; // in gzip's own checksum
const p = path.join(out, root + '.tar.gz'); fs.writeFileSync(p, gz); console.log(p);
