package service

import (
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func signedTestRequest(t *testing.T, key *rsa.PrivateKey, nonce, body, token string) *http.Request {
	t.Helper()
	blob := make([]byte, 283)
	for i, n := range []uint32{0x31415352, 2048, 3, 256, 0, 0} {
		binary.LittleEndian.PutUint32(blob[i*4:], n)
	}
	copy(blob[24:], []byte{1, 0, 1})
	key.N.FillBytes(blob[27:])
	r := httptest.NewRequest("POST", "https://api.example.test/api/session/heartbeat?test=1", strings.NewReader(body))
	hash := sha256.Sum256([]byte(strings.Join([]string{"OpenWorld-Device-v1", nonce, r.Method,
		r.URL.RequestURI(), digestHex([]byte(body)), digestHex([]byte(token))}, "\n")))
	signature, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, hash[:])
	if err != nil {
		t.Fatal(err)
	}
	proof, err := json.Marshal(map[string]string{"challenge": nonce,
		"public_key": base64.RawURLEncoding.EncodeToString(blob), "signature": base64.RawURLEncoding.EncodeToString(signature)})
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("X-OpenWorld-Proof", base64.RawURLEncoding.EncodeToString(proof))
	return r
}

func TestDeviceProofBindsRequestAndRejectsReplay(t *testing.T) {
	setupLoginTest(t, 1)
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	nonce, err := NewDeviceChallenge()
	if err != nil {
		t.Fatal(err)
	}
	body, token := `{"uuid":"pc"}`, "bearer"
	r := signedTestRequest(t, key, nonce, body, token)
	if _, err := VerifyDeviceProof(r, []byte(body+" "), token); err == nil {
		t.Fatal("modified body accepted")
	}
	if _, err := VerifyDeviceProof(r, []byte(body), token+"x"); err == nil {
		t.Fatal("different token accepted")
	}
	r.URL.RawQuery = "test=2"
	if _, err := VerifyDeviceProof(r, []byte(body), token); err == nil {
		t.Fatal("different URL accepted")
	}
	r.URL.RawQuery = "test=1"
	const workers = 8
	results := make(chan error, workers)
	for i := 0; i < workers; i++ {
		go func() { _, err := VerifyDeviceProof(r, []byte(body), token); results <- err }()
	}
	accepted := 0
	for i := 0; i < workers; i++ {
		if <-results == nil {
			accepted++
		}
	}
	if accepted != 1 {
		t.Fatalf("challenge accepted %d times", accepted)
	}
}

func TestDeviceProofExpiryAndMissingHeader(t *testing.T) {
	setupLoginTest(t, 1)
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	nonce, err := NewDeviceChallenge()
	if err != nil {
		t.Fatal(err)
	}
	if err := DB.Exec("UPDATE device_challenges SET expires_at = 1").Error; err != nil {
		t.Fatal(err)
	}
	r := signedTestRequest(t, key, nonce, "", "")
	if _, err := VerifyDeviceProof(r, nil, ""); err == nil {
		t.Fatal("expired proof accepted")
	}
	r.Header.Del("X-OpenWorld-Proof")
	if _, err := VerifyDeviceProof(r, nil, ""); err == nil {
		t.Fatal("unsigned request accepted")
	}
}
