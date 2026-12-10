# fez Security Document

I designed fez in my free time, to enable my dream of remote encrypted Time Machine backups to a cheap VPS provider that could be easily set up for my machines and those of my family members. I am a security professional by training, so fez's security is paramount to me - I put my own backups to this, but to some extent I must balance absolute security robustness with ease of installation and local overhead. The tradeoffs I have made are documented below.

### Reporting Security Vulnerabilities

Please report any security vulnerabilities to: `support{at}fezbackup.com` with `[SECURITY]` in the subject. I will do my best to quickly fix any vulnerabilities reported, push a new tagged release, and report an appropriate advisory to the [Github Advisories](https://github.com/fezbackup/fez/security/advisories).

Updating the software stack can be done from the original Mac admin machine, with the `--server-only` flag:

```
./install.sh --server-only --multiuser 1.2.3.4
```

Alternately, you can use `install.sh --local` directly on the Linux server:

```
sudo ./install.sh --local --multiuser
```

### Threat Model

I have roughly grouped the threats I am concerned about into a tree and attempted to enumerate my mitigations, and unresolved risks.

#### T1. Compromise of fez server.

The primary mitigation against a server-side compromise of fez is asking the user to choose a strong encryption password for all backups. By default, the install script generates a 128-bit UUID as a suggested password, and recommends writing it down somewhere.

a. **Vulnerability in fez's traefik container.** Traefik is the one necessarily exposed service in this stack, and was chosen because it supports the mTLS authentication mechanisms and SNI routing required here while being written in Go: the TLS handshake and ClientHello parsing, which make up the entire pre-authentication attack surface, are memory-safe. Logic bugs remain possible, and traefik is a much larger program than the configuration here needs. Some hardening mitigations exist:
- In single-user mode, an SMB password is still needed to access the Samba server container. In multi-user mode, traefik container compromise will allow you access to the admin UI, so SMB passwords do not help you.
- The traefik container is run as non-root, readonly, NNP, no capabilities, a few readonly mounts (the certificate files and the config) and one signalling fifo.

b. **Misconfiguration in fez's traefik config.** The best I can say is that I have personally audited the configuration many times. Certificate authentication is required, using the appropriate roots for Samba and (in multi-user mode) the admin UI.

c. **Vulnerability in fez's multiuser enroll-queue container.** This container is a single Node.js script, runs as nonroot, NNP, no capabilities, communicates with the admin UI container via a readonly mounted file containing the pending enroll code hashes and the SMB passwords encrypted with the plaintext enroll code. Upon successful enroll, the enroll-queue container nudges the admin UI process via a long-lived bus connection from admin UI on a separate, non-exposed port. The enroll-queue is accessible unauthenticated, gated by a randomly-generated SNI that is generated on install to eliminate driveby traffic and reduce fingerprinting.

d. **Vulnerability in fez's samba container.** This is entirely possible post-authentication, and probably a rich bug surface. The primary motivation here would be one authenticated user attacking another to gain access to their encrypted shares. A mitigation that is possible would be one Samba container per user; due to complexity and server overhead I declined to pursue this. The container keeps just CAP_SETUID, CAP_SETGID and CAP_DAC_OVERRIDE with no-new-privileges set.

e. **Separate server-side compromise of Linux host.** In the install guide, I recommend turning ssh off, which leaves the server with no externally-bound services besides the one exposed traefik port.

f. **Supply chain compromise on the server-side software.** Every server-side container is built on the server from the official `alpine` image, with traefik, samba, and nodejs installed from Alpine's official package repository.

g. **Cryptographic vulnerability in mTLS.** Mutual TLS authentication to the samba port and the enroll ports use pinned, self-signed EC P-348 certificates kept in a root-owned file on the host, mounted readonly into traefik. A per-share SMB password is still needed to connect to a samba share.

#### T2. Network MITM of fez client->server communication.

The primary mitigation is the use of TLS 1.3 with pinned certificates (EC P-348), and Time Machine encryption.

a. **Enrolling in a malicious server during a network MITM scenario.** To mitigate this, the TLS server fingerprint is pinned in the script, or can be supplied by the client with `--fingerprint`.

b. **Client consumes a malicious Time Machine backup during a network MITM scenario.** Mitigated by TLS 1.3 with pinned certificates.

#### T3. Compromise of fez client.

Such a vulnerability could be triggered by an active MITM attack (T2) or a compromise of the server (T1). While no new binaries are installed on the client, fez uses the `openssl` binary to wrap unsafe SMB tunnels in mutual TLS 1.3, and ultimately Time Machine and smbfs are piles of OS code.

a. **Vulnerability in <code>openssl</code> client.** To help mitigate this, the openssl command is run as "nobody" with a very tight macOS seatbelt sandbox allowing only a few read calls.

b. **Vulnerability in Time Machine or smbfs.** No mitigation exists for this.

c. **Bit-flipping and sector swapping of server-side Time Machine volume.** Time Machine encryption is <code>AES-XTS-128</code>, which does not include integrity checks - integrity checks of metadata are handled at the APFS layer, and file *content* has no memory check at all. As such, precise bit flips and sector swaps could net an attacker a foothold on a restored machine.

#### T4. Another process on the fez client host accessing the localhost SMB port.

The primary mitigation here is the SMB share password, which is randomly generated and saved in the keychain: as such access to the inetd port 127.0.0.1:445 does not net you authenticated access to any shares.

#### T5. Another process on the fez client host accessing the localhost admin UI port.

No mitigation exists for this at this; access to inetd port 127.0.0.2:8080 gives you access to all shares at the moment.
