package relay

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/coder/websocket"
	"qi/sync/protocol"
)

// C4, C9: A valid maximum-size encrypted gzip snapshot crosses the actual relay,
// survives persistence and arrives intact on a device which connects later.
func TestMaxDictThroughRelay(t *testing.T) {
	var v struct {
		Boundary struct{ MaxDict, MaxFrame, PlaintextBytes int }
	}
	fixture, err := os.ReadFile("../../tests/vectors/dict_snapshot.json")
	if err != nil {
		t.Fatal(err)
	}
	if err = json.Unmarshal(fixture, &v); err != nil {
		t.Fatal(err)
	}
	if v.Boundary.MaxDict != protocol.MaxDict || v.Boundary.MaxFrame != protocol.MaxFrame {
		t.Fatal("fixture limits drift")
	}
	srv, k, dir := setup(t)
	a, _, err := dial(t, srv, k.AuthToken())
	if err != nil {
		t.Fatal(err)
	}
	defer a.CloseNow()
	b, _, err := dial(t, srv, k.AuthToken())
	if err != nil {
		t.Fatal(err)
	}
	defer b.CloseNow()
	text := make([]byte, v.Boundary.PlaintextBytes)
	for i := range text {
		text[i] = byte(i % 251)
	}
	var zipped bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&zipped, gzip.NoCompression)
	zw.Write(text)
	zw.Close()
	h := hmac.New(sha256.New, k[:])
	h.Write([]byte("qi-enc-v1"))
	block, _ := aes.NewCipher(h.Sum(nil))
	g, _ := cipher.NewGCM(block)
	nonce := make([]byte, 12)
	raw := g.Seal(nonce, nonce, zipped.Bytes(), []byte("dict"))
	if len(raw) != protocol.MaxDict {
		t.Fatalf("not exact MaxDict: %d", len(raw))
	}
	f := protocol.Frame{T: "dict", F: "boundary", D: base64.StdEncoding.EncodeToString(raw)}
	wire, err := json.Marshal(f)
	if err != nil {
		t.Fatal(err)
	}
	if len(wire) >= protocol.MaxFrame {
		t.Fatal("JSON overhead exceeds MaxFrame")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err = a.Write(ctx, websocket.MessageText, wire); err != nil {
		t.Fatal(err)
	}
	read := func(c *websocket.Conn) {
		t.Helper()
		_, data, err := c.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		var got protocol.Frame
		if err = json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		plain, err := k.OpenDict(got)
		if err != nil || !bytes.Equal(plain, text) {
			t.Fatal("maximum snapshot corrupted", err)
		}
	}
	read(b)
	// C9: Wait for the relay's asynchronous disk write, then read through a fresh server.
	snapshot := filepath.Join(dir, "groups", protocol.Verifier(k.AuthToken()), "dict-boundary.json")
	for {
		stored, e := os.ReadFile(snapshot)
		if e == nil && bytes.Equal(stored, wire) {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("maximum snapshot not persisted", e)
		case <-time.After(10 * time.Millisecond):
		}
	}
	restored, err := New(dir)
	if err != nil {
		t.Fatal(err)
	}
	restarted := httptest.NewTLSServer(restored.Handler())
	defer restarted.Close()
	late, _, err := dial(t, restarted, k.AuthToken())
	if err != nil {
		t.Fatal(err)
	}
	defer late.CloseNow()
	read(late)
}
