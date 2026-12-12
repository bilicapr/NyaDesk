// Command punchtest exercises the hole-punching layer between two hosts without
// the signaling service: each side prints its candidates, the operator moves one
// line of JSON to the other side, and both then probe each other.
//
// It exists to diagnose "hole punching keeps failing" reports on real networks.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"nyadesk/net/internal/punch"
	"nyadesk/net/internal/signal"
)

type handshake struct {
	ID         uint64            `json:"id"`
	Candidates []signal.Candidate `json:"candidates"`
}

func filter(in []signal.Candidate, onlyType, onlyFamily string) []signal.Candidate {
	types := map[string]bool{}
	for _, t := range strings.Split(onlyType, ",") {
		if t = strings.TrimSpace(t); t != "" {
			types[t] = true
		}
	}
	if len(types) == 0 && onlyFamily == "" {
		return in
	}
	out := make([]signal.Candidate, 0, len(in))
	for _, c := range in {
		if len(types) > 0 && !types[c.Type] {
			continue
		}
		if onlyFamily != "" && c.Family != onlyFamily {
			continue
		}
		out = append(out, c)
	}
	return out
}

func main() {
	id := flag.Uint64("id", 4242, "shared session number; both sides must use the same value")
	stun := flag.String("stun", "stun.cloudflare.com:3478,stun.l.google.com:19302,stun.miwifi.com:3478", "comma separated STUN servers")
	probeFor := flag.Duration("probe", 8*time.Second, "how long to probe the peer")
	delay := flag.Duration("delay", 0, "wait this long before probing (emulates a slow signaling channel)")
	preferPhysical := flag.Bool("prefer-physical", false, "bind the UDP sockets to the physical interface")
	onlyType := flag.String("only-type", "", "advertise and probe only these candidate types (comma: srflx,host)")
	onlyFamily := flag.String("only-family", "", "advertise and probe only this family (ipv4 or ipv6)")
	spray := flag.Bool("spray", true, "after a failed probe, pre-authorise a peer port window and retry")
	peerFile := flag.String("peer-file", "", "read the peer handshake from this file instead of stdin; the file may appear after startup")
	waitFor := flag.Duration("wait", 30*time.Second, "how long to wait for -peer-file to appear")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	socks, err := punch.OpenWithOptions(0, punch.OpenOptions{PreferPhysicalUDP: *preferPhysical})
	if err != nil {
		fmt.Fprintf(os.Stderr, "open sockets: %v\n", err)
		os.Exit(1)
	}
	defer socks.Close()

	servers := []string{}
	for _, s := range strings.Split(*stun, ",") {
		if s = strings.TrimSpace(s); s != "" {
			servers = append(servers, s)
		}
	}
	socks.WarmSTUN(ctx, servers)

	gstart := time.Now()
	cands := filter(socks.Gather(ctx, servers), *onlyType, *onlyFamily)
	fmt.Fprintf(os.Stderr, "gather: %d candidates in %s\n", len(cands), time.Since(gstart).Round(time.Millisecond))
	for _, c := range cands {
		fmt.Fprintf(os.Stderr, "  %-6s %-8s %s\n", c.Type, c.Family, c.Addr)
	}

	// Line 1 on stdout is the payload the operator hands to the other side.
	enc := json.NewEncoder(os.Stdout)
	if err := enc.Encode(handshake{ID: *id, Candidates: cands}); err != nil {
		fmt.Fprintf(os.Stderr, "encode: %v\n", err)
		os.Exit(1)
	}
	os.Stdout.Close()

	// Line 1 on stdin is the peer's payload. With -peer-file the payload is
	// copied over out of band and may land after this process has started.
	var peer handshake
	var peerData []byte
	if *peerFile != "" {
		deadline := time.Now().Add(*waitFor)
		for {
			data, err := os.ReadFile(*peerFile)
			if err == nil && len(bytes.TrimSpace(data)) > 0 {
				peerData = data
				break
			}
			if time.Now().After(deadline) {
				fmt.Fprintf(os.Stderr, "peer handshake file %q did not appear within %s\n", *peerFile, *waitFor)
				os.Exit(2)
			}
			time.Sleep(200 * time.Millisecond)
		}
		fmt.Fprintf(os.Stderr, "peer handshake from %s\n", *peerFile)
	} else {
		scanner := bufio.NewScanner(os.Stdin)
		scanner.Buffer(make([]byte, 64*1024), 1<<20)
		if !scanner.Scan() {
			fmt.Fprintln(os.Stderr, "no peer handshake on stdin")
			os.Exit(2)
		}
		peerData = append([]byte(nil), scanner.Bytes()...)
	}
	if err := json.Unmarshal(peerData, &peer); err != nil {
		fmt.Fprintf(os.Stderr, "decode peer handshake: %v\n", err)
		os.Exit(2)
	}
	if peer.ID != *id {
		fmt.Fprintf(os.Stderr, "id mismatch: local %d peer %d\n", *id, peer.ID)
		os.Exit(2)
	}
	fmt.Fprintf(os.Stderr, "peer: %d candidates\n", len(peer.Candidates))
	for _, c := range peer.Candidates {
		fmt.Fprintf(os.Stderr, "  %-6s %-8s %s\n", c.Type, c.Family, c.Addr)
	}

	if *delay > 0 {
		fmt.Fprintf(os.Stderr, "delaying probe by %s\n", *delay)
		time.Sleep(*delay)
	}

	pctx, pcancel := context.WithTimeout(ctx, *probeFor)
	start := time.Now()
	endpoints, err := socks.Probe(pctx, *id, peer.Candidates, nil)
	elapsed := time.Since(start).Round(time.Millisecond)
	pcancel()
	if err != nil {
		fmt.Fprintf(os.Stderr, "PROBE FAILED after %s: %v\n", elapsed, err)
		if !*spray {
			os.Exit(3)
		}
		// Same ladder the daemon uses: pre-authorise a port window on our own
		// NAT, then probe again.
		sstart := time.Now()
		result := socks.Spray(ctx, *id, peer.Candidates, punch.SprayOptions{})
		fmt.Fprintf(os.Stderr, "spray: requests=%d windows=%d packets=%d failed=%d skipped=%q in %s\n",
			result.Requests, result.Windows, result.Packets, result.Failed, result.Skipped,
			time.Since(sstart).Round(time.Millisecond))
		if result.Packets == 0 {
			os.Exit(3)
		}
		retry, rcancel := context.WithTimeout(ctx, *probeFor)
		defer rcancel()
		start = time.Now()
		endpoints, err = socks.Probe(retry, *id, peer.Candidates, nil)
		elapsed = time.Since(start).Round(time.Millisecond)
		if err != nil {
			fmt.Fprintf(os.Stderr, "PROBE FAILED after spray in %s: %v\n", elapsed, err)
			os.Exit(3)
		}
		fmt.Fprintf(os.Stderr, "PROBE OK after spray in %s\n", elapsed)
	}
	fmt.Fprintf(os.Stderr, "PROBE OK after %s\n", elapsed)
	for _, ep := range endpoints {
		fmt.Fprintf(os.Stderr, "  endpoint %s\n", ep)
	}
}
