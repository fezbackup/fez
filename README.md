# fez backup

<img src="images/logo.svg" alt="logo.svg" width="50" align="left" vspace="14">

fez allows you to perform remote, encrypted Time Machine backups over the
internet, securely. It requires just a Linux server with SSH that can run
a docker container, and installs no local software on your mac.

Documentation can be found at <a href="https://fezbackup.com">fezbackup.com</a>.

## Quick start

```
curl -o /tmp/install_fez.sh https://fezbackup.com/install.sh
chmod +x /tmp/install_fez.sh
/tmp/install_fez.sh 1.2.3.4
```

Replace `1.2.3.4` with your server's address.

This script will install fez on the server if needed, and configure and mount a
share called "timemachine" that can be set up as a Time Machine destination. It
is idempotent, so you can run it multiple times on different macs. Use `--share`
to configure a new share.

## Recommended Provider

If you are near the US, we recommend InterServer's storage VPS offering, which
is extremely cheap and available in three DC locations.

If you'd like to support the project, consider using [our affiliate link](https://www.interserver.net/r/925312?url=https://www.interserver.net/vps/storage.html)!

InterServer rents storage VPS servers by the slice, at $3 per TB per month.

| Storage | Price | Good for |
| ------- | ------------- | ----------------------------------- |
| 1 TB | $3 per month | A laptop with a 256 or 512 GB drive |
| 2 TB | $6 per month | A 1 TB drive, or two macs |
| 4 TB | $12 per month | Several macs, or years of history |

## Usage

```
$ ./install.sh --help
fez installer 0.7.0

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
                      the server's admin list. The server does not serve the
                      admin page until one Mac has this.
      --server-only   Update/install the Linux server over ssh, does not touch
                      this Mac.
      --no-ssh        Set up this Mac only, without touching the server.
                      Use this when someone else runs the server: it prints a
                      certificate to send them, and they add it for you.
      --local         Use when running this script on the linux server to set
                      it up. Does not perform any of the Mac client steps.
      --uninstall     Undo everything on this Mac: the tunnels, /etc/fez, the
                      loopback alias and the logs. Leaves the server and the
                      backups on it alone.
      --sni-prefix    The hostname/SNI prefix to pin the server to.
      --fingerprint   Require the server certificate to match this SHA-256
                      fingerprint.
      --help          Show this message.

The server must be a Linux distro that you can SSH into. For non-Debian
based Linux, you must also install docker yourself first.
```

## How it works

<p align="center">
  <img src="images/architecture.svg" width="520"
       alt="Time Machine sends SMB in the clear to a loopback socket on your mac. A ruby tunnel carries it over mutual TLS to a golang mTLS server on your VPS, which forwards SMB over a private docker network to samba, which writes encrypted sparsebundles to /tm.">
</p>

Time Machine speaks plain SMB to a socket on your own machine. Everything that
leaves the mac is inside the tunnel.

The server answers three names on that one port. fez reads the name from the
TLS hello and sends the connection to the correct place. A random prefix, made
once at install time, gates all three. The server refuses every other name
before it sends its own certificate.

```
your-server:443                fez (one static Go binary, scratch image)
     |
     +-- <PREFIX>.fez.internal        your client certificate  -> Samba (alpine + samba)
     +-- <PREFIX>.admin.fez.internal  an admin certificate     -> admin page
     +-- <PREFIX>.public.fez.internal no certificate           -> enrollment
```

The admin page and the enrollment endpoint are part of the fez binary. There is
no separate container for them.

## Keeping it updated

To update all images on the server:

```
cd /etc/fez && docker compose build --pull && docker compose up -d
```

Both images are built on the server, so `docker compose pull` does nothing.

Re-running the installer against the same server is also safe. It keeps your
existing keys and certificates, rewrites the configuration and restarts the
containers, leaving your Time Machine setup alone:

```
/tmp/install_fez.sh 1.2.3.4
```

To see what is running now:

```
cd /etc/fez && docker compose config | grep image:
```

## License

MIT

## Trademarks

fez is not affiliated with, authorized by, or endorsed by Apple Inc. Time
Machine, Finder, macOS and mac are trademarks of Apple Inc., used here only to
describe what fez works with.
