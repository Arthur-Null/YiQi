package protocol

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"reflect"
	"testing"
)

type goldenBlock struct {
	Index  int    `json:"index"`
	Length int    `json:"plainLen"`
	Final  int    `json:"finalFlag"`
	Nonce  []byte `json:"nonce"`
	AAD    []byte `json:"aad"`
	Cipher []byte `json:"cipher,omitempty"`
	Hash   string `json:"blockSHA256"`
	Tag    []byte `json:"tag"`
}
type goldenFile struct {
	Route
	K              []byte        `json:"K"`
	ProfileKey     []byte        `json:"profileKey"`
	EnvelopeKey    []byte        `json:"envelopeKey"`
	Profile        []byte        `json:"profileJSON"`
	ProfileNonce   []byte        `json:"profileNonce"`
	ProfileAAD     []byte        `json:"profileAAD"`
	ProfileCipher  string        `json:"profileCipher"`
	Envelope       []byte        `json:"envelopeJSON"`
	EnvelopeNonce  []byte        `json:"envelopeNonce"`
	EnvelopeAAD    []byte        `json:"envelopeAAD"`
	EnvelopeCipher string        `json:"envelopeCipher"`
	Key            []byte        `json:"fileKey"`
	Prefix         []byte        `json:"noncePrefix"`
	Size           int64         `json:"plaintextSize"`
	Rule           string        `json:"plaintextRule"`
	Hash           string        `json:"sha256"`
	Count          int           `json:"chunkCount"`
	Total          int64         `json:"ciphertextSize"`
	Blocks         []goldenBlock `json:"blocks"`
	Batches        []int         `json:"batchLengths"`
}
type fixture struct {
	Cases    []goldenFile `json:"cases"`
	Negative []string     `json:"negativeMutations"`
}

