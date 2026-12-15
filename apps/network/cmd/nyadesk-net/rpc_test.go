package main

import (
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
)

func newRPCTestDaemon(t *testing.T) *daemon {
	t.Helper()
	dir := t.TempDir()
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	id, err := device.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	a, err := newDaemon(t.Context(), dir, "RPC test", cfg, id, slog.New(slog.NewTextHandler(io.Discard, nil)), false)
	if err != nil {
		t.Fatal(err)
	}
	return a
}

func callTestRPC(t *testing.T, a *daemon, role, method, params string) (any, *ipc.Fault) {
	t.Helper()
	return a.Call(t.Context(), role, ipc.Request{ID: "test-request", Method: method, Params: json.RawMessage(params)})
}

func assertRPCFault(t *testing.T, result any, got *ipc.Fault, code, message string) {
	t.Helper()
	if result != nil || got == nil || got.Code != code || got.Message != message {
		t.Fatalf("result = %#v, fault = %v; want nil and %s: %s", result, got, code, message)
	}
}

func otherDeviceID(self string) string {
	if self == "23456789A" {
		return "23456789B"
	}
	return "23456789A"
}

func TestRPCRolePolicy(t *testing.T) {
	a := newRPCTestDaemon(t)
	a.pairingCode = "123456"
	a.cfg.PairingCustomCode = "009988"
	const denied = "PERMISSION_DENIED"
	const offline = "DEVICE_OFFLINE"
	const unstarted = "SIGNAL_REJECTED"
	for _, tc := range []struct {
		method, params, ui, host string
	}{
		{"device.info", `{}`, "", ""}, // Also used by the headless CLI.
		{"settings.update", `{"role":"ui","fps":30}`, "", denied},
		{"pairing.create", `{}`, offline, offline},
		{"pairing.join", `{"role":"ui","code":"001234","password":"legacy"}`, offline, denied},
		{"session.connect", fmt.Sprintf(`{"role":"ui","device_id":%q,"mode":"view"}`, otherDeviceID(a.id.ID)), offline, denied},
		{"session.accept", `{"session_id":"1","allow":{"view":true}}`, unstarted, unstarted},
		{"session.reject", `{"session_id":"1"}`, unstarted, unstarted},
		{"session.close", `{"session_id":"1"}`, unstarted, unstarted},
		{"session.control", `{"session_id":"1","action":"clipboard","text":"hello"}`, unstarted, unstarted},
		{"hello", "", "", ""},
	} {
		for _, caller := range []struct{ role, code string }{
			{ipc.UI, tc.ui}, {ipc.Host, tc.host}, {"", denied}, {"observer", denied}, {"UI", denied},
		} {
			t.Run(tc.method+"/"+caller.role, func(t *testing.T) {
				params := tc.params
				if tc.method == "hello" {
					claimedRole := caller.role
					if claimedRole != ipc.UI && claimedRole != ipc.Host {
						claimedRole = ipc.UI
					}
					params = fmt.Sprintf(`{"role":%q,"profile":"default","proto":1,"name":"desktop"}`, claimedRole)
				}
				result, fault := callTestRPC(t, a, caller.role, tc.method, params)
				switch caller.code {
				case "":
					if fault != nil || result == nil {
						t.Fatalf("want a result; got %#v, %v", result, fault)
					}
				case denied:
					assertRPCFault(t, result, fault, denied, "IPC role is not allowed")
				case offline:
					assertRPCFault(t, result, fault, offline, "signaling is disconnected")
				case unstarted:
					assertRPCFault(t, result, fault, unstarted, "session manager is starting")
				}
			})
		}
	}

	// Role denial takes precedence over even syntactically bad parameters.
	for _, method := range []string{"settings.update", "pairing.join", "session.connect"} {
		result, fault := callTestRPC(t, a, ipc.Host, method, `{"private-input":`)
		assertRPCFault(t, result, fault, denied, "IPC role is not allowed")
	}
	result, fault := callTestRPC(t, a, ipc.UI, "not-a-method", `{}`)
	assertRPCFault(t, result, fault, "NOT_SUPPORTED", "unknown IPC method")
}

