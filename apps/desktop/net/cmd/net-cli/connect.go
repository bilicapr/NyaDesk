package main

import (
	"context"
	"encoding/binary"
	"flag"
	"fmt"
	"net"
	"time"

	"nyadesk/net/internal/ipc"
)

// runConnect drives a real UI session against a running daemon and verifies
// that video frames arrive on the media connection.
func runConnect(args []string, start time.Time) error {
	flags := flag.NewFlagSet("connect", flag.ContinueOnError)
	profile := flags.String("profile", "default", "daemon profile")
	device := flags.String("device", "", "target device id")
	mode := flags.String("mode", "control", "view or control")
	pairingCode := flags.String("pairing-code", "", "pairing code for unattended/auto-accept host (6 ASCII letters or digits, case-sensitive)")
	wait := flags.Duration("wait", 20*time.Second, "total timeout")
	inputTest := flags.Bool("input-test", false, "send a harmless key probe after connecting")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return fmt.Errorf("unexpected connect positional arguments")
	}
	if *device == "" {
		return fmt.Errorf("--device is required")
	}
	if *mode != "view" && *mode != "control" {
		return fmt.Errorf("--mode must be view or control")
	}

	ctx, cancel := context.WithTimeout(context.Background(), *wait)
	defer cancel()

	control, err := openIPC(ctx, *profile, ipc.UI, false)
	if err != nil {
		return fmt.Errorf("open control IPC: %w", err)
	}
	defer control.Close()

	media, err := openIPC(ctx, *profile, ipc.UI, true)
	if err != nil {
		return fmt.Errorf("open media IPC: %w", err)
	}
	defer media.Close()

	var result struct {
		SessionID string `json:"session_id"`
	}
	params := map[string]any{
		"device_id": *device,
		"mode":      *mode,
	}
	if *pairingCode != "" {
		params["pairing_code"] = *pairingCode
	}
	if err := control.rpc("session.connect", params, &result); err != nil {
		return fmt.Errorf("session.connect: %w", err)
	}
	if result.SessionID == "" {
		return fmt.Errorf("session.connect returned no session id")
	}
	if err := control.state(result.SessionID, "connected"); err != nil {
		return fmt.Errorf("waiting for connection: %w", err)
	}
	fmt.Printf("session %s connected\n", result.SessionID)

	if *inputTest {
		// Let the host finish authorizing before the probe arrives.
		time.Sleep(500 * time.Millisecond)
		for _, down := range []bool{true, false} {
			payload := fmt.Sprintf(
				`{"session_id":%q,"event":{"kind":"key","code":4,"down":%t}}`,
				result.SessionID, down)
			if err := control.write(ipc.Input, []byte(payload)); err != nil {
				return fmt.Errorf("send input event: %w", err)
			}
			time.Sleep(100 * time.Millisecond)
		}
		fmt.Printf("sent input probe key=A session=%s\n", result.SessionID)
	}

	frames, bytes := 0, 0
	var firstW, firstH uint16
	first := true
	deadline := time.Now().Add(*wait)
	for time.Now().Before(deadline) {
		_ = media.SetReadDeadline(time.Now().Add(2 * time.Second))
		kind, data, err := ipc.ReadFrame(media)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				continue
			}
			if first {
				return fmt.Errorf("read video frame: %w", err)
			}
			break
		}
		if kind != ipc.Video {
			continue
		}
		frames++
		bytes += len(data)
		if first && len(data) >= ipc.VideoHeader {
			firstW = binary.LittleEndian.Uint16(data[18:20])
			firstH = binary.LittleEndian.Uint16(data[20:22])
			first = false
		}
		if frames >= 90 {
			break
		}
	}
	if frames == 0 {
		return fmt.Errorf("session connected but no video frames arrived")
	}
	fmt.Printf("PASS e2e session=%s frames=%d bytes=%d first=%dx%d (%s)\n",
		result.SessionID, frames, bytes, firstW, firstH, time.Since(start).Round(time.Millisecond))
	return nil
}
