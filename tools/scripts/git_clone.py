#!/usr/bin/env python3
"""Tool: git_clone. Clone a Git repository without invoking a shell."""
import json
import os
import subprocess
import sys

MAX_OUTPUT = 128 * 1024


def derived_destination(url):
    cleaned = url.rstrip("/")
    name = os.path.basename(cleaned)
    if name.endswith(".git"):
        name = name[:-4]
    return name or "."


def main():
    try:
        args = json.loads(sys.argv[1])
    except (IndexError, json.JSONDecodeError) as e:
        print(json.dumps({"ok": False, "error": f"invalid arguments: {e}"}))
        return

    url = args.get("url")
    if not isinstance(url, str) or not url.strip():
        print(json.dumps({"ok": False, "error": "url is required"}))
        return
    url = url.strip()
    if url.startswith("-"):
        print(json.dumps({"ok": False, "error": "url must not start with '-'"}))
        return

    destination = args.get("destination")
    if destination is not None:
        if not isinstance(destination, str) or not destination.strip():
            print(json.dumps({"ok": False, "error": "destination must be a non-empty string"}))
            return
        destination = destination.strip()
        if destination.startswith("-"):
            print(json.dumps({"ok": False, "error": "destination must not start with '-'"}))
            return
    else:
        destination = derived_destination(url)

    branch = args.get("branch")
    if branch is not None:
        if not isinstance(branch, str) or not branch.strip():
            print(json.dumps({"ok": False, "error": "branch must be a non-empty string"}))
            return
        branch = branch.strip()
        if branch.startswith("-"):
            print(json.dumps({"ok": False, "error": "branch must not start with '-'"}))
            return

    depth = args.get("depth")
    if depth is not None:
        try:
            depth = int(depth)
        except (TypeError, ValueError):
            print(json.dumps({"ok": False, "error": "depth must be a positive integer"}))
            return
        if depth < 1:
            print(json.dumps({"ok": False, "error": "depth must be a positive integer"}))
            return

    cmd = ["git", "clone"]
    if branch:
        cmd += ["--branch", branch]
    if depth is not None:
        cmd += ["--depth", str(depth)]
    cmd += ["--", url]
    if destination:
        cmd += [destination]

    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    except subprocess.TimeoutExpired:
        print(json.dumps({"ok": False, "error": "git clone timed out"}))
        return
    except Exception as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return

    out = (proc.stdout or "") + (proc.stderr or "")
    truncated = False
    if len(out) > MAX_OUTPUT:
        out = out[:MAX_OUTPUT] + "\n...(output truncated)"
        truncated = True

    print(json.dumps({"ok": True, "data": {
        "url": url,
        "destination": destination,
        "output": out,
        "exit_code": proc.returncode,
        "truncated": truncated,
    }}))


if __name__ == "__main__":
    main()
