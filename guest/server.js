// Single-threaded TLS server.
//   GET /<32 hex digits of key>/<bytes>  streams the AES-128-CTR keystream of that key, so
//                                        `openssl enc` alone can say what the right bytes are
//   POST /up                             answers with the SHA-256 of what it was sent
// BURN is the work done on the one thread for every 64 KiB. Each request it acts on is logged once,
// with the name of the machine that did it: a request in two machines' logs was acted on twice.
const https = require('https'), fs = require('fs'), os = require('os'), crypto = require('crypto');
const BURN = Number(process.env.BURN ?? 4000);
const CHUNK = 65536, zeros = Buffer.alloc(CHUNK);
const { PerformanceObserver, performance } = require('perf_hooks');
let z; const zero = () => { z = { at: Date.now(), downs: 0, upEvents: 0, upBytes: 0, workMs: 0, slowest: 0, gcMs: 0, gcs: 0, turns: 0, conns: z ? z.conns : 0 }; }; zero();
const line = () => { const t = Date.now(); if (t - z.at < 500) return; const m = process.memoryUsage(); fs.appendFileSync('/run/node', JSON.stringify({ t, ms: t - z.at, ...z, at: undefined, workMs: Math.round(z.workMs), slowest: +z.slowest.toFixed(1), gcMs: Math.round(z.gcMs), heapMB: m.heapUsed >> 20, extMB: m.external >> 20, rssMB: m.rss >> 20 }) + '\n'); zero(); };
new PerformanceObserver((l) => { for (const e of l.getEntries()) { z.gcMs += e.duration; z.gcs++; } }).observe({ entryTypes: ['gc'] });
const turn = () => { z.turns++; line(); setTimeout(turn, 1); }; turn();
// A CPU profile of the 12 s from SIGUSR2 on: self time by function.
process.on('SIGUSR2', () => { const { Session } = require('inspector'), s = new Session(); s.connect();
  s.post('Profiler.enable'); s.post('Profiler.setSamplingInterval', { interval: 2000 }); s.post('Profiler.start');
  setTimeout(() => s.post('Profiler.stop', (e, { profile: p }) => { const by = {}, n = new Map(p.nodes.map((x) => [x.id, x.callFrame]));
    p.samples.forEach((id, i) => { const f = n.get(id), k = `${f.functionName || '(anonymous)'} ${f.url.split('/').pop()}:${f.lineNumber + 1}`; by[k] = (by[k] || 0) + p.timeDeltas[i] / 1000; });
    fs.appendFileSync('/run/profile', new Date().toISOString() + '\n' + Object.entries(by).sort((a, b) => b[1] - a[1]).slice(0, 25).map(([k, v]) => `${v.toFixed(0)} ms ${k}`).join('\n') + '\n'); }), 12000); });
const work = (n) => { const t = performance.now(); crypto.pbkdf2Sync('work', 'salt', Math.max(1, Math.round((BURN * n) / CHUNK)), 32, 'sha256'); const d = performance.now() - t; z.workMs += d; z.slowest = Math.max(z.slowest, d); line(); };
const acted = (req) => fs.appendFileSync('/srv/acted', `${req.url.split('?')[1] ?? '-'} ${os.hostname()}\n`);

https.createServer({ key: fs.readFileSync('/srv/key.pem'), cert: fs.readFileSync('/srv/cert.pem'), keepAliveTimeout: 0, requestTimeout: 0 }, (req, res) => {
  res.on('error', () => {}); req.on('error', () => {});
  if (req.method === 'POST') {
    const hash = crypto.createHash('sha256');
    req.on('data', (d) => { z.upEvents++; z.upBytes += d.length; work(d.length); hash.update(d); });
    req.on('end', () => { acted(req); res.end(hash.digest('hex')); });
    return;
  }
  const m = /^\/([0-9a-f]{32})\/(\d{1,12})(\?|$)/.exec(req.url);
  if (!m) return res.writeHead(404).end();
  acted(req);
  let left = Number(m[2]);
  const stream = crypto.createCipheriv('aes-128-ctr', Buffer.from(m[1], 'hex'), Buffer.alloc(16));
  res.writeHead(200, { 'content-length': left });
  const pump = () => {
    if (res.destroyed) return;
    if (left === 0) return res.end();
    const n = Math.min(left, CHUNK);
    z.downs++; work(n);
    left -= n;
    // One chunk per turn of the loop, so streams share the thread fairly.
    if (res.write(stream.update(zeros.subarray(0, n)))) setImmediate(pump); else res.once('drain', pump);
  };
  pump();
}).on('clientError', (e, s) => s.destroy()).listen(443, '0.0.0.0', 4096);