func TestRPCDeviceInfoAndHelloResults(t *testing.T) {
	a := newRPCTestDaemon(t)
	a.cfg.PairingCustomCode = "009988"
	expiresAt := time.Now().Add(time.Hour).UnixMilli()
	a.pairingCode, a.pairingExpires = "010203", expiresAt
	identity := map[string]any{
		"device_id": a.id.ID, "name": a.name, "platform": runtime.GOOS,
		"version": version, "server_connected": false,
	}
	result, fault := callTestRPC(t, a, ipc.Host, "hello", `{"role":"host","profile":"default","proto":1}`)
	if fault != nil || !reflect.DeepEqual(result, identity) {
		t.Fatalf("hello = %#v, %v; want only the device identity", result, fault)
	}
	for _, params := range []string{"", `null`, `{}`, `{"future_metadata":{"feature":"v2"}}`} {
		result, fault := callTestRPC(t, a, ipc.UI, "device.info", params)
		info, ok := result.(map[string]any)
		if fault != nil || !ok {
			t.Fatalf("device.info = %#v, %v; want an info object", result, fault)
		}
		for k, want := range identity {
			if info[k] != want {
				t.Errorf("device.info[%q] = %#v; want %#v", k, info[k], want)
			}
		}
		if info["pairing_code"] != "010203" || info["pairing_expires_at"] != expiresAt ||
			info["enable_relay"] != true || info["codec"] != a.cfg.Codec || info["allow_connections"] != true {
			t.Errorf("device.info did not preserve settings and pairing fields: %#v", info)
		}
		// D36: device.info is readable by the remote access path; the custom
		// pairing secret must never be disclosed there.
		if _, leaked := info["pairing_custom_code"]; leaked {
			t.Errorf("device.info exposed pairing_custom_code: %#v", info)
		}
		if info["pairing_custom_code_set"] != true {
			t.Errorf("device.info pairing_custom_code_set = %#v; want true for a configured custom code", info["pairing_custom_code_set"])
		}
	}
	a.cfg.PairingCustomCode = ""
	result, fault = callTestRPC(t, a, ipc.UI, "device.info", `{}`)
	if info, ok := result.(map[string]any); fault != nil || !ok || info["pairing_custom_code_set"] != false {
		t.Errorf("device.info pairing_custom_code_set without a custom code = %#v, %v; want false", result, fault)
	}
}

