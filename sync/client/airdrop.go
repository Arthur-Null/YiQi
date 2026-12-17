package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	p "qi/sync/protocol"
)

var (
	ErrUpgrade    = errors.New("当前中转服务器暂不支持隔空传送，请升级中转服务后重试")
	ErrPairing    = errors.New("请检查同步组配对")
	ErrHTTPS      = errors.New("请配置 HTTPS 中转服务器")
	ErrTooLarge   = errors.New("文件超过 100 MiB，无法发送")
	ErrConnection = errors.New("请检查连接或服务配置后重试")
)

type HTTPError struct{ Status int }

func (e HTTPError) Error() string { return fmt.Sprintf("隔空传送请求失败 (HTTP %d)", e.Status) }

type Peer struct {
	p.Device
	Profile *p.Profile // nil means authentication or validation failed.
}

// AirDrop is scoped to one pairing and one persistent device ID. Call Probe
// before manual use. Set Syncer.AirDrop before Start for automatic operation.
type AirDrop struct {
	base, id, stateDir string
	key                p.Key
	http               http.Client
	enabled            atomic.Bool
	downloads          sync.Mutex
	registration       sync.Mutex
	profile            p.Profile
	profileCipher      string
	retry              chan struct{}
}

func NewAirDrop(pairCode, id, stateDir string) (*AirDrop, error) {
	srv, k, err := p.ParsePairCode(pairCode)
	if err != nil || !p.DeviceID.MatchString(id) || stateDir == "" {
		return nil, ErrPairing
	}
	u, err := url.Parse(srv)
	if err != nil || u.User != nil || u.Hostname() == "" {
		return nil, ErrHTTPS
	}
	scheme := "https"
	if u.Scheme == "ws" && (net.ParseIP(u.Hostname()).IsLoopback() || strings.EqualFold(u.Hostname(), "localhost")) {
		scheme = "http"
	} else if u.Scheme != "wss" {
		return nil, ErrHTTPS
	}
	a := &AirDrop{base: scheme + "://" + u.Host, id: id, key: k, stateDir: stateDir, retry: make(chan struct{}, 1)}
	a.http.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	return a, nil
}
func (a *AirDrop) request(ctx context.Context, method, path string, body io.Reader, n int64) (*http.Response, error) {
	if !a.enabled.Load() && path != "/v1/capabilities" {
		return nil, ErrConnection
	}
	req, err := http.NewRequestWithContext(ctx, method, a.base+path, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+a.key.AuthToken())
	req.Header.Set("X-YiQi-Device-ID", a.id)
	req.Header.Set("User-Agent", "YiQi")
	req.Header.Set("Accept-Encoding", "identity")
	if n >= 0 {
		req.ContentLength = n
		req.Header.Set("Content-Type", "application/octet-stream")
	} else if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := a.http.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		resp.Body.Close()
		if resp.StatusCode == 401 {
			return nil, ErrPairing
		}
		return nil, HTTPError{resp.StatusCode}
	}
	return resp, nil
}
func decodeResponse(resp *http.Response, out any, limit int64) error {
	defer resp.Body.Close()
	if out == nil && resp.StatusCode == 204 {
		return nil
	}
	if out == nil || resp.StatusCode != 200 && resp.StatusCode != 201 || strings.TrimSpace(strings.Split(resp.Header.Get("Content-Type"), ";")[0]) != "application/json" {
		return ErrConnection
	}
	var buf bytes.Buffer
	if n, err := io.Copy(&buf, io.LimitReader(resp.Body, limit+1)); err != nil || n > limit || p.DecodeJSON(buf.Bytes(), out) != nil {
		return ErrConnection
	}
	return nil
}
func (a *AirDrop) json(ctx context.Context, method, path string, in, out any) error {
	ctx, cancel := context.WithTimeout(ctx, 40*time.Second)
	defer cancel()
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(b)
	}
	resp, err := a.request(ctx, method, path, body, -1)
	if err != nil {
		return err
	}
	if resp.StatusCode == 201 && !(method == "POST" && path == "/v1/transfers") {
		resp.Body.Close()
		return ErrConnection
	}
	limit := int64(16384)
	if method == "GET" && path == "/v1/transfers" {
		limit = 36 << 20
	}
	if method == "GET" && path == "/v1/devices" {
		limit = 3 << 20
	}
	return decodeResponse(resp, out, limit)
}
func (a *AirDrop) Probe(ctx context.Context) error {
	var v struct {
		Capabilities []string `json:"capabilities"`
	}
	err := a.json(ctx, "GET", "/v1/capabilities", nil, &v)
	if err == (HTTPError{404}) || err == (HTTPError{405}) || err == nil && !slices.Contains(v.Capabilities, p.AirDrop) {
		err = ErrUpgrade
	}
	a.enabled.Store(err == nil)
	return err
}
func (a *AirDrop) Register(ctx context.Context, v p.Profile) error {
	v.Name = strings.TrimSpace(v.Name)
	a.registration.Lock()
	defer a.registration.Unlock()
	if v != a.profile || a.profileCipher == "" {
		cipher, err := a.key.SealProfile(a.id, v)
		if err != nil {
			return err
		}
		a.profile, a.profileCipher = v, cipher
	}
	cipher := a.profileCipher
	var row p.Device
	if err := a.json(ctx, "PUT", "/v1/devices/me", map[string]string{"profileCipher": cipher}, &row); err != nil {
		return err
	}
	if row.DeviceID != a.id || row.ProfileCipher != cipher {
		return p.ErrInvalid
	}
	return nil
}
func (a *AirDrop) Devices(ctx context.Context) ([]Peer, error) {
	var v struct {
		Rows []p.Device `json:"devices"`
	}
	if err := a.json(ctx, "GET", "/v1/devices", nil, &v); err != nil {
		return nil, err
	}
	rows := make([]Peer, len(v.Rows))
	for i, d := range v.Rows {
		rows[i].Device = d
		if profile, err := a.key.OpenProfile(d.DeviceID, d.ProfileCipher); err == nil {
			rows[i].Profile = &profile
		}
	}
	sort.SliceStable(rows, func(i, j int) bool {
		x, y := rows[i], rows[j]
		if x.DeviceID == a.id || y.DeviceID == a.id {
			return x.DeviceID == a.id && y.DeviceID != a.id
		}
		if x.Online != y.Online {
			return x.Online
		}
		return x.LastSeenAt > y.LastSeenAt
	})
	return rows, nil
}
func (a *AirDrop) RemoveDevice(ctx context.Context, id string) error {
	if id == a.id || !p.DeviceID.MatchString(id) {
		return p.ErrInvalid
	}
	return a.json(ctx, "DELETE", "/v1/devices/"+id, nil, nil)
}
func (a *AirDrop) Transfers(ctx context.Context) (p.Transfers, error) {
	var v p.Transfers
	err := a.json(ctx, "GET", "/v1/transfers", nil, &v)
	if err != nil {
		return v, err
	}
	for i, rows := range [][]p.Transfer{v.Inbox, v.Sent} {
		for _, t := range rows {
			if !t.Route.Valid() || i == 0 && (t.To != a.id || t.Committed == nil) || i == 1 && t.From != a.id {
				return p.Transfers{}, p.ErrInvalid
			}
			switch t.State {
			case "ready", "uploading":
				if t.Payload == nil || !t.Create().Valid() || t.Next < 0 || t.Next > t.Count || t.Finished != nil || t.State == "ready" && (t.Next != t.Count || t.Committed == nil) || t.State == "uploading" && t.Committed != nil {
					return p.Transfers{}, p.ErrInvalid
				}
			case "received", "cancelled", "rejected", "expired":
				if t.Payload != nil || t.Finished == nil {
					return p.Transfers{}, p.ErrInvalid
				}
			default:
				return p.Transfers{}, p.ErrInvalid
			}
		}
	}
	return v, nil
}
func (a *AirDrop) Cancel(ctx context.Context, id string) error {
	if !p.TransferID.MatchString(id) {
		return p.ErrInvalid
	}
	return a.json(ctx, "DELETE", "/v1/transfers/"+id, nil, nil)
}

