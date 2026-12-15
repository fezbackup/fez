'use strict';

// Sits between traefik and samba to provide per-client connection logs,
// including bytes written/sent for traffic analysis.
//
// A second port accept()'s then close()'s to make traefik's sinkhole log happy.

const net = require('node:net');
const { log, clfTime, proxyHeader } = require('./common.js');

const BIND = '0.0.0.0';
const PORT = Number(process.env.RELAY_PORT || 4445);
const SINK_PORT = Number(process.env.SINK_PORT || 4446);
const SAMBA_HOST = process.env.SAMBA_HOST || 'samba';
const SAMBA_PORT = Number(process.env.SAMBA_PORT || 4445);

// nginx stream "basic": $remote_addr [$time_local] $protocol $status
// $bytes_sent $bytes_received $session_time
function access(client, startedAt, status, sent, received) {
  const seconds = ((Date.now() - startedAt) / 1000).toFixed(3);
  console.log(`${client} [${clfTime(new Date(startedAt))}] TCP ${status}`
    + ` ${sent} ${received} ${seconds}`);
}

const relay = net.createServer((sock) => {
  proxyHeader(sock, (headerBytes) => {
    const client = String(sock.remoteAddress || '-').replace(/^::ffff:/, '');
    const startedAt = Date.now();
    const samba = net.connect(SAMBA_PORT, SAMBA_HOST);
    let connected = false;
    let status = 200;
    let logged = false;

    const finish = () => {
      if (logged) return;
      logged = true;
      // bytesRead counts the header, which samba is never sent.
      access(client, startedAt, status, sock.bytesWritten,
        Math.max(0, sock.bytesRead - headerBytes));
      sock.destroy();
      samba.destroy();
    };

    sock.on('close', finish);
    samba.on('close', finish);
    sock.on('error', (err) => log('client', client, 'error:', err.message));
    samba.on('error', (err) => {
      // 502 only when it never opened, matching what nginx reports upstream.
      if (!connected) status = 502;
      log('samba', connected ? 'connection failed' : 'dial refused',
        'for', client + ':', err.message);
      finish();
    });

    samba.on('connect', () => {
      connected = true;
      sock.pipe(samba);
      samba.pipe(sock);
    });
  });
});

// Provide a port that accepts then closes, to avoid errors in traefik's log.
const sink = net.createServer((sock) => {
  sock.on('error', () => {});
  sock.resume();
  sock.end();
});

relay.listen(PORT, BIND, () =>
  log('smb relay on', BIND + ':' + PORT, '->', SAMBA_HOST + ':' + SAMBA_PORT));
sink.listen(SINK_PORT, BIND, () => log('sinkhole on', BIND + ':' + SINK_PORT));

process.on('SIGTERM', () => {
  relay.close();
  sink.close();
  process.exit(0);
});