func pattern(buf []byte, offset int) {
	for i := range buf {
		buf[i] = byte((offset + i) % 251)
	}
}
func seq(n, seed int) []byte { b := make([]byte, n); pattern(b, seed); return b }
func b64(b []byte) string    { return base64.StdEncoding.EncodeToString(b) }
func fixedSeal(k, n, b, aad []byte) string {
	return b64(append(bytes.Clone(n), gcm(k).Seal(nil, n, b, aad)...))
}
func airVector(t *testing.T, num int, size int64, raw *goldenFile) goldenFile {
	k := Key(seq(32, 0))
	r := Route{hex.EncodeToString(seq(16, num)), "A1", "desk_b-123456"}
	v := goldenFile{Route: r, K: k[:], ProfileKey: derive(k, profileLabel), EnvelopeKey: derive(k, envelopeLabel), ProfileNonce: seq(12, num), EnvelopeNonce: seq(12, 32+num), ProfileAAD: profileAAD(r.From), EnvelopeAAD: r.aad(envelopeLabel), Key: seq(32, num+64), Prefix: seq(8, num+96), Size: size, Rule: "byte[i] = i % 251 (zero-based)", Count: Chunks(size)}
	v.Total = size + 16*int64(v.Count)
	buf := make([]byte, ChunkSize+16)
	h := sha256.New()
	for i := 0; i < v.Count; i++ {
		b := buf[:PlainLen(size, i)]
		pattern(b, i*ChunkSize)
		h.Write(b)
	}
	v.Hash = hex.EncodeToString(h.Sum(nil))
	if raw == nil {
		v.Profile = []byte(`{"name":"我的电脑🌱","platform":"linux","formFactor":"desktop","updatedAt":1800000000000}`)
		v.Envelope = []byte(fmt.Sprintf(`{"fileName":"报告📄.txt","mimeType":"text/plain","plaintextSize":%d,"sha256":"%s","chunkSize":524288,"chunkCount":%d,"noncePrefix":"%s","fileKey":"%s"}`, size, v.Hash, v.Count, b64(v.Prefix), b64(v.Key)))
	} else {
		v.Profile = raw.Profile
		v.Envelope = raw.Envelope
	}
	v.ProfileCipher = fixedSeal(v.ProfileKey, v.ProfileNonce, v.Profile, v.ProfileAAD)
	v.EnvelopeCipher = fixedSeal(v.EnvelopeKey, v.EnvelopeNonce, v.Envelope, v.EnvelopeAAD)
	if profile, err := k.OpenProfile(r.From, v.ProfileCipher); err != nil || profile.Name != "我的电脑🌱" {
		t.Fatal(err)
	}
	c := Create{r, size, v.Count, v.Total, v.EnvelopeCipher}
	e, err := k.OpenEnvelope(c, r.To)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := NewBlocks(r, e)
	for i := 0; i < v.Count; {
		end, n := Batch(size, i)
		v.Batches = append(v.Batches, n)
		i = end
	}
	for i := 0; i < v.Count; i++ {
		plain := buf[:PlainLen(size, i)]
		pattern(plain, i*ChunkSize)
		block, err := b.Seal(i, plain)
		if err != nil {
			t.Fatal(err)
		}
		nonce, aad := b.params(i)
		hash := sha256.Sum256(block)
		item := goldenBlock{i, len(plain), int(aad[len(aad)-1]), nonce, aad, nil, hex.EncodeToString(hash[:]), bytes.Clone(block[len(plain):])}
		if len(block) < 1024 {
			item.Cipher = bytes.Clone(block)
		}
		v.Blocks = append(v.Blocks, item)
	}
	reader, writer := io.Pipe()
	go func() {
		defer writer.Close()
		for i := 0; i < v.Count; i++ {
			plain := buf[:PlainLen(size, i)]
			pattern(plain, i*ChunkSize)
			block, _ := b.Seal(i, plain)
			if _, err := writer.Write(block); err != nil {
				return
			}
		}
	}()
	defer reader.Close()
	if err = b.Receive(io.Discard, reader); err != nil {
		t.Fatal(err)
	}
	return v
}
func TestAirDropVectors(t *testing.T) {
	const path = "../../tests/vectors/airdrop.json"
	gen := os.Getenv("YIQI_GENERATE_AIRDROP") == "1"
	sizes := []int64{0, 1, 524287, 524288, 524289, 1048576, 4194176, 104857600}
	var expected fixture
	if !gen {
		data, err := os.ReadFile(path)
		if err != nil || json.Unmarshal(data, &expected) != nil || len(expected.Cases) != len(sizes) {
			t.Fatal("fixture", err)
		}
	}
	actual := fixture{Negative: []string{"K[0] ^= 1", "fromDeviceId = A2", "swap fromDeviceId and toDeviceId", "transferId[0] ^= 1 (raw bytes)", "index ^= 1", "finalFlag ^= 1", "profileCipher[12] ^= 1", "envelopeCipher[12] ^= 1", "block[0][0] ^= 1", "lastTag[15] ^= 1", "swap blocks 0 and 1", "repeat block 0", "remove final byte", "append 0x00", "sha256[0] ^= 1 (raw bytes, reseal envelope)", "plaintextSize = 104857601"}}
	for i, size := range sizes {
		var raw *goldenFile
		if !gen {
			raw = &expected.Cases[i]
		}
		v := airVector(t, i, size, raw)
		if !gen && !reflect.DeepEqual(*raw, v) {
			t.Fatalf("golden mismatch at %d", size)
		}
		actual.Cases = append(actual.Cases, v)
	}
	if gen {
		b, _ := json.MarshalIndent(actual, "", "  ")
		if err := os.WriteFile(path, append(b, '\n'), 0644); err != nil {
			t.Fatal(err)
		}
	} else if !reflect.DeepEqual(actual.Negative, expected.Negative) {
		t.Fatal("negative cases")
	}
	if end, n := Batch(4194176, 0); end != 8 || n != BatchBytes {
		t.Fatal(end, n)
	}
	if end, n := Batch(8*ChunkSize, 0); end != 7 || n != 7*(ChunkSize+16) {
		t.Fatal(end, n)
	}
}
func TestRejectAirDrop(t *testing.T) {
	v := airVector(t, 5, 2*ChunkSize, nil)
	k := Key(v.K)
	wrong := k
	wrong[0] ^= 1
	c := Create{v.Route, v.Size, v.Count, v.Total, v.EnvelopeCipher}
	flip := func(s string) string { b := decode(s); b[12] ^= 1; return b64(b) }
	for _, item := range []struct {
		k     Key
		id, s string
	}{{wrong, v.From, v.ProfileCipher}, {k, "A2", v.ProfileCipher}, {k, v.From, flip(v.ProfileCipher)}} {
		if _, err := item.k.OpenProfile(item.id, item.s); err == nil {
			t.Fatal("profile")
		}
	}
	if _, err := wrong.OpenEnvelope(c, v.To); err == nil {
		t.Fatal("key")
	}
	for i := 0; i < 6; i++ {
		x := c
		switch i {
		case 0:
			x.From = "A2"
		case 1:
			x.From, x.To = x.To, x.From
		case 2:
			x.ID = hex.EncodeToString(seq(16, 1))
		case 3:
			x.EnvelopeCipher = flip(x.EnvelopeCipher)
		case 4:
			x.Size = MaxFileBytes + 1
		case 5:
			x.Size--
			x.CipherSize--
		}
		if _, err := k.OpenEnvelope(x, x.To); err == nil {
			t.Fatal("envelope", i)
		}
	}
	e, _ := k.OpenEnvelope(c, v.To)
	b, _ := NewBlocks(v.Route, e)
	p0, _ := b.Seal(0, seq(ChunkSize, 0))
	p1, _ := b.Seal(1, seq(ChunkSize, ChunkSize))
	stream := bytes.Join([][]byte{p0, p1}, nil)
	reject := func(data []byte) {
		if b.Receive(io.Discard, bytes.NewReader(data)) == nil {
			t.Fatal("accepted bad payload")
		}
	}
	reject(append(bytes.Clone(p1), p0...))
	reject(append(bytes.Clone(p0), p0...))
	reject(stream[:len(stream)-1])
	reject(append(stream, 0))
	for _, i := range []int{0, len(stream) - 1} {
		stream[i] ^= 1
		reject(stream)
		stream[i] ^= 1
	}
	for _, i := range []int{1, 6} {
		n, a := b.params(0)
		a[len(a)-i] ^= 1
		bad := b.a.Seal(nil, n, seq(ChunkSize, 0), a)
		reject(append(bad, p1...))
	}
	b.e.SHA256 = fmt.Sprintf("%064d", 0)
	reject(stream)
}
func TestAirDropStrictJSON(t *testing.T) {
	for _, raw := range []string{`{}`, `{"t":"hello","t":"x"}`, `{"t":null}`, `{"T":"hi"}`, `{"t":"\ud800"}`, `{"t":"\udfff"}`, `{"t":"x","\u0074":"y"}`, `{"t":1e3}`, `{"t":1.2}`, `{"t":9007199254740992}`, `{"t":"x"}{}`} {
		if DecodeJSON([]byte(raw), &Event{}) == nil {
			t.Fatal(raw)
		}
	}
}
