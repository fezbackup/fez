#!/usr/bin/env bash
#
# fez installer script. Meant to run on a mac with ssh access to a server you
# wish to setup; to set up on the server by itself, use --local.
#

set -euo pipefail

FEZ_VERSION="$(cat <<'VERSION'
0.7.0
VERSION
)"

CONF_DIR="/etc/fez"
LOOPBACK_IP="127.0.0.2"
LOCAL_PORT="445"
REMOTE_TLS_PORT="443"
SERVER_NAME="fez.internal"
PUBLIC_NAME="public.fez.internal"
ADMIN_NAME="admin.fez.internal"
SHARE_NAME="timemachine"
SMB_USER="timemachine"
REMOTE_DATA_DIR="/tm"
REMOTE_CONF_DIR="/etc/fez"
LAUNCHD_DIR="/Library/LaunchDaemons"
TUNNEL_LABEL="com.fezbackup.tunnel"
LOOPBACK_LABEL="com.fezbackup.loopback"
ADMIN_LABEL="com.fezbackup.admin"
ADMIN_LOCAL_PORT="8080"
LOG_FILE="/var/log/fez.log"

# Save some mb, avoid backing up stuff no one wants.
TM_EXCLUDE="/private/var/db/diagnostics
            /private/var/db/uuidtext
            /private/var/db/CoreDuet
            /private/var/db/DuetActivityScheduler
            /private/var/log"
OPENSSL="/usr/bin/openssl"

SSH_HOST=""
SSH_PORT="22"
SSH_USER="root"
NO_AUTOMOUNT="0"
NO_SSH="0"
RECOVERY="0"
ADMIN="0"
SERVER_ONLY="0"
LOCAL="0"
UNINSTALL="0"
ENROLL_CODE=""
SNI_PREFIX=""
SNI_APPLIED=0
EXPECTED_FINGERPRINT=""
# Separate from the value: admin-ui bakes a default into the copy it serves.
FINGERPRINT_GIVEN="0"

WORK_DIR=""
SSH_CTL=""
CLIENT_CERT_EXPORT=""
ENROLLED_PASSWORD=""

# ---------------------------------------------------------------- output ----

if [ -t 1 ]; then
  BOLD=$(printf '\033[1m'); DIM=$(printf '\033[2m'); RED=$(printf '\033[31m')
  YELLOW=$(printf '\033[33m'); GREEN=$(printf '\033[32m'); RESET=$(printf '\033[0m')
else
  BOLD=""; DIM=""; RED=""; YELLOW=""; GREEN=""; RESET=""
fi

step() { printf '\n%s==>%s %s%s\n' "$GREEN" "$RESET" "$BOLD" "$1$RESET"; }
say()  { printf '    %s\n' "$1"; }
note() { printf '    %s%s%s\n' "$DIM" "$1" "$RESET"; }
warn() { printf '%s!!%s  %s\n' "$YELLOW" "$RESET" "$1" >&2; }
die()  { printf '\n%serror:%s %s\n' "$RED" "$RESET" "$1" >&2; exit 1; }

usage() {
  cat <<USAGE
fez installer ${FEZ_VERSION}

Usage: install.sh [HOST] [options]

Options:
      --server HOST   Hostname or IP of the Linux VPS server.
      --port PORT     SSH port (default: 22)
      --user USER     SSH user (default: root)
      --tls-port PORT The server port the tunnel listens on (default: 443)
      --share NAME    Name of the share on the server (default: timemachine)
      --enroll CODE   Join a server you have an invitation code for. No SSH
                      access needed: this Mac hands over its certificate and
                      gets its share name and password back.
      --recovery      Set this mac up to read an existing backup rather than
                      to make new ones. Installs the tunnel and mounts the
                      share exactly as usual, then tells you how to open the
                      backup instead of how to turn Time Machine on.
      --no-automount  Do not mount the share when finished
      --admin         Make this Mac an administrator: adds its certificate to
                      the server's admin list and switches the admin page on.
                      Needs SSH access to the server. Until some Mac is given
                      this, the admin pages are not served at all.
      --server-only   Update the server over ssh and nothing else.
      --no-ssh        Set up this Mac only, without touching the server.
                      Use this when someone else runs the server: it prints a
                      certificate to send them, and they add it for you.
      --local         Use when running this script on the linux server to set
                      it up. Does not perform any of the Mac client steps.
      --uninstall     Undo everything on this Mac: the tunnels, /etc/fez, the
                      loopback alias and the logs. Leaves the server and the
                      backups on it alone.
      --sni-prefix    The hostname prefix the server answers on at all.
                      Already built into the script the admin page serves;
                      only needed with a copy from elsewhere.
      --fingerprint   Require the server certificate to match this SHA-256
                      fingerprint rather than trusting whatever answers.
      --help          Show this message

The server must be a Linux distro that you can SSH into. For non-Debian
based Linux, you must also install docker yourself first.
USAGE
}

cleanup() {
  local code=$?
  if [ -n "$SSH_CTL" ] && [ -S "$SSH_CTL" ]; then
    ssh -o ControlPath="$SSH_CTL" -O exit "$SSH_USER@$SSH_HOST" 2>/dev/null || true
  fi
  [ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
  exit $code
}
trap cleanup EXIT INT TERM

# ------------------------------------------------------------- arguments ----

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --server) SSH_HOST="${2:-}"; shift 2 ;;
      --port) SSH_PORT="${2:-}"; shift 2 ;;
      --user) SSH_USER="${2:-}"; shift 2 ;;
      --no-automount) NO_AUTOMOUNT="1"; shift ;;
      --no-ssh) NO_SSH="1"; shift ;;
      --recovery) RECOVERY="1"; shift ;;
      --local) LOCAL="1"; shift ;;
      --uninstall) UNINSTALL="1"; shift ;;
      --admin) ADMIN="1"; shift ;;
      --server-only) SERVER_ONLY="1"; shift ;;
      --enroll) ENROLL_CODE="${2:-}"; shift 2 ;;
      --share) SHARE_NAME="${2:-}"; shift 2 ;;
      --tls-port) REMOTE_TLS_PORT="${2:-}"; shift 2 ;;
      --sni-prefix) SNI_PREFIX="${2:-}"; shift 2 ;;
      --fingerprint) EXPECTED_FINGERPRINT="${2:-}"; FINGERPRINT_GIVEN="1"; shift 2 ;;
      --help) usage; exit 0 ;;
      -*) die "unknown option: $1 (try --help)" ;;
      *) SSH_HOST="$1"; shift ;;
    esac
  done

  # Nothing below needs a server: uninstalling only touches this Mac.
  if [ "$UNINSTALL" = "1" ]; then
    return 0
  fi

  # Strip spaces, colons and any "SHA256 Fingerprint=" prefix
  if [ "$FINGERPRINT_GIVEN" = "1" ]; then
    local bad="fingerprint must be 64 hex characters, as printed by openssl x509 -noout -fingerprint -sha256: $EXPECTED_FINGERPRINT"
    EXPECTED_FINGERPRINT="$(printf '%s' "$EXPECTED_FINGERPRINT" \
      | tr -d '[:space:]:' | sed 's/.*=//' | tr 'A-F' 'a-f')"
    case "$EXPECTED_FINGERPRINT" in
      *[!0-9a-f]*) die "$bad" ;;
    esac
    [ "${#EXPECTED_FINGERPRINT}" = "64" ] || die "$bad"
  fi

  # check for contradictory or nonsensical flag combinations.
  if [ "$ADMIN" = "1" ]; then
    if [ "$LOCAL" = "1" ]; then
      die "--admin adds this Mac's certificate and --local has no Mac; switch the admin page on from the Mac you administer from"
    fi
    if [ "$NO_SSH" = "1" ] || [ -n "$ENROLL_CODE" ]; then
      die "--admin writes to the server's admin list, so it needs SSH access; it cannot be combined with --no-ssh or --enroll"
    fi
  fi

  if [ "$SERVER_ONLY" = "1" ]; then
    if [ "$LOCAL" = "1" ]; then
      die "--local already sets up the machine it runs on; --server-only works over ssh"
    fi
    if [ "$NO_SSH" = "1" ] || [ -n "$ENROLL_CODE" ]; then
      die "--server-only touches only the server, so it cannot be used with --no-ssh or --enroll"
    fi
    if [ "$ADMIN" = "1" ]; then
      die "--admin registers this mac's certificate, which --server-only skips"
    fi
    if [ "$RECOVERY" = "1" ]; then
      die "--recovery only changes what is printed for a mac, and --server-only sets none up"
    fi
  fi

  if [ -z "$SSH_HOST" ]; then
    printf 'VPS hostname or IP address: '
    read -r SSH_HOST
  fi
  [ -n "$SSH_HOST" ] || die "no host given"

  case "$SSH_PORT" in
    ''|*[!0-9]*) die "port must be a number: $SSH_PORT" ;;
  esac
  case "$REMOTE_TLS_PORT" in
    ''|*[!0-9]*) die "tls port must be a number: $REMOTE_TLS_PORT" ;;
  esac

  if [ -n "$ENROLL_CODE" ]; then
    # An invitation means no account on the server, so nothing to ssh into.
    NO_SSH="1"
    case "$ENROLL_CODE" in
      *[!a-f0-9]*) die "that invitation code has characters it should not; it is 32 letters a-f and digits" ;;
    esac
    [ "${#ENROLL_CODE}" = "32" ] || die "that invitation code is ${#ENROLL_CODE} characters, it should be 32"
  fi

  apply_sni_prefix

  # The share name is also a Unix username on the server.
  case "$SHARE_NAME" in
    [a-z0-9]*) ;;
    *) die "share name must start with a lowercase letter or digit: $SHARE_NAME" ;;
  esac
  case "$SHARE_NAME" in
    *[!a-z0-9-]*) die "share name may only contain lowercase letters, digits and dashes: $SHARE_NAME" ;;
  esac
  SMB_USER="$SHARE_NAME"
}

preflight() {
  [ "$(uname -s)" = "Darwin" ] || die "this installer runs on macOS; run it on the Mac you want to back up"

  # Mounting as root hides the share from Finder and Time Machine.
  [ "$(id -u)" != "0" ] || die "run this as yourself, not with sudo; it asks for sudo when it needs it"

  local missing=""
  for cmd in ssh openssl uuidgen nc ifconfig; do
    command -v "$cmd" > /dev/null 2>&1 || missing="$missing $cmd"
  done
  [ -z "$missing" ] || die "missing required commands:$missing"
  [ -x "$OPENSSL" ] || die "$OPENSSL not found"

  WORK_DIR="$(mktemp -d /tmp/fez.XXXXXX)"
  chmod 700 "$WORK_DIR"
}

# ------------------------------------------------------------------- ssh ----

ssh_connect() {
  step "Connecting to $SSH_USER@$SSH_HOST:$SSH_PORT"
  note "you will be asked for the server password once; the connection is then reused"

  SSH_CTL="$WORK_DIR/ssh.sock"
  if ! ssh -p "$SSH_PORT" \
       -o StrictHostKeyChecking=accept-new \
       -o ControlMaster=auto -o ControlPath="$SSH_CTL" -o ControlPersist=600 \
       -o ConnectTimeout=15 \
       "$SSH_USER@$SSH_HOST" "true"; then
    die "cannot SSH to $SSH_USER@$SSH_HOST:$SSH_PORT
    if you rebuilt this server, its key changed and you need to forget the old one:
      ssh-keygen -R $SSH_HOST"
  fi
  say "connected"
}

ssh_run() {
  # Reuses the multiplexed connection if there is one; enrollment has none.
  local conn=(-o ConnectTimeout=15)
  if [ -n "$SSH_CTL" ]; then conn=(-o ControlPath="$SSH_CTL"); fi
  ssh -p "$SSH_PORT" -o StrictHostKeyChecking=accept-new \
      "${conn[@]}" "$SSH_USER@$SSH_HOST" "$@"
}

# The server is either at the far end of an ssh connection or this machine.
server_run() {
  if [ "$LOCAL" = "1" ]; then eval "$1"; else ssh_run "$1"; fi
}

# --------------------------------------------------------- client certs -----

generate_client_identity() {
  step "Setting up client certificate"

  if sudo test -f "$CONF_DIR/client-cert.pem" && sudo test -f "$CONF_DIR/client-key.pem"; then
    say "already present in $CONF_DIR, keeping it"
    return 0
  fi

  # Self-signed: the server trusts this one cert, no CA to manage. CA:TRUE with
  # keyCertSign, because OpenSSL will not take it as its own issuer otherwise
  # and RFC 5280 requires the two together.
  #
  # The subject must be unique. OpenSSL indexes its trust store by subject, so
  # a bundle of certs all called CN=localhost only ever authenticates one of
  # them.
  #
  # A config file, not -addext: the LibreSSL on Monterey and earlier has no
  # -addext. x509_extensions works everywhere.
  cat > "$WORK_DIR/client.cnf" <<CLIENTCNF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext

[dn]
CN = $(uuidgen)

[ext]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,digitalSignature,keyCertSign
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
CLIENTCNF

  "$OPENSSL" ecparam -name secp384r1 -genkey -noout -out "$WORK_DIR/client-key.pem"
  "$OPENSSL" req -new -x509 -sha384 -config "$WORK_DIR/client.cnf" \
    -key "$WORK_DIR/client-key.pem" -out "$WORK_DIR/client-cert.pem" -days 3650

  sudo mkdir -p "$CONF_DIR"
  sudo chmod 755 "$CONF_DIR"
  sudo install -o root -g wheel -m 600 "$WORK_DIR/client-key.pem"  "$CONF_DIR/client-key.pem"
  sudo install -o root -g wheel -m 644 "$WORK_DIR/client-cert.pem" "$CONF_DIR/client-cert.pem"
  say "created $CONF_DIR/client-cert.pem and client-key.pem"
}

