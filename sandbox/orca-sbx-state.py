"""Reads `sbx` JSON from stdin for the launch scripts.

    sbx ls --json            | python3 orca-sbx-state.py roots <sandbox>
    sbx ls --json            | python3 orca-sbx-state.py mount-source <sandbox> <path-in-sandbox>
    sbx ls --json            | python3 orca-sbx-state.py sandbox-id <sandbox>
    sbx ls --json            | python3 orca-sbx-state.py sandbox-status <sandbox>
    sbx policy ls <s> --json | python3 orca-sbx-state.py localhost-rules
    orca ... --json          | python3 orca-sbx-state.py json-first <dotted.path>...

roots:           writable host folders mounted in the sandbox, one per line.
mount-source:    host folder mounted at <path-in-sandbox>; nothing if there is none.
sandbox-id:      the id sbx gave the sandbox (what orca-sbx records as proof it created it).
sandbox-status:  the status sbx reports for the sandbox (`running`, `stopped`); nothing if unknown.
json-first:      the first of the dotted paths (`result.launch.outcome.handle`) that holds a
                 non-empty string or integer; exit 3 when none does. Used by orca-sbx-worker.
localhost-rules: `localhost:<port>` resources of rules scoped to that sandbox, one per line.

Exits 3 when the sandbox is not in the listing.
"""
import json
import re
import sys


def parse_mount(mount):
    """`host[:container][:ro]` -> (host, container, read_only)."""
    read_only = mount.endswith(":ro")
    if read_only:
        mount = mount[: -len(":ro")]
    host, _, container = mount.partition(":")
    return host, container or host, read_only


def find_sandbox(listing, name):
    for sandbox in listing:
        if sandbox.get("name") == name:
            return sandbox
    sys.exit(3)


def json_first(data, paths):
    for path in paths:
        value = data
        for key in path.split("."):
            value = value.get(key) if isinstance(value, dict) else None
        if isinstance(value, bool):
            continue
        if isinstance(value, (str, int)) and str(value).strip():
            return str(value)
    return None


def main():
    command = sys.argv[1]
    data = json.load(sys.stdin)
    if command == "json-first":
        found = json_first(data, sys.argv[2:])
        if found is None:
            sys.exit(3)
        print(found)
    elif command == "sandbox-status":
        print(find_sandbox(data, sys.argv[2]).get("status") or "")
    elif command == "roots":
        mounts = find_sandbox(data, sys.argv[2]).get("mounts") or []
        for host, _, read_only in map(parse_mount, mounts):
            if not read_only:
                print(host)
    elif command == "mount-source":
        mounts = find_sandbox(data, sys.argv[2]).get("mounts") or []
        for host, container, _ in map(parse_mount, mounts):
            if container == sys.argv[3]:
                print(host)
    elif command == "sandbox-id":
        print(find_sandbox(data, sys.argv[2]).get("id") or "")
    elif command == "localhost-rules":
        for rule in data.get("rules", []):
            if rule.get("scope") == "global" or rule.get("applies_to") == "all":
                continue
            for resource in rule.get("resources") or []:
                if re.fullmatch(r"localhost:\d+", resource):
                    print(resource)
    else:
        sys.exit(f"orca-sbx-state: unknown command {command}")


main()
