#!/usr/bin/env python3
"""Build the macOS bundle on a remote Mac and bring the artifacts back.

The macOS package needs ScreenCaptureKit and a Qt kit, so it is built on a Mac.
This script ships the current working tree over SSH (not a git clone: the tree may
contain the change being released), runs apps/desktop/scripts/dist-macos.sh there,
and copies the .dmg/.zip into apps/desktop/dist.

    python build-macos-remote.py --root <repo> [--host H] [--user U] [--version V]

The password comes from MAC_PASS (or --password-env) so it never lands on disk.
Exit codes: 0 built, 3 host unreachable or login refused, 1 build failed.
"""
import argparse
import io
import os
import posixpath
import socket
import subprocess
import sys
import tarfile
import tempfile
import time

EXCLUDES = ('.git', 'node_modules', '__pycache__')


def log(message):
    print(f"[macos] {message}", flush=True)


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


class Mac:
    def __init__(self, host, user, password, port=22):
        import paramiko  # imported late so --help works without it

        self.paramiko = paramiko
        self.host, self.user, self.port = host, user, port
        self.client = paramiko.SSHClient()
        self.client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        self.client.connect(host, port=port, username=user, password=password,
                            timeout=10, banner_timeout=20, auth_timeout=20,
                            allow_agent=False, look_for_keys=False)
        self.client.get_transport().set_keepalive(20)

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


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', default=os.getcwd(), help='repository root to ship')
    parser.add_argument('--host', default=os.environ.get('MAC_HOST', '192.168.31.234'))
    parser.add_argument('--user', default=os.environ.get('MAC_USER', 'bilicapr'))
    parser.add_argument('--port', type=int, default=int(os.environ.get('MAC_PORT', '22')))
    parser.add_argument('--password-env', default='MAC_PASS')
    parser.add_argument('--work', default=os.environ.get('MAC_WORK', 'nyadesk-build'))
    parser.add_argument('--version', default='')
    parser.add_argument('--proxy', default=os.environ.get('MAC_PROXY', 'http://192.168.31.60:10808'))
    parser.add_argument('--qt', default=os.environ.get('MAC_QT', 'tools/Qt/6.9.3/macos'))
    parser.add_argument('--probe-only', action='store_true', help='only report reachability')
    args = parser.parse_args()

    if not probe(args.host, args.port, 6):
        return 3
    if args.probe_only:
        return 0

    password = os.environ.get(args.password_env, '')
    if not password:
        log(f"{args.password_env} is empty")
        return 3
    try:
        mac = Mac(args.host, args.user, password, args.port)
    except Exception as exc:
        log(f"login to {args.user}@{args.host} failed ({exc})")
        return 3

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
        with tempfile.TemporaryDirectory() as tmp:
            archive = os.path.join(tmp, 'nyadesk-src.tar.gz')
            count = tar_tree(root, archive, args.version)
            size = os.path.getsize(archive)
            log(f"shipping {count} files ({size / 1e6:.1f} MB) to {args.user}@{args.host}:{remote}")

            mac.run(f'mkdir -p {remote} && rm -rf {remote}/NyaDesk && rm -f {remote}/src.tar.gz', timeout=120)
            mac.put(archive, f'{remote}/src.tar.gz')
            rc = mac.run(f'cd {remote} && tar xzf src.tar.gz && ls -d NyaDesk/apps/desktop', timeout=300)
            if rc != 0:
                log('unpacking the tree failed')
                return 1

            env = (
                f'export https_proxy={args.proxy} http_proxy={args.proxy} ALL_PROXY={args.proxy}; '
                'export PATH="$HOME/tools/go/bin:$HOME/.cargo/bin:$HOME/Library/Python/3.9/bin:$PATH"; '
                f'export QT_PREFIX="$HOME/{args.qt}" CMAKE_PREFIX_PATH="$HOME/{args.qt}"; '
            )
            started = time.time()
            rc = mac.run(
                env + f'cd {remote}/NyaDesk/apps/desktop && BUILD_DIR=build-macos bash scripts/dist-macos.sh 2>&1',
                timeout=5400,
            )
            log(f"remote build exited {rc} after {int(time.time() - started)}s")
            if rc != 0:
                return 1

            listing = mac.client.exec_command(
                f'cd {remote}/NyaDesk/apps/desktop/dist && ls -1 NyaDesk-*macos*.dmg NyaDesk-*macos*.zip 2>/dev/null'
            )[1].read().decode().split()
            if not listing:
                log('the remote build produced no macOS bundle')
                return 1
            out = os.path.join(root, 'apps', 'desktop', 'dist')
            os.makedirs(out, exist_ok=True)
            for name in listing:
                target = os.path.join(out, name)
                log(f"fetching {name}")
                mac.get(f'{remote}/NyaDesk/apps/desktop/dist/{name}', target)
                log(f"  -> {target} ({os.path.getsize(target) / 1e6:.1f} MB)")
        return 0
    finally:
        mac.close()


if __name__ == '__main__':
    sys.exit(main())
