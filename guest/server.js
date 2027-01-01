// Single-threaded TLS server.
//   GET /<32 hex digits of key>/<bytes>  streams the AES-128-CTR keystream of that key, so
//                                        `openssl enc` alone can say what the right bytes are
//   POST /up                             answers with the SHA-256 of what it was sent
// BURN is the work done on the one thread for every 64 KiB. Each request it acts on is logged once,
// with the name of the machine that did it: a request in two machines' logs was acted on twice.
const https = require('https'), fs = require('fs'), os = require('os'), crypto = require('crypto');
const BURN = Number(process.env.BURN ?? 4000);
const CHUNK = 65536, zeros = Buffer.alloc(CHUNK);
// THINK=1: as much work again between reading a download's request and acting on it, for the tests.
const think = process.env.THINK === '1' ? CHUNK : 0;
const work = (n) => crypto.pbkdf2Sync('work', 'salt', Math.max(1, Math.round((BURN * n) / CHUNK)), 32, 'sha256');
const acted = (req) => fs.appendFileSync('/srv/acted', `${req.url.split('?')[1] ?? '-'} ${req.socket.remotePort} ${os.hostname()}\n`);

https.createServer({ key: fs.readFileSync('/srv/key.pem'), cert: fs.readFileSync('/srv/cert.pem'), keepAliveTimeout: 0, requestTimeout: 0 }, (req, res) => {
  res.on('error', () => {}); req.on('error', () => {});
  if (req.method === 'POST') {
    const hash = crypto.createHash('sha256');
    req.on('data', (d) => { work(d.length); hash.update(d); });
    req.on('end', () => { acted(req); res.end(hash.digest('hex')); });
    return;
  }
  const m = /^\/([0-9a-f]{32})\/(\d{1,12})(\?|$)/.exec(req.url);
  if (!m) return res.writeHead(404).end();
  if (think) work(think);
  acted(req);
  let left = Number(m[2]);
  const stream = crypto.createCipheriv('aes-128-ctr', Buffer.from(m[1], 'hex'), Buffer.alloc(16));
  res.writeHead(200, { 'content-length': left });
  const pump = () => {
    if (res.destroyed) return;
    if (left === 0) return res.end();
    const n = Math.min(left, CHUNK);
    work(n);
    left -= n;
    // One chunk per turn of the loop, so streams share the thread fairly.
    if (res.write(stream.update(zeros.subarray(0, n)))) setImmediate(pump); else res.once('drain', pump);
  };
  pump();
}).on('clientError', (e, s) => s.destroy()).listen(443, '0.0.0.0', 4096);
