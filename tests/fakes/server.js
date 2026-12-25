// node server.js <port> <file> [silent] [pid file]: a stand-in gateway or Discord webhook. Answers 200 and appends
// each POST body to the file. "silent" accepts connections and never answers, "slow" answers the first
// request after 13 seconds and the others after 3, like a gateway on an overloaded PC.
const fs = require('fs'), [port, file, mode, pidFile] = process.argv.slice(2);
if (mode === 'silent') require('net').createServer(() => {}).listen(+port, '127.0.0.1');
else require('http').createServer((req, res) => {
  const wait = mode !== 'slow' ? 0 : global.asked ? 3000 : 13000; global.asked = true;
  let b = ''; req.on('data', d => b += d);
  req.on('end', () => { if (req.method === 'POST') { fs.appendFileSync(file, b + '\n'); res.writeHead(204); res.end(); } else { setTimeout(() => { res.writeHead(200); res.end('ok'); }, wait); } });
}).listen(+port, '127.0.0.1', () => { if (pidFile) fs.writeFileSync(pidFile, '' + process.pid); });
