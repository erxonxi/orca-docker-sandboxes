"""Reads `sbx` JSON from stdin for the launch scripts.

    sbx ls --json            | python3 orca-sbx-state.py roots <sandbox>
    sbx ls --json            | python3 orca-sbx-state.py mount-source <sandbox> <path-in-sandbox>
    sbx ls --json            | python3 orca-sbx-state.py sandbox-id <sandbox>
    sbx policy ls <s> --json | python3 orca-sbx-state.py localhost-rules

roots:           writable host folders mounted in the sandbox, one per line.
mount-source:    host folder mounted at <path-in-sandbox>; nothing if there is none.
sandbox-id:      the id sbx gave the sandbox (what orca-sbx records as proof it created it).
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


def main():
    command = sys.argv[1]
    data = json.load(sys.stdin)
    if command == "roots":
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
