// N connections, each one checked to the last byte and never reopened. Each asks for 1000 bytes; once
// all have them, some download, some upload, and some sit idle until SIGUSR2 and then ask again.
//   node client.js ADDRESS DOWN UP IDLE BYTES RESULT
const https = require('https'), fs = require('fs'), crypto = require('crypto');
const [host, down, up, idle, size, result] = process.argv.slice(2).map((v) => (/^\d+$/.test(v) ? Number(v) : v));
const ca = fs.readFileSync('/srv/cert.pem');
const run = crypto.randomBytes(4).toString('hex');
const keystream = (key) => crypto.createCipheriv('aes-128-ctr', key, Buffer.alloc(16));
const r = { run, wanted: down + up + idle, ok: 0, open: 0, failed: [], silences: [], waits: [] };
const all_open = new Promise((y) => { r.opened = () => { if (++r.open === r.wanted) y(); save(); }; });
const save = () => { fs.writeFileSync(result + '.tmp', JSON.stringify(r)); fs.renameSync(result + '.tmp', result); };
setInterval(() => {}, 1e6); // idle sockets alone don't keep node running
let go; const told = new Promise((y) => { go = y; }); process.on('SIGUSR2', () => go());

// One request on the agent's only socket. Resolves to the SHA-256 of the answer, or its text.
function ask(agent, path, { body, again } = {}) {
  return new Promise((yes, no) => {
    const req = https.request({ host, port: 443, path, agent, ca, servername: 'vip.test', method: body ? 'POST' : 'GET', headers: body ? { 'content-length': size } : {} }, (res) => {
      if (res.statusCode !== 200) return no(new Error('status ' + res.statusCode));
      const hash = crypto.createHash('sha256'); let n = 0, text = '', last = Date.now(), silence = 0;
      res.on('data', (d) => { const t = Date.now(); silence = Math.max(silence, t - last); last = t; n += d.length; hash.update(d); if (body) text += d; });
      res.on('end', () => yes({ n, silence, sha: hash.digest('hex'), text }));
      res.on('error', no); res.on('aborted', () => no(new Error('cut short')));
    });
    req.on('error', no);
    req.on('socket', (s) => { if (Boolean(again) !== req.reusedSocket) no(new Error('a new connection was opened')); });
    if (body) body(req); else req.end();
  });
}
async function one(kind, i) {
  const agent = new https.Agent({ keepAlive: true, maxSockets: 1 });
  const key = crypto.randomBytes(16), id = `${run}-${kind}-${i}`;
  const right = (n) => crypto.createHash('sha256').update(keystream(key).update(Buffer.alloc(n))).digest('hex');
  try {
    const first = await ask(agent, `/${key.toString('hex')}/1000?${id}-a`);
    if (first.sha !== right(1000)) throw new Error('wrong bytes');
    r.opened(); await all_open;
    if (kind === 'down') {
      const a = await ask(agent, `/${key.toString('hex')}/${size}?${id}`, { again: true });
      if (a.n !== size || a.sha !== right(size)) throw new Error('wrong bytes');
      r.silences.push(a.silence);
    } else if (kind === 'up') {
      const a = await ask(agent, `/up?${id}`, { again: true, body: (req) => {
        const c = keystream(key); let left = size;
        const push = () => { while (left) { const n = Math.min(left, 16384); left -= n; if (!req.write(c.update(Buffer.alloc(n)))) return req.once('drain', push); } req.end(); };
        push();
      } });
      if (a.text !== right(size)) throw new Error('the server got wrong bytes');
    } else {
      await told; const t = Date.now();
      const b = await ask(agent, `/${key.toString('hex')}/1000?${id}-b`, { again: true });
      if (b.sha !== right(1000)) throw new Error('wrong bytes');
      r.waits.push(Date.now() - t);
    }
    r.ok++;
  } catch (e) { r.failed.push(`${id}: ${e.code || e.message}`); }
  agent.destroy(); save();
}
const all = [];
for (const [kind, n] of [['idle', idle], ['up', up], ['down', down]]) for (let i = 0; i < n; i++) all.push(one(kind, i));
Promise.all(all).then(() => { r.done = true; save(); process.exit(0); });
