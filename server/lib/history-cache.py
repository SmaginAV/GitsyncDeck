"""Keep a published Git commit as a shallow, blob-filtered base for the next export."""
import ctypes
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def git(repo, *args, **kwargs):
    return subprocess.run(["git", "-C", repo, "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never", *args],
                          check=True, stdout=kwargs.pop("stdout", subprocess.PIPE), **kwargs).stdout


def copy_base(source, target, sha, directory):
    # Keep trees for Git negotiation and overlays, including files owned by the
    # repository outside the managed directory. Exported file bodies come from 1C.
    prefix = os.fsencode(directory) + b"/" if directory != "." else b""
    keep = {sha.encode(), git(source, "rev-parse", sha + "^{tree}").strip()}
    markers = {prefix + b"VERSION", prefix + b"AUTHORS", b".projz/origin.json"}
    for record in git(source, "ls-tree", "-r", "-t", "-z", sha).split(b"\0"):
        if record:
            header, name = record.split(b"\t", 1)
            _, kind, oid = header.split()
            if kind == b"tree" or kind == b"blob" and (not name.startswith(prefix) or name in markers):
                keep.add(oid)
    with tempfile.TemporaryFile(dir=target) as pack:
        git(source, "pack-objects", "--stdout", input=b"\n".join(sorted(keep)) + b"\n", stdout=pack)
        pack.seek(0)
        git(target, "index-pack", "--stdin", "--promisor", stdin=pack)


def compact(repo, scratch, sha, directory, remote):
    ref = "refs/heads/projz-history"
    if git(repo, "for-each-ref", "--format=%(refname) %(objectname)").decode().splitlines() != [f"{ref} {sha}"]:
        raise ValueError("unexpected local refs during cache rotation")
    temporary = Path(tempfile.mkdtemp(dir=scratch))
    try:
        git(temporary, "init", "-q", "--initial-branch=export")
        git(temporary, "config", "remote.projz.promisor", "true")
        git(temporary, "config", "remote.projz.url", remote)
        # A shallow boundary has trees but no exported blobs. Git's HTTPS
        # packer can otherwise try reading a discarded blob as a delta base.
        git(temporary, "config", "pack.window", "0")
        git(temporary, "config", "pack.useSparse", "false")
        copy_base(repo, temporary, sha, directory)
        fresh = temporary / ".git"
        (fresh / "shallow").write_text(sha + "\n", encoding="ascii")
        git(temporary, "update-ref", ref, sha)
        git(temporary, "config", "projz.cacheBoundary", sha)
        subprocess.run(["sync", "-f", temporary], check=True)
        # All profile readers see either complete repository. Both directories
        # are on the profile filesystem. A killed worker leaves only staging.
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.renameat2(-100, os.fsencode(fresh), -100, os.fsencode(Path(repo) / ".git"), 2):
            errno = ctypes.get_errno()
            raise OSError(errno, os.strerror(errno))
        subprocess.run(["sync", "-f", repo], check=True)
    finally:
        shutil.rmtree(temporary)


if __name__ == "__main__":
    if sys.argv[1] == "compact":
        compact(*sys.argv[2:])
    elif sys.argv[1] == "copy-base":
        copy_base(*sys.argv[2:])
    else:
        sys.exit(2)
