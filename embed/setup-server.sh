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
@@EMBED:go.mod@@
GOMOD
cat > /etc/fez/build/main.go <<'MAINGO'
@@EMBED:main.go@@
MAINGO
cat > /etc/fez/build/log.go <<'LOGGO'
@@EMBED:log.go@@
LOGGO
cat > /etc/fez/build/enroll.go <<'ENROLLGO'
@@EMBED:enroll.go@@
ENROLLGO
cat > /etc/fez/build/admin.go <<'ADMINGO'
@@EMBED:admin.go@@
ADMINGO
cat > /etc/fez/build/style.go <<'STYLEGO'
@@EMBED:style.go@@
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
@@EMBED:timemachine-entrypoint@@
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
@@EMBED:docker-compose.yml@@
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
