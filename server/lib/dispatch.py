"""Relay only ProjZ service actions while the controller runs as projz-sync."""
import os
import socket
import subprocess
import sys
from threading import Thread


def dispatch(channel):
    with channel.makefile("rb") as requests:
        while line := requests.readline(128):
            if not line.endswith(b"\n") or not line.isascii() or b"\0" in line:
                channel.shutdown(socket.SHUT_WR)
                return
            args = line[:-1].decode("ascii").split(" ")
            if (args[0] in ("start", "remove-timer") and len(args) == 2 or
                    args[0] == "schedule" and len(args) == 4):
                # The root-owned helper validates the profile, arguments and
                # maintenance state again, exactly as for a direct request.
                try:
                    result = subprocess.run(
                        ["/usr/local/libexec/projz-sync-admin", *args],
                        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    )
                    success = result.returncode == 0
                except OSError:
                    success = False
            else:
                success = False
            try:
                channel.sendall(b"ok\n" if success else b"error\n")
            except (BrokenPipeError, ConnectionResetError):
                return


def main():
    if os.geteuid() != 0 or sys.argv[1:] not in (["control"], ["recover"]):
        return 2
    script = f"/opt/projz-sync/current/projz-{sys.argv[1]}.sh"
    parent, child = socket.socketpair()
    with parent, child:
        fd = child.fileno()
        with subprocess.Popen(
            ["/usr/sbin/runuser", "-u", "projz-sync", "--", script],
            pass_fds=(fd,), env={**os.environ, "PROJZ_DISPATCH_FD": str(fd)},
        ) as process:
            child.close()
            relay = Thread(target=dispatch, args=(parent,))
            relay.start()
            try:
                return process.wait()
            finally:
                # A background descendant may still have an inherited descriptor.
                parent.shutdown(socket.SHUT_RDWR)
                relay.join()


if __name__ == "__main__":
    sys.exit(main())
