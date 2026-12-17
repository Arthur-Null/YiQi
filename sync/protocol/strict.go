package protocol

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"reflect"
	"strconv"
	"strings"
	"unicode/utf8"
)

var ErrInvalid = errors.New("invalid airdrop data")

// DecodeJSON checks exact wire names, required fields and duplicate keys before
// decoding. encoding/json alone folds case and silently repairs broken Unicode.
func DecodeJSON(b []byte, v any) error {
	if !utf8.Valid(b) || !json.Valid(b) {
		return ErrInvalid
	}
	for i := 0; i < len(b); i++ {
		if b[i] != '\\' {
			continue
		}
		i++
		if b[i] != 'u' {
			continue
		}
		n, _ := strconv.ParseUint(string(b[i+1:i+5]), 16, 16)
		i += 4
		if n < 0xd800 || n > 0xdfff {
			continue
		}
		if n >= 0xdc00 || i+7 > len(b) || string(b[i+1:i+3]) != "\\u" {
			return ErrInvalid
		}
		low, _ := strconv.ParseUint(string(b[i+3:i+7]), 16, 16)
		if low < 0xdc00 || low > 0xdfff {
			return ErrInvalid
		}
		i += 6
	}
	d := json.NewDecoder(bytes.NewReader(b))
	d.UseNumber()
	if !checkJSON(d, reflect.TypeOf(v).Elem(), 0) {
		return ErrInvalid
	}
	if _, err := d.Token(); err != io.EOF {
		return ErrInvalid
	}
	return json.Unmarshal(b, v)
}

func checkJSON(d *json.Decoder, t reflect.Type, depth int) bool {
	tok, err := d.Token()
	if err != nil || depth > 32 {
		return false
	}
	if t.Kind() == reflect.Pointer {
		if tok == nil {
			return true
		}
		t = t.Elem()
	}
	switch x := tok.(type) {
	case json.Number:
		n, e := strconv.ParseUint(string(x), 10, 53)
		return e == nil && n < 1<<53
	case bool:
		return t.Kind() == reflect.Bool
	case string:
		return t.Kind() == reflect.String
	case json.Delim:
		switch x {
		case '[':
			if t.Kind() != reflect.Slice {
				return false
			}
			for d.More() {
				if !checkJSON(d, t.Elem(), depth+1) {
					return false
				}
			}
		case '{':
			if t.Kind() != reflect.Struct {
				return false
			}
			fields := map[string]reflect.StructField{}
			for _, f := range reflect.VisibleFields(t) {
				if f.Anonymous {
					continue
				}
				k, _, _ := strings.Cut(f.Tag.Get("json"), ",")
				if k != "-" {
					fields[k] = f
				}
			}
			for d.More() {
				key, e := d.Token()
				if e != nil {
					return false
				}
				f, ok := fields[key.(string)]
				if !ok || !checkJSON(d, f.Type, depth+1) {
					return false
				}
				delete(fields, key.(string))
			}
			// Active transfers embed five payload fields. Receipts omit all five.
			if t == reflect.TypeOf(Transfer{}) {
				keys := []string{"plaintextSize", "chunkCount", "ciphertextSize", "envelopeCipher", "nextChunk"}
				missing := 0
				for _, key := range keys {
					if _, ok := fields[key]; ok {
						missing++
						delete(fields, key)
					}
				}
				if missing != 0 && missing != len(keys) {
					return false
				}
			}
			for _, f := range fields {
				if !strings.Contains(f.Tag.Get("json"), ",omitempty") {
					return false
				}
			}
		default:
			return false
		}
		_, err = d.Token()
		return err == nil
	}
	return false
}
