// C3, C5, C7, C9: Run from sync/: go run ../tests/vectors/generate.go.
package main

import (
	"bytes"
	"compress/gzip"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"

	"qi/sync/protocol"
)

func main() {
	var k, other protocol.Key
	for i := range k {
		k[i] = byte(i)
		other[i] = byte(255 - i)
	}
	b64 := func(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }
	write := func(name string, v any) {
		b, err := json.MarshalIndent(v, "", "  ")
		must(err)
		must(os.WriteFile(filepath.Join("../tests/vectors", name+".json"), append(b, '\n'), 0644))
	}
	seal := func(plain []byte, aad string, n byte) protocol.Frame {
		m := hmac.New(sha256.New, k[:])
		m.Write([]byte("qi-enc-v1"))
		block, err := aes.NewCipher(m.Sum(nil))
		must(err)
		a, err := cipher.NewGCM(block)
		must(err)
		nonce := bytes.Repeat([]byte{n}, 12)
		typ := "clip"
		if aad != "" {
			typ = "dict"
		}
		return protocol.Frame{T: typ, D: base64.StdEncoding.EncodeToString(a.Seal(nonce, nonce, plain, []byte(aad)))}
	}
	server := "wss://sync.example.com/v1/ws"
	write("pair_and_derive", map[string]any{"key": b64(k[:]), "server": server, "pairCode": protocol.PairCode(server, k), "authToken": k.AuthToken(), "verifier": protocol.Verifier(k.AuthToken())})
	clip := protocol.Clip{ID: "golden-clip-v1", From: "desktop", TS: 1735689600123, Text: strings.Repeat("一炁输入法跨端同步，中文、标点与 Emoji 🌿🔑。\n第二行：你好，世界！\n", 160)}
	plain, err := json.Marshal(clip)
	must(err)
	cf := seal(plain, "", 1)
	write("clip_long_cn", map[string]any{"key": b64(k[:]), "clip": clip, "frame": cf})
	snapshot, err := os.ReadFile("../tests/vectors/rime_frost.userdb.txt")
	must(err)
	text := string(snapshot)
	var zb bytes.Buffer
	zw := gzip.NewWriter(&zb)
	_, err = zw.Write([]byte(text))
	must(err)
	must(zw.Close())
	df := seal(zb.Bytes(), "dict", 2)
	df.F = "phone"
	write("dict_snapshot", map[string]any{"key": b64(k[:]), "text": text, "frame": df, "boundary": map[string]any{"maxDict": protocol.MaxDict, "maxFrame": protocol.MaxFrame, "nonceBytes": 12, "tagBytes": 16, "gzipLevel": gzip.NoCompression, "pattern": "byte(index % 251)", "plaintextBytes": 2621189}})
	write("wrong_group_key", map[string]any{"key": b64(other[:]), "clipFrame": cf, "dictFrame": df})
}
func must(err error) {
	if err != nil {
		panic(err)
	}
}
