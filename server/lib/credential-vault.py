"""Seal profile credentials using systemd's authenticated host-key format.

Only the socket-activated process can read the application-specific host key.
It accepts bytes, never caller-selected filesystem paths.
"""
import base64
import fcntl
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import tempfile


SOCKET = "/run/projz-sync-vault.sock"
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
REF = r"[a-z0-9][a-z0-9_-]{0,63}"
HEADER = re.compile(rf"(encrypt|decrypt) ({UUID}) ({REF}) (source|database|https|ssh)\n")
LIMIT = 256 * 1024
# systemd's CRED_AES256_GCM_BY_HOST. Reject its unkeyed initrd format.
HOST_FORMAT = bytes.fromhex("5a1c6a86df9d4096b1d5a65e0862f19a")


def bounded(stream):
    value = stream.read(LIMIT + 1)
    if not value or len(value) > LIMIT:
        raise ValueError("invalid credential length")
    return value


def transform(operation, name, data):
    if operation == "decrypt":
        binary = base64.b64decode(b"".join(data.split()), validate=True)
        if not binary.startswith(HOST_FORMAT):
            raise ValueError("invalid credential format")
    args = ["/usr/bin/systemd-creds", "--name=" + name]
    if operation == "encrypt":
        args.append("--with-key=host")
    return subprocess.run(args + [operation, "-", "-"], input=data, capture_output=True,
                          timeout=10, check=True).stdout


def serve():
    stream = sys.stdin.buffer
    header = HEADER.fullmatch(stream.readline(160).decode("ascii"))
    if not header:
        raise ValueError("invalid operation")
    operation, profile, ref, kind = header.groups()
    name = f"projz-{profile}.{ref}.{kind}"
    data = bounded(stream)
    result = transform(operation, name, data)
    if operation == "encrypt" and transform("decrypt", name, result) != data:
        raise ValueError("credential verification failed")
    sys.stdout.buffer.write(b"OK\n" + result)


def request(operation, profile, ref, kind, data):
    header = f"{operation} {profile} {ref} {kind}\n"
    if not HEADER.fullmatch(header) or not 0 < len(data) <= LIMIT:
        raise ValueError("invalid request")
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(30)
        channel.connect(SOCKET)
        channel.sendall(header.encode("ascii") + data)
        channel.shutdown(socket.SHUT_WR)
        with channel.makefile("rb") as stream:
            if stream.readline(4) != b"OK\n":
                raise ValueError("credential service failed")
            return bounded(stream)


def sync_directory(path):
    fd = os.open(path, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def private(path, mode):
    info = path.lstat()
    if info.st_uid != os.geteuid() or info.st_mode != mode:
        raise ValueError("unexpected credential permissions")


def migrate_file(path, profile_id, ref, kind):
    sealed = path.with_name(path.name + ".cred")
    if not path.exists() and not path.is_symlink():
        if sealed.exists() or sealed.is_symlink():
            private(sealed, stat.S_IFREG | 0o600)
            with sealed.open("rb") as stream:
                request("decrypt", profile_id, ref, kind, bounded(stream))
        return
    private(path, stat.S_IFREG | 0o600)
    with path.open("rb") as stream:
        plain = bounded(stream)
    if not sealed.exists() and not sealed.is_symlink():
        ciphertext = request("encrypt", profile_id, ref, kind, plain)
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".sealed-", delete=False) as out:
            temp = Path(out.name)
            try:
                out.write(ciphertext)
                out.flush()
                os.fsync(out.fileno())
                os.replace(temp, sealed)
            finally:
                temp.unlink(missing_ok=True)
        sync_directory(path.parent)
    private(sealed, stat.S_IFREG | 0o600)
    with sealed.open("rb") as stream:
        if request("decrypt", profile_id, ref, kind, bounded(stream)) != plain:
            raise ValueError("migration conflict")
    path.unlink()
    sync_directory(path.parent)


def migrate_profile(directory):
    profile_id = directory.name
    secrets = directory / "secrets"
    private(directory, stat.S_IFDIR | 0o700)
    private(secrets, stat.S_IFDIR | 0o700)
    entries = {path.name.removesuffix(".cred") for path in secrets.iterdir()}
    for entry in sorted(entries):
        path = secrets / entry
        source = re.fullmatch(rf"({REF})\.(1c|database)\.json", entry)
        git = re.fullmatch(rf"git-({REF})", path.name)
        if source:
            ref, kind = source.groups()
            migrate_file(path, profile_id, ref, "source" if kind == "1c" else "database")
        elif git:
            private(path, stat.S_IFDIR | 0o700)
            for revision in path.iterdir():
                if not re.fullmatch(r"[a-f0-9]{32}", revision.name):
                    continue
                private(revision, stat.S_IFDIR | 0o700)
                for filename, kind in (("auth.json", "https"), ("key", "ssh")):
                    migrate_file(revision / filename, profile_id, git[1], kind)


def migrate(root):
    profiles = root / "profiles"
    if not profiles.exists():
        return
    locks = root / "locks"
    locks.mkdir(mode=0o700, exist_ok=True)
    for profile in profiles.iterdir():
        if not re.fullmatch(UUID, profile.name):
            continue
        with (locks / f"profile-{profile.name}.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            migrate_profile(profile)
            # Legacy access/history scratch may survive SIGKILL. Reuse the
            # exporter's type-checked cleanup while holding its profile lock.
            subprocess.run(["/bin/bash", "-c",
                            'script_directory=$1; source "$1/lib/history.sh"; fail() { exit 1; }; profile_cleanup_staging "$2"',
                            "cleanup", str(Path(__file__).resolve().parents[1]), str(profile)], check=True)


if __name__ == "__main__":
    try:
        args = sys.argv[1:]
        if args == ["serve"]:
            serve()
        elif args == ["migrate"]:
            migrate(Path("/var/lib/projz-sync"))
        elif len(args) == 4:
            sys.stdout.buffer.write(request(*args, bounded(sys.stdin.buffer)))
        else:
            sys.exit(2)
    except (OSError, ValueError, UnicodeError, subprocess.SubprocessError):
        sys.exit(1)
