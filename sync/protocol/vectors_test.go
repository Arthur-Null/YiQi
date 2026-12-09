package protocol

import (
	"bytes"
	"compress/gzip"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// C3, C5, C7, C9: Every language consumes these same committed wire fixtures.
func vector(t *testing.T, name string, into any) {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("../../tests/vectors", name+".json"))
	if err != nil {
		t.Fatal(err)
	}
	if err = json.Unmarshal(b, into); err != nil {
		t.Fatal(err)
	}
}
func vectorKey(t *testing.T, s string) Key {
	t.Helper()
	b, err := base64.RawURLEncoding.DecodeString(s)
	if err != nil || len(b) != 32 {
		t.Fatal("bad fixture key", err)
	}
	var k Key
	copy(k[:], b)
	return k
}
func TestGoldenVectors(t *testing.T) {
	var p struct{ Key, Server, PairCode, AuthToken, Verifier string }
	vector(t, "pair_and_derive", &p)
	k := vectorKey(t, p.Key)
	if PairCode(p.Server, k) != p.PairCode || k.AuthToken() != p.AuthToken || Verifier(k.AuthToken()) != p.Verifier {
		t.Fatal("pair derivation drift")
	}
	server, parsed, err := ParsePairCode(p.PairCode)
	if err != nil || server != p.Server || parsed != k {
		t.Fatal("pair parsing", err)
	}
	var c struct {
		Key   string
		Clip  Clip
		Frame Frame
	}
	vector(t, "clip_long_cn", &c)
	opened, err := k.Open(c.Frame)
	if err != nil || opened != c.Clip {
		t.Fatal("Go clip fixture", err)
	}
	if len([]rune(opened.Text)) < 4000 {
		t.Fatal("fixture is not long Chinese text")
	}
	var d struct {
		Key, Text string
		Frame     Frame
	}
	vector(t, "dict_snapshot", &d)
	plain, err := k.OpenDict(d.Frame)
	if err != nil || string(plain) != d.Text {
		t.Fatal("Go dict fixture", err)
	}
	if _, err = k.Open(d.Frame); err == nil {
		t.Fatal("dict accepted without AAD")
	}
	if _, err = k.OpenDict(c.Frame); err == nil {
		t.Fatal("clip accepted with dict AAD")
	}
	var w struct {
		Key                  string
		ClipFrame, DictFrame Frame
	}
	vector(t, "wrong_group_key", &w)
	wrong := vectorKey(t, w.Key)
	if _, err = wrong.Open(w.ClipFrame); err == nil {
		t.Fatal("foreign clip decrypted")
	}
	if _, err = wrong.OpenDict(w.DictFrame); err == nil {
		t.Fatal("foreign dict decrypted")
	}
}

// C9: An authenticated, valid gzip snapshot reaches the exact ciphertext ceiling.
func TestMaxDictBoundary(t *testing.T) {
	var d struct {
		Key      string
		Boundary struct{ MaxDict, MaxFrame, PlaintextBytes int }
	}
	vector(t, "dict_snapshot", &d)
	if d.Boundary.MaxDict != MaxDict || d.Boundary.MaxFrame != MaxFrame {
		t.Fatal("boundary constants drift")
	}
	text := make([]byte, d.Boundary.PlaintextBytes)
	for i := range text {
		text[i] = byte(i % 251)
	}
	var zb bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&zb, gzip.NoCompression)
	zw.Write(text)
	zw.Close()
	k := vectorKey(t, d.Key)
	a := k.aead()
	nonce := make([]byte, a.NonceSize())
	raw := a.Seal(nonce, nonce, zb.Bytes(), []byte("dict"))
	if len(raw) != MaxDict {
		t.Fatalf("boundary recipe: %d != %d", len(raw), MaxDict)
	}
	f := Frame{T: "dict", F: "boundary", D: base64.StdEncoding.EncodeToString(raw)}
	wire, _ := json.Marshal(f)
	if len(wire) >= MaxFrame {
		t.Fatal("boundary exceeds frame limit")
	}
	got, err := k.OpenDict(f)
	if err != nil || !bytes.Equal(got, text) {
		t.Fatal("boundary open", err)
	}
}

// C5, C9: Consume the ciphertext exported by the simulator test, not a Go round trip.
func TestSwiftExportedFrames(t *testing.T) {
	path := os.Getenv("YIQI_SWIFT_FRAMES")
	if path == "" {
		t.Skip("set YIQI_SWIFT_FRAMES to simulator output; required by iOS CI")
	}
	var v struct {
		Key                  string
		ClipFrame, DictFrame Frame
	}
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err = json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	k := vectorKey(t, v.Key)
	var c struct{ Clip Clip }
	vector(t, "clip_long_cn", &c)
	clip, err := k.Open(v.ClipFrame)
	if err != nil || clip != c.Clip {
		t.Fatal("Swift clip wire mismatch", err)
	}
	var d struct{ Text string }
	vector(t, "dict_snapshot", &d)
	text, err := k.OpenDict(v.DictFrame)
	if err != nil || string(text) != d.Text {
		t.Fatal("Swift gzip/AES wire mismatch", err)
	}
}

// C9: Incompressible data exceeding the sender ceiling must never become a frame.
func TestDictSenderRejectsOversize(t *testing.T) {
	text := make([]byte, MaxDict+65536)
	if _, err := rand.Read(text); err != nil {
		t.Fatal(err)
	}
	var k Key
	if _, err := k.SealDict("desktop", text); err == nil {
		t.Fatal("oversized encrypted snapshot accepted")
	}
}