func TestRPCMalformedParameters(t *testing.T) {
	a := newRPCTestDaemon(t)
	peer := otherDeviceID(a.id.ID)
	connect := func(id, mode, password, code string) string {
		return fmt.Sprintf(`{"device_id":%q,"mode":%q,"password":%q,"pairing_code":%q}`, id, mode, password, code)
	}
	type invalidParams struct{ name, raw string }
	for _, tc := range []struct {
		method, code, message string
		params                []invalidParams
	}{
		{"hello", "AUTH_FAILED", "invalid hello parameters", []invalidParams{
			{"mismatched-role", `{"role":"host","profile":"default","proto":1}`},
			{"proto-type", `{"role":"ui","profile":"default","proto":"1"}`},
			{"profile-type", `{"role":"ui","profile":true,"proto":1}`},
			{"missing-role", `{"profile":"default","proto":1}`},
		}},
		{"device.info", "NOT_SUPPORTED", "invalid device.info parameters", []invalidParams{
			{"array", `[]`}, {"scalar", `"info"`}, {"trailing-json", `{} {}`},
			{"invalid-utf8", "{\"extra\":\"\xff\"}"}, {"too-large", `{"extra":"` + strings.Repeat("x", ipc.MaxControl) + `"}`},
		}},
		{"settings.update", "NOT_SUPPORTED", "invalid settings parameters", []invalidParams{
			{"null-object", `null`}, {"missing-object", ""}, {"wrong-type", `{"fps":"30"}`},
			{"non-integral-fps", `{"fps":30.1}`}, {"invalid-list-element", `{"stun":[1]}`},
			{"duplicate-setting", `{"fps":30,"FPS":240}`},
		}},
		{"pairing.create", "NOT_SUPPORTED", "invalid pairing.create parameters", []invalidParams{
			{"array", `[]`}, {"scalar", `true`},
		}},
		{"pairing.join", "PAIR_CODE_INVALID", "expected six ASCII letters or digits in the pairing code", []invalidParams{
			{"missing-code", `{}`}, {"numeric-code", `{"code":123456}`},
			{"short-code", `{"code":"12345"}`}, {"non-ascii-code", `{"code":"１２３４５６"}`},
			{"punctuation", `{"code":"aB-123"}`}, {"trailing-newline", `{"code":"aBc123\n"}`},
			{"bad-legacy-password-type", `{"code":"123456","password":[]}`},
		}},
		{"session.connect", "SIGNAL_REJECTED", "invalid peer, password length or mode", []invalidParams{
			{"bad-peer", connect("not-a-device", "view", "", "")}, {"self", connect(a.id.ID, "control", "", "")},
			{"bad-mode", connect(peer, "admin", "", "")}, {"missing-mode", fmt.Sprintf(`{"device_id":%q}`, peer)},
			{"password-type", fmt.Sprintf(`{"device_id":%q,"mode":"view","password":true}`, peer)},
			{"password-too-long", connect(peer, "view", strings.Repeat("a", 1025), "")},
			{"pairing-code-too-long", connect(peer, "control", "", strings.Repeat("a", 65))},
		}},
		{"session.accept", "SIGNAL_REJECTED", "expected a session_id and view permission", []invalidParams{
			{"missing-permission", `{"session_id":"1"}`}, {"wrong-permission-shape", `{"session_id":"1","allow":true}`},
			{"control-without-view", `{"session_id":"1","allow":{"view":false,"control":true}}`},
			{"wrong-control-type", `{"session_id":"1","allow":{"view":true,"control":"false"}}`},
			{"duplicate-permission", `{"session_id":"1","allow":{"view":true,"control":false,"Control":true}}`},
		}},
		{"session.reject", "SIGNAL_REJECTED", "invalid session parameters", []invalidParams{
			{"reason-type", `{"session_id":"1","reason":[]}`},
			{"reason-too-long", fmt.Sprintf(`{"session_id":"1","reason":%q}`, strings.Repeat("a", 513))},
		}},
		{"session.close", "SIGNAL_REJECTED", "invalid session parameters", []invalidParams{
			{"empty-id", `{"session_id":""}`}, {"numeric-id", `{"session_id":1}`}, {"zero-id", `{"session_id":"0"}`},
			{"leading-zero", `{"session_id":"01"}`}, {"overflows-id", `{"session_id":"18446744073709551616"}`},
		}},
		{"session.control", "SIGNAL_REJECTED", "expected a session_id and control action", []invalidParams{
			{"missing-action", `{"session_id":"1"}`}, {"action-type", `{"session_id":"1","action":["force_idr"]}`},
			{"empty-action", `{"session_id":"1","action":" \t"}`},
			{"duplicate-id", `{"session_id":"1","session_id":"2","action":"force_idr"}`},
			{"folded-id", `{"session_id":"1","\u017fession_id":"2","action":"force_idr"}`},
			{"duplicate-action", `{"session_id":"1","action":"force_idr","actio\u006e":"clipboard"}`},
		}},
	} {
		for _, p := range tc.params {
			t.Run(tc.method+"/"+p.name, func(t *testing.T) {
				result, fault := callTestRPC(t, a, ipc.UI, tc.method, p.raw)
				assertRPCFault(t, result, fault, tc.code, tc.message)
			})
		}
	}
	result, fault := callTestRPC(t, a, ipc.UI, "hello", `{"role":"ui","profile":"default","proto":2}`)
	assertRPCFault(t, result, fault, "PROTO_UNSUPPORTED", "expected protocol 1")
	result, fault = callTestRPC(t, a, ipc.UI, "pairing.join", `{"code":"aBc123"}`)
	assertRPCFault(t, result, fault, "DEVICE_OFFLINE", "signaling is disconnected")

	// Boundary values remain valid. These fail for lack of a backend rather
	// than being mistaken for malformed parameters.
	result, fault = callTestRPC(t, a, ipc.UI, "session.connect", connect(peer, "control", strings.Repeat("a", 1024), strings.Repeat("b", 64)))
	assertRPCFault(t, result, fault, "DEVICE_OFFLINE", "signaling is disconnected")
	result, fault = callTestRPC(t, a, ipc.UI, "session.reject", fmt.Sprintf(`{"session_id":"18446744073709551615","reason":%q}`, strings.Repeat("a", 512)))
	assertRPCFault(t, result, fault, "SIGNAL_REJECTED", "session manager is starting")
}

