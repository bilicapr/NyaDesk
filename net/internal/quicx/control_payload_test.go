package quicx

import (
	"bytes"
	"compress/flate"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"
)

// controlLogRecorder captures slog records so tests can prove that rejected
// control bodies surface an observable error instead of being dropped silently.
type controlLogRecorder struct {
	mu      sync.Mutex
	records []slog.Record
}

func (h *controlLogRecorder) Enabled(context.Context, slog.Level) bool { return true }

func (h *controlLogRecorder) Handle(_ context.Context, r slog.Record) error {
	h.mu.Lock()
	h.records = append(h.records, r.Clone())
	h.mu.Unlock()
	return nil
}

func (h *controlLogRecorder) WithAttrs([]slog.Attr) slog.Handler { return h }
func (h *controlLogRecorder) WithGroup(string) slog.Handler     { return h }

func (h *controlLogRecorder) warnings() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	n := 0
	for _, r := range h.records {
		if r.Level >= slog.LevelWarn {
			n++
		}
	}
	return n
}

func TestParseControlObjectRejectsNonObjectBodies(t *testing.T) {
	oversizedInvalid := json.RawMessage(strings.Repeat("9", 256<<10))
	oversizedValid := json.RawMessage(`{"action":"clipboard","text":"` + strings.Repeat("x", 200<<10) + `"}`)

	cases := []struct {
		name string
		raw  json.RawMessage
		want bool // accepted as a JSON object
	}{
		{"null literal", json.RawMessage(`null`), false},
		{"null padded", json.RawMessage("  null\n"), false},
		{"empty array", json.RawMessage(`[]`), false},
		{"array of objects", json.RawMessage(`[{"action":"ping"}]`), false},
		{"string literal", json.RawMessage(`"str"`), false},
		{"number literal", json.RawMessage(`123`), false},
		{"bool literal", json.RawMessage(`true`), false},
		{"empty body", json.RawMessage(``), false},
		{"whitespace body", json.RawMessage(" \t\n"), false},
		{"truncated object", json.RawMessage(`{"action":`), false},
		{"object then trailing value", json.RawMessage(`{"a":1}{"b":2}`), false},
		{"oversized non-object", oversizedInvalid, false},
		{"empty object", json.RawMessage(`{}`), true},
		{"valid object", json.RawMessage(`{"action":"quality","value":"high"}`), true},
		{"valid object with padding", json.RawMessage("\n {\"action\":\"force_idr\"} \n"), true},
		{"oversized valid object", oversizedValid, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			payload, err := ParseControlObject(tc.raw)
			if tc.want {
				if err != nil {
					t.Fatalf("ParseControlObject(%q...) err = %v, want nil", truncateForLog(tc.raw), err)
				}
				if payload == nil {
					t.Fatal("ParseControlObject returned a nil map for a valid object")
				}
				return
			}
			if err == nil {
				t.Fatalf("ParseControlObject(%q...) accepted a non-object body", truncateForLog(tc.raw))
			}
			if !errors.Is(err, ErrControlNotObject) {
				t.Fatalf("err = %v, want ErrControlNotObject", err)
			}
			if payload != nil {
				t.Fatalf("payload = %v, want nil for rejected body", payload)
			}
		})
	}
}

func truncateForLog(raw json.RawMessage) string {
	const max = 24
	if len(raw) > max {
		return string(raw[:max]) + "..."
	}
	return string(raw)
}

