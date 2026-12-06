"""Build publication commits from 1C metadata or a profile's unpublished Git trees."""
import json
import subprocess
import sys


def build_commit(email, tree, parent, date, version, credit, message, previous_credit=None):
    prefix = f"Версия {version}.".encode()
    if "\n" in credit or "\r" in credit or not credit.strip():
        raise ValueError("invalid source credit")
    credit_header = " Автор 1С: ".encode()
    separator = " — ".encode()
    if previous_credit is not None:
        old_prefix = prefix + credit_header + previous_credit
        if not message.startswith(old_prefix):
            raise ValueError("inconsistent source credit")
        comment = message[len(old_prefix):].removeprefix(separator)
    else:
        comment = message.removeprefix(prefix).removeprefix(b" ") if message.startswith(prefix) else message
    title = prefix + credit_header + credit.encode()
    identity = f"ProjZ Sync <{email}> {date}\n"
    headers = [f"tree {tree}\n"]
    if parent:
        headers.append(f"parent {parent}\n")
    headers.extend([f"author {identity}", f"committer {identity}", f"projz-source-credit {credit}\n\n"])
    if comment and not comment.startswith((b"\n", b"\r")):
        title += separator
    return "".join(headers).encode() + title + comment


def rebuild_pending(repo, email, published, tip, context):
    def git(*args, data=None):
        return subprocess.run(["git", "-C", repo, "-c", "gc.auto=0", *args], input=data,
                              stdout=subprocess.PIPE, check=True).stdout

    old_parent = new_parent = published
    number = max(context["publishedVersion"] + 1, context["firstVersion"])
    interval = f"{published}..{tip}" if published else tip
    for sha in git("rev-list", "--reverse", "--first-parent", interval).decode().splitlines():
        headers, message = git("cat-file", "commit", sha).split(b"\n\n", 1)
        pairs = [line.split(b" ", 1) for line in headers.split(b"\n")]
        parents = [value.decode() for key, value in pairs if key == b"parent"]
        if parents != ([old_parent] if old_parent else []):
            raise ValueError("unpublished chain has changed")
        fields = dict(pairs)
        origin = json.loads(git("show", f"{sha}:.projz/origin.json"))
        if (origin["format"] != "projz-origin-v1" or origin["version"] != number
                or origin["sourceAnchor"] != context["anchor"] or origin["sourceId"] != context["source"]
                or origin["directory"] != context["directory"]):
            raise ValueError("inconsistent unpublished version")
        previous_credit = fields.get(b"projz-source-credit")
        mapped = context["authors"].get(origin["author"])
        if mapped:
            credit = mapped.get("email") or mapped.get("name") or origin["author"]
        elif previous_credit is not None:
            credit = previous_credit.decode()
        else:
            name, rest = fields[b"author"].decode().rsplit(" <", 1)
            credit = name if origin["technicalAuthor"] else rest.split(">", 1)[0]
        raw = build_commit(email, fields[b"tree"].decode(), new_parent, origin["gitDate"],
                           number, credit, message, previous_credit)
        new_parent = git("hash-object", "-w", "-t", "commit", "--stdin", data=raw).decode().strip()
        old_parent = sha
        number += 1
    if old_parent != tip or number != context["exportedVersion"] + 1:
        raise ValueError("incomplete unpublished history")
    return new_parent


if __name__ == "__main__":
    if sys.argv[1] == "pending":
        print(rebuild_pending(*sys.argv[2:], json.load(sys.stdin)))
    elif sys.argv[1] == "new":
        sys.stdout.buffer.write(build_commit(*sys.argv[2:], sys.stdin.buffer.read()))
    else:
        sys.exit(2)