register_client_cert() {
  step "Registering your certificate on the server"

  local cert_b64
  cert_b64="$(sudo cat "$CONF_DIR/client-cert.pem" | "$OPENSSL" base64 -A)"

  ssh_run "CERT_B64='$cert_b64' ADMIN='$ADMIN' SHARE='$SHARE_NAME' bash -s" <<'REGISTER' || die "could not register the certificate on $SSH_HOST"
set -euo pipefail
mkdir -p /etc/fez

NEW="$(mktemp)"
printf '%s' "$CERT_B64" | base64 -d > "$NEW"
NEW_FP="$(openssl x509 -in "$NEW" -noout -fingerprint -sha256 | cut -d= -f2)"

# Appends this Mac's certificate to a trust bundle, and never twice.
add_to_bundle() {
  bundle="$1"; label="$2"
  touch "$bundle"
  chmod 644 "$bundle"

  SPLIT="$(mktemp -d)"
  awk -v d="$SPLIT" '/-----BEGIN CERTIFICATE-----/{n++} n>0 {print >> (d "/c" n ".pem")}' "$bundle"
  for f in "$SPLIT"/c*.pem; do
    [ -e "$f" ] || continue
    FP="$(openssl x509 -in "$f" -noout -fingerprint -sha256 2> /dev/null | cut -d= -f2 || true)"
    if [ "$FP" = "$NEW_FP" ]; then
      rm -rf "$SPLIT"
      echo "    already in $label"
      return 0
    fi
  done
  rm -rf "$SPLIT"

  # Same annotation the admin page writes, so this Mac shows up by name.
  printf '#fez user=%s added=%s\n' "$SHARE" "$(date -u +%Y-%m-%d)" >> "$bundle"
  cat "$NEW" >> "$bundle"
  echo "    added to $label ($(grep -c 'BEGIN CERTIFICATE' "$bundle") now)"
}

add_to_bundle /etc/fez/client-certs.pem "the client trust list"

if [ "${ADMIN:-0}" = "1" ]; then
  add_to_bundle /etc/fez/admin-certs.pem "the administrator list"
fi
rm -f "$NEW"

# Graceful reload if the proxy is already up, so no backup is interrupted.
if [ -f /etc/fez/docker-compose.yml ]; then
  cd /etc/fez && docker compose kill -s HUP tls > /dev/null 2>&1 || true
fi
REGISTER
}

# ----------------------------------------------------------- the server -----

setup_server() {
  step "Setting up the server (this takes a few minutes)"

  server_run "HOST_ADDR='$SSH_HOST' TLS_PORT='$REMOTE_TLS_PORT' SHARE='$SHARE_NAME' bash -s" <<'REMOTE'
#!/bin/bash
#
# fez server-side setup.
# Called over ssh by install.sh with HOST_ADDR, TLS_PORT and SHARE set.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# Only attempt install dependencies that are missing.
MISSING=""
command -v docker > /dev/null 2>&1 || MISSING="$MISSING docker.io"
docker compose version > /dev/null 2>&1 || MISSING="$MISSING docker-compose-v2"
docker buildx version > /dev/null 2>&1 || MISSING="$MISSING docker-buildx"
command -v openssl > /dev/null 2>&1 || MISSING="$MISSING openssl"

if [ -n "$MISSING" ]; then
  echo "--- installing packages:$MISSING"
  apt-get update -qq
  apt-get install -y -qq $MISSING > /dev/null
else
  echo "--- docker and openssl are already installed"
fi

# Only touch the service if we are the ones who installed Docker.
case "$MISSING" in
  *docker.io*) systemctl enable --now docker > /dev/null 2>&1 || true ;;
esac

# Fail early with a clear reason if deps missing
need() { echo "$1" >&2; exit 1; }
command -v docker > /dev/null 2>&1 || need "docker is not installed; install it and re-run"
docker compose version > /dev/null 2>&1 || need "the docker compose plugin is missing: apt-get install docker-compose-v2"
docker info > /dev/null 2>&1 || need "docker is installed but not usable; is the daemon running?"
docker buildx version > /dev/null 2>&1 || need "docker buildx is missing, and the samba image is built here: apt-get install docker-buildx"
command -v openssl > /dev/null 2>&1 || need "openssl is missing: apt-get install openssl"

# Create global directories and top-level configs.
mkdir -p /etc/fez /tm
# Root only. Containers reach what they need through named bind mounts, which
# docker resolves as root, so nothing inside has to traverse this.
chmod 700 /etc/fez
mkdir -p /etc/fez/users
chmod 700 /etc/fez/users
# admin-certs.pem stays empty until --admin, but must exist or docker would
# create a directory in its place at the mount point.
touch /etc/fez/client-certs.pem /etc/fez/admin-certs.pem /etc/fez/install.sh
# Pending invitations.
[ -s /etc/fez/enrollments.json ] || echo '[]' > /etc/fez/enrollments.json
chown root:65534 /etc/fez/enrollments.json
chmod 640 /etc/fez/enrollments.json
chmod 644 /etc/fez/client-certs.pem /etc/fez/admin-certs.pem /etc/fez/install.sh
if [ ! -f /etc/fez/server-cert.pem ]; then
  echo "--- generating server certificate"
  openssl ecparam -name secp384r1 -genkey -noout -out /etc/fez/server-key.pem
  openssl req -new -x509 -sha384 -key /etc/fez/server-key.pem \
    -out /etc/fez/server-cert.pem -days 3650 -subj "/CN=localhost" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,digitalSignature,keyCertSign" \
    -addext "extendedKeyUsage=serverAuth" \
    -addext "subjectAltName=DNS:localhost" \
    -addext "subjectKeyIdentifier=hash"
  chmod 644 /etc/fez/server-cert.pem
else
  echo "--- keeping existing server certificate"
fi

# The server runs as root, so nothing else needs to read this.
chown root:root /etc/fez/server-key.pem
chmod 400 /etc/fez/server-key.pem

# Gates every name the server answers on; without it nothing is reachable.
if [ ! -s /etc/fez/sni-prefix ]; then
  openssl rand -hex 8 > /etc/fez/sni-prefix
  chmod 600 /etc/fez/sni-prefix
fi
SNI_PREFIX="$(cat /etc/fez/sni-prefix)"

echo "--- writing the server sources"
mkdir -p /etc/fez/build
cat > /etc/fez/build/go.mod <<'GOMOD'
module fez

// Rewritten at image build time to whichever go alpine shipped.
go 1.27

godebug (
	// Disable silly multipath TCP default on linux.
	multipathtcp=0
	// Nothing negotiates h2 here; this keeps the code path out entirely.
	http2server=0
	// Data independent timing. Arm64 only, a no-op everywhere else.
	dataindependenttiming=1
)
GOMOD
cat > /etc/fez/build/main.go <<'MAINGO'
package main

import (
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

type route int

const (
	routeNone route = iota
	routeSMB
	routeAdmin
	routeEnroll
)

var (
	confDir   = env("FEZ_DIR", "/etc/fez")
	bindAddr  = env("BIND", "0.0.0.0")
	listenAt  = env("PORT", "8443")
	sambaAddr = env("SAMBA_ADDR", "samba:4445")
	sniPrefix string
	clients   *bundle
	admins    *bundle
)

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

// Each bundle entry is the device certificate itself, so trust is an exact
// fingerprint match; re-read on mtime, which replaces any reload signal.
type bundle struct {
	path  string
	mu    sync.Mutex
	mtime time.Time
	certs map[string]bool
}

func newBundle(path string) *bundle {
	return &bundle{path: path, certs: map[string]bool{}}
}

func (b *bundle) current() map[string]bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	info, err := os.Stat(b.path)
	if err != nil {
		return b.certs
	}
	if info.ModTime().Equal(b.mtime) {
		return b.certs
	}
	raw, err := os.ReadFile(b.path)
	if err != nil {
		return b.certs
	}
	certs := map[string]bool{}
	for rest := raw; len(rest) > 0; {
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil {
			break
		}
		if block.Type != "CERTIFICATE" {
			continue
		}
		if _, err := x509.ParseCertificate(block.Bytes); err != nil {
			logf("ignoring an unparseable block in %s", b.path)
			continue
		}
		certs[fingerprint(block.Bytes)] = true
	}
	b.mtime, b.certs = info.ModTime(), certs
	logf("trusting %d certificate(s) from %s", len(certs), b.path)
	return certs
}

func fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	return hex.EncodeToString(sum[:])
}

func routeFor(sni string) route {
	if sniPrefix == "" || !strings.HasPrefix(sni, sniPrefix+".") {
		return routeNone
	}
	switch routeName(sni) {
	case "fez.internal":
		return routeSMB
	case "admin.fez.internal":
		return routeAdmin
	case "public.fez.internal":
		return routeEnroll
	}
	return routeNone
}

// Only these certificates are accepted, by exact match, and only while inside
// their own validity window: the bundle is a pin, not a reason to ignore dates.
func pinnedTo(certs map[string]bool) func([][]byte, [][]*x509.Certificate) error {
	return func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
		if len(rawCerts) == 0 {
			return errors.New("no certificate presented")
		}
		fp := fingerprint(rawCerts[0])
		if !certs[fp] {
			return fmt.Errorf("untrusted certificate %.16s", fp)
		}
		leaf, err := x509.ParseCertificate(rawCerts[0])
		if err != nil {
			return fmt.Errorf("unparseable certificate %.16s", fp)
		}
		now := time.Now()
		if now.Before(leaf.NotBefore) {
			return fmt.Errorf("certificate %.16s is not valid until %s", fp, leaf.NotBefore.UTC())
		}
		if now.After(leaf.NotAfter) {
			return fmt.Errorf("certificate %.16s expired on %s", fp, leaf.NotAfter.UTC())
		}
		return nil
	}
}

// Yields connections handed to it, so one accept loop feeds net/http for the
// web routes while SMB is piped straight through.
type handoff struct {
	conns chan net.Conn
	addr  net.Addr
	once  sync.Once
}

func (h *handoff) Accept() (net.Conn, error) {
	c, ok := <-h.conns
	if !ok {
		return nil, net.ErrClosed
	}
	return c, nil
}

func (h *handoff) Close() error   { h.once.Do(func() { close(h.conns) }); return nil }
func (h *handoff) Addr() net.Addr { return h.addr }

// Pipes one authenticated client to samba and logs the session.
func toSamba(conn *tls.Conn) {
	at := time.Now()
	client := host(conn.RemoteAddr().String())
	defer conn.Close()

	up, err := net.DialTimeout("tcp", sambaAddr, 10*time.Second)
	if err != nil {
		logf("samba dial refused for %s: %v", client, err)
		stream(client, at, 502, 0, 0, "-")
		return
	}
	defer up.Close()
	src := "-"
	if local, ok := up.LocalAddr().(*net.TCPAddr); ok {
		src = fmt.Sprint(local.Port)
	}

	var sent, received int64
	done := make(chan struct{}, 2)
	go func() { received, _ = io.Copy(up, conn); done <- struct{}{} }()
	go func() { sent, _ = io.Copy(conn, up); done <- struct{}{} }()
	// Both directions, or the counts are read before the copies have set them.
	<-done
	conn.Close()
	up.Close()
	<-done
	stream(client, at, 200, received, sent, src)
}

func main() {
	raw, err := os.ReadFile(confDir + "/sni-prefix")
	if err != nil {
		logf("cannot read the sni prefix: %v", err)
		os.Exit(1)
	}
	sniPrefix = strings.TrimSpace(string(raw))
	clients = newBundle(confDir + "/client-certs.pem")
	admins = newBundle(confDir + "/admin-certs.pem")

	cert, err := tls.LoadX509KeyPair(confDir+"/server-cert.pem", confDir+"/server-key.pem")
	if err != nil {
		logf("cannot load the server certificate: %v", err)
		os.Exit(1)
	}

	base := &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}
	// Per SNI, because only some routes want a certificate at all. No ClientCAs
	// is deliberate: it is what stops go advertising the bundle as CA names.
	base.GetConfigForClient = func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
		c := base.Clone()
		c.GetConfigForClient = nil
		switch routeFor(hello.ServerName) {
		case routeSMB:
			c.ClientAuth = tls.RequireAnyClientCert
			c.VerifyPeerCertificate = pinnedTo(clients.current())
			return c, nil
		case routeAdmin:
			// No administrator enrolled means the pages are not served at all.
			trusted := admins.current()
			if len(trusted) == 0 {
				return nil, errors.New("no administrator is enrolled")
			}
			c.ClientAuth = tls.RequireAnyClientCert
			c.VerifyPeerCertificate = pinnedTo(trusted)
			return c, nil
		case routeEnroll:
			c.ClientAuth = tls.NoClientCert
			return c, nil
		}
		// Refused before our own certificate is sent, so nothing is learned.
		return nil, fmt.Errorf("no route for %q", hello.ServerName)
	}

	ln, err := net.Listen("tcp", net.JoinHostPort(bindAddr, listenAt))
	if err != nil {
		logf("cannot listen: %v", err)
		os.Exit(1)
	}

	web := &handoff{conns: make(chan net.Conn), addr: ln.Addr()}
	server := &http.Server{
		Handler:           http.HandlerFunc(serve),
		ReadHeaderTimeout: 15 * time.Second,
	}
	go server.Serve(web)

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-stop
		logf("shutting down")
		ln.Close()
		os.Exit(0)
	}()

	logf("fez on %s:%s, samba at %s", bindAddr, listenAt, sambaAddr)
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go func(conn net.Conn) {
			tc := tls.Server(conn, base)
			tc.SetDeadline(time.Now().Add(30 * time.Second))
			if err := tc.Handshake(); err != nil {
				logf("handshake refused from %s: %v", host(conn.RemoteAddr().String()), err)
				conn.Close()
				return
			}
			tc.SetDeadline(time.Time{})
			if routeFor(tc.ConnectionState().ServerName) == routeSMB {
				toSamba(tc)
				return
			}
			web.conns <- tc
		}(conn)
	}
}

// One entry point for both web routes, so every request is logged once.
func serve(w http.ResponseWriter, r *http.Request) {
	at := time.Now()
	rec := &recorder{ResponseWriter: w}
	var redact func(string) string
	sni := ""
	if r.TLS != nil {
		sni = r.TLS.ServerName
	}
	switch routeFor(sni) {
	case routeAdmin:
		adminHandler(rec, r)
	case routeEnroll:
		redact = redactCode
		enrollHandler(rec, r)
	default:
		http.Error(rec, "not found\n", http.StatusNotFound)
	}
	access(rec, r, at, redact)
}
MAINGO
cat > /etc/fez/build/log.go <<'LOGGO'
package main

import (
	"fmt"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
)

// Diagnostics, distinct from the access logs below.
func logf(format string, args ...any) {
	fmt.Fprintf(os.Stdout, "%s %s\n", time.Now().UTC().Format(time.RFC3339),
		fmt.Sprintf(format, args...))
}

// nginx $time_local, e.g. 10/Dec/2026:11:24:23 +0000
func clfTime(t time.Time) string {
	return t.Format("02/Jan/2006:15:04:05 -0700")
}

// nginx escaping, so a hostile user-agent cannot forge a whole log line.
func clfQuote(v string) string {
	if v == "" {
		v = "-"
	}
	var b strings.Builder
	b.WriteByte('"')
	for _, c := range []byte(v) {
		switch {
		case c == '\\' || c == '"':
			b.WriteByte('\\')
			b.WriteByte(c)
		case c < 0x20 || c == 0x7f:
			fmt.Fprintf(&b, "\\x%02x", c)
		default:
			b.WriteByte(c)
		}
	}
	b.WriteByte('"')
	return b.String()
}

// Every routed name is <prefix>.<route>, and the prefix is the shared secret.
func routeName(sni string) string {
	if i := strings.IndexByte(sni, '.'); i >= 0 {
		return sni[i+1:]
	}
	return ""
}

