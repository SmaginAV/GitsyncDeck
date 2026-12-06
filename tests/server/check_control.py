"""Runs ONLY inside the developer's Ubuntu lab; sources are synthetic."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

server = Path(sys.argv[1]).resolve()
examples = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
responses: list[dict] = []
checks: list[dict] = []


def request(operation, parameters, request_id=None):
    return {"schemaVersion": 2, "requestId": request_id or str(uuid.uuid4()),
            "operation": operation, "parameters": parameters}


def invoke(root, value, record=False):
    raw = value if isinstance(value, bytes) else json.dumps(value, ensure_ascii=False).encode()
    result = subprocess.run(["bash", str(server / "projz-control.sh")], input=raw,
                            env={**os.environ, "PROJZ_SYNC_ROOT": str(root)},
                            capture_output=True, timeout=40)
    assert result.returncode == 0, result.stderr.decode(errors="replace")
    assert not result.stderr, result.stderr.decode(errors="replace")
    assert len(result.stdout) <= 262_144
    reply = json.loads(result.stdout)
    assert set(reply) == {"schemaVersion", "requestId", "ok", "result", "error"}
    assert reply["schemaVersion"] == 2
    if isinstance(value, dict):
        assert reply["requestId"] == value["requestId"]
        if record:
            responses.append({"operation": value["operation"], "requestId": value["requestId"], "response": reply})
    assert (reply["error"] is None) == reply["ok"]
    return reply


def success(root, value, record=False):
    reply = invoke(root, value, record)
    assert reply["ok"], reply
    return reply["result"]


def error(root, value, code, record=False):
    reply = invoke(root, value, record)
    assert not reply["ok"] and reply["error"]["code"] == code, reply
    return reply


def checked(name):
    checks.append({"name": name, "passed": True})


# Internal worker/storage test harness: writes only synthetic test-owned state.
# Never exposed as a JSON operation, flag, environment failpoint or unit command.
def worker_storage(root, profile_id, mode, raw_request=None):
    harness = r'''
set -Eeuo pipefail
umask 077
fail() { exit 97; }
source "$1/lib/store.sh"
store_open "$2"
store_load_profile "$3"
case "$4" in
progress)
  state=$(jq -c '.transferStarted=true | .lastExportedVersion=5 | .lastPublishedVersion=3
    | .lastExportedSha="1111111111111111111111111111111111111111"
    | .lastPublishedSha="2222222222222222222222222222222222222222"' <<<"$state")
  ;;
long-log)
  journal=$(jq -cn --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[range(1;1001)|{sequence:.,time:$time,code:"TEST",message:"Synthetic",operationId:null}]')
  ;;
invalid-state)
  state=$(jq -c '.lastPublishedVersion=99' <<<"$state")
  ;;
before-commit|after-commit)
  raw_request=$(cat)
  profile=$(jq -c --arg name "$(jq -r '.parameters.name' <<<"$raw_request")" '.name=$name' <<<"$profile")
  ;;
esac
store_write_revision "$3"
[[ "$4" != before-commit ]] || kill -KILL $$
candidate_id=$(cat /proc/sys/kernel/random/uuid)
request_digest=internal-test-worker
response='{}'
if [[ "$4" == after-commit ]]; then
  candidate_id=$(jq -r '.requestId' <<<"$raw_request")
  request_digest=$(jq -Sc . <<<"$raw_request" | sha256sum | cut -d' ' -f1)
  response=$(jq -cn --arg id "$candidate_id" --argjson profile "$profile" --argjson state "$state" \
    '{schemaVersion:2,requestId:$id,ok:true,result:{profile:$profile,state:$state},error:null}')
fi
store_commit "$response"
[[ "$4" != after-commit ]] || kill -KILL $$
'''
    result = subprocess.run(["bash", "-c", harness, "storage-test", str(server), str(root), profile_id, mode],
                            input=json.dumps(raw_request or {}, ensure_ascii=False).encode(),
                            capture_output=True, timeout=40)
    expected = -9 if mode in ("before-commit", "after-commit") else (97 if mode == "invalid-state" else 0)
    assert result.returncode == expected, (mode, result.returncode, result.stderr.decode(errors="replace"))


def main():
    for path in [server / "projz-control.sh", server / "lib/store.sh"]:
        subprocess.run(["bash", "-n", str(path)], check=True, capture_output=True)
    checked("bash-syntax")
    with tempfile.TemporaryDirectory(prefix="projz-block3-") as temporary:
        root = Path(temporary) / "store"
        invalid_root = Path(temporary) / "must-not-be-created"
        invalid = request("doctor", {})
        invalid["schemaVersion"] = 1
        error(invalid_root, invalid, "UNSUPPORTED_SCHEMA")
        error(invalid_root, request("unknown", {}), "UNKNOWN_OPERATION")
        error(invalid_root, b'{invalid json', "INVALID_JSON")
        error(invalid_root, b'{}\n{}', "INVALID_JSON")
        error(invalid_root, b'{\x00}', "INVALID_JSON")
        error(invalid_root, b'\n' * 65537, "REQUEST_TOO_LARGE")
        assert not invalid_root.exists()
        checked("reject-invalid-format-before-storage")

        success(root, examples[0]["request"], True)
        success(root, examples[1]["request"], True)
        parameters_a = deepcopy(examples[2]["request"]["parameters"])
        create_a = request("profile-save", parameters_a)
        a = success(root, create_a, True)
        a_id = a["profile"]["profileId"]
        uuid.UUID(a_id)
        assert a_id != parameters_a["profileId"]
        assert a["state"]["lastExportedVersion"] == a["state"]["lastPublishedVersion"] == 0
        assert (root / "profiles" / a_id / "git/.git").is_dir()
        assert (root / "profiles" / a_id / "secrets").is_dir()
        manifest_before = (root / "manifest.json").read_bytes()
        assert success(root, create_a) == a
        assert (root / "manifest.json").read_bytes() == manifest_before
        conflict = deepcopy(create_a)
        conflict["parameters"]["name"] = "Другая настройка"
        error(root, conflict, "REQUEST_ID_CONFLICT")
        checked("server-generated-id-and-idempotent-create")

        parameters_b = deepcopy(parameters_a)
        parameters_b["name"] = "Вторая конфигурация"
        parameters_b["source"]["endpoint"] = "tcp://ubuntu.example.invalid/second"
        parameters_b["source"]["identity"] = "storage-second"
        parameters_b["target"]["remote"] = "https://gitlab.example.invalid/group/second.git"
        parameters_b["source"]["credentialRef"] = "source-second"
        b = success(root, request("profile-save", parameters_b))
        b_id = b["profile"]["profileId"]
        assert a_id != b_id
        assert a["profile"]["source"]["credentialRef"] != b["profile"]["source"]["credentialRef"]
        duplicate = deepcopy(parameters_a)
        duplicate["target"]["remote"] = "ssh://git@GITLAB.example.invalid:22/group/main"
        error(root, request("profile-save", duplicate), "TARGET_IN_USE")
        checked("two-isolated-profiles-and-canonical-target-ownership")

        status = success(root, request("run-status", {"profileId": a_id, "operationId": None}), True)
        assert status["operation"] is None and status["state"]["status"] == "needsSetup"
        error(root, request("run-start", {"profileId": a_id}), "EXECUTOR_NOT_READY", True)
        error(root, request("schedule-set", {"profileId": a_id, "enabled": True, "interval": 1, "unit": "minutes"}), "EXECUTOR_NOT_READY")
        error(root, request("run-status", {"profileId": a_id, "operationId": str(uuid.uuid4())}), "OPERATION_NOT_FOUND")
        checked("unavailable-worker-never-reports-accepted-execution")

        schedule_b = request("schedule-set", {"profileId": b_id, "enabled": False, "interval": 2, "unit": "hours"})
        b_scheduled = success(root, schedule_b, True)
        assert success(root, schedule_b) == b_scheduled
        assert b_scheduled["profile"]["schedule"]["interval"] == 2
        listed = success(root, request("profile-list", {}))["profiles"]
        assert next(p for p in listed if p["profile"]["profileId"] == a_id) == a
        checked("independent-schedules-and-idempotent-update")

        worker_storage(root, a_id, "progress")
        updated_a = deepcopy(parameters_a)
        updated_a.update(profileId=a_id, name="Переименованная конфигурация")
        renamed_a = success(root, request("profile-save", updated_a))
        assert renamed_a["state"]["lastExportedVersion"] == 5
        assert renamed_a["state"]["lastPublishedVersion"] == 3
        assert renamed_a["profile"]["profileId"] == a_id
        for part, field, value in [("source", "endpoint", "tcp://ubuntu.example.invalid/other"),
                                   ("source", "identity", "different-storage"),
                                   ("target", "remote", "https://gitlab.example.invalid/group/other.git"),
                                   ("target", "branch", "another-branch")]:
            changed = deepcopy(updated_a)
            changed[part][field] = value
            error(root, request("profile-save", changed), "BINDING_IMMUTABLE")
        changed = {**updated_a, "timeZone": "UTC"}
        error(root, request("profile-save", changed), "BINDING_IMMUTABLE")
        b_state = success(root, request("run-status", {"profileId": b_id, "operationId": None}))["state"]
        assert b_state["lastExportedVersion"] == b_state["lastPublishedVersion"] == 0
        checked("rename-preserves-history-immutable-binding-and-independent-boundaries")

        before = (root / "manifest.json").read_bytes()
        worker_storage(root, a_id, "invalid-state")
        assert (root / "manifest.json").read_bytes() == before
        checked("invalid-version-boundaries-cannot-be-committed")

        crash_request = request("profile-save", {**updated_a, "name": "После аварии"})
        before = (root / "manifest.json").read_bytes()
        worker_storage(root, a_id, "before-commit", crash_request)
        assert (root / "manifest.json").read_bytes() == before
        after_retry = success(root, crash_request)
        assert after_retry["profile"]["name"] == "После аварии"
        assert after_retry["state"] == renamed_a["state"]
        crash_request = request("profile-save", {**updated_a, "name": "Ответ потерян"})
        worker_storage(root, a_id, "after-commit", crash_request)
        committed = (root / "manifest.json").read_bytes()
        assert success(root, crash_request)["profile"]["name"] == "Ответ потерян"
        assert (root / "manifest.json").read_bytes() == committed
        checked("sigkill-before-commit-and-after-commit-before-reply")

        parallel = deepcopy(parameters_b)
        parallel["target"]["branch"] = "parallel"
        same_request = request("profile-save", parallel)
        with ThreadPoolExecutor(max_workers=4) as pool:
            replies = list(pool.map(lambda _: invoke(root, same_request), range(4)))
        assert all(item == replies[0] and item["ok"] for item in replies)
        parallel["target"]["branch"] = "competing"
        requests = [request("profile-save", deepcopy(parallel)) for _ in range(2)]
        with ThreadPoolExecutor(max_workers=2) as pool:
            replies = list(pool.map(lambda value: invoke(root, value), requests))
        assert sum(item["ok"] for item in replies) == 1
        assert next(item for item in replies if not item["ok"])["error"]["code"] == "TARGET_IN_USE"
        checked("parallel-idempotency-and-branch-claim-under-flock")

        worker_storage(root, b_id, "long-log")
        updated_b = deepcopy(parameters_b)
        updated_b.update(profileId=b_id, name="Журнал")
        success(root, request("profile-save", updated_b))
        page = success(root, request("run-log", {"profileId": b_id, "cursor": 1, "limit": 3}), True)
        assert len(page["entries"]) == 3 and page["nextCursor"] == 4 and page["hasMore"]
        # Cursor 1 still immediately precedes the first retained entry, hence no gap.
        assert page["entries"][0]["sequence"] == 2 and not page["truncated"]
        success(root, request("profile-save", updated_b))
        page = success(root, request("run-log", {"profileId": b_id, "cursor": 1, "limit": 100}))
        assert not page["truncated"] and page["entries"][0]["sequence"] == 2
        assert len(list((root / "profiles" / b_id / "revisions").iterdir())) <= 2
        checked("log-pagination-stable-cursors-during-busy-day")

        for limit in [0, 101, 1.5]:
            error(root, request("run-log", {"profileId": a_id, "cursor": 0, "limit": limit}), "INVALID_REQUEST")
        error(root, request("run-log", {"profileId": "../../escape", "cursor": 0, "limit": 1}), "INVALID_REQUEST")
        for interval in [0, -1, 0.1, 525601]:
            error(root, request("schedule-set", {"profileId": a_id, "enabled": False, "interval": interval, "unit": "minutes"}), "INVALID_REQUEST")
        secret = deepcopy(updated_b)
        secret["sshPassword"] = "SYNTHETIC-SECRET-NOT-TO-PERSIST"
        error(root, request("profile-save", secret), "INVALID_REQUEST")
        injected = deepcopy(updated_b)
        injected["target"]["remote"] = "https://gitlab/repo;touch /tmp/projz-must-not-exist"
        error(root, request("profile-save", injected), "INVALID_REQUEST")
        injected = deepcopy(updated_b)
        injected["target"]["remote"] = "https://token:secret@gitlab/repo.git"
        error(root, request("profile-save", injected), "INVALID_REQUEST")
        for address in ("tcp://ubuntu.example.invalid/repo;id", "tcp://ubuntu.example.invalid/../outside",
                        "tcp://ubuntu.example.invalid:65536/main", "tcp://ubuntu.example.invalid/$(id)"):
            injected = deepcopy(updated_b)
            injected["source"]["endpoint"] = address
            error(root, request("profile-save", injected), "INVALID_REQUEST")
        assert all(b"SYNTHETIC-SECRET-NOT-TO-PERSIST" not in p.read_bytes() for p in root.rglob("*.json"))
        checked("input-limits-traversal-userinfo-and-secret-fields-rejected")

        marker = Path(temporary) / "must-not-exist"
        inert_name = {**updated_b, "name": f"Текст $(touch {marker}); `touch {marker}`"}
        assert success(root, request("profile-save", inert_name))["profile"]["name"] == inert_name["name"]
        assert not marker.exists()
        checked("shell-constructs-in-display-name-remain-data")

        assert root.stat().st_mode & 0o077 == 0
        assert all(p.stat().st_mode & 0o077 == 0 for p in root.rglob("*.json"))
        checked("private-store-permissions")

        limit_root = Path(temporary) / "limits"
        success(limit_root, request("doctor", {}))
        limit_manifest = {"schemaVersion": 1, "profiles": {},
                          "requests": {str(uuid.uuid4()): {"digest": "synthetic", "response": {}} for _ in range(10000)}}
        (limit_root / "manifest.json").write_text(json.dumps(limit_manifest))
        error(limit_root, request("profile-save", parameters_a), "LIMIT_EXCEEDED")
        limit_manifest["requests"] = {}
        limit_manifest["profiles"] = {str(uuid.uuid4()): str(uuid.uuid4()) for _ in range(50)}
        (limit_root / "manifest.json").write_text(json.dumps(limit_manifest))
        error(limit_root, request("profile-save", parameters_a), "LIMIT_EXCEEDED")
        checked("profile-and-request-ledger-capacity-limits")

    print(json.dumps({"kind": "block3-ubuntu-contract-and-store", "actual1cTested": False,
                      "workerExecutionTested": False, "checks": checks, "responses": responses,
                      "passed": True}, ensure_ascii=False))


if __name__ == "__main__":
    main()
