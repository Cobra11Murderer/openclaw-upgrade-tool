// node site.js <port> <folder>: a stand-in for nodejs.org and npm's registry, serving the files of a folder.
const fs = require('fs'), path = require('path'), [port, dir] = process.argv.slice(2);
require('http').createServer((req, res) => {
  const f = path.join(dir, decodeURIComponent(req.url.split('?')[0]));
  if (!fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end('no such file'); }
  res.writeHead(200, { 'Content-Type': /\.zip$|\.msi$/.test(f) ? 'application/octet-stream' : /\.txt$/.test(f) ? 'text/plain' : 'application/json' });
  fs.createReadStream(f).pipe(res);
}).listen(+port, '127.0.0.1');