// Captures what the combined log needs that the handler would otherwise eat.
type recorder struct {
	http.ResponseWriter
	status int
	bytes  int
}

func (r *recorder) WriteHeader(status int) {
	if r.status == 0 {
		r.status = status
	}
	r.ResponseWriter.WriteHeader(status)
}

func (r *recorder) Write(p []byte) (int, error) {
	if r.status == 0 {
		r.status = http.StatusOK
	}
	n, err := r.ResponseWriter.Write(p)
	r.bytes += n // $body_bytes_sent counts the body only, not the headers
	return n, err
}

// nginx "combined" plus $ssl_server_name, so the route is on every line. The
// query is always dropped and redact hides anything secret left in the path.
func access(w *recorder, r *http.Request, at time.Time, redact func(string) string) {
	uri := r.URL.Path
	if redact != nil {
		uri = redact(uri)
	}
	sni := ""
	if r.TLS != nil {
		sni = routeName(r.TLS.ServerName)
	}
	status := w.status
	if status == 0 {
		status = http.StatusOK
	}
	fmt.Printf("%s - - [%s] %s %d %d %s %s %s\n",
		host(r.RemoteAddr), clfTime(at),
		clfQuote(fmt.Sprintf("%s %s %s", r.Method, uri, r.Proto)),
		status, w.bytes,
		clfQuote(r.Referer()), clfQuote(r.UserAgent()), clfQuote(sni))
}

// nginx stream "basic", labelled: up is from the client, down is to it. src is
// the port samba sees us dial from, which is how its own log lines correlate.
func stream(client string, at time.Time, status, up, down int64, src string) {
	fmt.Printf("%s [%s] Samba TCP %d %d up %d down %.3fs src %s\n",
		client, clfTime(at), status, up, down, time.Since(at).Seconds(), src)
}

// Address without the port, leaving bracketed IPv6 literals readable.
func host(addr string) string {
	if h, _, err := net.SplitHostPort(addr); err == nil {
		return h
	}
	return addr
}
LOGGO
cat > /etc/fez/build/enroll.go <<'ENROLLGO'
package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
)

// A certificate is ~1-2 KB. Anything much larger is not a certificate.
const maxBody = 16 * 1024

var (
	codePattern  = regexp.MustCompile(`^[a-f0-9]{32}$`)
	enrollPath   = regexp.MustCompile(`^/enroll/([^/]+)$`)
	enrollFile   = env("ENROLL_FILE", "/etc/fez/enrollments.json")
	pendingMu    sync.Mutex
	pendingMtime time.Time
	pendingCache = map[string]invitation{}
)

type invitation struct {
	Hash    string `json:"hash"`
	User    string `json:"user"`
	Sealed  string `json:"sealed"`
	Expires int64  `json:"expires"`
}

func redactCode(uri string) string {
	if strings.HasPrefix(uri, "/enroll/") {
		return "/enroll/<code>"
	}
	return uri
}

// Separate digests: the stored id must not also be the encryption key.
func idOf(code string) string {
	sum := sha256.Sum256([]byte("fez-id:" + code))
	return hex.EncodeToString(sum[:])
}

func keyOf(code string) []byte {
	sum := sha256.Sum256([]byte("fez-key:" + code))
	return sum[:]
}

// Only a holder of the code can read the password back out.
func openPassword(code, sealed string) (string, error) {
	parts := strings.Split(sealed, ".")
	if len(parts) != 3 {
		return "", errors.New("malformed sealed password")
	}
	iv, err := hex.DecodeString(parts[0])
	if err != nil {
		return "", err
	}
	tag, err := hex.DecodeString(parts[1])
	if err != nil {
		return "", err
	}
	body, err := hex.DecodeString(parts[2])
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(keyOf(code))
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
	if err != nil {
		return "", err
	}
	plain, err := gcm.Open(nil, iv, append(body, tag...), nil)
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

// admin owns the file and stores only hashes and passwords sealed with the code.
func pendingByHash() map[string]invitation {
	pendingMu.Lock()
	defer pendingMu.Unlock()
	info, err := os.Stat(enrollFile)
	if err != nil {
		return pendingCache
	}
	if info.ModTime().Equal(pendingMtime) {
		return pendingCache
	}
	raw, err := os.ReadFile(enrollFile)
	if err != nil {
		logf("cannot read %s: %v", enrollFile, err)
		return pendingCache
	}
	var list []invitation
	if err := json.Unmarshal(raw, &list); err != nil {
		logf("cannot parse %s: %v", enrollFile, err)
		return pendingCache
	}
	byHash := map[string]invitation{}
	for _, entry := range list {
		if entry.Hash != "" {
			byHash[entry.Hash] = entry
		}
	}
	pendingMtime, pendingCache = info.ModTime(), byHash
	return byHash
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	payload, err := json.Marshal(body)
	if err != nil {
		payload = []byte(`{"error":"could not encode the reply"}`)
		status = http.StatusInternalServerError
	}
	w.Header().Set("content-type", "application/json")
	w.Header().Set("cache-control", "no-store")
	w.WriteHeader(status)
	w.Write(payload)
}

// Internet facing, one route: PUT /enroll/<code>
func enrollHandler(w http.ResponseWriter, r *http.Request) {
	match := enrollPath.FindStringSubmatch(r.URL.Path)
	if r.Method != http.MethodPut || match == nil {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "not found"})
		return
	}
	code := match[1]
	if !codePattern.MatchString(code) {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown code"})
		return
	}
	entry, ok := pendingByHash()[idOf(code)]
	if !ok || (entry.Expires != 0 && entry.Expires <= time.Now().UnixMilli()) {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown code"})
		return
	}

	body, err := io.ReadAll(io.LimitReader(r.Body, maxBody+1))
	if err != nil || len(body) > maxBody {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]string{"error": "certificate too large"})
		return
	}

	// Parsed, not pattern matched, so junk can't reach the trusted bundle.
	block, _ := pem.Decode(body)
	if block == nil || block.Type != "CERTIFICATE" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "not a certificate"})
		return
	}
	if _, err := x509.ParseCertificate(block.Bytes); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "not a certificate"})
		return
	}

	// Before publishing: a failure here must not spend the invitation.
	password, err := openPassword(code, entry.Sealed)
	if err != nil {
		logf("cannot unseal password for %s: %v", entry.User, err)
		writeJSON(w, http.StatusInternalServerError,
			map[string]string{"error": "could not unseal the share password"})
		return
	}

	// The code in the clear proves a client presented it; admin spends it.
	applyEnrollment(enrollment{
		User:        entry.User,
		Code:        code,
		Cert:        string(pem.EncodeToMemory(block)),
		Fingerprint: fingerprint(block.Bytes),
	})
	logf("enrolled %s %s", entry.User, fmt.Sprintf("%.16s", fingerprint(block.Bytes)))

	writeJSON(w, http.StatusOK, map[string]string{"user": entry.User, "password": password})
}
ENROLLGO
cat > /etc/fez/build/admin.go <<'ADMINGO'
package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"html"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var errUsageSlow = fmt.Errorf("gave up walking the share")

const (
	usageTimeout = 20 * time.Second
	enrollTTL    = 14 * 24 * time.Hour
	logTail      = 1024 * 1024
	maxForm      = 8192
	adminLabel   = "com.fezbackup.admin" // matches ADMIN_LABEL in install.sh
)

var (
	usersDir    = filepath.Join(confDir, "users")
	clientCerts = filepath.Join(confDir, "client-certs.pem")
	dataDir     = env("TM_DATA_DIR", "/tm")
	installer   = env("FEZ_INSTALLER", "/app/install.sh")
	serverCert  = env("FEZ_SERVER_CERT", filepath.Join(confDir, "server-cert.pem"))
	dockerLogs  = env("DOCKER_LOG_DIR", "/var/lib/docker/containers")
	signalDir   = env("FEZ_SIGNALS", "/signals")
	// Off in tests, where there is no samba to signal.
	signalProcs = os.Getenv("SIGNAL_PROCESSES") != "0"

	userPattern  = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,30}$`)
	quotaPattern = regexp.MustCompile(`^[0-9]{1,6} ?[GTMgtm]$`)
	hashPattern  = regexp.MustCompile(`^[a-f0-9]{64}$`)
	hostPattern  = regexp.MustCompile(`^[A-Za-z0-9.:\[\]-]+$`)
	loopbackHost = regexp.MustCompile(`^(127\.\d{1,3}\.\d{1,3}\.\d{1,3}|localhost|\[::1\]|::1)$`)
	annotation   = regexp.MustCompile(`^#fez\s+(.*)$`)
	containerID  = regexp.MustCompile(`^[0-9a-f]{64}$`)

	// Guards the bundle, the invitation file and the banner below.
	adminMu   sync.Mutex
	lastShown *shown
)

// Shown once after a share is created, so the admin can copy the details.
type shown struct {
	Name     string
	Password string
	Kind     string // "new", "replacement" or "password"
	Code     string
	Expires  int64
	Server   string
	Pin      string
}

type enrollment struct {
	User        string
	Code        string
	Cert        string
	Fingerprint string
}

type share struct {
	Name, User, UID, Quota, Password string
}

type trustedCert struct {
	PEM         string
	User, Added string
	Fingerprint string
	Expires     time.Time
}

// ------------------------------------------------------------- the shares ---

func readShares() []share {
	entries, err := os.ReadDir(usersDir)
	if err != nil {
		return nil
	}
	var out []share
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".conf") {
			continue
		}
		body, err := os.ReadFile(filepath.Join(usersDir, e.Name()))
		if err != nil {
			continue
		}
		field := map[string]string{}
		for _, line := range strings.Split(string(body), "\n") {
			key, value, ok := strings.Cut(line, "=")
			if !ok {
				continue
			}
			// The installer single-quotes the quota, which is not part of it.
			field[key] = strings.Trim(strings.TrimSpace(value), "'")
		}
		name := field["SHARE_NAME"]
		if name == "" {
			name = strings.TrimSuffix(e.Name(), ".conf")
		}
		out = append(out, share{
			Name:     name,
			User:     field["TM_USERNAME"],
			UID:      field["TM_UID"],
			Quota:    field["VOLUME_SIZE_LIMIT"],
			Password: field["PASSWORD"], // kept so a replacement can hand it back
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func findShare(name string) (share, bool) {
	for _, s := range readShares() {
		if s.Name == name {
			return s, true
		}
	}
	return share{}, false
}

func nextUID(shares []share) int {
	uid := 1000
	for _, s := range shares {
		if v, err := strconv.Atoi(s.UID); err == nil && v >= uid {
			uid = v + 1
		}
	}
	return uid
}

// du -sk, in process: allocated blocks rather than apparent size, each hard
// linked file counted once, symlinks never followed. Bounded, because a share
// is millions of files and the page must not wait on a sick filesystem.
func diskUsage(name string) (int64, bool) {
	root := filepath.Join(dataDir, name)
	if _, err := os.Lstat(root); err != nil {
		return 0, false
	}
	deadline := time.Now().Add(usageTimeout)
	seen := map[[2]uint64]bool{}
	var blocks int64
	var checked int

	err := filepath.WalkDir(root, func(_ string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil // an unreadable corner is skipped, as du does
		}
		// Checking the clock per entry would dominate; every few thousand is plenty.
		if checked++; checked%4096 == 0 && time.Now().After(deadline) {
			return errUsageSlow
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return nil
		}
		// A hard linked file holds its blocks once, however many names it has.
		if !d.IsDir() && uint64(st.Nlink) > 1 {
			key := [2]uint64{uint64(st.Dev), uint64(st.Ino)}
			if seen[key] {
				return nil
			}
			seen[key] = true
		}
		blocks += int64(st.Blocks)
		return nil
	})
	if err != nil {
		logf("usage of %s: %v", root, err)
		return 0, false
	}
	return blocks / 2, true // 512 byte blocks to KiB, as du -sk reports
}

func humanSize(kb int64, ok bool) string {
	if !ok {
		return "unknown"
	}
	for _, u := range []struct {
		suffix string
		size   int64
	}{{"T", 1 << 30}, {"G", 1 << 20}, {"M", 1 << 10}, {"K", 1}} {
		if kb >= u.size {
			v := float64(kb) / float64(u.size)
			if kb >= u.size*10 {
				return fmt.Sprintf("%.0f%s", v, u.suffix)
			}
			return fmt.Sprintf("%.1f%s", v, u.suffix)
		}
	}
	return "0K"
}

func randomHex(n int) string {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		panic(err) // a failing CSPRNG must not yield a guessable secret
	}
	return hex.EncodeToString(buf)
}

func createShare(name, quota string) (share, error) {
	shares := readShares()
	for _, s := range shares {
		if s.Name == name {
			return share{}, fmt.Errorf("share %q already exists", name)
		}
	}

	dir := filepath.Join(dataDir, name)
	uid := 0
	reused := false
	if info, err := os.Stat(dir); err == nil && info.IsDir() {
		// Reusing a name keeps the old uid, or the backups inside are unreadable.
		if st, ok := info.Sys().(*syscall.Stat_t); ok && st.Uid >= 1000 {
			uid, reused = int(st.Uid), true
		}
	}
	if !reused {
		uid = nextUID(shares)
	}
	password := randomHex(8)

	// Same format the installer writes for the first share.
	conf := strings.Join([]string{
		"TM_USERNAME=" + name,
		"TM_GROUPNAME=" + name,
		"PASSWORD=" + password,
		"SHARE_NAME=" + name,
		"TM_UID=" + strconv.Itoa(uid),
		"TM_GID=" + strconv.Itoa(uid),
		"VOLUME_SIZE_LIMIT='" + quota + "'",
		"",
	}, "\n")
	if err := os.WriteFile(filepath.Join(usersDir, name+".conf"), []byte(conf), 0o600); err != nil {
		return share{}, err
	}

	if reused {
		logf("reusing %s and its uid %d", dir, uid)
	} else {
		// Created 0700, not widened then narrowed, so there is no open window.
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return share{}, err
		}
		// chmod while root still owns it, so no CAP_FOWNER is needed.
		if err := os.Chmod(dir, 0o700); err != nil {
			logf("WARNING: could not set mode on %s: %v", dir, err)
		}
		if err := os.Chown(dir, uid, uid); err != nil {
			logf("WARNING: could not set ownership on %s: %v", dir, err)
		}
	}

	logf("created share %s uid %d", name, uid)
	// The container rebuilds smb.conf and re-applies passwords on the nudge.
	poke("samba")
	return share{Name: name, UID: strconv.Itoa(uid), Password: password}, nil
}

// -------------------------------------------------------- the invitations ---

