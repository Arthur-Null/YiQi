package relay

import (
	"bytes"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	p "qi/sync/protocol"
	"strings"
)

var codes = map[int]string{400: "bad_request", 401: "unauthorized", 403: "forbidden", 404: "not_found", 409: "state_conflict", 410: "gone", 411: "length_required", 413: "too_large", 415: "unsupported_media_type", 429: "busy", 500: "storage_error", 507: "quota_exceeded"}

func reply(w http.ResponseWriter, status int, v any) {
	if status == 0 {
		return
	}
	if status == 204 {
		w.WriteHeader(status)
		return
	}
	if v == nil {
		v = map[string]string{"error": codes[status]}
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}
func input(r *http.Request, v any) int {
	if r.ContentLength > 16384 {
		return 413
	}
	typ, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || typ != "application/json" || len(r.Header.Values("Content-Type")) != 1 || len(r.Header.Values("Content-Encoding")) > 0 {
		return 415
	}
	var b bytes.Buffer
	n, err := io.Copy(&b, io.LimitReader(r.Body, 16385))
	if n > 16384 {
		return 413
	}
	if err != nil || p.DecodeJSON(b.Bytes(), v) != nil {
		return 400
	}
	return 0
}
func (s *Server) airdrop(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	status, v := s.dispatch(w, r)
	reply(w, status, v)
}
func (s *Server) dispatch(w http.ResponseWriter, r *http.Request) (int, any) {
	if len(r.Header.Values("Authorization")) != 1 {
		return 401, nil
	}
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok || len(token) != 43 || !validID.MatchString(token) {
		return 401, nil
	}
	s.mu.Lock()
	g := s.groups[p.Verifier(token)]
	s.mu.Unlock()
	if g == nil {
		return 401, nil
	}
	if !g.drop.same() {
		g.drop.retire()
		return 401, nil
	}
	id := r.Header.Get("X-YiQi-Device-ID")
	if len(r.Header.Values("X-YiQi-Device-ID")) != 1 || !validID.MatchString(id) {
		return 400, nil
	}
	path := r.URL.Path
	if r.URL.RawPath != "" || r.URL.RawQuery != "" && !strings.HasSuffix(path, "/chunks") {
		return 400, nil
	}
	op := r.Method + " " + path
	if !s.limits.Enabled {
		return 404, nil
	}
	var c p.Create
	var profile struct {
		Cipher string `json:"profileCipher"`
	}
	switch op {
	case "POST /v1/transfers":
		if e := input(r, &c); e != 0 {
			return e, nil
		}
	case "PUT /v1/devices/me":
		if e := input(r, &profile); e != 0 {
			return e, nil
		}
		if !p.ValidCipher(profile.Cipher) {
			return 400, nil
		}
	default:
		if !(r.Method == "PUT" && strings.HasSuffix(path, "/chunks")) && r.ContentLength != 0 {
			return 400, nil
		}
	}
	// Both reservation checks precede any chunk reads or response writes.
	// Revalidate the original directory, task and cursor after releasing its lock.
	run := func() (int, any) { return g.drop.handle(w, r, id, op, c, profile.Cipher) }
	status, v := run()
	if status == retryQuota {
		s.reapMissing()
		status, v = run()
		if status == retryQuota {
			return 507, nil
		}
	}
	return status, v
}

func (d *directory) handle(w http.ResponseWriter, r *http.Request, id, op string, c p.Create, cipher string) (int, any) {
	path := r.URL.Path
	d.Lock()
	defer d.unlockAndRetireIfMissing()
	if !d.validLocked() {
		return 401, nil
	}
	switch op {
	case "GET /v1/capabilities":
		return 200, map[string]any{"capabilities": []string{p.AirDrop}}
	case "GET /v1/devices", "PUT /v1/devices/me":
		return d.deviceRequest(r.Method, id, "", cipher)
	}
	if target, ok := strings.CutPrefix(path, "/v1/devices/"); ok && r.Method == "DELETE" {
		return d.deviceRequest("DELETE", id, target, "")
	}
	if op == "GET /v1/transfers" || op == "POST /v1/transfers" {
		for _, t := range d.tasks {
			if !d.expire(t) && t.ID == c.ID {
				return 500, nil
			}
		}
		if r.Method == "GET" {
			return 200, d.list(id)
		}
		return d.create(c, id)
	}
	rest, ok := strings.CutPrefix(path, "/v1/transfers/")
	if !ok {
		return 404, nil
	}
	key, action, has := strings.Cut(rest, "/")
	if !p.TransferID.MatchString(key) || has && action == "" {
		return 400, nil
	}
	if t := d.tasks[key]; t != nil && !d.expire(t) {
		return 500, nil
	}
	t := d.tasks[key]
	if t == nil || id != t.From && (id != t.To || t.Committed == nil) {
		return 404, nil
	}
	switch r.Method + " " + action {
	case "PUT chunks", "GET content", "POST commit":
		if (action == "content") != (id == t.To) {
			return 403, nil
		}
		if t.Payload == nil {
			return 410, nil
		}
		if action == "commit" {
			return d.commit(t)
		}
		return d.transfer(w, r, t, action == "chunks")
	case "DELETE ", "POST ack":
		state := "cancelled"
		if action == "ack" {
			if id != t.To {
				return 403, nil
			}
			state = "received"
		} else if id == t.To {
			state = "rejected"
		}
		if t.State == state {
			return 204, nil
		}
		if t.Payload == nil {
			return 409, nil
		}
		if !d.finish(t, state) {
			return 500, nil
		}
		return 204, nil
	}
	return 404, nil
}
