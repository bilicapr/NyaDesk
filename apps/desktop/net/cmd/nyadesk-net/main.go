// nyadesk-net serves local IPC and connects explicitly approved peers over QUIC.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	osSignal "os/signal"
	"strings"
	"syscall"

	"nyadesk/net/internal/config"
	"nyadesk/net/internal/device"
	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/session"
)

const version = "0.2.69"

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "nyadesk-net:", err)
		os.Exit(1)
	}
}

func run() error {
	profile := flag.String("profile", "default", "local IPC profile")
	server := flag.String("server", "", "override the configured Worker URL")
	dir := flag.String("data-dir", "", "override the profile data directory")
	port := flag.Int("listen-port", 0, "UDP port (zero chooses ephemeral ports)")
	noSignal := flag.Bool("no-signal", false, "disable Worker registration and signaling")
	logLevel := flag.String("log-level", "info", "debug, info, warn, or error")
	flag.Parse()
	if flag.NArg() != 0 {
		return errors.New("unexpected positional arguments")
	}
	if !config.ValidProfile(*profile) {
		return errors.New("invalid --profile")
	}
	if *port < 0 || *port > 65535 {
		return errors.New("invalid --listen-port")
	}
	var level slog.Level
	if err := level.UnmarshalText([]byte(*logLevel)); err != nil {
		return err
	}
	log := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: level}))
	slog.SetDefault(log)
	signalCtx, stop := osSignal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithCancel(signalCtx)
	defer cancel()
	if *dir == "" {
		var err error
		*dir, err = config.DefaultDataDir(*profile)
		if err != nil {
			return err
		}
	}
	cfg, err := config.Load(*dir)
	if err != nil {
		return fmt.Errorf("load settings: %w", err)
	}
	if *server != "" {
		cfg.ServerURL = *server
	}
	cfg.ServerURL = strings.TrimRight(cfg.ServerURL, "/")
	if err := cfg.Validate(); err != nil {
		return err
	}
	log.Info("nyadesk-net starting",
		"version", version,
		"profile", *profile,
		"data_dir", *dir,
		"listen_port", *port,
		"server", cfg.ServerURL,
		"signaling", !*noSignal,
		"prefer_physical_udp", cfg.PreferPhysicalUDP,
		"log_level", *logLevel,
		"pid", os.Getpid(),
	)
	name, err := os.Hostname()
	if name == "" || err != nil {
		name = "NyaDesk"
	}
	id, err := device.Load(*dir)
	if err != nil {
		return fmt.Errorf("load device identity: %w", err)
	}
	app, err := newDaemon(ctx, *dir, name, cfg, id, log, !*noSignal)
	if err != nil {
		return err
	}
	app.cancel = cancel
	// Dial the signaling server immediately in parallel with local UDP/QUIC/IPC init.
	go app.signaling()
	go app.pairingLoop()
	defer func() {
		stop()
		<-app.signalDone
	}()
	app.p2pPort = *port
	sockets, transport, err := app.openP2P(*port, cfg.PreferPhysicalUDP)
	if err != nil {
		return err
	}
	sockets.WarmSTUN(ctx, cfg.STUN)
	sm := session.NewOwned(ctx, sockets, transport, id, app, log, os.Getenv("NYADESK_SESSION_PASSWORD"))
	sm.SetLocalPlatform(friendlyPlatform())
	app.sessions.Store(sm)
	defer sm.Close()
	go app.watchNetwork()
	endpoint, err := ipc.Start(ctx, *profile, app)
	if err != nil {
		return fmt.Errorf("start local IPC: %w", err)
	}
	app.endpoint.Store(endpoint)
	defer endpoint.Close()
	log.Info("ipc ready", "profile", *profile, "device_id", id.ID, "udp4", sockets.IPv4 != nil, "udp6", sockets.IPv6 != nil)
	<-ctx.Done()
	return nil
}
