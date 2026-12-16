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
