'use strict';
// Lets a new Mac hand over its cert without ssh access: trades an invitation
// code for an enrollment. server.js routes the public SNI here.

const crypto = require('node:crypto');
const fs = require('node:fs');
const { log, access } = require('./common.js');

// A certificate is ~1-2 KB. Anything much larger is not a certificate.
const MAX_BODY = 16 * 1024;
const CODE_PATTERN = /^[a-f0-9]{32}$/;
const ENROLL_FILE = process.env.ENROLL_FILE || '/etc/fez/enrollments.json';

let cache = { mtime: -1, byHash: new Map() }; // stat-time cache of ENROLL_FILE

function json(res, status, body) {
  const payload = Buffer.from(JSON.stringify(body));
  res.writeHead(status, {
    'content-type': 'application/json',
    'content-length': payload.length,
    'cache-control': 'no-store',
  });
  res.end(payload);
}

// Reads a request body, refusing anything oversized rather than buffering it.
function readBody(req, limit = MAX_BODY) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        reject(new Error('body too large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

// Separate digests: the stored id must not also be the encryption key.
function idOf(code) {
  return crypto.createHash('sha256').update('fez-id:' + code).digest('hex');
}

function keyOf(code) {
  return crypto.createHash('sha256').update('fez-key:' + code).digest();
}

function openPassword(code, sealed) {
  const [iv, tag, body] = String(sealed || '').split('.');
  const d = crypto.createDecipheriv('aes-256-gcm', keyOf(code), Buffer.from(iv, 'hex'));
  d.setAuthTag(Buffer.from(tag, 'hex'));
  return Buffer.concat([d.update(Buffer.from(body, 'hex')), d.final()]).toString('utf8');
}

// admin-ui owns the file and stores only hashes and share passwords encrypted
// with the hash.
function pendingByHash() {
  let stat;
  try {
    stat = fs.statSync(ENROLL_FILE);
  } catch {
    return new Map();
  }
  if (stat.mtimeMs === cache.mtime) return cache.byHash;

  const byHash = new Map();
  try {
    for (const entry of JSON.parse(fs.readFileSync(ENROLL_FILE, 'utf8'))) {
      if (entry && typeof entry.hash === 'string') byHash.set(entry.hash, entry);
    }
  } catch (err) {
    log('cannot read', ENROLL_FILE + ':', err.message);
    return cache.byHash;
  }
  cache = { mtime: stat.mtimeMs, byHash };
  return byHash;
}

// Set by server.js to admin.applyEnrollment; one process, so no bus.
let subscriber = null;

function publish(event) {
  if (!subscriber) {
    log('no subscriber for', event.type, 'event');
    return;
  }
  subscriber(event);
}

// ---------------------------------------------------------------- public ----

// Internet facing, one route: PUT /enroll/<code>
async function handle(req, res) {
  access(req, res, (uri) => uri.replace(/^(\/enroll\/).+$/, '$1<code>'));
  const url = new URL(req.url, 'http://localhost');
  const match = url.pathname.match(/^\/enroll\/([^/]+)$/);

  if (req.method !== 'PUT' || !match) {
    json(res, 404, { error: 'not found' });
    return;
  }

  const code = match[1];
  if (!CODE_PATTERN.test(code)) {
    json(res, 404, { error: 'unknown code' });
    return;
  }

  const entry = pendingByHash().get(idOf(code));
  if (!entry || (entry.expires && entry.expires <= Date.now())) {
    json(res, 404, { error: 'unknown code' });
    return;
  }

  let cert;
  try {
    cert = await readBody(req);
  } catch {
    json(res, 413, { error: 'certificate too large' });
    return;
  }

  // Parsed, not pattern matched, so junk can't reach the trusted bundle.
  let parsed;
  try {
    parsed = new crypto.X509Certificate(cert);
  } catch {
    json(res, 400, { error: 'not a certificate' });
    return;
  }

  // Before publishing: a failure here must not spend the invitation.
  let password;
  try {
    password = openPassword(code, entry.sealed);
  } catch (err) {
    log('cannot unseal password for', entry.user + ':', err.message);
    json(res, 500, { error: 'could not unseal the share password' });
    return;
  }

  // The code in the clear proves a client presented it; admin-ui spends it.
  publish({
    type: 'enroll',
    user: entry.user,
    code,
    cert: parsed.toString(),
    fingerprint: parsed.fingerprint256,
  });
  log('enrolled', entry.user, parsed.fingerprint256);

  json(res, 200, { user: entry.user, password });
}

module.exports = { handle, subscribe: (fn) => { subscriber = fn; } };
