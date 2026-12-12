package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"time"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/quicx"
	"nyadesk/net/internal/signal"
)

func selftest() error {
	unix := runtime.GOOS == "linux" || runtime.GOOS == "darwin"
	parent := ""
	if unix {
		parent = "/tmp" // Keep Unix socket names short even on macOS.
	}
	root, err := os.MkdirTemp(parent, "nyadesk-net-selftest-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(root)
	built, cancelBuild := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancelBuild()
	binaryPath := filepath.Join(root, "nyadesk-net")
	if runtime.GOOS == "windows" {
		binaryPath += ".exe"
	}
	goExe := filepath.Join(runtime.GOROOT(), "bin", "go")
	if runtime.GOOS == "windows" {
		goExe += ".exe"
	}
	out, err := exec.CommandContext(built, goExe, "build", "-o", binaryPath, "./cmd/nyadesk-net").CombinedOutput()
	if err != nil {
		return fmt.Errorf("build daemon: %w\n%s", err, out)
	}

	mock := httptest.NewServer(newMockSignal())
	defer mock.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	started := time.Now()
	suffix := "-" + strconv.Itoa(os.Getpid())
	profiles := []string{"a" + suffix, "b" + suffix}
	if unix {
		previous, existed := os.LookupEnv("XDG_RUNTIME_DIR")
		if err := os.Setenv("XDG_RUNTIME_DIR", root); err != nil {
			return err
		}
		defer func() {
			if existed {
				_ = os.Setenv("XDG_RUNTIME_DIR", previous)
			} else {
				_ = os.Unsetenv("XDG_RUNTIME_DIR")
			}
		}()
	}
	for _, profile := range profiles {
		dataDir := filepath.Join(root, profile)
		if err := (config.Settings{
			ServerURL:    mock.URL,
			STUN:         []string{},
			AllowControl: true,
			FPS:          60,
			BitrateKbps:  8000,
			Resolution:   "auto",
			Codec:        "h264",
		}).Save(dataDir); err != nil {
			return err
		}
		cmd := exec.CommandContext(ctx, binaryPath, "--profile", profile, "--data-dir", dataDir)
		// The selftest attaches from this CLI binary, which is neither the UI nor
		// the host; opt the freshly built daemon out of image-path verification.
		cmd.Env = append(os.Environ(), "NYADESK_SESSION_PASSWORD=local-selftest",
			"NYADESK_ALLOW_LOOPBACK_CANDIDATES=1", "NYADESK_IPC_ALLOW_UNVERIFIED_PEERS=1")
		logPath := filepath.Join(root, profile+".log")
		log, err := os.Create(logPath)
		if err != nil {
			return err
		}
		cmd.Stdout, cmd.Stderr = log, log
		err = cmd.Start()
		log.Close()
		if err != nil {
			return err
		}
		defer func() {
			cmd.Process.Kill()
			_ = cmd.Wait()
			if b, err := os.ReadFile(logPath); err == nil && len(b) != 0 {
				fmt.Printf("[%s]\n%s", profile, b)
			}
		}()
	}

	ui, uiID, err := waitIPC(ctx, profiles[0], ipc.UI)
	if err != nil {
		return err
	}
	defer ui.Close()
	host, hostID, err := waitIPC(ctx, profiles[1], ipc.Host)
	if err != nil {
		return err
	}
	defer host.Close()
	var hostUI *ipcClient
	if unix {
		hostUI, _, err = waitIPC(ctx, profiles[1], ipc.UI)
		if err != nil {
			return err
		}
		defer hostUI.Close()
	}
	if uiID == hostID {
		return errors.New("instances share an identity")
	}
	fmt.Printf("registered two devices over HTTP and WebSocket (%s)\n", time.Since(started).Round(time.Millisecond))
	uMedia, err := openIPC(ctx, profiles[0], ipc.UI, true)
	if err != nil {
		return err
	}
	defer uMedia.Close()
	hMedia, err := openIPC(ctx, profiles[1], ipc.Host, true)
	if err != nil {
		return err
	}
	defer hMedia.Close()
	var pair signal.Pairing
	if err := host.rpc("pairing.create", struct{}{}, &pair); err != nil {
		return err
	}
	var peer signal.Peer
	if err := ui.rpc("pairing.join", map[string]string{"code": pair.Code}, &peer); err != nil {
		return err
	}
	if peer.DeviceID != hostID || len(peer.Fingerprint) != 64 {
		return errors.New("pairing returned a different identity")
	}
	var connect struct {
		ID string `json:"session_id"`
	}
	if err := ui.rpc("session.connect", map[string]string{"device_id": hostID, "mode": "control", "password": "local-selftest", "pairing_code": pair.Code}, &connect); err != nil {
		return err
	}
	id := connect.ID
	incoming, err := host.match(func(e envelope) (bool, error) { return e.Event == "session.incoming", nil })
	if err != nil {
		return fmt.Errorf("waiting for incoming offer: %w", err)
	}
	var offered struct {
		ID   string `json:"session_id"`
		From string `json:"from_device_id"`
	}
	if json.Unmarshal(incoming.Data, &offered) != nil || offered.ID != id || offered.From != uiID {
		return errors.New("unexpected incoming offer")
	}
	approval := map[string]any{"session_id": id, "allow": quicx.Permission{View: true, Control: true}}
	if hostUI != nil {
		if err := hostUI.rpc("session.accept", approval, nil); err != nil {
			return fmt.Errorf("approving local desktop access: %w", err)
		}
		if _, err := host.match(func(e envelope) (bool, error) {
			return e.Event == "session.approved", nil
		}); err != nil {
			return fmt.Errorf("waiting for local desktop approval: %w", err)
		}
	}
	// This test process represents a host that already has desktop permission.
	if err := host.rpc("session.accept", approval, nil); err != nil {
		return err
	}
	if err := ui.state(id, "connected"); err != nil {
		return err
	}
	if err := host.state(id, "connected"); err != nil {
		return err
	}
	fmt.Printf("pairing, local approval, UDP probes, QUIC and auth complete (%s)\n", time.Since(started).Round(time.Millisecond))

	number, err := strconv.ParseUint(id, 10, 64)
	if err != nil {
		return err
	}
	video := make([]byte, ipc.VideoHeader, ipc.VideoHeader+6)
	binary.LittleEndian.PutUint64(video, number)
	video = append(video, 0, 0, 0, 1, 0x65, 0x80)
	if err := hMedia.write(ipc.Video, video); err != nil {
		return err
	}
	display, err := uMedia.read()
	if err != nil {
		return fmt.Errorf("waiting for video: %w", err)
	}
	if display.kind != ipc.Video || !bytes.Equal(display.raw, video) {
		return errors.New("video payload changed")
	}
	input := []byte(fmt.Sprintf(`{"session_id":%q,"event":{"kind":"key","code":4,"down":true}}`, id))
	if err := ui.write(ipc.Input, input); err != nil {
		return err
	}
	if err := expectKey(host, id, true); err != nil {
		return fmt.Errorf("input forwarding: %w", err)
	}
	if err := waitStats(ui, id); err != nil {
		return err
	}
	if err := ui.rpc("session.close", map[string]string{"session_id": id}, nil); err != nil {
		return err
	}
	if err := ui.state(id, "closed"); err != nil {
		return err
	}
	if err := expectKey(host, id, false); err != nil {
		return fmt.Errorf("release after close: %w", err)
	}
	if err := host.state(id, "closed"); err != nil {
		return err
	}
	fmt.Printf("control pong, video, input and key-up on close verified (%s)\n", time.Since(started).Round(time.Millisecond))
	return nil
}

func waitIPC(ctx context.Context, profile, role string) (*ipcClient, string, error) {
	var last error
	for ctx.Err() == nil {
		dialCtx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
		// Keep the parent's longer deadline for all subsequent RPCs.
		client, err := openIPC(dialCtx, profile, role, false)
		cancel()
		if err == nil {
			client.ctx = ctx
			var info struct {
				ID     string `json:"device_id"`
				Online bool   `json:"server_connected"`
			}
			err = client.rpc("device.info", struct{}{}, &info)
			if err == nil && info.Online && info.ID != "" {
				return client, info.ID, nil
			}
			if err == nil {
				err = errors.New("signaling is not yet connected")
			}
			client.Close()
		}
		last = err
		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
		case <-timer.C:
		}
	}
	return nil, "", fmt.Errorf("profile %s did not become ready: %w", profile, last)
}

func expectKey(dst *ipcClient, id string, down bool) error {
	_, err := dst.match(func(e envelope) (bool, error) {
		if e.kind != ipc.Input {
			return false, nil
		}
		var msg struct {
			SessionID string `json:"session_id"`
			Event     struct {
				Kind string `json:"kind"`
				Code int    `json:"code"`
				Down *bool  `json:"down"`
			} `json:"event"`
		}
		if err := json.Unmarshal(e.raw, &msg); err != nil {
			return false, err
		}
		return msg.SessionID == id && msg.Event.Kind == "key" && msg.Event.Code == 4 && msg.Event.Down != nil && *msg.Event.Down == down, nil
	})
	return err
}

func waitStats(ui *ipcClient, id string) error {
	_, err := ui.match(func(e envelope) (bool, error) {
		if e.Event != "session.stats" {
			return false, nil
		}
		var stats struct {
			SessionID string  `json:"session_id"`
			RTTMs     float64 `json:"rtt_ms"`
		}
		if err := json.Unmarshal(e.Data, &stats); err != nil {
			return false, err
		}
		return stats.SessionID == id, nil
	})
	if err != nil {
		return fmt.Errorf("QUIC stream 0 ping/pong stats: %w", err)
	}
	return nil
}
