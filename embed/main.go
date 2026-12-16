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
