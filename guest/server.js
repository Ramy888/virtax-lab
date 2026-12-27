// Single-threaded TLS server. GET /<32 hex digits of key>/<bytes> streams the AES-128-CTR
// keystream of that key, so `openssl enc` alone can say what the right bytes are.
// BURN is the work done on the one thread for every 64 KiB.
const https = require('https'), fs = require('fs'), crypto = require('crypto');
const BURN = Number(process.env.BURN ?? 4000);
const CHUNK = 65536, zeros = Buffer.alloc(CHUNK);

https.createServer({ key: fs.readFileSync('/srv/key.pem'), cert: fs.readFileSync('/srv/cert.pem') }, (req, res) => {
  const m = /^\/([0-9a-f]{32})\/(\d{1,12})$/.exec(req.url);
  if (!m) return res.writeHead(404).end();
  let left = Number(m[2]);
  const stream = crypto.createCipheriv('aes-128-ctr', Buffer.from(m[1], 'hex'), Buffer.alloc(16));
  res.writeHead(200, { 'content-length': left });
  res.on('error', () => {});
  const pump = () => {
    if (res.destroyed) return;
    if (left === 0) return res.end();
    crypto.pbkdf2Sync('work', 'salt', BURN, 32, 'sha256');
    const n = Math.min(left, CHUNK);
    left -= n;
    // One chunk per turn of the loop, so streams share the thread fairly.
    if (res.write(stream.update(zeros.subarray(0, n)))) setImmediate(pump); else res.once('drain', pump);
  };
  pump();
}).on('clientError', (e, s) => s.destroy()).listen(443, '0.0.0.0');
