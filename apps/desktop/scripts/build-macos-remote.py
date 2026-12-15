#!/usr/bin/env python3
"""Build the macOS bundle on a remote Mac and bring the artifacts back.

The macOS package needs ScreenCaptureKit and CocoaPods, so it is built on a Mac.
This script ships the current working tree over SSH (not a git clone: the tree may
contain the change being released), runs apps/desktop/scripts/dist-macos.sh there,
and copies the .dmg/.zip into apps/desktop/dist.

    python build-macos-remote.py --root <repo> [--host H] [--user U] [--version V]

Authentication and integrity:

* The host key is verified against ~/.ssh/known_hosts (and --known-hosts /
  MAC_KNOWN_HOSTS when given); unknown or changed keys abort the run. For a first
  connection, verify the fingerprint out of band and pass --host-fingerprint
  SHA256:... (or MAC_HOST_FINGERPRINT) to trust exactly that key.
* Login uses an SSH key (--identity / MAC_IDENTITY, default ~/.ssh/id_ed25519,
  ...), the ssh-agent, or ssh-askpass. The script never reads or stores an SSH
  password. An encrypted key can take its passphrase from MAC_KEY_PASSPHRASE or
  the agent; interactive password prompts are left to OpenSSH, not to this script.
* Every downloaded artifact is checked against the SHA-256 computed on the Mac;
  a mismatch deletes the download and fails the run.

Exit codes: 0 built and verified, 3 host unreachable / login or host key refused,
1 build or download verification failed.
"""
import argparse
import base64
import hashlib
import hmac
import os
import posixpath
import re
import shlex
import socket
import subprocess
import sys
import tarfile
import tempfile
import time

EXCLUDES = ('.git', 'node_modules', '__pycache__')
ARTIFACT_RE = re.compile(r'^NyaDesk-[A-Za-z0-9._-]*-macos-[A-Za-z0-9._-]+\.(dmg|zip)$')
FINGERPRINT_RE = re.compile(r'^SHA256:[A-Za-z0-9+/]{43}=?$')


def log(message):
    print(f"[macos] {message}", flush=True)


def fingerprint(key):
    """OpenSSH-style SHA256 fingerprint of a paramiko key."""
    digest = hashlib.sha256(key.asbytes()).digest()
    return 'SHA256:' + base64.b64encode(digest).decode('ascii').rstrip('=')


def local_sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def probe(host, port, timeout):
    """A refused/timed-out TCP connect is the cheap 'is the VM even up' check."""
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError as exc:
        log(f"{host}:{port} unreachable ({exc})")
        return False


def tar_tree(root, destination, version):
    """Pack the working tree: tracked files plus untracked-but-not-ignored ones."""
    def git(*args):
        out = subprocess.run(['git', '-C', root, *args], capture_output=True, check=True)
        return [p for p in out.stdout.decode('utf-8', 'replace').split('\0') if p]

    try:
        paths = git('ls-files', '-z') + git('ls-files', '-z', '--others', '--exclude-standard')
    except (OSError, subprocess.CalledProcessError) as exc:
        log(f"cannot list the tree with git ({exc}); falling back to a plain walk")
        paths = []
        for base, dirs, files in os.walk(root):
            dirs[:] = [d for d in dirs if d not in EXCLUDES and not d.startswith('build')]
            for name in files:
                rel = os.path.relpath(os.path.join(base, name), root).replace('\\', '/')
                paths.append(rel)

    # A git checkout can list a path that a build or a clean has since removed.
    paths = [p for p in dict.fromkeys(paths) if os.path.isfile(os.path.join(root, p))]
    with tarfile.open(destination, 'w:gz', compresslevel=6) as archive:
        for rel in paths:
            archive.add(os.path.join(root, rel), arcname=f'NyaDesk/{rel}', recursive=False)
    return len(paths)


def default_identity():
    configured = os.environ.get('MAC_IDENTITY', '').strip()
    if configured:
        return os.path.expanduser(configured)
    for name in ('id_ed25519', 'id_ecdsa', 'id_rsa'):
        candidate = os.path.expanduser(os.path.join('~', '.ssh', name))
        if os.path.isfile(candidate):
            return candidate
    return None


class PinnedFingerprintPolicy:
    """trust on first use ONLY for an explicitly supplied, verified fingerprint."""

    def __init__(self, expected, paramiko_module):
        self.expected = expected
        self.paramiko = paramiko_module

    def missing_host_key(self, client, hostname, key):
        actual = fingerprint(key)
        if not hmac.compare_digest(actual, self.expected):
            raise self.paramiko.SSHException(
                f"host key for {hostname} does not match --host-fingerprint "
                f"(expected {self.expected}, got {actual})")
        client.get_host_keys().add(hostname, key.get_name(), key)
        log(f"trusted pinned host key for {hostname} ({actual}); add it to known_hosts to keep this")


