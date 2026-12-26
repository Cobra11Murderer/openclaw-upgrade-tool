// node site.js <port> <folder>: a stand-in for nodejs.org, npm's registry and GitHub, serving the files of a folder.
// What's posted, and every address that was asked for, goes to asked.txt next to them.
const fs = require('fs'), path = require('path'), [port, dir] = process.argv.slice(2);
require('http').createServer((req, res) => {
  const f = path.join(dir, decodeURIComponent(req.url.split('?')[0]));
  let b = ''; req.on('data', d => b += d); req.on('end', () => fs.appendFileSync(path.join(dir, 'asked.txt'), `${req.method} ${req.url} ${b}\n`));
  if (!fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end('no such file'); }
  res.writeHead(200, { 'Content-Type': /\.zip$|\.msi$/.test(f) ? 'application/octet-stream' : /\.txt$/.test(f) ? 'text/plain' : 'application/json' });
  fs.createReadStream(f).pipe(res);
}).listen(+port, '127.0.0.1');
