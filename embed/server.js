'use strict';
// The whole front door: terminates mTLS, routes by SNI, pipes SMB through to
// samba and serves enroll and admin here. Replaces the tls proxy entirely.

const tls = require('node:tls');
const http = require('node:http');
const net = require('node:net');
const fs = require('node:fs');
const crypto = require('node:crypto');
const { log, stream } = require('./common.js');
const admin = require('./admin.js');
const enroll = require('./enroll.js');

const CONF = process.env.FEZ_DIR || '/etc/fez';
const BIND = process.env.BIND || '0.0.0.0';
const PORT = Number(process.env.PORT || 8443);
const SAMBA_HOST = process.env.SAMBA_HOST || 'samba';
const SAMBA_PORT = Number(process.env.SAMBA_PORT || 4445);
const PREFIX = fs.readFileSync(`${CONF}/sni-prefix`, 'utf8').trim();

const PEM = /-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----/g;

// Each bundle entry is the device certificate itself, so trust is an exact
// fingerprint match; re-read on mtime, which replaces the old reload signal.
function bundle(file) {
  let cache = { mtime: -1, set: new Set() };
  return () => {
    let stat;
    try {
      stat = fs.statSync(file);
    } catch {
      return cache.set;
    }
    if (stat.mtimeMs === cache.mtime) return cache.set;
    const set = new Set();
    for (const block of (fs.readFileSync(file, 'utf8').match(PEM) || [])) {
      try {
        set.add(new crypto.X509Certificate(block).fingerprint256);
      } catch {
        log('ignoring an unparseable block in', file);
      }
    }
    cache = { mtime: stat.mtimeMs, set };
    log('trusting', set.size, 'certificate(s) from', file);
    return set;
  };
}

const clients = bundle(`${CONF}/client-certs.pem`);
const admins = bundle(`${CONF}/admin-certs.pem`);

const ROUTES = new Map([
  [`${PREFIX}.fez.internal`, 'smb'],
  [`${PREFIX}.admin.fez.internal`, 'admin'],
  [`${PREFIX}.public.fez.internal`, 'enroll'],
]);

const web = http.createServer((req, res) => {
  if (req.socket.fezRoute === 'admin') return admin.handle(req, res);
  return enroll.handle(req, res);
});
web.headersTimeout = 15_000;
web.requestTimeout = 30_000;

// Pipes one authenticated client to samba and logs the session.
function toSamba(sock, client) {
  const startedAt = Date.now();
  const up = net.connect(SAMBA_PORT, SAMBA_HOST);
  let connected = false;
  let status = 200;
  let logged = false;
  let src = '-'; // captured on connect, because destroy() clears it

  const finish = () => {
    if (logged) return;
    logged = true;
    stream(client, startedAt, status, sock.bytesRead, sock.bytesWritten, src);
    sock.destroy();
    up.destroy();
  };

  sock.on('close', finish);
  up.on('close', finish);
  sock.on('error', (err) => log('client', client, 'error:', err.message));
  up.on('error', (err) => {
    if (!connected) status = 502;
    log('samba', connected ? 'connection failed' : 'dial refused', 'for', client + ':', err.message);
    finish();
  });
  up.on('connect', () => {
    connected = true;
    src = up.localPort;
    sock.pipe(up);
    up.pipe(sock);
  });
}

const server = tls.createServer({
  cert: fs.readFileSync(`${CONF}/server-cert.pem`),
  key: fs.readFileSync(`${CONF}/server-key.pem`),
  minVersion: 'TLSv1.2',
  // Asked for on every route, then checked here. No ca is given on purpose:
  // it is what makes node advertise no CA names, which would be the roster.
  requestCert: true,
  rejectUnauthorized: false,
}, (sock) => {
  const route = ROUTES.get(sock.servername || '');
  const client = String(sock.remoteAddress || '-').replace(/^::ffff:/, '');
  const fingerprint = (sock.getPeerCertificate() || {}).fingerprint256;

  // Anything unrouted is dropped unanswered, so there is nothing to fingerprint.
  if (!route) return sock.destroy();

  if (route === 'smb') {
    if (!fingerprint || !clients().has(fingerprint)) {
      log('refused smb from', client, fingerprint ? 'untrusted certificate' : 'with no certificate');
      return sock.destroy();
    }
    return toSamba(sock, client);
  }

  if (route === 'admin') {
    // No admin certificate enrolled means the admin pages are not served at all.
    if (!admins().size) {
      log('refused admin from', client + ': no administrator is enrolled');
      return sock.destroy();
    }
    if (!fingerprint || !admins().has(fingerprint)) {
      log('refused admin from', client, fingerprint ? 'untrusted certificate' : 'with no certificate');
      return sock.destroy();
    }
  }

  sock.fezRoute = route;
  web.emit('connection', sock);
});

// A plaintext or bad-SNI probe lands here; it got no bytes, so just count it.
server.on('tlsClientError', (err, sock) => {
  const peer = sock && sock.remoteAddress ? sock.remoteAddress.replace(/^::ffff:/, '') : '-';
  log('handshake refused from', peer + ':', err.message.split('\n')[0]);
});

enroll.subscribe(admin.applyEnrollment);

server.listen(PORT, BIND, () => {
  log('fez on', BIND + ':' + PORT, 'routing', [...ROUTES.keys()].length, 'names');
  log('smb ->', SAMBA_HOST + ':' + SAMBA_PORT);
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    log('shutting down');
    server.close();
    process.exit(0);
  });
}