def build_client(host, user, port, identity, known_hosts, expected_fingerprint):
    import paramiko  # imported late so --help works without it

    client = paramiko.SSHClient()
    loaded = 0
    try:
        if known_hosts:
            client.load_host_keys(known_hosts)
            loaded += 1
        else:
            user_known = os.path.expanduser(os.path.join('~', '.ssh', 'known_hosts'))
            if os.path.isfile(user_known):
                client.load_host_keys(user_known)
                loaded += 1
    except (OSError, paramiko.SSHException) as exc:
        log(f"cannot load known_hosts ({exc})")
        raise
    if expected_fingerprint:
        if not FINGERPRINT_RE.match(expected_fingerprint):
            raise ValueError('--host-fingerprint must look like SHA256:<base64>')
        client.set_missing_host_key_policy(PinnedFingerprintPolicy(expected_fingerprint, paramiko))
    else:
        client.set_missing_host_key_policy(paramiko.RejectPolicy())
        if loaded == 0:
            log('no known_hosts file found; pass --known-hosts or --host-fingerprint to pin the Mac host key')
    passphrase = os.environ.get('MAC_KEY_PASSPHRASE') or None
    key_files = [identity] if identity else None
    connect_args = dict(
        port=port, username=user, timeout=10, banner_timeout=20, auth_timeout=20,
        allow_agent=True, look_for_keys=identity is None,
    )
    if key_files:
        connect_args['key_filename'] = key_files
        connect_args['passphrase'] = passphrase
    client.connect(host, **connect_args)
    client.get_transport().set_keepalive(20)
    presented = fingerprint(client.get_transport().get_remote_server_key())
    log(f"host key verified: {presented}")
    return client, paramiko


class Mac:
    def __init__(self, client, paramiko_module):
        self.paramiko = paramiko_module
        self.client = client

    def run(self, command, timeout=3600):
        channel = self.client.get_transport().open_session()
        channel.settimeout(timeout)
        channel.get_pty()
        channel.exec_command(command)
        while True:
            try:
                data = channel.recv(65536)
            except Exception:
                break
            if not data:
                break
            sys.stdout.write(data.decode('utf-8', 'replace'))
            sys.stdout.flush()
        channel.shutdown_read()
        return channel.recv_exit_status()

    def capture(self, command, timeout=120):
        _stdin, stdout, stderr = self.client.exec_command(command, timeout=timeout)
        rc = stdout.channel.recv_exit_status()
        out = stdout.read().decode('utf-8', 'replace').strip()
        err = stderr.read().decode('utf-8', 'replace').strip()
        return rc, out, err

    def put(self, local, remote):
        sftp = self.client.open_sftp()
        try:
            sftp.put(local, remote)
        finally:
            sftp.close()

    def get(self, remote, local):
        sftp = self.client.open_sftp()
        try:
            sftp.get(remote, local)
        finally:
            sftp.close()

    def close(self):
        self.client.close()


