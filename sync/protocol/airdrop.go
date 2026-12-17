package protocol

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"io"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	AirDrop       = "airdrop-v1"
	ChunkSize     = 524288
	MaxFileBytes  = 100 << 20
	BatchBytes    = 4 << 20
	profileLabel  = "qi-device-profile-v1"
	envelopeLabel = "qi-file-envelope-v1"
)

var (
	DeviceID    = regexp.MustCompile("^[A-Za-z0-9_-]{1,64}$")
	TransferID  = regexp.MustCompile("^[0-9a-f]{32}$")
	digest      = regexp.MustCompile("^[0-9a-f]{64}$")
	mimePattern = regexp.MustCompile("^[A-Za-z0-9!#$%&'*+.^_\x60|~-]+/[A-Za-z0-9!#$%&'*+.^_\x60|~-]+$")
)

type Hello struct {
	T            string   `json:"t"`
	DeviceID     string   `json:"deviceId"`
	Role         string   `json:"role"`
	Capabilities []string `json:"capabilities"`
}
type Event struct {
	T          string `json:"t"`
	TransferID string `json:"transferId,omitempty"`
}
type Device struct {
	DeviceID      string `json:"deviceId"`
	ProfileCipher string `json:"profileCipher"`
	Online        bool   `json:"online"`
	LastSeenAt    int64  `json:"lastSeenAt"`
}
type Profile struct {
	Name       string `json:"name"`
	Platform   string `json:"platform"`
	FormFactor string `json:"formFactor"`
	UpdatedAt  int64  `json:"updatedAt"`
}

func (p Profile) Valid() bool {
	switch p.Platform {
	case "macos", "windows", "linux", "android", "ios":
	default:
		return false
	}
	switch p.FormFactor {
	case "desktop", "mobile", "tablet":
	default:
		return false
	}
	return p.UpdatedAt >= 0 && p.UpdatedAt < 1<<53 && len(p.Name) > 0 && len(p.Name) <= 128 && utf8.ValidString(p.Name) && strings.TrimSpace(p.Name) == p.Name && strings.IndexFunc(p.Name, unicode.IsControl) < 0
}

type Route struct {
	ID   string `json:"transferId"`
	From string `json:"fromDeviceId"`
	To   string `json:"toDeviceId"`
}

func (r Route) Valid() bool {
	return TransferID.MatchString(r.ID) && DeviceID.MatchString(r.From) && DeviceID.MatchString(r.To) && r.From != r.To
}

type Create struct {
	Route
	Size           int64  `json:"plaintextSize"`
	Count          int    `json:"chunkCount"`
	CipherSize     int64  `json:"ciphertextSize"`
	EnvelopeCipher string `json:"envelopeCipher"`
}

func (c Create) Valid() bool {
	return c.Route.Valid() && c.Size >= 0 && c.Size <= MaxFileBytes && c.Count == Chunks(c.Size) && c.CipherSize == c.Size+16*int64(c.Count) && ValidCipher(c.EnvelopeCipher)
}

type Payload struct {
	Size           int64  `json:"plaintextSize"`
	Count          int    `json:"chunkCount"`
	CipherSize     int64  `json:"ciphertextSize"`
	EnvelopeCipher string `json:"envelopeCipher"`
	Next           int    `json:"nextChunk"`
}
type Transfer struct {
	Route
	*Payload
	State     string `json:"state"`
	Created   int64  `json:"createdAt"`
	Committed *int64 `json:"committedAt"`
	Expires   int64  `json:"expiresAt"`
	Finished  *int64 `json:"finishedAt"`
}

func (t Transfer) Create() Create {
	return Create{t.Route, t.Size, t.Count, t.CipherSize, t.EnvelopeCipher}
}

type Transfers struct {
	Inbox []Transfer `json:"inbox"`
	Sent  []Transfer `json:"sent"`
}
type Envelope struct {
	FileName  string `json:"fileName"`
	MIME      string `json:"mimeType"`
	Size      int64  `json:"plaintextSize"`
	SHA256    string `json:"sha256"`
	ChunkSize int    `json:"chunkSize"`
	Count     int    `json:"chunkCount"`
	Prefix    string `json:"noncePrefix"`
	FileKey   string `json:"fileKey"`
}

func (e Envelope) Valid() bool {
	return e.Size >= 0 && e.Size <= MaxFileBytes && e.ChunkSize == ChunkSize && e.Count == Chunks(e.Size) && len(e.FileName) > 0 && len(e.FileName) <= 1024 && utf8.ValidString(e.FileName) && !strings.ContainsAny(e.FileName, "/\\") && len(e.MIME) <= 255 && mimePattern.MatchString(e.MIME) && digest.MatchString(e.SHA256) && len(decode(e.Prefix)) == 8 && len(decode(e.FileKey)) == 32
}
func decode(s string) []byte {
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || strings.ContainsAny(s, "\r\n") {
		return nil
	}
	return b
}
func ValidCipher(s string) bool { return len(s) <= 8192 && len(decode(s)) >= 28 }

