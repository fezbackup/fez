'use strict';
// Logging shared across the one server process: diagnostics, the nginx
// combined access log for http, and the stream log for piped SMB.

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

// Every routed name is <prefix>.<route>, and the prefix is the shared secret.
function route(servername) {
  return String(servername || '').replace(/^[^.]+\./, '');
}

// nginx "combined" plus $ssl_server_name, so the route is on every line. The
// query is always dropped and redact() hides anything secret left in the path.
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
      + clfQuote(req.headers['user-agent']) + ' '
      + clfQuote(route(req.socket.servername)));
  });
}

// nginx stream "basic", labelled: up is from the client, down is to it. src is
// the port samba sees us dial from, which is how its own log lines correlate.
function stream(client, startedAt, status, up, down, src) {
  const seconds = ((Date.now() - startedAt) / 1000).toFixed(3);
  console.log(`${client} [${clfTime(new Date(startedAt))}] Samba TCP ${status}`
    + ` ${up} up ${down} down ${seconds}s src ${src}`);
}

module.exports = { log, clfTime, access, stream };