// Only a holder of the code can read the password back out.
func sealPassword(code, password string) (string, error) {
	iv := make([]byte, 12)
	if _, err := rand.Read(iv); err != nil {
		return "", err
	}
	block, err := aes.NewCipher(keyOf(code))
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	sealed := gcm.Seal(nil, iv, []byte(password), nil)
	body, tag := sealed[:len(sealed)-gcm.Overhead()], sealed[len(sealed)-gcm.Overhead():]
	return strings.Join([]string{hex.EncodeToString(iv), hex.EncodeToString(tag),
		hex.EncodeToString(body)}, "."), nil
}

// Pending invitations. Only the hash is kept, so a code cannot be read back.
func readEnrollments() []invitation {
	raw, err := os.ReadFile(enrollFile)
	if err != nil {
		return nil
	}
	var list []invitation
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil
	}
	var out []invitation
	for _, e := range list {
		if e.Hash != "" {
			out = append(out, e)
		}
	}
	return out
}

// In place: a single file bind mount would not survive a rename.
func writeEnrollments(list []invitation) error {
	now := time.Now().UnixMilli()
	kept := []invitation{}
	for _, e := range list {
		if e.Expires == 0 || e.Expires > now {
			kept = append(kept, e)
		}
	}
	body, err := json.MarshalIndent(kept, "", " ")
	if err != nil {
		return err
	}
	return os.WriteFile(enrollFile, append(body, '\n'), 0o640)
}

func issueInvite(name, password string, replacement bool) error {
	code := randomHex(16)
	sealed, err := sealPassword(code, password)
	if err != nil {
		return err
	}
	expires := time.Now().Add(enrollTTL).UnixMilli()
	// One outstanding invitation per share; a new one supersedes the old.
	list := []invitation{}
	for _, e := range readEnrollments() {
		if e.User != name {
			list = append(list, e)
		}
	}
	list = append(list, invitation{Hash: idOf(code), User: name, Sealed: sealed, Expires: expires})
	if err := writeEnrollments(list); err != nil {
		return err
	}
	kind := "new"
	if replacement {
		kind = "replacement"
	}
	announce(name, password, code, expires, kind)
	logf("%s invitation for %s", kind, name)
	return nil
}

// invite code is empty when the admin asked for a share without one.
func announce(name, password, code string, expires int64, kind string) {
	lastShown = &shown{
		Name: name, Password: password, Kind: kind, Code: code, Expires: expires,
		Server: env("SERVER_ADDRESS", "<server address>"), Pin: serverFingerprint(),
	}
}

// ------------------------------------------------------- trusting a Mac -----

// A "#fez user=alice added=2026-09-10" line is kept above each cert.
func annotate(user, added string) string {
	if added == "" {
		added = time.Now().UTC().Format("2006-01-02")
	}
	return fmt.Sprintf("#fez user=%s added=%s\n", user, added)
}

// Pairs each cert with the annotation above it. Ones without are still
// returned, so a hand-edited bundle shows up rather than vanishing.
func readTrustedCerts() []trustedCert {
	raw, err := os.ReadFile(clientCerts)
	if err != nil {
		return nil
	}
	var out []trustedCert
	var pendingUser, pendingAdded string
	var block []string
	inBlock := false

	for _, line := range strings.Split(string(raw), "\n") {
		if !inBlock {
			if note := annotation.FindStringSubmatch(line); note != nil {
				pendingUser, pendingAdded = "", ""
				for _, pair := range strings.Fields(note[1]) {
					k, v, _ := strings.Cut(pair, "=")
					switch k {
					case "user":
						pendingUser = v
					case "added":
						pendingAdded = v
					}
				}
				continue
			}
			if strings.HasPrefix(line, "-----BEGIN CERTIFICATE-----") {
				block, inBlock = []string{line}, true
			}
			continue
		}
		block = append(block, line)
		if !strings.HasPrefix(line, "-----END CERTIFICATE-----") {
			continue
		}
		body := strings.Join(block, "\n") + "\n"
		inBlock = false
		user, added := pendingUser, pendingAdded
		pendingUser, pendingAdded = "", ""

		der, _ := pem.Decode([]byte(body))
		if der == nil {
			logf("ignoring an unparseable block in the trusted bundle")
			continue
		}
		parsed, err := x509.ParseCertificate(der.Bytes)
		if err != nil {
			logf("ignoring an unparseable block in the trusted bundle")
			continue
		}
		out = append(out, trustedCert{
			PEM: body, User: user, Added: added,
			Fingerprint: fingerprint(der.Bytes), Expires: parsed.NotAfter,
		})
	}
	return out
}

func certificateAlreadyTrusted(fp string) bool {
	for _, c := range readTrustedCerts() {
		if c.Fingerprint == fp {
			return true
		}
	}
	return false
}

// Rewrites the bundle without that cert (in place, since it is bind mounted).
func revokeCertificate(fp string) error {
	var kept strings.Builder
	var removed *trustedCert
	for _, entry := range readTrustedCerts() {
		if entry.Fingerprint == fp {
			e := entry
			removed = &e
			continue
		}
		if entry.User != "" {
			kept.WriteString(annotate(entry.User, entry.Added))
		}
		kept.WriteString(entry.PEM)
	}
	if removed == nil {
		return fmt.Errorf("that certificate is no longer in the bundle")
	}
	if err := os.WriteFile(clientCerts, []byte(kept.String()), 0o644); err != nil {
		return err
	}
	who := removed.User
	if who == "" {
		who = "unattributed"
	}
	logf("revoked certificate %.16s for %s", removed.Fingerprint, who)
	return nil
}

func applyEnrollment(event enrollment) {
	adminMu.Lock()
	defer adminMu.Unlock()

	der, _ := pem.Decode([]byte(event.Cert))
	if der == nil {
		logf("ignoring enrollment with an unparseable certificate")
		return
	}
	if _, err := x509.ParseCertificate(der.Bytes); err != nil {
		logf("ignoring enrollment with an unparseable certificate")
		return
	}
	if !userPattern.MatchString(event.User) {
		logf("ignoring enrollment with a suspicious user name")
		return
	}

	var invite *invitation
	for _, e := range readEnrollments() {
		if e.Hash == idOf(event.Code) {
			v := e
			invite = &v
			break
		}
	}
	if invite == nil {
		logf("ignoring enrollment: no outstanding invitation for that code")
		return
	}
	if invite.User != event.User {
		logf("ignoring enrollment: code belongs to %s not %s", invite.User, event.User)
		return
	}

	fp := fingerprint(der.Bytes)
	if certificateAlreadyTrusted(fp) {
		logf("certificate for %s is already trusted", event.User)
	} else {
		f, err := os.OpenFile(clientCerts, os.O_APPEND|os.O_WRONLY|os.O_CREATE, 0o644)
		if err != nil {
			logf("cannot append to the trusted bundle: %v", err)
			return
		}
		_, err = f.WriteString(annotate(event.User, "") + strings.TrimSpace(event.Cert) + "\n")
		f.Close()
		if err != nil {
			logf("cannot append to the trusted bundle: %v", err)
			return
		}
		os.Chmod(clientCerts, 0o644)
		logf("trusted certificate for %s %.16s", event.User, fp)
	}

	// Spending it here, not in the enroll handler, is what makes a code single use.
	list := []invitation{}
	for _, e := range readEnrollments() {
		if e.Hash != invite.Hash {
			list = append(list, e)
		}
	}
	if err := writeEnrollments(list); err != nil {
		logf("cannot rewrite the invitations: %v", err)
	}
}

// ------------------------------------------------------------- signalling ---

// Each container watches its own fifo, so no signal crosses a boundary.
// Non-blocking: with nothing reading, the open fails at once instead of hanging.
func poke(name string) {
	if !signalProcs {
		return
	}
	fd, err := syscall.Open(filepath.Join(signalDir, name),
		syscall.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		logf("could not signal %s: %v", name, err)
		return
	}
	syscall.Write(fd, []byte("go\n"))
	syscall.Close(fd)
	logf("poked %s", name)
}

// Opening without writing delivers nothing, so this only reports liveness.
func listening(name string) bool {
	if !signalProcs {
		return true
	}
	fd, err := syscall.Open(filepath.Join(signalDir, name),
		syscall.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	syscall.Close(fd)
	return true
}

// ------------------------------------------------------------------ logs ----

// Which container holds each log, by the hostname compose gave it.
var logSources = []struct{ label, hostname string }{
	{"fez", "fez"},
	{"samba", "samba"},
}

func logHostname(label string) (string, bool) {
	for _, s := range logSources {
		if s.label == label {
			return s.hostname, true
		}
	}
	return "", false
}

// Ids change on every recreate, so resolve by hostname from docker's own dir.
func containerIDFor(hostname string) string {
	entries, err := os.ReadDir(dockerLogs)
	if err != nil {
		return ""
	}
	best, newest := "", time.Time{}
	for _, e := range entries {
		id := e.Name()
		if !containerID.MatchString(id) {
			continue
		}
		host, err := os.ReadFile(filepath.Join(dockerLogs, id, "hostname"))
		if err != nil || strings.TrimSpace(string(host)) != hostname {
			continue
		}
		// A replaced but unremoved container leaves a stale dir; newest wins.
		info, err := os.Stat(filepath.Join(dockerLogs, id, id+"-json.log"))
		if err != nil {
			continue
		}
		if info.ModTime().After(newest) {
			best, newest = id, info.ModTime()
		}
	}
	return best
}

// Tail of the live log; a line that will not parse is printed as it is.
func tailLog(id string) (string, error) {
	path := filepath.Join(dockerLogs, id, id+"-json.log")
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return "", err
	}
	from := info.Size() - logTail
	if from < 0 {
		from = 0
	}
	if _, err := f.Seek(from, io.SeekStart); err != nil {
		return "", err
	}
	raw, err := io.ReadAll(f)
	if err != nil {
		return "", err
	}
	lines := strings.Split(string(raw), "\n")
	if from > 0 && len(lines) > 0 {
		lines = lines[1:] // a partial first line, cut by the seek
	}
	var out strings.Builder
	for _, line := range lines {
		if line == "" {
			continue
		}
		var entry struct {
			Log string `json:"log"`
		}
		if err := json.Unmarshal([]byte(line), &entry); err != nil || entry.Log == "" {
			out.WriteString(line + "\n")
			continue
		}
		out.WriteString(entry.Log)
	}
	return out.String(), nil
}

// ------------------------------------------------------------- installer ----

// SHA-256 of the server certificate, for pinning an install against a MITM.
var (
	pinOnce sync.Once
	pinned  string
)

func serverFingerprint() string {
	pinOnce.Do(func() {
		raw, err := os.ReadFile(serverCert)
		if err != nil {
			logf("could not read %s: %v", serverCert, err)
			return
		}
		block, _ := pem.Decode(raw)
		if block == nil {
			logf("could not parse %s", serverCert)
			return
		}
		pinned = fingerprint(block.Bytes)
	})
	return pinned
}

// Goes into a double-quoted shell string, so refuse anything but a host.
func serverAddress() string {
	addr := os.Getenv("SERVER_ADDRESS")
	if addr != "" && !hostPattern.MatchString(addr) {
		logf("warning: SERVER_ADDRESS is not a hostname or address, not baking it in")
		return ""
	}
	return addr
}

// Fills in the installer's own defaults, so the copy we hand out needs no
// arguments. Defaults only: a flag on the command line still wins.
func bakeInstaller(body []byte, code string) []byte {
	want := map[string]string{
		"SSH_HOST":             serverAddress(),
		"EXPECTED_FINGERPRINT": serverFingerprint(),
		"SNI_PREFIX":           sniPrefix,
		"ENROLL_CODE":          code,
	}
	lines := strings.Split(string(body), "\n")
	for i, line := range lines {
		name, rest, ok := strings.Cut(line, "=")
		if !ok || rest != `""` {
			continue
		}
		if value := want[name]; value != "" {
			lines[i] = name + `="` + value + `"`
			delete(want, name)
		}
	}
	for name, value := range want {
		if value != "" {
			logf("warning: no %s line to bake in %s", name, installer)
		}
	}
	return []byte(strings.Join(lines, "\n"))
}

// ------------------------------------------------------------------- ui -----

const logo = `<svg class="logo" viewBox="0 0 24 24" fill="none" stroke-width="1.7"
  stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path class="cloud"
  d="M18 10h-1.26A8 8 0 1 0 9 20h9a5 5 0 0 0 0-10z"/><circle class="clock" cx="11.5"
  cy="14.4" r="3.2"/><path class="clock" d="M11.5 12.8v1.6l1.4.9"/></svg>`

func esc(v string) string { return html.EscapeString(v) }

func pageHTML(body string) string {
	return `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>fez admin</title><style>` + style + `</style></head><body><div class="wrap">
<header><h1>` + logo + `fez admin</h1></header>
` + body + `
</div></body></html>`
}

func day(ms int64) string { return time.UnixMilli(ms).UTC().Format("2006-01-02") }

