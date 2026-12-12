// net-cli drives the daemon through its real IPC endpoints.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"time"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/stun"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: net-cli selftest | stun [--server host:port] | ipc [--profile name] | pairing-create [--profile name] | connect --profile name --device id [--pairing-code code]")
	}
	start := time.Now()
	switch args[0] {
	case "selftest":
		if len(args) != 1 {
			return errors.New("usage: net-cli selftest")
		}
		if err := selftest(); err != nil {
			return fmt.Errorf("FAIL selftest (%s): %w", time.Since(start).Round(time.Millisecond), err)
		}
		fmt.Printf("PASS selftest (%s)\n", time.Since(start).Round(time.Millisecond))
	case "stun":
		flags := flag.NewFlagSet("stun", flag.ContinueOnError)
		server := flags.String("server", "stun.cloudflare.com:3478", "STUN endpoint")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		if flags.NArg() != 0 {
			return errors.New("unexpected STUN positional arguments")
		}
		socket, err := punch.Listen("ipv4", 0)
		if err != nil {
			return err
		}
		defer socket.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		addr, err := stun.Query(ctx, socket, "ip4", *server)
		if err != nil {
			return fmt.Errorf("FAIL STUN %s: %w", *server, err)
		}
		fmt.Printf("PASS STUN %s IPv4 mapped=%s (%s)\n", *server, addr, time.Since(start).Round(time.Millisecond))
	case "ipc":
		flags := flag.NewFlagSet("ipc", flag.ContinueOnError)
		profile := flags.String("profile", "default", "daemon profile")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		if flags.NArg() != 0 {
			return errors.New("unexpected IPC positional arguments")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		client, err := openIPC(ctx, *profile, ipc.UI, false)
		if err != nil {
			return err
		}
		defer client.Close()
		var info any
		if err := client.rpc("device.info", struct{}{}, &info); err != nil {
			return err
		}
		fmt.Printf("PASS IPC profile=%s %+v\n", *profile, info)
	case "pairing-create":
		flags := flag.NewFlagSet("pairing-create", flag.ContinueOnError)
		profile := flags.String("profile", "default", "daemon profile")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		if flags.NArg() != 0 {
			return errors.New("unexpected pairing-create positional arguments")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		client, err := openIPC(ctx, *profile, ipc.Host, false)
		if err != nil {
			return err
		}
		defer client.Close()
		var pair struct {
			Code string `json:"code"`
		}
		if err := client.rpc("pairing.create", struct{}{}, &pair); err != nil {
			return err
		}
		fmt.Println(pair.Code)
	case "connect":
		return runConnect(args[1:], start)
	default:
		return fmt.Errorf("unknown command %q", args[0])
	}
	return nil
}