def remote_sha256(mac, path):
    rc, out, err = mac.capture(f'shasum -a 256 -- {shlex.quote(path)}')
    if rc != 0:
        log(f"cannot hash {path} on the Mac ({err or out or rc})")
        return None
    match = re.match(r'^([0-9a-fA-F]{64})\s', out)
    if not match:
        log(f"unexpected shasum output for {path}: {out[:120]}")
        return None
    return match.group(1).lower()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', default=os.getcwd(), help='repository root to ship')
    parser.add_argument('--host', default=os.environ.get('MAC_HOST', '192.168.31.234'))
    parser.add_argument('--user', default=os.environ.get('MAC_USER', 'bilicapr'))
    parser.add_argument('--port', type=int, default=int(os.environ.get('MAC_PORT', '22')))
    parser.add_argument('--identity', default='', help='SSH private key (default: MAC_IDENTITY, else ~/.ssh/id_ed25519 / id_ecdsa / id_rsa; ssh-agent is always allowed)')
    parser.add_argument('--known-hosts', default=os.environ.get('MAC_KNOWN_HOSTS', ''), help='known_hosts file (default: ~/.ssh/known_hosts)')
    parser.add_argument('--host-fingerprint', default=os.environ.get('MAC_HOST_FINGERPRINT', ''), help='pin SHA256:... for a first connection whose key is not in known_hosts yet')
    parser.add_argument('--work', default=os.environ.get('MAC_WORK', 'nyadesk-build'))
    parser.add_argument('--version', default='')
    parser.add_argument('--proxy', default=os.environ.get('MAC_PROXY', 'http://192.168.31.60:10808'))
    parser.add_argument('--probe-only', action='store_true', help='only report reachability')
    args = parser.parse_args()

    if not probe(args.host, args.port, 6):
        return 3
    if args.probe_only:
        return 0

    identity = default_identity() if not args.identity else os.path.expanduser(args.identity)
    if identity and not os.path.isfile(identity):
        log(f"SSH identity not found: {identity}")
        return 3
    known_hosts = os.path.expanduser(args.known_hosts) if args.known_hosts else ''
    if known_hosts and not os.path.isfile(known_hosts):
        log(f"known_hosts not found: {known_hosts}")
        return 3
    try:
        client, paramiko_module = build_client(
            args.host, args.user, args.port, identity, known_hosts, args.host_fingerprint)
    except ValueError as exc:
        log(str(exc))
        return 2
    except paramiko_module.SSHException as exc:
        log(f"SSH refused to {args.user}@{args.host}: {exc}")
        key_hint = identity or 'a default ~/.ssh/id_* key or ssh-agent'
        log(f"if this is the first connection, verify the Mac's host key fingerprint out of band and pass --host-fingerprint SHA256:...; user authentication needs an SSH key in {key_hint} (or MAC_KEY_PASSPHRASE for an encrypted key)")
        return 3
    except Exception as exc:
        log(f"login to {args.user}@{args.host} failed ({exc})")
        return 3
    mac = Mac(client, paramiko_module)

    root = os.path.abspath(args.root)
    try:
        # SFTP does not expand "~", so the work directory is anchored on the real
        # home path the server reports.
        sftp = mac.client.open_sftp()
        try:
            home = sftp.normalize('.')
        finally:
            sftp.close()
        remote = args.work if args.work.startswith('/') else posixpath.join(home, args.work)
        qremote = shlex.quote(remote)
        with tempfile.TemporaryDirectory() as tmp:
            archive = os.path.join(tmp, 'nyadesk-src.tar.gz')
            count = tar_tree(root, archive, args.version)
            size = os.path.getsize(archive)
            log(f"shipping {count} files ({size / 1e6:.1f} MB) to {args.user}@{args.host}:{remote}")

            mac.run(f'mkdir -p {qremote} && rm -rf {qremote}/NyaDesk && rm -f {qremote}/src.tar.gz', timeout=120)
            mac.put(archive, f'{remote}/src.tar.gz')
            rc = mac.run(f'cd {qremote} && tar xzf src.tar.gz && ls -d NyaDesk/apps/desktop', timeout=300)
            if rc != 0:
                log('unpacking the tree failed')
                return 1

            env = (
                f'export https_proxy={shlex.quote(args.proxy)} http_proxy={shlex.quote(args.proxy)} ALL_PROXY={shlex.quote(args.proxy)}; '
                'export PATH="$HOME/tools/go/bin:$HOME/.cargo/bin:$HOME/Library/Python/3.9/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; '
            )
            started = time.time()
            rc = mac.run(
                env + f'cd {qremote}/NyaDesk/apps/desktop && BUILD_DIR=build-macos bash scripts/dist-macos.sh 2>&1',
                timeout=5400,
            )
            log(f"remote build exited {rc} after {int(time.time() - started)}s")
            if rc != 0:
                return 1

            dist_remote = posixpath.join(remote, 'NyaDesk', 'apps', 'desktop', 'dist')
            rc, out, err = mac.capture(
                f"cd {shlex.quote(dist_remote)} && ls -1 NyaDesk-*macos*.dmg NyaDesk-*macos*.zip 2>/dev/null")
            listing = [name for name in out.split() if name]
            if rc != 0 or not listing:
                log('the remote build produced no macOS bundle')
                return 1
            out_dir = os.path.join(root, 'apps', 'desktop', 'dist')
            os.makedirs(out_dir, exist_ok=True)
            for name in listing:
                if not ARTIFACT_RE.match(name):
                    log(f"ignoring unexpected artifact name {name!r}")
                    return 1
                remote_path = posixpath.join(dist_remote, name)
                expected = remote_sha256(mac, remote_path)
                if not expected:
                    return 1
                target = os.path.join(out_dir, name)
                partial = target + '.part'
                log(f"fetching {name}")
                try:
                    mac.get(remote_path, partial)
                    actual = local_sha256(partial)
                    if not hmac.compare_digest(actual, expected):
                        log(f"SHA-256 mismatch for {name}: remote {expected}, downloaded {actual}; discarded")
                        raise ValueError('checksum mismatch')
                    os.replace(partial, target)
                finally:
                    if os.path.exists(partial):
                        os.remove(partial)
                log(f"  -> {target} ({os.path.getsize(target) / 1e6:.1f} MB) sha256={actual} verified")
        return 0
    finally:
        mac.close()


if __name__ == '__main__':
    sys.exit(main())