func renderHome(errMsg string) string {
	shares := readShares()
	var b strings.Builder

	// Shown once, then dismissed: the code is never stored in the clear.
	if lastShown != nil {
		who := esc(lastShown.Name)
		heading := "created " + who
		switch {
		case lastShown.Kind == "password":
			heading = "password for " + who
		case lastShown.Kind == "replacement":
			heading = "replacement invitation for " + who
		case lastShown.Code != "":
			heading = "send this to " + who
		}
		var body string
		switch {
		case lastShown.Code != "":
			note := ""
			if lastShown.Kind == "replacement" {
				note = `<p class="muted">Remember to revoke any old client certificates under <strong>allowed clients</strong>.</p>`
			}
			pin := ""
			if lastShown.Pin != "" {
				pin = " \\\n  --fingerprint " + esc(lastShown.Pin)
			}
			sni := ""
			if sniPrefix != "" {
				sni = " \\\n  --sni-prefix " + esc(sniPrefix)
			}
			body = `<p><a href="/install.sh?invite=` + esc(idOf(lastShown.Code)) + `" download>download
      ` + who + `'s install.sh</a> and send it over. The server address, the certificate
      fingerprint and the invitation are embedded in it.</p>
      ` + note + `
      <p>To use it, run:</p>
      <pre>bash ~/Downloads/install.sh</pre>
      <p class="muted">The invitation works only once, and expires on
      ` + day(lastShown.Expires) + `. With a copy of
      install.sh from anywhere else, the command is:</p>
      <pre>bash ~/Downloads/install.sh --server ` + esc(lastShown.Server) +
				` --enroll ` + esc(lastShown.Code) + pin + sni + `</pre>`
		case lastShown.Kind == "password":
			body = `<pre>Share password: ` + esc(lastShown.Password) + `</pre>
      <p class="muted">Type this into Finder when mounting the share.`
		default:
			body = `<pre>Share password: ` + esc(lastShown.Password) + `</pre>
      <p class="muted">No enroll code was generated, so only an existing client can
      connect to this share. Use <strong>new invitation</strong> on its row when you are
      ready to hand it out.`
		}
		b.WriteString(`<div class="banner">
      <a class="close" href="/?dismiss=1" title="dismiss" aria-label="dismiss">&times;</a>
      <h3>` + heading + `</h3>
      ` + body + `</p></div>`)
	}

	if errMsg != "" {
		b.WriteString(`<div class="banner err"><h3>that did not work</h3><p>` +
			esc(errMsg) + `</p></div>`)
	}

	// A dead watcher means reloads silently stop, so say so up front.
	if !listening("samba") {
		b.WriteString(`<div class="banner err"><h3>reloads are not getting through</h3>
       <p>Nothing is watching the samba fifo, so share changes made here will
       not reach it.</p></div>`)
	}

	b.WriteString("\n<h2>shares</h2>\n")
	if len(shares) == 0 {
		b.WriteString(`<p class="muted">no shares yet</p>`)
	} else {
		b.WriteString(`<table><tr><th>share</th><th>user</th><th>uid</th><th>quota</th><th>used</th><th></th></tr>`)
		for _, s := range shares {
			quota := s.Quota
			if quota == "" {
				quota = "none"
			}
			b.WriteString(`<tr>
      <td>` + esc(s.Name) + `</td>
      <td>` + esc(s.User) + `</td>
      <td>` + esc(s.UID) + `</td>
      <td>` + esc(quota) + `</td>
      <td>` + humanSize(diskUsage(s.Name)) + `</td>
      <td><form method="POST" action="/invite" class="inline">
        <input type="hidden" name="name" value="` + esc(s.Name) + `">
        <button type="submit" class="linkish">new invitation</button>
      </form>
      <form method="POST" action="/password" class="inline">
        <input type="hidden" name="name" value="` + esc(s.Name) + `">
        <button type="submit" class="linkish">show password</button>
      </form></td>
    </tr>`)
		}
		b.WriteString(`</table>`)
	}

	// Grouped by owner, so revoking a lost Mac means finding the person.
	if trusted := readTrustedCerts(); len(trusted) > 0 {
		b.WriteString(`<h2>allowed clients</h2><table>
    <tr><th>name</th><th>added</th><th>expires</th><th>fingerprint</th><th></th></tr>`)
		for _, c := range trusted {
			user := `<span class="muted">unattributed</span>`
			if c.User != "" {
				user = esc(c.User)
			}
			added := `<span class="muted">unknown</span>`
			if c.Added != "" {
				added = esc(c.Added)
			}
			b.WriteString(`<tr>
      <td>` + user + `</td>
      <td>` + added + `</td>
      <td>` + c.Expires.UTC().Format("2006-01-02") + `</td>
      <td class="fp">` + esc(c.Fingerprint) + `</td>
      <td><form method="POST" action="/revoke" class="inline">
        <input type="hidden" name="fingerprint" value="` + esc(c.Fingerprint) + `">
        <button type="submit" class="linkish danger">revoke</button>
      </form></td>
    </tr>`)
		}
		b.WriteString(`</table>`)
	}

	// No code column: only its hash is stored, so it is shown once and not again.
	if waiting := readEnrollments(); len(waiting) > 0 {
		b.WriteString(`<h2>waiting to enroll</h2><table>
      <tr><th>share</th><th>expires</th><th></th></tr>`)
		for _, e := range waiting {
			b.WriteString(`<tr>
        <td>` + esc(e.User) + `</td>
        <td>` + day(e.Expires) + `</td>
        <td><form method="POST" action="/cancel" class="inline">
          <input type="hidden" name="hash" value="` + esc(e.Hash) + `">
          <button type="submit" class="linkish danger">cancel</button>
        </form></td></tr>`)
		}
		b.WriteString(`</table>`)
	}

	b.WriteString(`
<h2>add a share</h2>
<form method="POST" action="/users">
  <label for="name">name (lowercase letters, digits and dashes)</label>
  <input id="name" name="name" required pattern="[a-z0-9][a-z0-9-]*" autocomplete="off">
  <label for="quota">quota, optional (for example 500 G, or 1 T)</label>
  <input id="quota" name="quota" placeholder="leave empty for no limit" autocomplete="off">
  <label class="check"><input type="checkbox" name="invite" value="1" checked>
    generate enroll code</label>
  <button type="submit">add share</button>
</form>

<h2>view logs</h2>
<p class="muted">
`)
	links := make([]string, 0, len(logSources))
	for _, s := range logSources {
		links = append(links, `<a href="/logs/`+s.label+`">`+s.label+`</a>`)
	}
	b.WriteString(strings.Join(links, " &middot; "))
	b.WriteString(`
</p>

<h2>disable admin interface</h2>
<p class="muted">To disable the local admin interface on <code>http://127.0.0.2:8080</code>:</p>
<pre>sudo launchctl bootout system/` + adminLabel + `
sudo launchctl disable system/` + adminLabel + `</pre>
`)
	return pageHTML(b.String())
}

// --------------------------------------------------------------- routing ---

// No DNS rebinding.
func hostAllowed(r *http.Request) bool {
	raw := r.Host
	host := raw
	if strings.HasPrefix(raw, "[") {
		if i := strings.LastIndex(raw, "]"); i >= 0 {
			host = raw[:i+1]
		}
	} else if i := strings.LastIndexByte(raw, ':'); i >= 0 {
		host = raw[:i]
	}
	return loopbackHost.MatchString(host)
}

// CSRF: posting here blind is enough to create shares or revoke a Mac. Browsers
// always send Origin cross-origin, so a mismatch is a no. Missing means curl.
func originAllowed(r *http.Request) bool {
	origin := r.Header.Get("Origin")
	if origin == "" {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	return loopbackHost.MatchString(u.Hostname())
}

// One table, so a route cannot be reachable without a handler or the reverse.
var posts = map[string]func(url.Values) error{
	"/revoke":   postRevoke,
	"/cancel":   postCancel,
	"/password": postPassword,
	"/invite":   postInvite,
	"/users":    postUsers,
}

func postRevoke(form url.Values) error {
	{
		fp := strings.TrimSpace(form.Get("fingerprint"))
		if !hashPattern.MatchString(fp) {
			return fmt.Errorf("that is not a fingerprint")
		}
		return revokeCertificate(fp)
	}
}

func postCancel(form url.Values) error {
	{
		hash := strings.TrimSpace(form.Get("hash"))
		if !hashPattern.MatchString(hash) {
			return fmt.Errorf("that is not an invitation")
		}
		list := readEnrollments()
		kept, who := []invitation{}, ""
		for _, e := range list {
			if e.Hash == hash {
				who = e.User
				continue
			}
			kept = append(kept, e)
		}
		if who == "" {
			return fmt.Errorf("that invitation is already gone")
		}
		if err := writeEnrollments(kept); err != nil {
			return err
		}
		logf("cancelled invitation for %s", who)
		return nil
	}
}

// Reads a share password back out, for when someone has lost theirs.
func postPassword(form url.Values) error {
	{
		name := strings.TrimSpace(form.Get("name"))
		if !userPattern.MatchString(name) {
			return fmt.Errorf("that is not a share name")
		}
		s, ok := findShare(name)
		if !ok {
			return fmt.Errorf("there is no share called %q", name)
		}
		if s.Password == "" {
			return fmt.Errorf("no PASSWORD= in %s.conf", name)
		}
		announce(name, s.Password, "", 0, "password")
		return nil
	}
}

func postInvite(form url.Values) error {
	{
		name := strings.TrimSpace(form.Get("name"))
		if !userPattern.MatchString(name) {
			return fmt.Errorf("that is not a share name")
		}
		s, ok := findShare(name)
		if !ok {
			return fmt.Errorf("there is no share called %q", name)
		}
		if s.Password == "" {
			return fmt.Errorf("no PASSWORD= in %s.conf, so there is nothing to send", name)
		}
		return issueInvite(name, s.Password, true)
	}
}

func postUsers(form url.Values) error {
	{
		name := strings.TrimSpace(form.Get("name"))
		quota := strings.TrimSpace(form.Get("quota"))
		if !userPattern.MatchString(name) {
			return fmt.Errorf("name is lowercase letters, digits and dashes")
		}
		if quota != "" && !quotaPattern.MatchString(quota) {
			return fmt.Errorf("quota looks like \"500 G\" or \"1 T\", or empty")
		}
		s, err := createShare(name, quota)
		if err != nil {
			return err
		}
		// Checkboxes only submit when ticked, so absence means they unticked it.
		if form.Get("invite") != "" {
			return issueInvite(name, s.Password, false)
		}
		announce(name, s.Password, "", 0, "new")
		return nil
	}
}

func adminHandler(w http.ResponseWriter, r *http.Request) {
	send := func(status int, contentType, body string) {
		w.Header().Set("content-type", contentType)
		w.Header().Set("cache-control", "no-store")
		w.WriteHeader(status)
		io.WriteString(w, body)
	}

	if !hostAllowed(r) {
		logf("refused host %q", r.Host)
		send(http.StatusForbidden, "text/plain", "reach this page at 127.0.0.2, not by name\n")
		return
	}
	if r.Method != http.MethodGet && !originAllowed(r) {
		logf("refused cross origin request from %q", r.Header.Get("Origin"))
		send(http.StatusForbidden, "text/plain", "cross origin requests are not accepted\n")
		return
	}

	adminMu.Lock()
	defer adminMu.Unlock()

	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/":
		if r.URL.Query().Get("dismiss") != "" {
			lastShown = nil
		}
		send(http.StatusOK, "text/html; charset=utf-8", renderHome(""))

	// The copy the installer left on the server, so the admin can send both
	// halves: the script and the line to run it with.
	case r.Method == http.MethodGet && r.URL.Path == "/install.sh":
		body, err := os.ReadFile(installer)
		if err != nil {
			send(http.StatusNotFound, "text/plain", "no installer on this server\n")
			return
		}
		if len(body) == 0 {
			send(http.StatusNotFound, "text/plain", "the installer copy is empty\n")
			return
		}
		// The plaintext code is never stored, only held for the open banner, so
		// a pre-filled installer exists for that one invitation and no other.
		code := ""
		if want := r.URL.Query().Get("invite"); want != "" {
			if lastShown == nil || lastShown.Code == "" || idOf(lastShown.Code) != want {
				send(http.StatusNotFound, "text/plain",
					"that invitation is no longer open; issue a new one\n")
				return
			}
			open := false
			for _, e := range readEnrollments() {
				if e.Hash == want {
					open = true
				}
			}
			if !open {
				send(http.StatusNotFound, "text/plain",
					"that invitation has been used or cancelled\n")
				return
			}
			code = lastShown.Code
		}
		baked := bakeInstaller(body, code)
		w.Header().Set("content-type", "text/x-shellscript")
		w.Header().Set("content-disposition", `attachment; filename="install.sh"`)
		w.Header().Set("content-length", strconv.Itoa(len(baked)))
		w.Header().Set("cache-control", "no-store")
		w.WriteHeader(http.StatusOK)
		w.Write(baked)

	case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/logs/"):
		label := strings.TrimPrefix(r.URL.Path, "/logs/")
		hostname, ok := logHostname(label)
		if !ok {
			send(http.StatusNotFound, "text/plain", "no such log\n")
			return
		}
		id := containerIDFor(hostname)
		if id == "" {
			send(http.StatusServiceUnavailable, "text/plain",
				fmt.Sprintf("no running %s container found\n", label))
			return
		}
		body, err := tailLog(id)
		if err != nil {
			send(http.StatusServiceUnavailable, "text/plain",
				fmt.Sprintf("could not read the %s log: %v\n", label, err))
			return
		}
		if body == "" {
			body = "(the log is empty)\n"
		}
		send(http.StatusOK, "text/plain; charset=utf-8", body)

	case r.Method == http.MethodPost && posts[r.URL.Path] != nil:
		r.Body = http.MaxBytesReader(w, r.Body, maxForm)
		if err := r.ParseForm(); err != nil {
			send(http.StatusBadRequest, "text/plain", "could not read the form\n")
			return
		}
		if err := posts[r.URL.Path](r.PostForm); err != nil {
			send(http.StatusBadRequest, "text/html; charset=utf-8", renderHome(err.Error()))
			return
		}
		w.Header().Set("location", "/")
		w.WriteHeader(http.StatusSeeOther)

	default:
		send(http.StatusNotFound, "text/plain", "not found\n")
	}
}
ADMINGO
cat > /etc/fez/build/style.go <<'STYLEGO'
package main

