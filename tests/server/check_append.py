"""Exercise an explicit start against a local Git repository on Linux."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid


def command(*args, **kw):
    return subprocess.check_output(args, text=True, **kw).strip()


def check(work):
    server = work / "server"
    shutil.copytree(Path(__file__).resolve().parents[2] / "server", server)
    seed = work / "seed"
    seed.mkdir()
    directory = "Конфигурация"
    command("git", "init", "-q", "--initial-branch=main", seed)

    def git(*args):
        return command("git", "-C", seed, *args)

    def commit(message):
        git("add", "-A")
        git("-c", "user.name=Tester", "-c", "user.email=test@example.invalid", "commit", "-qm", message)
        return git("rev-parse", "HEAD")

    (seed / directory).mkdir()
    (seed / directory / "Old.xml").write_text("different legacy export")
    (seed / "README.md").write_text("keep")
    commit("Версия 836")
    remote = work / "example.git"
    command("git", "clone", "-q", "--bare", seed, remote)
    env = dict(os.environ, PROJZ_SYNC_ROOT=str(work / "state"), TEST_REMOTE=str(remote))
    # Replace only the external 1C source and network transport in the test copy.
    with (server / "lib/history-source.sh").open("a") as out:
        out.write(r'''
history_provider_ready() { return 0; }
history_source_metadata() {
    source_id=test-source
    jq -cn '[range(836;839)|{version:.,author:"test",timestamp:"2025-01-01T10:00:00Z",comment:"test"}]' >"$scratch/versions.json"
    echo '{}' >"$scratch/source-authors.json"
}
history_source_snapshot() { mkdir "$2"; printf '%s' "$1" >"$2/Configuration.xml"; }
history_git_credentials() { remote=$TEST_REMOTE; }
history_git_network() {
    git_error=GIT_HISTORY
    git -C "$git_dir" -c core.hooksPath=/dev/null "$@" >"$scratch/git.out" 2>"$scratch/git.err"
}
''')

    def request(op, params, expected=None, key=None):
        message = {"schemaVersion": 2, "requestId": key or str(uuid.uuid4()), "operation": op, "parameters": params}
        reply = json.loads(command("bash", server / "projz-control.sh", env=env, input=json.dumps(message)))
        assert (reply["error"] or {}).get("code") == expected, (op, reply)
        return reply["result"]

    profile = request("profile-save", {
        "profileId": None, "name": "Demo", "connectionId": "test",
        "source": {"endpoint": "tcp://example.invalid/demo", "identity": "test-source",
                   "platformVersion": "8.3", "credentialRef": "source"},
        "target": {"remote": "https://example.invalid/demo.git", "branch": "main",
                   "credentialRef": "git", "botEmail": "bot@example.invalid"}, "timeZone": "UTC",
    })
    pid = profile["profile"]["profileId"]
    params = {"profileId": pid, "mode": "append", "version": 837, "directory": directory,
              "expectedSha": None, "proof": None}
    request("history-inspect", {**params, "mode": "resume", "version": 836}, "BASELINE_MISMATCH")
    request("history-inspect", {**params, "version": 900}, "SOURCE_VERSION_MISSING")
    request("history-inspect", {**params, "directory": "missing"}, "GIT_DIRECTORY_MISSING")

    def preview():
        result = request("history-inspect", params)
        assert result["plan"]["firstVersion"] == 837 and result["plan"]["baselineVersion"] == 0
        return {**params, "expectedSha": result["plan"]["baselineSha"], "proof": result["proof"]}

    stale = preview()
    (seed / "README.md").write_text("keep newer")
    parent = commit("Update README")
    git("push", str(remote), "main")
    request("history-confirm", stale, "GIT_BRANCH_CHANGED")
    confirmed = preview()
    key = str(uuid.uuid4())
    request("history-confirm", confirmed, key=key)
    request("history-confirm", confirmed, key=key)
    request("history-inspect", params, "HISTORY_IMMUTABLE")
    assert command("git", "-C", remote, "rev-parse", "main") == parent

    worker = '''
set -Eeuo pipefail
script_directory=$1 id=$2
fail() { echo "$1" >&2; exit 1; }
source "$script_directory/lib/store.sh"
source "$script_directory/lib/jobs.sh"
source "$script_directory/lib/history.sh"
store_open "$PROJZ_SYNC_ROOT"; store_load_profile "$id"; store_close
trap history_cleanup EXIT
history_run
'''
    def run():
        return command("bash", "-c", worker, "test-worker", server, pid, env=env)

    def read(*args):
        return command("git", "-C", remote, *args)

    assert run() == "published"
    tip = read("rev-parse", "main")
    rows = read("rev-list", "--reverse", f"{parent}..main").splitlines()
    assert len(rows) == 2 and read("rev-parse", rows[0] + "^") == parent
    for version, sha in zip([837, 838], rows):
        assert read("show", f"{sha}:{directory}/Configuration.xml") == str(version)
        assert read("show", f"{sha}:README.md") == "keep newer"
        assert json.loads(read("show", f"{sha}:.projz/origin.json"))["version"] == version
    assert read("ls-tree", "-r", "--name-only", "main", directory + "/Old.xml") == ""
    assert run() == "noChanges" and read("rev-parse", "main") == tip
    state = request("run-status", {"profileId": pid, "operationId": None})["state"]
    assert state["lastPublishedVersion"] == state["lastExportedVersion"] == 838
    print("PASS: checked 836, appended 837 and 838, retained parent and README, repeat produced no commits")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        check(Path(temp))