// Host configures desktop operation. Callbacks run on the worker, outside
// clipboard and dictionary processing. DownloadDir="" disables automatic save.
type Host struct {
	Profile               func() p.Profile
	StateDir, DownloadDir string
	OnReady               func(*AirDrop)
	OnChange              func(p.Event, []Peer, p.Transfers)
	OnSaved               func(id, path string)
	OnError               func(error)
}

func (a *AirDrop) Retry() {
	select {
	case a.retry <- struct{}{}:
	default:
	}
}
func (h *Host) run(ctx context.Context, srv, id string, k p.Key, c *websocket.Conn, events <-chan p.Event) {
	report := func(err error) {
		if h.OnError != nil && ctx.Err() == nil {
			h.OnError(err)
		}
	}
	a, err := NewAirDrop(p.PairCode(srv, k), id, h.StateDir)
	if err != nil {
		report(err)
		return
	}
	announced := false
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	var event p.Event
	hello, probe := false, true
	for ctx.Err() == nil {
		if probe {
			err = a.Probe(ctx)
			if err == nil && !hello {
				data, _ := json.Marshal(p.Hello{T: "hello", Role: "host", DeviceID: id, Capabilities: []string{p.AirDrop}})
				wc, cancel := context.WithTimeout(ctx, 10*time.Second)
				err = c.Write(wc, websocket.MessageText, data)
				cancel()
				if err != nil {
					return
				}
				hello = true
			}
			if err == nil && h.Profile != nil {
				err = a.Register(ctx, h.Profile())
			}
			probe = err != nil
			if !announced && ctx.Err() == nil && h.OnReady != nil {
				h.OnReady(a)
				announced = true
			}
			if err != nil {
				report(err)
			}
		}
		if !probe {
			peers, e := a.Devices(ctx)
			if e != nil {
				report(e)
			}
			rows, e := a.Transfers(ctx)
			if e != nil {
				report(e)
			} else if ctx.Err() == nil {
				if h.OnChange != nil {
					h.OnChange(event, peers, rows)
				}
				if h.DownloadDir != "" {
					for _, t := range rows.Inbox {
						if t.State != "ready" {
							continue
						}
						path, e := a.Receive(ctx, t, h.DownloadDir)
						if e != nil {
							report(e)
						} else if h.OnSaved != nil && ctx.Err() == nil {
							h.OnSaved(t.ID, path)
						}
					}
				}
			}
		}
		select {
		case <-ctx.Done():
			return
		case event = <-events:
		case <-ticker.C:
			event = p.Event{}
		case <-a.retry:
			probe = true
			event = p.Event{}
		}
	}
}