// The admin pages are the only html, so one stylesheet, inlined.
const style = `
:root {
  --bg:#ffffff; --panel:#f6f7f9; --ink:#1f2933; --bright:#0b1f33;
  --muted:#5a6673; --line:#d3d9e0; --accent:#0b3d6b; --gold:#8a6a1f;
  --warn:#8a2f2f;
  --mono:ui-monospace,SFMono-Regular,"SF Mono",Menlo,Consolas,monospace;
}
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--ink);
  font:15px/1.65 -apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,sans-serif; }
.wrap { max-width:64rem; margin:0 auto; padding:0 1.75rem 3rem; }

header { padding:2.5rem 0 1.75rem; margin-bottom:2rem;
  border-bottom:3px double var(--accent); }
h1 { font-size:1.95rem; font-weight:700; margin:0; color:var(--accent);
  letter-spacing:-.01em; }
.logo { width:1em; height:1em; vertical-align:-.12em; margin-right:.4rem; }
.logo .cloud { stroke:var(--accent); stroke-width:1.6; }
.logo .clock { stroke:var(--gold); stroke-width:1.6; }

h2 { font-size:.82rem; font-weight:700; color:var(--accent);
  text-transform:uppercase; letter-spacing:.09em;
  margin:2.5rem 0 .9rem; padding-bottom:.45rem;
  border-bottom:1px solid var(--line); }
h3 { font-size:1rem; font-weight:700; color:var(--bright); margin:0 0 .4rem; }
p { margin:0 0 .9rem; }
a { color:var(--accent); text-decoration:underline; text-underline-offset:2px; }
strong { color:var(--bright); font-weight:700; }
code { font-family:var(--mono); font-size:.88em; color:var(--bright);
  background:var(--panel); padding:.05em .3em; border:1px solid var(--line); }
pre { background:var(--panel); border:1px solid var(--line);
  border-left:4px solid var(--accent); padding:.9rem 1.1rem; overflow-x:auto;
  margin:0 0 1.1rem; font:.82rem/1.6 var(--mono); color:var(--bright); }

table { border-collapse:collapse; width:100%; margin:0 0 1.2rem; font-size:.9rem; }
th, td { text-align:left; padding:.55rem .7rem; border:1px solid var(--line); }
th { background:var(--accent); color:#fff; font-weight:700; font-size:.72rem;
  text-transform:uppercase; letter-spacing:.07em; }
tbody tr:nth-child(even) { background:var(--panel); }
td:first-child { font-weight:700; color:var(--bright); white-space:nowrap; }
td:last-child { white-space:nowrap; }
td.fp { font-family:var(--mono); font-size:.76rem; font-weight:400;
  color:var(--muted); }

form { background:var(--panel); border:1px solid var(--line);
  border-left:4px solid var(--gold); padding:1.1rem 1.2rem; }
label { display:block; margin:.7rem 0 .25rem; color:var(--muted); font-size:.72rem;
  text-transform:uppercase; letter-spacing:.07em; font-weight:700; }
label.check { display:flex; align-items:center; gap:.5rem; margin-top:1rem;
  text-transform:none; letter-spacing:0; font-weight:400; font-size:.9rem;
  color:var(--ink); }
label.check input { width:auto; }
input { font:inherit; background:var(--bg); color:var(--ink);
  border:1px solid var(--line); padding:.45rem .55rem; width:100%; max-width:22rem; }
input:focus { outline:2px solid var(--accent); outline-offset:-1px; }
button { font:inherit; margin-top:1.1rem; background:var(--accent); color:#fff;
  border:0; padding:.55rem 1.2rem; cursor:pointer; font-weight:700;
  font-size:.74rem; text-transform:uppercase; letter-spacing:.08em; }
button:hover { background:var(--bright); }

.banner { position:relative; background:var(--panel); border:1px solid var(--line);
  border-left:4px solid var(--gold); padding:1rem 1.2rem; margin:0 0 1.4rem; }
.banner h3 { margin:0 2rem .45rem 0; color:var(--accent); }
.banner .close { position:absolute; top:.5rem; right:.85rem; line-height:1;
  font-size:1.35rem; color:var(--muted); text-decoration:none; }
.banner .close:hover { color:var(--accent); }
.err { border-left-color:var(--warn); }
.err h3 { color:var(--warn); }
.muted { color:var(--muted); font-size:.86rem; }

/* The per row action sits in a table cell, so it must not carry the panel
   styling the add form has. */
form.inline { display:inline; background:none; border:0; padding:0; margin:0 .6rem 0 0; }
button.linkish { font:inherit; font-size:.86rem; margin:0; padding:0; background:none;
  border:0; color:var(--accent); cursor:pointer; font-weight:400;
  text-transform:none; letter-spacing:0; text-decoration:underline;
  text-underline-offset:2px; }
button.linkish:hover { background:none; color:var(--bright); }
button.linkish.danger { color:var(--warn); }
button.linkish.danger:hover { color:#5e1f1f; }
`
STYLEGO
chmod 644 /etc/fez/build/go.mod /etc/fez/build/*.go

echo "--- setting up share '$SHARE'"
SHARE_CREATED=0
if [ ! -f "/etc/fez/users/$SHARE.conf" ]; then
  # Its own uid, so permissions actually separate the shares.
  UID_NEXT=1000
  for f in /etc/fez/users/*.conf; do
    [ -e "$f" ] || continue
    used="$(sed -n 's/^TM_UID=//p' "$f" | head -1)"
    [ -n "$used" ] && [ "$used" -ge "$UID_NEXT" ] && UID_NEXT=$((used + 1))
  done

  # Empty VOLUME_SIZE_LIMIT means no quota.
  cat > "/etc/fez/users/$SHARE.conf" <<CONFFILE
TM_USERNAME=$SHARE
TM_GROUPNAME=$SHARE
PASSWORD=$(openssl rand -hex 8)
SHARE_NAME=$SHARE
TM_UID=$UID_NEXT
TM_GID=$UID_NEXT
VOLUME_SIZE_LIMIT=
CONFFILE
  chmod 600 "/etc/fez/users/$SHARE.conf"

  mkdir -p "/tm/$SHARE"
  chown "$UID_NEXT:$UID_NEXT" "/tm/$SHARE"
  chmod 700 "/tm/$SHARE"
  SHARE_CREATED=1
fi

cat > /etc/fez/timemachine-entrypoint <<'TMENTRY'
#!/bin/sh
# Builds smb.conf from /etc/fez/users/*.conf, then runs smbd in the foreground.
set -eu

CONF=/etc/samba/smb.conf

mkdir -p /var/lib/samba/private /var/log/samba/cores /run/samba

# Rebuilds smb.conf and syncs every share into samba. Safe to re-run: the new
# config is swapped in atomically and passwords are re-applied every time.
build_config() {
  tmp="$CONF.new"

  # macOS-required settings and overrides. do not change.
  cat > "$tmp" <<'GLOBAL' || return 1
[global]
   access based share enum = yes
   hide unreadable = yes
   inherit permissions = no
   load printers = no
   max log size = 0
   security = user
   server min protocol = SMB2
   ntlm auth = no
   server role = standalone server
   smb ports = 4445
   workgroup = WORKGROUP
   vfs objects = fruit streams_xattr
   fruit:aapl = yes
   fruit:nfs_aces = no
   fruit:model = TimeCapsule8,119
   fruit:metadata = stream
   fruit:veto_appledouble = no
   fruit:posix_rename = yes
   fruit:zero_file_id = yes
   fruit:wipe_intentionally_left_blank_rfork = yes
   fruit:delete_empty_adfiles = yes
GLOBAL

  # Level 1 is startup and errors only; auth_audit:3 logs each login attempt.
  echo "   log level = ${LOG_LEVEL:-1 auth_audit:3}" >> "$tmp" || return 1

  # smbpasswd refuses to run without a loadable config, and $CONF is only
  # written at the end, so seed the global section on a first boot.
  [ -s "$CONF" ] || cp "$tmp" "$CONF" || return 1

  for conf in /etc/fez/users/*.conf; do
    [ -e "$conf" ] || continue
    unset TM_USERNAME TM_GROUPNAME TM_UID TM_GID PASSWORD SHARE_NAME VOLUME_SIZE_LIMIT
    . "$conf"
    TM_GROUPNAME="${TM_GROUPNAME:-${TM_USERNAME:-}}"
    if [ -z "${TM_USERNAME:-}" ] || [ -z "${TM_UID:-}" ] || [ -z "${TM_GID:-}" ] \
      || [ -z "${PASSWORD:-}" ] || [ -z "${SHARE_NAME:-}" ]; then
      echo "ERROR: $conf is missing one of TM_USERNAME TM_UID TM_GID PASSWORD SHARE_NAME" >&2
      rm -f "$tmp"
      return 1
    fi

    grep -q "^$TM_GROUPNAME:" /etc/group || addgroup -g "$TM_GID" "$TM_GROUPNAME" || return 1
    # -H: admin-ui already made and chowned the share dir on the host.
    id -u "$TM_USERNAME" > /dev/null 2>&1 || adduser -u "$TM_UID" -H \
      -G "$TM_GROUPNAME" -h "/tm/$TM_USERNAME" -s /sbin/nologin -D "$TM_USERNAME" || return 1

    # -a fails when the user is already in the passdb, which a reload expects.
    smbpasswd -L -a -n "$TM_USERNAME" > /dev/null 2>&1 || true
    smbpasswd -L -e -n "$TM_USERNAME" > /dev/null || return 1
    # Unconditional, so a rotated share password lands without a restart.
    printf '%s\n%s\n' "$PASSWORD" "$PASSWORD" \
      | smbpasswd -L -s "$TM_USERNAME" > /dev/null || return 1

    cat >> "$tmp" <<SHARE || return 1

[$SHARE_NAME]
   path = /tm/$TM_USERNAME
   inherit permissions = no
   read only = no
   valid users = $TM_USERNAME
   vfs objects = fruit streams_xattr
   fruit:time machine = yes
SHARE
    # Empty means no quota; admin-ui allows "500 G" but samba wants no space.
    LIMIT="$(printf '%s' "${VOLUME_SIZE_LIMIT:-}" | tr -d ' ')"
    if [ -n "$LIMIT" ]; then
      echo "   fruit:time machine max size = $LIMIT" >> "$tmp" || return 1
    fi
    echo "--- share $SHARE_NAME at /tm/$TM_USERNAME uid $TM_UID"
  done

  mv "$tmp" "$CONF" || return 1
}

build_config || exit 1

# Without xattrs Time Machine corrupts backups quietly, so say so loudly.
if touch /tm/.xattr-test 2> /dev/null; then
  setfattr -n user.fez -v 1 /tm/.xattr-test 2> /dev/null \
    || echo "WARNING: /tm cannot store xattrs; Time Machine backups may fail" >&2
  rm -f /tm/.xattr-test
else
  echo "WARNING: /tm is not writable" >&2
fi

# admin-ui pokes the fifo when a share is added or its password rotates. Rebuild
# and SIGHUP smbd instead of restarting, so backups in flight are not dropped.
if [ -p /signals/samba ]; then
  (
    exec 3<> /signals/samba
    while read -r _ <&3; do
      if build_config; then
        if kill -HUP 1; then
          echo "--- smb.conf reloaded"
        else
          echo "WARNING: could not signal smbd to reload" >&2
        fi
      else
        echo "WARNING: nudge ignored, smb.conf left as it was" >&2
      fi
    done
  ) &
fi

exec smbd --foreground --no-process-group --debug-stdout
TMENTRY
chmod 755 /etc/fez/timemachine-entrypoint


# Fifos, not files: a write blocks until the watcher reads it, and a write with
# nothing listening fails at once instead of being lost.
mkdir -p /etc/fez/signals
chmod 700 /etc/fez/signals
[ -p /etc/fez/signals/samba ] || { rm -f /etc/fez/signals/samba; mkfifo /etc/fez/signals/samba; }
chown root:root /etc/fez/signals/samba
chmod 600 /etc/fez/signals/samba

echo "--- writing docker-compose.yml"

# Quoted heredoc, so the dockerfile's own $ and \ survive; sed fills the gaps.
cat <<'COMPOSE' | sed \
  -e "s|__HOST_ADDR__|$HOST_ADDR|g" \
  -e "s|__SNI_PREFIX__|$SNI_PREFIX|g" \
  -e "s|__TLS_PORT__|$TLS_PORT|g" \
  > /etc/fez/docker-compose.yml
x-logging: &fez-logging
  driver: json-file
  options:
    max-size: "20m"
    max-file: "2"

services:
  samba:
    image: fez-samba:local
    build:
      context: ./build
      dockerfile_inline: |
        FROM alpine:3
        RUN apk add --no-cache samba-server samba-common-tools attr
        RUN touch /etc/samba/lmhosts && rm -f /etc/samba/smb.conf
    container_name: fez-samba
    hostname: samba
    restart: always
    logging: *fez-logging
    entrypoint: ["/bin/sh", "/entrypoint.sh"]
    cap_drop:
      - ALL
    cap_add:
      - SETUID # smbd forks per connection and becomes the share's user
      - SETGID
      - DAC_OVERRIDE
    security_opt:
      - no-new-privileges:true
    volumes:
      - /tm:/tm
      - /etc/fez/users:/etc/fez/users:ro
      - /etc/fez/timemachine-entrypoint:/entrypoint.sh:ro
      # Restarts samba when admin-ui pokes the fifo.
      - /etc/fez/signals/samba:/signals/samba
    tmpfs:
      - /run/samba
    networks:
      - smb

  # Everything else: terminates mTLS, routes by SNI, serves enroll and admin.
  fez:
    image: fez-server:local
    # Built here from the sources setup put in ./build, with alpine's own go.
    # The result is static, so the stage it runs in can be empty.
    build:
      context: ./build
      dockerfile_inline: |
        FROM alpine:3 AS build
        RUN apk add --no-cache go
        COPY go.mod *.go /src/
        # Update go.mod so toolset always matches the alpine version.
        RUN cd /src \
         && sed -i "s/^go .*/go $(go env GOVERSION | cut -c3- | cut -d. -f1,2)/" go.mod \
         && GOTOOLCHAIN=local CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /fez .
        FROM scratch
        COPY --from=build /fez /fez
    container_name: fez
    hostname: fez
    restart: always
    logging: *fez-logging
    depends_on:
      - samba
    command: ["/fez"]
    read_only: true
    cap_drop:
      - ALL
    cap_add:
      - CHOWN # make new share dirs the correct uid
      - DAC_READ_SEARCH # traverse the 0700 dirs root does not own
    security_opt:
      - no-new-privileges:true
    environment:
      - SERVER_ADDRESS=__HOST_ADDR__
      - SNI_PREFIX=__SNI_PREFIX__
    ports:
      - "__TLS_PORT__:8443"
    volumes:
      - /etc/fez/install.sh:/app/install.sh:ro
      - /etc/fez/sni-prefix:/etc/fez/sni-prefix:ro
      - /etc/fez/server-cert.pem:/etc/fez/server-cert.pem:ro
      - /etc/fez/server-key.pem:/etc/fez/server-key.pem:ro
      - /etc/fez/users:/etc/fez/users
      - /etc/fez/client-certs.pem:/etc/fez/client-certs.pem
      - /etc/fez/admin-certs.pem:/etc/fez/admin-certs.pem
      - /etc/fez/enrollments.json:/etc/fez/enrollments.json
      - /etc/fez/signals/samba:/signals/samba
      - /tm:/tm # writable, for creating share folders
      # Container logs for the admin page
      - /var/lib/docker/containers:/var/lib/docker/containers:ro
    networks:
      - smb
      - edge
COMPOSE

cat >> /etc/fez/docker-compose.yml <<'COMPOSE'
networks:
  # No egress; only edge carries the published port.
  smb:
    internal: true
  edge:
COMPOSE
chmod 600 /etc/fez/docker-compose.yml

echo "--- starting containers"
cd /etc/fez
docker compose up -d --build

# A container started just now already has the share; one that was already
# running needs a nudge. The fifo blocks on no reader, so cap the wait.
if [ "$SHARE_CREATED" = "1" ]; then
  echo "--- reloading Samba for '$SHARE'"
  timeout 5 sh -c 'printf "\n" > /etc/fez/signals/samba' \
    || echo "--- no reader on the fifo; samba will pick it up on next start"
fi

echo "--- server ready"
REMOTE

  say "server configured"
}

# Leaves a copy on the server so the admin page can hand it out.
upload_installer() {
  if [ ! -f "$0" ]; then
    note "running from a pipe, so no installer to copy to the server"
    return 0
  fi
  step "Copying the installer to the server"
  server_run "mkdir -p $REMOTE_CONF_DIR && cat > $REMOTE_CONF_DIR/install.sh && chmod 644 $REMOTE_CONF_DIR/install.sh" < "$0"
  say "$REMOTE_CONF_DIR/install.sh"
}

# The server decides the password: it may already have one from an earlier Mac.
fetch_share_password() {
  local password
  password="$(ssh_run "sed -n 's/^PASSWORD=//p' $REMOTE_CONF_DIR/users/$SHARE_NAME.conf | head -1")"
  case "$password" in
    ''|*[!0-9a-f]*) die "could not read the share password back from the server" ;;
  esac
  printf '%s' "$password"
}

