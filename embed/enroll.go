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
