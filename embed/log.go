package main

import (
	"fmt"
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
	if i := strings.LastIndexByte(addr, ':'); i > 0 {
		return strings.Trim(addr[:i], "[]")
	}
	return addr
}