# ------------------------------------------------------------ enrollment ----

# Every name is gated by the server's prefix, so a client without it reaches
# nothing and is never told which certificates the server would accept.
apply_sni_prefix() {
  [ "$SNI_APPLIED" = "0" ] || return 0
  [ -n "$SNI_PREFIX" ] || return 0
  SERVER_NAME="$SNI_PREFIX.$SERVER_NAME"
  PUBLIC_NAME="$SNI_PREFIX.$PUBLIC_NAME"
  ADMIN_NAME="$SNI_PREFIX.$ADMIN_NAME"
  SNI_APPLIED=1
}

# Read back over ssh, since only the server knows it and it never changes.
fetch_sni_prefix() {
  local prefix
  prefix="$(ssh_run "cat $REMOTE_CONF_DIR/sni-prefix")"
  case "$prefix" in
    ''|*[!0-9a-f]*) die "could not read the server name prefix back from the server" ;;
  esac
  SNI_PREFIX="$prefix"
  apply_sni_prefix
}

# Swaps an invitation code for a place on the server.
submit_enrollment() {
  step "Handing your certificate to the server"

  local cert body response
  cert="$(sudo cat "$CONF_DIR/client-cert.pem")"
  body="$cert"$'\n'

  # curl checks the hostname and our cert says localhost, ugh
  response="$( {
      printf 'PUT /enroll/%s HTTP/1.1\r\nHost: %s\r\n' "$ENROLL_CODE" "$PUBLIC_NAME"
      printf 'Content-Type: application/x-pem-file\r\nContent-Length: %s\r\n' "${#body}"
      printf 'Connection: close\r\n\r\n%s' "$body"
    } | "$OPENSSL" s_client -quiet \
      -connect "$SSH_HOST:$REMOTE_TLS_PORT" -servername "$PUBLIC_NAME" \
      -CAfile "$CONF_DIR/server-ca.pem" -verify 5 -verify_return_error 2> /dev/null || true)"

  [ -n "$response" ] || die "no answer from $SSH_HOST:$REMOTE_TLS_PORT
    the server may not be running the enrollment service."

  case "$response" in
    *'"error"'*|*' 404 '*|*' 400 '*|*' 413 '*)
      local reason
      reason="$(printf '%s' "$response" | sed -n 's/.*"error":"\([^"]*\)".*/\1/p' | head -1)"
      [ -n "$reason" ] || reason="the server refused it"
      die "enrollment failed: $reason
    invitation codes are single use and expire; ask for a new one" ;;
  esac

  local user password
  user="$(printf '%s' "$response" | sed -n 's/.*"user":"\([^"]*\)".*/\1/p' | head -1)"
  password="$(printf '%s' "$response" | sed -n 's/.*"password":"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$user" ] || die "the server answered, but not with a share name; nothing was changed on this Mac"

  SHARE_NAME="$user"
  SMB_USER="$user"
  ENROLLED_PASSWORD="$password"
  say "enrolled as '$user'"
  note "the server is adding your certificate now"
}

# One mutual-TLS handshake. The caller decides where the output goes.
client_handshake() {
  printf 'Q\n' | sudo "$OPENSSL" s_client -connect "$SSH_HOST:$REMOTE_TLS_PORT" \
    -servername "$SERVER_NAME" -cert "$CONF_DIR/client-cert.pem" \
    -key "$CONF_DIR/client-key.pem" -CAfile "$CONF_DIR/server-ca.pem" \
    -verify 5 -verify_return_error
}

# The proxy needs a second to reload before it'll accept the new cert.
wait_until_trusted() {
  step "Waiting to be let in"

  local waited=0
  while [ "$waited" -lt 30 ]; do
    if client_handshake > /dev/null 2>&1; then
      say "the server accepts this Mac"
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done

  warn "the server has not accepted this certificate yet"
  note "it usually takes a couple of seconds; the tunnel is installed either"
  note "way, so try mounting the share again in a minute"
}

# sha256 of a certificate on stdin, as lowercase hex without colons: the same
# form --fingerprint takes, so the two are directly comparable.
fingerprint_of() {
  "$OPENSSL" x509 -noout -fingerprint -sha256 2>/dev/null \
    | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}

# Refuses to continue unless the given certificate is exactly the one pinned
# with --fingerprint. The check runs even when the certificate came over SSH,
# so a misbehaving server is caught there too.
check_server_fingerprint() {
  local cert="$1" actual
  [ -n "$EXPECTED_FINGERPRINT" ] || return 0

  actual="$(printf '%s\n' "$cert" | fingerprint_of)"
  if [ "$actual" != "$EXPECTED_FINGERPRINT" ]; then
    die "the server certificate does not match --fingerprint
    expected: $EXPECTED_FINGERPRINT
    actual:   ${actual:-<unparseable certificate>}

    This could mean the address is wrong or someone is between you and the
    server. Do not continue; confirm the fingerprint with whoever runs the
    server."
  fi
  say "server certificate matches --fingerprint (sha256)"
}

# Grabs the server cert off the wire, TOFU.
certificate_from_tls() {
  # openssl exits non-zero here because we send no client certificate
  { "$OPENSSL" s_client -connect "$SSH_HOST:$REMOTE_TLS_PORT" \
      -servername "$SERVER_NAME" -showcerts < /dev/null 2> /dev/null || true; } \
    | awk '/-----BEGIN CERTIFICATE-----/ { if (n++ == 0) p = 1 }
           p { print }
           /-----END CERTIFICATE-----/ { p = 0 }'
}

fetch_server_certificate() {
  step "Fetching the server certificate"

  local cert
  if [ "$NO_SSH" = "1" ]; then
    cert="$(certificate_from_tls)"
    [ -n "$cert" ] || die "nothing answered at $SSH_HOST:$REMOTE_TLS_PORT
    check the address, and that the server is running"
    say "read from $SSH_HOST:$REMOTE_TLS_PORT"
  else
    cert="$(ssh_run "cat $REMOTE_CONF_DIR/server-cert.pem")"
  fi
  case "$cert" in
    *"BEGIN CERTIFICATE"*) ;;
    *) die "server certificate looks wrong" ;;
  esac

  check_server_fingerprint "$cert"

  printf '%s\n' "$cert" | sudo tee "$CONF_DIR/server-ca.pem" > /dev/null
  sudo chmod 644 "$CONF_DIR/server-ca.pem"
  say "saved to $CONF_DIR/server-ca.pem"

  if [ "$NO_SSH" = "1" ]; then
    note "fingerprint: $(printf '%s\n' "$cert" | fingerprint_of)"
    if [ -z "$EXPECTED_FINGERPRINT" ]; then
      note "worth confirming that with whoever runs the server"
    fi
  fi
}

# ----------------------------------------------------------- the tunnel -----

# Drops a plist in place and reloads it. Reads the plist on stdin.
# Second argument: "on" starts it, "off" installs it disabled so launchd also
# skips it at boot, "keep" rewrites the plist without touching whether it runs.
install_plist() {
  local label="$1" mode="${2:-on}" path="$LAUNCHD_DIR/$1.plist" loaded=0
  if sudo launchctl print "system/$label" > /dev/null 2>&1; then loaded=1; fi

  sudo tee "$path" > /dev/null
  sudo chown root:wheel "$path"
  sudo chmod 644 "$path"

  case "$mode" in
    off)
      sudo launchctl bootout "system/$label" 2> /dev/null || true
      sudo launchctl disable "system/$label"
      ;;
    keep)
      # Only reload if it was already running, so a re-run never switches it on
      # or off behind your back.
      if [ "$loaded" = "1" ]; then
        sudo launchctl bootout "system/$label" 2> /dev/null || true
        sudo launchctl bootstrap system "$path"
      fi
      ;;
    *)
      sudo launchctl bootout "system/$label" 2> /dev/null || true
      # In case an earlier run disabled it; bootstrap is refused otherwise.
      sudo launchctl enable "system/$label" 2> /dev/null || true
      sudo launchctl bootstrap system "$path"
      ;;
  esac
}

install_launchd_jobs() {
  step "Installing the local tunnel"

  # Sandbox for the relay: outbound to one port, and a handful of files.
  # Everything else is denied.
  sudo tee "$CONF_DIR/tunnel.sb" > /dev/null <<SANDBOX
(version 1)
(deny default)

(allow process-exec (literal "/usr/bin/ruby"))

; Metadata only, not contents: getaddrinfo stats paths outside the list below,
; and a path scoped file-read* does not cover that.
(allow file-read-metadata)

; Ruby resolves the realpath of everything it loads, so the directories on the
; way have to be readable too, not just the leaves.
(allow file-read*
       (literal "/")
       (literal "/private")
       ; /etc is a symlink to private/etc
       (literal "/etc")
       (literal "/private/etc")
       (literal "/private/etc/hosts")
       (literal "/private/etc/resolv.conf")
       (subpath "/private/etc/fez")
       (subpath "/usr")
       (subpath "/System")
       (subpath "/dev"))

; The unix socket is how getaddrinfo reaches mDNSResponder, so a hostname works
; here and not just a literal address.
(allow network-outbound
       (literal "/private/var/run/mDNSResponder")
       (remote ip "*:$REMOTE_TLS_PORT"))
SANDBOX
  sudo chown root:wheel "$CONF_DIR/tunnel.sb"
  sudo chmod 644 "$CONF_DIR/tunnel.sb"

  # Quoted heredoc: the script is full of $stdin and #{} that must survive.
  sudo tee "$CONF_DIR/tunnel.rb" > /dev/null <<'TUNNELRB'
#!/usr/bin/ruby
# Relays the launchd socket on fd 0 and 1 to the server over mutual TLS.
# Replaces openssl s_client, whose LibreSSL build spins at 100% cpu on a closed
# connection and cannot be told to stop without it eating bytes of the stream.
require 'openssl'
require 'socket'

CONF, HOST, PORT, SNI = ARGV
abort "usage: tunnel.rb CONF_DIR HOST PORT SNI" if SNI.nil?

# The key arrives on fd 4, opened by root before privileges were dropped, so
# this process never needs read access to the file itself.
key = IO.new(4).read

ctx = OpenSSL::SSL::SSLContext.new
ctx.cert = OpenSSL::X509::Certificate.new(File.read("#{CONF}/client-cert.pem"))
ctx.key = OpenSSL::PKey.read(key)
ctx.ca_file = "#{CONF}/server-ca.pem"
ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
# The server certificate is deliberately generic, so it is pinned by its issuer
# rather than by name; the SNI below is what selects the route, not an identity.
ctx.verify_hostname = false
ctx.min_version = OpenSSL::SSL::TLS1_2_VERSION

$stdin.binmode
$stdout.binmode
$stdout.sync = true

tcp = TCPSocket.new(HOST, PORT.to_i)
tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, true)
ssl = OpenSSL::SSL::SSLSocket.new(tcp, ctx)
ssl.hostname = SNI
ssl.sync_close = true
ssl.connect

# One thread per direction. copy_stream reads through the ssl object, so records
# already decrypted into its buffer are not stranded the way a bare select
# would strand them, and it returns on eof instead of spinning on a ready fd.
done = Thread::Queue.new
up = Thread.new do
  IO.copy_stream($stdin, ssl) rescue nil
  done << :up
end
down = Thread.new do
  IO.copy_stream(ssl, $stdout) rescue nil
  done << :down
end

# Either direction finishing ends the session: ruby cannot half close a tls
# socket, so there is no way to shut one way down and keep draining the other.
done.pop
[up, down].each(&:kill)
ssl.close rescue nil
TUNNELRB
  sudo chown root:wheel "$CONF_DIR/tunnel.rb"
  sudo chmod 644 "$CONF_DIR/tunnel.rb"

  # The alias has to exist before launchd can bind 127.0.0.2:445 to it.
  sudo ifconfig lo0 alias "$LOOPBACK_IP" up 2> /dev/null || true

  install_plist "$LOOPBACK_LABEL" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LOOPBACK_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>-c</string>
    <!-- add the 127.0.0.2 alias, then bounce the tunnel in case it failed.
         ordering is not otherwise guaranteed by launchctl. -->
    <string>/sbin/ifconfig lo0 alias $LOOPBACK_IP up
rebind() {
  [ -f "\$1" ] || return 0
  /bin/launchctl bootout "system/\$2" 2&gt;/dev/null || /bin/launchctl unload "\$1" 2&gt;/dev/null
  /bin/launchctl bootstrap system "\$1" 2&gt;/dev/null || /bin/launchctl load "\$1" 2&gt;/dev/null
}
rebind $LAUNCHD_DIR/$TUNNEL_LABEL.plist $TUNNEL_LABEL
rebind $LAUNCHD_DIR/$ADMIN_LABEL.plist $ADMIN_LABEL</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
PLIST

  install_plist "$TUNNEL_LABEL" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$TUNNEL_LABEL</string>
  <key>Sockets</key>
  <dict>
    <key>Listener</key>
    <dict>
      <key>SockNodeName</key>
      <string>$LOOPBACK_IP</string>
      <key>SockServiceName</key>
      <string>$LOCAL_PORT</string>
      <key>SockType</key>
      <string>stream</string>
      <key>SockFamily</key>
      <string>IPv4</string>
    </dict>
  </dict>
  <key>inetdCompatibility</key>
  <dict>
    <key>Wait</key>
    <false/>
  </dict>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-c</string>
    <string>exec 4&lt; &lt;(/bin/cat $CONF_DIR/client-key.pem); exec /usr/bin/su -m nobody -c "exec /usr/bin/sandbox-exec -f $CONF_DIR/tunnel.sb /usr/bin/ruby --disable-gems $CONF_DIR/tunnel.rb $CONF_DIR $SSH_HOST $REMOTE_TLS_PORT $SERVER_NAME"</string>
  </array>
  <key>StandardErrorPath</key>
  <string>$LOG_FILE</string>
</dict>
</plist>
PLIST

  say "listening on $LOOPBACK_IP:$LOCAL_PORT"

  # --admin switches it on; otherwise a re-run leaves it as you had it.
  local admin_mode=off
  if [ "$ADMIN" = "1" ]; then
    admin_mode=on
  elif [ -f "$LAUNCHD_DIR/$ADMIN_LABEL.plist" ]; then
    admin_mode=keep
  fi
  install_plist "$ADMIN_LABEL" "$admin_mode" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$ADMIN_LABEL</string>
  <key>Sockets</key>
  <dict>
    <key>Listener</key>
    <dict>
      <key>SockNodeName</key>
      <string>$LOOPBACK_IP</string>
      <key>SockServiceName</key>
      <string>$ADMIN_LOCAL_PORT</string>
      <key>SockType</key>
      <string>stream</string>
      <key>SockFamily</key>
      <string>IPv4</string>
    </dict>
  </dict>
  <key>inetdCompatibility</key>
  <dict>
    <key>Wait</key>
    <false/>
  </dict>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-c</string>
    <!-- after reading the key, openssl is run as the nobody user, in a seatbelt sandbox -->
    <string>exec 4&lt; &lt;(/bin/cat $CONF_DIR/client-key.pem); exec /usr/bin/su -m nobody -c "exec /usr/bin/sandbox-exec -f $CONF_DIR/tunnel.sb /usr/bin/ruby --disable-gems $CONF_DIR/tunnel.rb $CONF_DIR $SSH_HOST $REMOTE_TLS_PORT $ADMIN_NAME"</string>
  </array>
  <key>StandardErrorPath</key>
  <string>$LOG_FILE</string>
