package device

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base32"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"nyadesk/net/internal/config"
)

const Alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

var encoding = base32.NewEncoding(Alphabet).WithPadding(base32.NoPadding)

type state struct {
	Seed   []byte `json:"seed_b64"`
	Token  string `json:"device_token,omitempty"`
	Server string `json:"token_server,omitempty"`
}

type Identity struct {
	ID          string
	Fingerprint string
	Public      ed25519.PublicKey
	Private     ed25519.PrivateKey

	path  string
	mu    sync.Mutex
	state state
}

func ID(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return encoding.EncodeToString(sum[:])[:9]
}

func ValidID(id string) bool {
	return len(id) == 9 && strings.IndexFunc(id, func(c rune) bool { return !strings.ContainsRune(Alphabet, c) }) == -1
}

func Fingerprint(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return hex.EncodeToString(sum[:])
}

func CertFingerprint(pub ed25519.PublicKey) string {
	spki, _ := x509.MarshalPKIXPublicKey(pub)
	sum := sha256.Sum256(spki)
	return hex.EncodeToString(sum[:])
}

func ValidFingerprint(fp string) bool {
	_, err := hex.DecodeString(fp)
	return len(fp) == 64 && strings.ToLower(fp) == fp && err == nil
}

func Load(dir string) (*Identity, error) {
	d := &Identity{path: filepath.Join(dir, "device.json")}
	var err error
	d.state, err = loadOrCreate(d.path)
	if err != nil {
		return nil, err
	}
	if len(d.state.Seed) != ed25519.SeedSize {
		return nil, errors.New("invalid device.json Ed25519 seed size")
	}
	d.Private = ed25519.NewKeyFromSeed(d.state.Seed)
	d.Public = d.Private.Public().(ed25519.PublicKey)
	d.ID, d.Fingerprint = ID(d.Public), Fingerprint(d.Public)
	return d, nil
}

func loadOrCreate(path string) (state, error) {
	current, err := readState(path)
	if err == nil {
		return current, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return state{}, err
	}

	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return state{}, fmt.Errorf("create device identity directory: %w", err)
	}

	// Another process may have created the identity while this process made
	// the directory. Prefer that persisted identity before generating a seed.
	current, err = readState(path)
	if err == nil {
		return current, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return state{}, err
	}

	candidate := state{Seed: make([]byte, ed25519.SeedSize)}
	if _, err := rand.Read(candidate.Seed); err != nil {
		return state{}, fmt.Errorf("generate device identity: %w", err)
	}
	published, err := publishIdentityIfAbsent(path, candidate)
	if err != nil {
		return state{}, err
	}
	if published {
		return candidate, nil
	}

	// A competing process published first. The file is complete because the
	// hard link is created only after the candidate has been synced and closed.
	current, err = readState(path)
	if err != nil {
		return state{}, fmt.Errorf("read concurrently published device identity: %w", err)
	}
	return current, nil
}

func readState(path string) (state, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return state{}, err
	}
	var current state
	if err := json.Unmarshal(b, &current); err != nil {
		return state{}, err
	}
	return current, nil
}

// publishIdentityIfAbsent stages a complete identity beside its destination,
// then uses an atomic no-replace hard link as the cross-process winner check.
// This works on local NTFS, APFS and common Linux filesystems without relying
// on platform-specific advisory locks.
func publishIdentityIfAbsent(path string, candidate state) (bool, error) {
	dir := filepath.Dir(path)
	temp, err := os.CreateTemp(dir, ".device-*.tmp")
	if err != nil {
		return false, fmt.Errorf("stage device identity: %w", err)
	}
	tempPath := temp.Name()
	defer os.Remove(tempPath)

	data, err := json.MarshalIndent(candidate, "", "  ")
	if err == nil {
		data = append(data, '\n')
		_, err = temp.Write(data)
	}
	if err == nil {
		err = temp.Sync()
	}
	closeErr := temp.Close()
	if err != nil {
		return false, fmt.Errorf("write staged device identity: %w", err)
	}
	if closeErr != nil {
		return false, fmt.Errorf("close staged device identity: %w", closeErr)
	}

	if err := os.Link(tempPath, path); err != nil {
		if errors.Is(err, os.ErrExist) {
			return false, nil
		}
		// Android 10+ rejects hard links inside the app-private directory with
		// EACCES even though ordinary renames succeed. Fall back to a
		// no-replace check plus rename; the identity directory has a single
		// writer per app process, so the check-then-rename window is safe.
		if _, statErr := os.Stat(path); statErr == nil {
			return false, nil
		} else if !errors.Is(statErr, os.ErrNotExist) {
			return false, fmt.Errorf("publish device identity: %w", err)
		}
		if renameErr := os.Rename(tempPath, path); renameErr != nil {
			return false, fmt.Errorf("publish device identity: %w", renameErr)
		}
		return true, nil
	}
	return true, nil
}

func (d *Identity) Token(server string) string {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.state.Server == server {
		return d.state.Token
	}
	return ""
}

func (d *Identity) SaveToken(server, token string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	next := d.state
	next.Server, next.Token = server, token
	if err := config.WriteJSON(d.path, next); err != nil {
		return err
	}
	d.state = next
	return nil
}