func TestSettingsRPCRejectsPartialAndUnauthorizedWrites(t *testing.T) {
	a := newRPCTestDaemon(t)
	before := a.cfg
	path := filepath.Join(a.dir, "settings.json")
	for _, tc := range []struct{ role, params, code, message string }{
		{ipc.Host, `{"role":"ui","auto_accept":true}`, "PERMISSION_DENIED", "IPC role is not allowed"},
		{ipc.UI, `{"auto_accept":true,"fps":"30"}`, "NOT_SUPPORTED", "invalid settings parameters"},
		{ipc.UI, `{"auto_accept":true,"fps":0}`, "NOT_SUPPORTED", "invalid settings values"},
		{ipc.UI, `{"auto_accept":true,"stun":["not-for-the-rpc-fault"]}`, "NOT_SUPPORTED", "invalid settings values"},
	} {
		result, fault := callTestRPC(t, a, tc.role, "settings.update", tc.params)
		assertRPCFault(t, result, fault, tc.code, tc.message)
	}
	result, fault := callTestRPC(t, a, ipc.UI, "settings.update", `{}`)
	if result != (struct{}{}) || fault != nil {
		t.Fatalf("empty patch = %#v, %v; want no-op success", result, fault)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("rejected or empty patch touched settings.json: %v", err)
	}
	if !reflect.DeepEqual(a.cfg, before) || a.pairingRevision != 0 || len(a.reload) != 0 {
		t.Fatal("rejected or empty patch changed daemon state")
	}

	result, fault = callTestRPC(t, a, ipc.UI, "settings.update", `{"allow_control":false,"stun":[],"enable_relay":false,"relay_url":"https://relay.example/","pairing_custom_code":" aBc123 "}`)
	if result != (struct{}{}) || fault != nil {
		t.Fatalf("valid patch = %#v, %v; want success", result, fault)
	}
	saved, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if saved.AllowControl || saved.RelayEnabled() || saved.STUN == nil || len(saved.STUN) != 0 ||
		saved.RelayURL != "https://relay.example" || saved.PairingCustomCode != "aBc123" || saved.FPS != before.FPS {
		t.Fatalf("settings patch did not preserve explicit false/empty values or omitted defaults: %+v", saved)
	}
}

func TestSettingsRPCAutoAcceptPatchPreservesDisabledControl(t *testing.T) {
	a := newRPCTestDaemon(t)
	for _, params := range []string{
		`{"allow_control":false}`,
		`{"auto_accept":true}`,
	} {
		result, fault := callTestRPC(t, a, ipc.UI, "settings.update", params)
		if result != (struct{}{}) || fault != nil {
			t.Fatalf("settings.update(%s) = %#v, %v; want success", params, result, fault)
		}
	}

	saved, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if !saved.AutoAccept || saved.AllowControl {
		t.Fatalf("auto-accept patch changed disabled control permission: auto_accept=%t allow_control=%t", saved.AutoAccept, saved.AllowControl)
	}
}

func TestSettingsRPCAccepts4KAndHighFrameRates(t *testing.T) {
	a := newRPCTestDaemon(t)
	for step, params := range []string{
		`{"resolution":"2160p"}`,
		`{"resolution":"1440p","fps":165}`,
		`{"fps":240,"pairing_mode":"both"}`,
	} {
		if result, fault := callTestRPC(t, a, ipc.UI, "settings.update", params); result != (struct{}{}) || fault != nil {
			t.Fatalf("settings.update(%s) = %#v, %v; want success", params, result, fault)
		}
		stored, loadErr := config.Load(a.dir)
		if loadErr != nil {
			t.Fatal(loadErr)
		}
		if step == 0 && stored.Resolution != "2160p" {
			t.Fatalf("first update: resolution = %q, want 2160p", stored.Resolution)
		}
		if step == 1 && (stored.Resolution != "1440p" || stored.FPS != 165) {
			t.Fatalf("second update: resolution = %q fps = %d, want 1440p/165", stored.Resolution, stored.FPS)
		}
	}
	saved, err := config.Load(a.dir)
	if err != nil {
		t.Fatal(err)
	}
	if saved.Resolution != "1440p" || saved.FPS != 240 || saved.PairingMode != "both" {
		t.Fatalf("saved = resolution %q fps %d mode %q; want 1440p/240/both", saved.Resolution, saved.FPS, saved.PairingMode)
	}

	if _, fault := callTestRPC(t, a, ipc.UI, "settings.update", `{"resolution":"4320p"}`); fault == nil {
		t.Fatal("8K resolution was accepted; the encoder caps out at 3840x2160")
	}
}