</dict>
</plist>
PLIST
  if sudo launchctl print "system/$ADMIN_LABEL" > /dev/null 2>&1; then
    say "admin page running at http://$LOOPBACK_IP:$ADMIN_LOCAL_PORT/"
  else
    say "admin page installed but switched off"
  fi
}

export_client_cert() {
  step "Putting your certificate on the Desktop"

  local name
  name="$(hostname -s 2> /dev/null || echo mac)"
  CLIENT_CERT_EXPORT="$HOME/Desktop/fez-client-$name.pem"

  sudo cat "$CONF_DIR/client-cert.pem" > "$CLIENT_CERT_EXPORT"
  chmod 644 "$CLIENT_CERT_EXPORT"
  say "$CLIENT_CERT_EXPORT"
  note "this is a public certificate, it is safe to email"
}

# Keeps Time Machine from shipping the system logs. On a slow link this is the
# difference between a 5 MB incremental and a 40 MB one.
exclude_log_churn() {
  step "Excluding system logs from Time Machine"
  local path
  for path in $TM_EXCLUDE; do
    sudo tmutil addexclusion -p "$path" 2> /dev/null || true
    # Ask rather than trust the exit status, which lies on some versions.
    case "$(tmutil isexcluded "$path" 2> /dev/null)" in
      *Excluded*) say "$path" ;;
      *) warn "could not exclude $path (not fatal, backups just carry more)" ;;
    esac
  done
}

# Waits up to $1 seconds for the share to show up in the mount table.
wait_for_mount() {
  local waited=0
  while [ "$waited" -lt "$1" ]; do
    if mount | grep -q "/Volumes/$SHARE_NAME"; then
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

mount_share() {
  local password="$1" url

  # Password in the URL so Finder mounts without prompting
  url="smb://$SMB_USER:$password@$LOOPBACK_IP/$SHARE_NAME"

  if [ "$NO_AUTOMOUNT" = "1" ]; then
    step "Not mounting the share (--no-automount)"
    note "mount it yourself with: open 'smb://$SMB_USER@$LOOPBACK_IP/$SHARE_NAME'"
    return 0
  fi

  step "Mounting the share"
  open "$url" 2> /dev/null || true

  if wait_for_mount 90; then
    say "mounted at /Volumes/$SHARE_NAME"
    return 0
  fi

  # Finder may still have asked, or the tunnel may not be up yet.
  note "not mounted yet. Mount it whenever you like with:"
  note "  open 'smb://$SMB_USER@$LOOPBACK_IP/$SHARE_NAME'"
  note "and the share password is: $password"
}

verify() {
  step "Checking the connection"

  local out="$WORK_DIR/verify.log"
  if client_handshake > "$out" 2>&1; then
    say "mutual TLS to $SSH_HOST:$REMOTE_TLS_PORT works"
  else
    warn "could not complete the TLS handshake to $SSH_HOST:$REMOTE_TLS_PORT"
    note "last lines of the attempt:"
    tail -5 "$out" | sed 's/^/      /'
    note "if the server just started, wait a few seconds and try:"
    note "  nc -z $SSH_HOST $REMOTE_TLS_PORT"
    return 0
  fi

  if nc -z -G 5 "$LOOPBACK_IP" "$LOCAL_PORT" 2> /dev/null; then
    say "local tunnel is accepting connections"
  else
    warn "nothing is listening on $LOOPBACK_IP:$LOCAL_PORT yet"
    note "check $LOG_FILE"
  fi
}

# ---------------------------------------------------------------- finish ----

print_instructions() {
  local smb_password="$1" backup_password="$2"

  cat <<BANNER

${GREEN}${BOLD}Setup is complete.${RESET}

${BOLD}Write your backup password down now. You cannot restore your backups if you lose it!${RESET}

  Backup password     ${BOLD}$backup_password${RESET}
                      (use this when Time Machine asks to encrypt the disk)

Other share details:

  Share            smb://$LOOPBACK_IP/$SHARE_NAME
  Share username   $SMB_USER
  Share password   $smb_password
                   (tick "Remember this password in my keychain" when Finder asks)

${BOLD}Turn on Time Machine${RESET}

  1. Open System Settings, then General, then Time Machine
  2. Click Add Backup Disk and choose $SHARE_NAME
  3. Turn on Encrypt Backup and enter the backup password above
  4. Click Done. The first backup will take a while

BANNER

  if [ "$NO_SSH" != "1" ]; then
    cat <<BANNER
  Server files: $REMOTE_CONF_DIR on $SSH_HOST
  Backups live in $REMOTE_DATA_DIR on the server
BANNER
  fi

  local admin_state
  if [ "$ADMIN" = "1" ]; then
    admin_state="  The admin page is running at ${BOLD}http://$LOOPBACK_IP:$ADMIN_LOCAL_PORT/${RESET} on this Mac."
  else
    admin_state="  The admin page is off, and the server does not serve it until some
  Mac is given --admin. Switch this one on with:

    sudo launchctl enable system/$ADMIN_LABEL
    sudo launchctl bootstrap system $LAUNCHD_DIR/$ADMIN_LABEL.plist"
  fi

  cat <<BANNER

${BOLD}Adding other people${RESET}

$admin_state

  This page lists the shares and how much each is using, and the Add button creates
  one and gives you an invitation code to send.
BANNER

  printf '\n'
}

print_instructions_no_ssh() {
  local backup_password="$1"

  cat <<BANNER

${GREEN}${BOLD}This Mac is ready. One step is left, which the server owner must do.${RESET}

Your certificate is on your Desktop:

  ${BOLD}$CLIENT_CERT_EXPORT${RESET}

${BOLD}Send that file to the server owner${RESET} and ask them to run:

  cat $(basename "$CLIENT_CERT_EXPORT") >> $REMOTE_CONF_DIR/client-certs.pem
  cd $REMOTE_CONF_DIR && docker compose kill -s HUP tls

${BOLD}Then, once they confirm${RESET}

  1. Ask them for the share password
  2. Run: open 'smb://$SMB_USER@$LOOPBACK_IP/$SHARE_NAME'
  3. Enter the share password, tick "Remember this password in my keychain"
  4. System Settings, then General, then Time Machine
  5. Add Backup Disk, choose $SHARE_NAME
  6. Turn on Encrypt Backup with the password below

  Restoring rather than starting fresh? Skip 4 to 6. Double-click
  <your mac>.sparsebundle inside the share and use Migration Assistant.

${BOLD}Write your backup password down now. You cannot restore your backups if you lose it!${RESET}

  Backup password  ${BOLD}$backup_password${RESET}

  Tunnel logs:     $LOG_FILE

BANNER
}

# --recovery: everything is set up, but you are here to read the backup, not to
# start a new one, so say nothing about turning Time Machine on.
print_instructions_restore() {
  local smb_password="$1"

  cat <<BANNER

${GREEN}${BOLD}Ready to restore.${RESET} The tunnel is installed and the share is mounted.

  Share password   $smb_password

${BOLD}Open the backup${RESET}

  1. In Finder, open smb://$LOOPBACK_IP/$SHARE_NAME
  2. Double-click <your mac>.sparsebundle
  3. Enter the backup password

${BOLD}Then restore${RESET}

  Open Migration Assistant from the Utilities folder, choose to transfer from
  a Time Machine backup, and pick "Time Machine Backups".

  Tunnel logs: $LOG_FILE

BANNER
}

# ------------------------------------------------------------- uninstall ----

uninstall() {
  printf '%s%sfez uninstaller%s\n\n' "$BOLD" "$GREEN" "$RESET"
  say "This removes, on this Mac only:"
  say ""
  say "  the three launchd jobs and their plists"
  say "  $CONF_DIR, including your client key and certificate"
  say "  the $LOOPBACK_IP alias on lo0"
  say "  $LOG_FILE"
  say ""
  say "Your backups, and the server hosting them, are not touched. Without the"
  say "key in $CONF_DIR this Mac can no longer connect, so keep a"
  say "note of your backup password before going further."
  say ""
  printf '    Type yes to continue: '
  local reply
  read -r reply
  [ "$reply" = "yes" ] || die "nothing was changed"

  sudo -v || die "this needs administrator access on this Mac"

  step "Stopping the tunnels"
  local label
  for label in "$TUNNEL_LABEL" "$ADMIN_LABEL" "$LOOPBACK_LABEL"; do
    sudo launchctl bootout "system/$label" 2> /dev/null || true
    # Clear the disabled flag too, or a later reinstall starts out blocked.
    sudo launchctl enable "system/$label" 2> /dev/null || true
    if [ -f "$LAUNCHD_DIR/$label.plist" ]; then
      sudo rm -f "$LAUNCHD_DIR/$label.plist"
      say "removed $label"
    fi
  done

  step "Unmounting shares"
  local point found=0
  for point in $(mount | awk -v m="@$LOOPBACK_IP/" 'index($1, m) { for (i = 1; i <= NF; i++) if ($i == "on") { print $(i + 1); break } }'); do
    if umount "$point" 2> /dev/null || sudo umount "$point" 2> /dev/null; then
      say "unmounted $point"
    else
      warn "could not unmount $point; Time Machine may still be using it"
    fi
    found=1
  done
  [ "$found" = "1" ] || say "nothing mounted from $LOOPBACK_IP"

  step "Removing files"
  sudo rm -rf "$CONF_DIR"
  sudo rm -f "$LOG_FILE"
  say "$CONF_DIR and $LOG_FILE"

  step "Removing the loopback alias"
  if /sbin/ifconfig lo0 2> /dev/null | grep -q "$LOOPBACK_IP"; then
    sudo /sbin/ifconfig lo0 -alias "$LOOPBACK_IP" 2> /dev/null || true
    say "removed $LOOPBACK_IP from lo0"
  else
    say "$LOOPBACK_IP was not there"
  fi

  # Best effort: macOS may have saved the share password when it mounted.
  local n=0
  while [ "$n" -lt 10 ] && security delete-internet-password -s "$LOOPBACK_IP" > /dev/null 2>&1; do
    n=$((n + 1))
  done
  [ "$n" = "0" ] || say "removed $n saved password(s) from your keychain"

  cat <<BANNER

${GREEN}${BOLD}Done.${RESET} This Mac is back to how it was.

${BOLD}Two things this did not do${RESET}

  Time Machine may still list the backup disk. Remove it in System Settings,
  General, Time Machine, or it will keep trying and failing.

  The server still trusts this Mac's certificate. If you are finished with it,
  revoke it on the admin page, or remove its block from
  $REMOTE_CONF_DIR/client-certs.pem and reload with:

    cd $REMOTE_CONF_DIR && docker compose kill -s HUP tls

BANNER
}

# --recovery swaps the closing instructions and changes nothing else.
finish() {
  exclude_log_churn

  if [ "$RECOVERY" = "1" ]; then
    print_instructions_restore "$1"
  else
    print_instructions "$1" "$2"
  fi
}

# ------------------------------------------------------------------ main ----

main() {
  parse_args "$@"

  if [ "$LOCAL" = "1" ]; then
    [ "$(id -u)" = "0" ] || die "--local sets this machine up, so run it as root"
    upload_installer
    setup_server
    SNI_PREFIX="$(cat "$REMOTE_CONF_DIR/sni-prefix" 2> /dev/null || true)"
    cat <<BANNER

${GREEN}${BOLD}Server set up at $SSH_HOST:$REMOTE_TLS_PORT.${RESET}

The proxy needs at least one trusted client, so this is not finished yet.
On each Mac:

    ./install.sh $SSH_HOST --no-ssh --sni-prefix $SNI_PREFIX

then add the certificate it leaves on the Desktop and start the containers:

    cat fez-client-*.pem >> $REMOTE_CONF_DIR/client-certs.pem
    cd $REMOTE_CONF_DIR && docker compose up -d

BANNER
    return 0
  fi

  preflight

  if [ "$UNINSTALL" = "1" ]; then
    uninstall
    return 0
  fi

  printf '%s%sfez installer %s%s\n' "$BOLD" "$GREEN" "$FEZ_VERSION" "$RESET"
  if [ -n "$ENROLL_CODE" ]; then
    note "server: $SSH_HOST:$REMOTE_TLS_PORT (joining with an invitation)"
  elif [ "$NO_SSH" = "1" ]; then
    note "server: $SSH_HOST:$REMOTE_TLS_PORT (not logging in, --no-ssh)"
  else
    note "server: $SSH_USER@$SSH_HOST:$SSH_PORT"
  fi

  # Nothing below this point is wanted: no certificate, no plists, no mount,
  # and so no sudo either.
  if [ "$SERVER_ONLY" = "1" ]; then
    ssh_connect
    upload_installer
    setup_server
    cat <<BANNER

${GREEN}${BOLD}Server updated.${RESET} Nothing on this mac was changed.

  Containers were recreated where their configuration changed. Certificates,
  share passwords and the backups in $REMOTE_DATA_DIR were left alone.

BANNER
    return 0
  fi

  step "Checking for administrator access"
  say "If you are asked for a password here, it is the login password for this"
  say "Mac, the one you use to unlock it. (Not your server password!)"
  note "needed to install the tunnel into /etc and /Library/LaunchDaemons"
  sudo -v || die "this installer needs administrator access on this Mac"
  say "ok"

  local backup_password
  backup_password="$(uuidgen)"

  if [ -n "$ENROLL_CODE" ]; then
    generate_client_identity
    fetch_server_certificate
    submit_enrollment
    install_launchd_jobs
    wait_until_trusted
    mount_share "$ENROLLED_PASSWORD"
    finish "$ENROLLED_PASSWORD" "$backup_password"
    return 0
  fi

  if [ "$NO_SSH" = "1" ]; then
    generate_client_identity
    fetch_server_certificate
    install_launchd_jobs
    export_client_cert
    exclude_log_churn
    print_instructions_no_ssh "$backup_password"
    return 0
  fi

  ssh_connect
  generate_client_identity
  register_client_cert
  upload_installer
  setup_server
  fetch_sni_prefix
  fetch_server_certificate
  install_launchd_jobs

  local smb_password
  smb_password="$(fetch_share_password)"

  verify
  mount_share "$smb_password"
  finish "$smb_password" "$backup_password"
}

main "$@"
