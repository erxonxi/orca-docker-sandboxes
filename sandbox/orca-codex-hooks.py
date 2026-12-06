"""Prints the Orca entries of a Codex hooks.json, dropping the hooks of other tools.

    python3 orca-codex-hooks.py <hooks.json>

Orca marks its hook commands with `orca-agent-hook-form`; the rest belong to the person's other
tools and run host paths the sandbox does not have.
"""
import json
import sys

ORCA_MARK = "orca-agent-hook-form"


def orca_hooks(groups):
    kept = []
    for group in groups:
        commands = [hook for hook in group.get("hooks", []) if ORCA_MARK in hook.get("command", "")]
        if commands:
            kept.append({**group, "hooks": commands})
    return kept


def main():
    path = sys.argv[1]
    try:
        with open(path, encoding="utf-8") as source:
            config = json.load(source)
        events = {event: orca_hooks(groups) for event, groups in config.get("hooks", {}).items()}
    except (OSError, ValueError, AttributeError, TypeError) as error:
        sys.exit(f"orca-sbx: cannot use the Codex hooks in {path}: {error}")
    print(json.dumps({**config, "hooks": {event: groups for event, groups in events.items() if groups}}, separators=(",", ":")))


main()