// TestServeControlRejectsNonObjectControlBodies proves the dispatch point rejects
// null/array/scalar/oversized bodies with a visible warning, never invokes the
// control callback for them, and keeps the session (and later valid traffic) alive.
func TestServeControlRejectsNonObjectControlBodies(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	clientSess, hostSess := openTestSessionPair(t, ctx, Permission{View: true, Control: true})

	recorder := &controlLogRecorder{}
	hostSess.log = slog.New(recorder)

	gotCh := make(chan json.RawMessage, 8)
	failCh := make(chan error, 1)
	go func() {
		failCh <- hostSess.ServeControl(nil, func(raw json.RawMessage) {
			gotCh <- append(json.RawMessage(nil), raw...)
		})
	}()

	send := func(raw json.RawMessage) {
		t.Helper()
		if err := clientSess.SendControl(raw); err != nil {
			t.Fatalf("SendControl(%q...) failed: %v", truncateForLog(raw), err)
		}
	}

	invalid := []json.RawMessage{
		json.RawMessage(`null`),
		json.RawMessage(`[]`),
		json.RawMessage(`"str"`),
		json.RawMessage(`123`),
		json.RawMessage(strings.Repeat("9", 256<<10)), // oversized non-object, compresses to control_z
	}
	for _, raw := range invalid {
		send(raw)
	}

	// A rejected body must never reach the callback, so nothing may arrive here.
	select {
	case got := <-gotCh:
		t.Fatalf("invalid control body was forwarded: %q...", truncateForLog(got))
	case err := <-failCh:
		t.Fatalf("invalid control body ended the session: %v", err)
	case <-time.After(400 * time.Millisecond):
	}

	if n := recorder.warnings(); n != len(invalid) {
		t.Fatalf("rejection warnings = %d, want %d (rejections must be observable)", n, len(invalid))
	}

	want := json.RawMessage(`{"action":"quality","value":"high"}`)
	send(want)
	select {
	case got := <-gotCh:
		if string(got) != string(want) {
			t.Fatalf("valid control = %s, want %s", got, want)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for the valid control body")
	}
	select {
	case err := <-failCh:
		t.Fatalf("session ended after valid control: %v", err)
	case <-time.After(100 * time.Millisecond):
	}
}

// TestServeControlRejectsNullAfterDecompression covers the control_z branch: a
// compressed body that inflates to a non-object must be rejected and logged too.
func TestServeControlRejectsNullAfterDecompression(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	clientSess, hostSess := openTestSessionPair(t, ctx, Permission{View: true, Control: true})
	recorder := &controlLogRecorder{}
	hostSess.log = slog.New(recorder)

	gotCh := make(chan json.RawMessage, 8)
	failCh := make(chan error, 1)
	go func() {
		failCh <- hostSess.ServeControl(nil, func(raw json.RawMessage) {
			gotCh <- append(json.RawMessage(nil), raw...)
		})
	}()

	for _, body := range []string{`null`, `[]`, `"str"`, `123`} {
		enc, err := deflateBase64(body)
		if err != nil {
			t.Fatalf("deflate %q: %v", body, err)
		}
		if raw, err := decompressControl(enc); err != nil || string(raw) != body {
			t.Fatalf("decompressControl(%q) = (%q, %v), want %q", body, raw, err, body)
		}
		if err := clientSess.writeControl(controlMessage{Type: "control_z", Compressed: enc}); err != nil {
			t.Fatalf("send control_z(%q): %v", body, err)
		}
	}

	select {
	case got := <-gotCh:
		t.Fatalf("invalid control_z body was forwarded: %q...", truncateForLog(got))
	case err := <-failCh:
		t.Fatalf("invalid control_z body ended the session: %v", err)
	case <-time.After(400 * time.Millisecond):
	}
	if n := recorder.warnings(); n != 4 {
		t.Fatalf("control_z rejection warnings = %d, want 4", n)
	}

	// Legitimate compressed control traffic must still be delivered unchanged.
	large := json.RawMessage(`{"action":"clipboard","text":"` + strings.Repeat("clipboard sync line\\n", 400) + `"}`)
	if err := clientSess.SendControl(large); err != nil {
		t.Fatalf("SendControl(large): %v", err)
	}
	select {
	case got := <-gotCh:
		if string(got) != string(large) {
			t.Fatalf("valid compressed control mismatch: len=%d want=%d", len(got), len(large))
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for the valid compressed control body")
	}
}

// deflateBase64 compresses body into the exact wire form produced by SendControl
// for control_z frames, without the size heuristic that skips tiny payloads.
func deflateBase64(body string) (string, error) {
	var buf bytes.Buffer
	fw, err := flate.NewWriter(&buf, flate.BestCompression)
	if err != nil {
		return "", err
	}
	if _, err := fw.Write([]byte(body)); err != nil {
		return "", err
	}
	if err := fw.Close(); err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(buf.Bytes()), nil
}