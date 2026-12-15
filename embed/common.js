'use strict';
// Shared by enroll-queue.js and admin-ui.js: the diagnostic log, the nginx
// format access log, and the PROXY protocol front that recovers the client.

const net = require('node:net');

function log(...args) {
  console.log(new Date().toISOString(), ...args);
}

const CLF_MONTHS = 'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(' ');

// nginx $time_local, e.g. 10/Dec/2026:11:24:23 +0000
function clfTime(d) {
  const p = (n) => String(n).padStart(2, '0');
  const off = -d.getTimezoneOffset();
  return `${p(d.getDate())}/${CLF_MONTHS[d.getMonth()]}/${d.getFullYear()}:${p(d.getHours())}:`
    + `${p(d.getMinutes())}:${p(d.getSeconds())} ${off < 0 ? '-' : '+'}`
    + `${p(Math.floor(Math.abs(off) / 60))}${p(Math.abs(off) % 60)}`;
}

// nginx escaping, so a hostile user-agent cannot forge a whole log line.
function clfQuote(v) {
  return '"' + String(v || '-').replace(/[\\"]/g, '\\$&')
    .replace(/[\x00-\x1f\x7f]/g, (c) => '\\x' + c.charCodeAt(0).toString(16).padStart(2, '0')) + '"';
}

// nginx "combined". The query is always dropped and redact() hides anything
// secret left in the path, because both carry credentials here.
function access(req, res, redact) {
  const at = new Date();
  let bytes = 0; // $body_bytes_sent counts the body only, not the headers
  const write = res.write.bind(res);
  const end = res.end.bind(res);
  const count = (c, e) => {
    if (c && typeof c !== 'function') bytes += Buffer.byteLength(c, typeof e === 'string' ? e : undefined);
  };
  res.write = (c, ...a) => { count(c, a[0]); return write(c, ...a); };
  res.end = (c, ...a) => { count(c, a[0]); return end(c, ...a); };
  res.on('finish', () => {
    const addr = String(req.socket.remoteAddress || '-').replace(/^::ffff:/, '');
    let uri = String(req.url).split('?')[0];
    if (redact) uri = redact(uri);
    console.log(`${addr} - - [${clfTime(at)}] `
      + clfQuote(`${req.method} ${uri} HTTP/${req.httpVersion}`)
      + ` ${res.statusCode} ${bytes} ${clfQuote(req.headers.referer)} `
      + clfQuote(req.headers['user-agent']));
  });
}

const PROXY_MAX = 107; // the v1 spec's longest possible line
const PROXY_TIMEOUT = 10_000;
const PROXY_V1 = /^PROXY (TCP4|TCP6) (\S+) (\S+) (\d{1,5}) (\d{1,5})$/;
const PROXY_V2_SIG = Buffer.from('0d0a0d0a000d0a515549540a', 'hex');

// Reads traefik's PROXY v1 header off the front of a connection and rewrites
// remoteAddress to the real client, then reports the bytes it consumed.
// The header is required: without that, anything able to reach the port could
// skip it and be logged with the proxy's own address instead.
// Hands back a paused socket with any surplus pushed in front of it, so the
// caller resumes or pipes once it is ready to read.
function proxyHeader(sock, done) {
  let buf = Buffer.alloc(0);
  const peer = String(sock.remoteAddress || '?').replace(/^::ffff:/, '');
  const reject = (why) => {
    log('proxy protocol: refused', peer + ':', why);
    sock.destroy();
  };
  sock.on('error', (err) => log('proxy protocol:', peer, 'socket error:', err.message));
  sock.setTimeout(PROXY_TIMEOUT, () => reject('no header before the timeout'));

  const onData = (chunk) => {
    buf = Buffer.concat([buf, chunk]);

    // A v2 header is binary and starts with CRLF, so name it rather than
    // letting it fail later as a malformed v1 line.
    const n = Math.min(buf.length, PROXY_V2_SIG.length);
    if (buf.subarray(0, n).equals(PROXY_V2_SIG.subarray(0, n))) {
      if (buf.length < PROXY_V2_SIG.length) return;
      return reject('v2 header, but only v1 is parsed here');
    }

    const stop = buf.indexOf('\r\n');
    if (stop < 0) {
      if (buf.length > PROXY_MAX) reject('header longer than the v1 maximum');
      return;
    }

    const line = buf.subarray(0, stop).toString('latin1');
    const rest = buf.subarray(stop + 2);
    const found = PROXY_V1.exec(line);
    // "PROXY UNKNOWN" is legal and carries no address, so keep the socket's.
    if (!found && !line.startsWith('PROXY UNKNOWN')) return reject('malformed header');

    sock.removeListener('data', onData);
    sock.setTimeout(0);
    if (found) {
      Object.defineProperty(sock, 'remoteAddress', { value: found[2], configurable: true });
      Object.defineProperty(sock, 'remotePort', { value: Number(found[4]), configurable: true });
    }
    // unshift needs a paused stream, so it stays paused until the caller acts.
    sock.pause();
    if (rest.length) sock.unshift(rest);
    done(stop + 2);
  };

  sock.on('data', onData);
}

// Fronts an http.Server, which needs the stream flowing again or it reads
// nothing at all.
function proxyProtocol(server) {
  return net.createServer((sock) => proxyHeader(sock, () => {
    server.emit('connection', sock);
    sock.resume();
  }));
}

module.exports = { log, clfTime, access, proxyHeader, proxyProtocol };
