package main

import (
	"context"
	"encoding/json"
	"fmt"
	"reflect"
	"testing"
	"time"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/session"
	"nyadesk/net/internal/signal"
)

// This bridge negotiates a real loopback session without an external Worker.
// Only the initial offer/answer candidates are needed on a single machine.
type rpcSignalPipe chan signal.Payload

func (p rpcSignalPipe) Send(ctx context.Context, _ string, data signal.Payload) error {
	if data.Kind != "offer" && data.Kind != "answer" {
		return nil
	}
	var loopback []signal.Candidate
	for _, c := range data.Candidates {
		if addr, err := punch.CandidateAddr(c); err == nil && addr.Addr().IsLoopback() {
			loopback = append(loopback, c)
		}
	}
	data.Candidates = loopback
	select {
	case p <- data:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

type rpcSessionSink struct {
	ready   chan struct{}
	control chan map[string]any
}

func (s *rpcSessionSink) Event(_ string, name string, data any) {
	switch name {
	case "session.permission":
		s.ready <- struct{}{}
	case "session.control":
		s.control <- data.(map[string]any)
	}
}

func (*rpcSessionSink) Broadcast(string, byte, []byte) {}

func awaitRPCSession[T any](t *testing.T, ctx context.Context, ch <-chan T, what string) T {
	t.Helper()
	select {
	case value := <-ch:
		return value
	case <-ctx.Done():
		t.Fatalf("waiting for %s: %v", what, ctx.Err())
		var zero T
		return zero
	}
}

func TestRPCSessionOwnership(t *testing.T) {
	t.Setenv("NYADESK_ALLOW_LOOPBACK_CANDIDATES", "1")
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	newPeer := func() (*daemon, *session.Manager, *rpcSessionSink) {
		a := newRPCTestDaemon(t)
		sockets, transport, err := a.openP2P(0, false)
		if err != nil {
			t.Fatal(err)
		}
		sink := &rpcSessionSink{ready: make(chan struct{}, 1), control: make(chan map[string]any, 4)}
		sm := session.NewOwned(ctx, sockets, transport, a.id, sink, a.log, "")
		a.sessions.Store(sm)
		t.Cleanup(sm.Close)
		return a, sm, sink
	}
	ui, uiSessions, uiSink := newPeer()
	host, hostSessions, hostSink := newPeer()
	uiSignals, hostSignals := make(rpcSignalPipe, 1), make(rpcSignalPipe, 1)
	sid, err := uiSessions.Start(uiSignals, host.id.ID, host.id.Fingerprint, "", "control", "", ui.name, friendlyPlatform(), nil, session.StartOption{})
	if err != nil {
		t.Fatal(err)
	}
	unknownID := "1"
	if sid == unknownID {
		unknownID = "2"
	}

	approval := func(id string) string {
		return fmt.Sprintf(`{"session_id":%q,"allow":{"view":true,"control":true}}`, id)
	}
	sessionParams := func(id string) string { return fmt.Sprintf(`{"session_id":%q}`, id) }
	// Neither frontend can approve or reject an outgoing session. Faults do
	// not disclose whether a supplied ID is unknown or belongs to that side.
	for _, role := range []string{ipc.UI, ipc.Host} {
		for _, id := range []string{sid, unknownID} {
			result, fault := callTestRPC(t, ui, role, "session.accept", approval(id))
			assertRPCFault(t, result, fault, "SIGNAL_REJECTED", "no incoming session awaiting approval")
			result, fault = callTestRPC(t, ui, role, "session.reject", sessionParams(id))
			assertRPCFault(t, result, fault, "SIGNAL_REJECTED", "no incoming session awaiting approval")
		}
	}

	offer := awaitRPCSession(t, ctx, uiSignals, "loopback offer")
	hostSessions.Signal(hostSignals, ui.id.ID, offer, ui.id.Fingerprint, nil, session.Policy{UIOnline: true, AllowControl: true})
	if result, fault := callTestRPC(t, host, ipc.Host, "session.accept", approval(sid)); result != (struct{}{}) || fault != nil {
		t.Fatalf("host could not approve an incoming session: %#v, %v", result, fault)
	}
	answer := awaitRPCSession(t, ctx, hostSignals, "loopback answer")
	uiSessions.Signal(uiSignals, host.id.ID, answer, host.id.Fingerprint, nil, session.Policy{})
	awaitRPCSession(t, ctx, uiSink.ready, "UI connected")
	awaitRPCSession(t, ctx, hostSink.ready, "host connected")

	for _, side := range []struct {
		a                         *daemon
		owner, wrong, controlArgs string
		receiver                  *rpcSessionSink
	}{
		{ui, ipc.UI, ipc.Host, `"action":"clipboard","text":"hello","future":{"format":2}`, hostSink},
		{host, ipc.Host, ipc.UI, `"action":"host_stats","cap_fps":59.5,"future":{"samples":[1,2]}`, uiSink},
	} {
		t.Run(side.owner, func(t *testing.T) {
			for _, id := range []string{sid, unknownID} {
				// Claiming the other role in params cannot override the pipe role.
				params := fmt.Sprintf(`{"session_id":%q,"role":%q}`, id, side.owner)
				result, fault := callTestRPC(t, side.a, side.wrong, "session.close", params)
				assertRPCFault(t, result, fault, "SIGNAL_REJECTED", "session not found")
				params = fmt.Sprintf(`{"session_id":%q,"role":%q,"action":"must-not-be-forwarded"}`, id, side.owner)
				result, fault = callTestRPC(t, side.a, side.wrong, "session.control", params)
				assertRPCFault(t, result, fault, "SIGNAL_REJECTED", "session not connected")
			}

			params := fmt.Sprintf(`{"session_id":%q,%s}`, sid, side.controlArgs)
			if result, fault := callTestRPC(t, side.a, side.owner, "session.control", params); result != (struct{}{}) || fault != nil {
				t.Fatalf("owner could not send control: %#v, %v", result, fault)
			}
			got := awaitRPCSession(t, ctx, side.receiver.control, "control delivery")
			var want map[string]any
			if err := json.Unmarshal([]byte(params), &want); err != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("forwarded control = %#v, want %#v (decode error: %v)", got, want, err)
			}
		})
	}
	if result, fault := callTestRPC(t, host, ipc.Host, "session.close", sessionParams(sid)); result != (struct{}{}) || fault != nil {
		t.Fatalf("host could not close its own session: %#v, %v", result, fault)
	}
}