func Chunks(size int64) int          { return max(1, int((size+ChunkSize-1)/ChunkSize)) }
func PlainLen(size int64, i int) int { return int(min(ChunkSize, size-int64(i)*ChunkSize)) }
func Batch(size int64, start int) (end, n int) {
	end = start
	for ; end < Chunks(size) && end-start < 8; end++ {
		block := PlainLen(size, end) + 16
		if n+block > BatchBytes {
			break
		}
		n += block
	}
	return
}
func label(s string) []byte { return append([]byte{byte(len(s))}, s...) }
func (r Route) aad(tag string) []byte {
	id, _ := hex.DecodeString(r.ID)
	a := append(label(tag), id...)
	a = append(a, label(r.From)...)
	return append(a, label(r.To)...)
}
func profileAAD(id string) []byte { return append(label(profileLabel), label(id)...) }
func gcm(key []byte) cipher.AEAD  { b, _ := aes.NewCipher(key); g, _ := cipher.NewGCM(b); return g }
func (k Key) seal(tag string, aad []byte, v any) (string, error) {
	b, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, 12)
	if _, err = rand.Read(nonce); err != nil {
		return "", err
	}
	s := base64.StdEncoding.EncodeToString(gcm(derive(k, tag)).Seal(nonce, nonce, b, aad))
	if !ValidCipher(s) {
		return "", ErrInvalid
	}
	return s, nil
}
func (k Key) open(tag string, aad []byte, s string, v any) error {
	if !ValidCipher(s) {
		return ErrInvalid
	}
	raw := decode(s)
	b, err := gcm(derive(k, tag)).Open(nil, raw[:12], raw[12:], aad)
	if err != nil {
		return err
	}
	return DecodeJSON(b, v)
}
func (k Key) SealProfile(id string, p Profile) (string, error) {
	if !DeviceID.MatchString(id) || !p.Valid() {
		return "", ErrInvalid
	}
	return k.seal(profileLabel, profileAAD(id), p)
}
func (k Key) OpenProfile(id, s string) (Profile, error) {
	var p Profile
	if !DeviceID.MatchString(id) || k.open(profileLabel, profileAAD(id), s, &p) != nil || !p.Valid() {
		return Profile{}, ErrInvalid
	}
	return p, nil
}
func (k Key) SealEnvelope(r Route, e Envelope) (Create, error) {
	if !r.Valid() || !e.Valid() {
		return Create{}, ErrInvalid
	}
	s, err := k.seal(envelopeLabel, r.aad(envelopeLabel), e)
	return Create{r, e.Size, e.Count, e.Size + 16*int64(e.Count), s}, err
}
func (k Key) OpenEnvelope(c Create, self string) (Envelope, error) {
	var e Envelope
	if self != c.To || !c.Valid() || k.open(envelopeLabel, c.Route.aad(envelopeLabel), c.EnvelopeCipher, &e) != nil || !e.Valid() || e.Size != c.Size {
		return Envelope{}, ErrInvalid
	}
	return e, nil
}

type Blocks struct {
	a      cipher.AEAD
	prefix []byte
	aad    []byte
	e      Envelope
}

func NewBlocks(r Route, e Envelope) (*Blocks, error) {
	if !r.Valid() || !e.Valid() {
		return nil, ErrInvalid
	}
	a := binary.BigEndian.AppendUint64(r.aad("qi-file-chunk-v1"), uint64(e.Size))
	a = binary.BigEndian.AppendUint32(a, ChunkSize)
	a = binary.BigEndian.AppendUint32(a, uint32(e.Count))
	return &Blocks{gcm(decode(e.FileKey)), decode(e.Prefix), a, e}, nil
}
func (b *Blocks) params(i int) (nonce, aad []byte) {
	nonce = binary.BigEndian.AppendUint32(b.prefix[:8:8], uint32(i))
	aad = binary.BigEndian.AppendUint32(b.aad[:len(b.aad):len(b.aad)], uint32(i))
	aad = binary.BigEndian.AppendUint32(aad, uint32(PlainLen(b.e.Size, i)))
	flag := byte(0)
	if i == b.e.Count-1 {
		flag = 1
	}
	return nonce, append(aad, flag)
}

// Seal encrypts in place. Each index belongs to exactly one immutable source block.
func (b *Blocks) Seal(i int, p []byte) ([]byte, error) {
	if i < 0 || i >= b.e.Count || len(p) != PlainLen(b.e.Size, i) {
		return nil, ErrInvalid
	}
	n, a := b.params(i)
	return b.a.Seal(p[:0], n, p, a), nil
}

// Receive writes only authenticated blocks. Publish the private destination only on success.
func (b *Blocks) Receive(dst io.Writer, src io.Reader) error {
	h := sha256.New()
	buf := make([]byte, ChunkSize+16)
	for i := 0; i < b.e.Count; i++ {
		block := buf[:PlainLen(b.e.Size, i)+16]
		if _, err := io.ReadFull(src, block); err != nil {
			return err
		}
		n, a := b.params(i)
		p, err := b.a.Open(block[:0], n, block, a)
		if err != nil {
			return err
		}
		h.Write(p)
		if m, err := dst.Write(p); err != nil {
			return err
		} else if m != len(p) {
			return io.ErrShortWrite
		}
	}
	if n, err := io.ReadFull(src, buf[:1]); n != 0 || err != io.EOF || hex.EncodeToString(h.Sum(nil)) != b.e.SHA256 {
		return ErrInvalid
	}
	return nil
}
