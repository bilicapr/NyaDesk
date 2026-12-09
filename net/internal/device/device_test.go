package device

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestDeviceIdentityVector(t *testing.T) {
	// RFC 8032 test vector public key.
	pub, err := hex.DecodeString("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
	if err != nil {
		t.Fatal(err)
	}
	if got := ID(pub); got != "69Z55RX3C" || !ValidID(got) {
		t.Fatalf("device ID = %q", got)
	}
	if got := Fingerprint(pub); got != "21fe31dfa154a261626bf854046fd2271b7bed4b6abe45aa58877ef47f9721b9" {
		t.Fatalf("public key fingerprint = %q", got)
	}
	if got := CertFingerprint(pub); got != "06e3fd8fda29bb60ab59557de61edb0aecdb231134be30e75b455f8e1b792fa9" {
		t.Fatalf("SPKI fingerprint = %q", got)
	}
	for _, bad := range []string{"69Z55RX30", "69Z55RX31", "69Z55RX3I", "69Z55RX3O", "69z55rx3c", "69Z55RX3CL"} {
		if ValidID(bad) {
			t.Errorf("accepted invalid ID %q", bad)
		}
	}
}

func TestIdentityPersistsAndScopesToken(t *testing.T) {
	dir := t.TempDir()
	first, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := first.SaveToken("https://worker.invalid", "mock-token"); err != nil {
		t.Fatal(err)
	}
	next, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if first.ID != next.ID || first.Fingerprint != next.Fingerprint {
		t.Fatal("identity changed after reloading")
	}
	if next.Token("https://worker.invalid") != "mock-token" || next.Token("https://another.invalid") != "" {
		t.Fatal("token not restored or scoped incorrectly")
	}
}

func TestLoadCreatesPrivateIdentity(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "identity")
	if _, err := Load(dir); err != nil {
		t.Fatal(err)
	}
	assertOnlyIdentityFile(t, dir)

	// On Windows, the file inherits the directory's ACL.
	if runtime.GOOS == "windows" {
		return
	}
	for path, want := range map[string]os.FileMode{
		dir:                               0700,
		filepath.Join(dir, "device.json"): 0600,
	} {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		if got := info.Mode().Perm(); got != want {
			t.Errorf("%s permissions = %04o, want %04o", path, got, want)
		}
	}
}

func TestPublishIdentityKeepsWinner(t *testing.T) {
	dir := t.TempDir()
	winner, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	published, err := publishIdentityIfAbsent(filepath.Join(dir, "device.json"), state{
		Seed: bytes.Repeat([]byte{0x42}, ed25519.SeedSize),
	})
	if err != nil || published {
		t.Fatalf("publish over existing identity = %v, %v", published, err)
	}
	assertOnlyIdentityFile(t, dir)
	loaded, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if loaded.Fingerprint != winner.Fingerprint {
		t.Fatal("publication collision changed the existing identity")
	}
}

func TestLoadPreservesExistingIdentityFiles(t *testing.T) {
	for _, tc := range []struct {
		name    string
		content string
		wantID  string
	}{
		{
			name: "legacy seed and token",
			content: `{
  "seed_b64": "nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A=",
  "device_token": "old-token",
  "token_server": "https://worker.invalid"
}`,
			wantID: "69Z55RX3C",
		},
		{name: "malformed JSON", content: "{"},
		{name: "short seed", content: `{"seed_b64":"AQ=="}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "device.json")
			if err := os.WriteFile(path, []byte(tc.content), 0600); err != nil {
				t.Fatal(err)
			}
			identity, err := Load(dir)
			if tc.wantID == "" {
				if err == nil || identity != nil {
					t.Fatal("Load accepted an invalid identity file")
				}
			} else {
				if err != nil {
					t.Fatal(err)
				}
				if identity.ID != tc.wantID || identity.Token("https://worker.invalid") != "old-token" {
					t.Fatal("Load did not restore the existing ID and token")
				}
			}
			contents, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if string(contents) != tc.content {
				t.Fatal("Load rewrote the existing identity file")
			}
			assertOnlyIdentityFile(t, dir)
		})
	}
}

func TestLoadRejectsBlockedStoragePath(t *testing.T) {
	file := filepath.Join(t.TempDir(), "regular-file")
	if err := os.WriteFile(file, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if identity, err := Load(filepath.Join(file, "profile")); err == nil || identity != nil {
		t.Fatal("Load accepted a storage path below a regular file")
	}
}

func assertOnlyIdentityFile(t *testing.T, dir string) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || entries[0].Name() != "device.json" || !entries[0].Type().IsRegular() {
		t.Fatalf("expected only a regular device.json in the identity directory, found %v", entries)
	}
}

const identityProcessDirEnv = "NYADESK_TEST_LOAD_IDENTITY_DIR"

func TestLoadIdentityProcess(t *testing.T) {
	dir := os.Getenv(identityProcessDirEnv)
	if dir == "" {
		return
	}
	fmt.Println("ready")
	if _, err := io.Copy(io.Discard, os.Stdin); err != nil {
		t.Fatal(err)
	}
	identity, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Println(identity.ID)
}

func TestConcurrentProcessLoadsUseOnePersistedIdentity(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "identity")
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	gate, release, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer gate.Close()
	defer release.Close()

	type loader struct {
		cmd    *exec.Cmd
		output *bufio.Reader
	}
	start := func(stdin *os.File) loader {
		t.Helper()
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestLoadIdentityProcess$")
		cmd.Env = append(cmd.Environ(), identityProcessDirEnv+"="+dir)
		if stdin != nil {
			cmd.Stdin = stdin
		}
		cmd.Stderr = os.Stderr
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if cmd.ProcessState == nil {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
			}
		})
		return loader{cmd: cmd, output: bufio.NewReader(stdout)}
	}
	awaitReady := func(child loader) {
		t.Helper()
		line, err := child.output.ReadString('\n')
		if err != nil || line != "ready\n" {
			t.Fatalf("identity loader did not reach the barrier: %q, %v", line, err)
		}
	}
	readID := func(child loader) string {
		t.Helper()
		output, err := io.ReadAll(child.output)
		if err != nil {
			t.Fatal(err)
		}
		if err := child.cmd.Wait(); err != nil {
			t.Fatalf("identity loader: %v\n%s", err, output)
		}
		id, _, _ := strings.Cut(string(output), "\n")
		if !ValidID(id) {
			t.Fatalf("identity loader returned invalid ID in %q", output)
		}
		return id
	}

	first, second := start(gate), start(gate)
	awaitReady(first)
	awaitReady(second)
	if _, err := os.Stat(filepath.Join(dir, "device.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("device.json should be absent before opening the barrier: %v", err)
	}
	// Both children start loading when their shared pipe reaches EOF.
	if err := release.Close(); err != nil {
		t.Fatal(err)
	}
	want := readID(first)
	if got := readID(second); got != want {
		t.Fatalf("second process ID = %q, first process ID = %q", got, want)
	}

	restarted := start(nil)
	awaitReady(restarted)
	if got := readID(restarted); got != want {
		t.Fatalf("restarted process ID = %q, want %q", got, want)
	}
	assertOnlyIdentityFile(t, dir)
}
