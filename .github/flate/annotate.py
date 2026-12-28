#!/usr/bin/env python3
"""Turn flate renders into check-run payloads that annotate a PR's changed manifests.

Prints one JSON payload per line: the first creates the check run, the rest update it.
"""

import argparse
import json
import re
import subprocess
from collections import Counter
from pathlib import Path, PurePosixPath

BATCH = 50  # annotations accepted per Checks API request
MESSAGE_LIMIT = 6000  # keeps a chart rewrite from burying the file it is attached to
TEXT_LIMIT = 65000  # Checks API allows 65535 characters
HUNK = re.compile(r"^@@ (?P<field>.*) @@\n# (?P<object>\S+)\n", re.M)


def changed_lines(base, head):
    """Map each changed manifest to its last changed line, or None if deleted."""
    diff = subprocess.run(
        ["git", "diff", "-U0", f"{base}...{head}", "--", "kubernetes"],
        capture_output=True, text=True, check=True,
    ).stdout
    files = {}
    path = None
    for line in diff.splitlines():
        if match := re.match(r"diff --git a/.* b/(.*)", line):
            path = match[1]
            files[path] = 1
        elif line == "+++ /dev/null":
            files[path] = None
        elif files.get(path) and (match := re.match(r"@@ -\S+ \+(\d+)(?:,(\d+))? @@", line)):
            files[path] = max(1, int(match[1]) + max(int(match[2] or 1) - 1, 0))
    return files


def object_id(change):
    parts = [change["apiVersion"], change["kind"], change.get("namespace"), change["name"]]
    return "/".join(part for part in parts if part)


def hunks(markdown):
    """Yield (object, field, body) for each hunk of `flate diff -o github`."""
    found = list(HUNK.finditer(markdown))
    for match, following in zip(found, found[1:] + [None]):
        body = markdown[match.end() : following.start() if following else None]
        yield match["object"], match["field"], body.strip("\n")


def key(resource):
    return resource.get("namespace", ""), resource["name"]


def load(directory, name):
    return json.loads((directory / name).read_text())


def collect(renders):
    """Return Kustomization paths, and rendered hunks tagged with their Kustomization."""
    paths = {
        key(ks): PurePosixPath(ks["path"]) for ks in load(renders, "kustomizations.json")
    }
    owners = {}
    for release in load(renders, "helmreleases.json"):
        labels = release["metadata"]["labels"]
        prefix = "kustomize.toolkit.fluxcd.io"
        owners[key(release["metadata"])] = (labels[f"{prefix}/namespace"], labels[f"{prefix}/name"])

    rendered = []
    for resource in ("kustomization", "helmrelease"):
        objects = {}
        for change in load(renders, f"{resource}.json")["changes"]:
            parent = key(change["parent"])
            owner = owners.get(parent) if resource == "helmrelease" else parent
            objects[object_id(change)] = owner
        for obj, field, body in hunks((renders / f"{resource}.md").read_text()):
            # The PR's own diff already shows an edited HelmRelease.
            if "/HelmRelease/" not in obj:
                rendered.append((objects.get(obj), obj, field, body))
    return paths, rendered


def scope(path, paths):
    """Kustomizations a file feeds, or None when it is shared by all of them."""
    file = PurePosixPath(path)
    above = [ks for ks, root in paths.items() if root in file.parents]
    if above:
        deepest = max(len(paths[ks].parts) for ks in above)
        return {ks for ks in above if len(paths[ks].parts) == deepest}
    return {ks for ks, root in paths.items() if file.parent in root.parents} or None


def describe(changes):
    lines = []
    previous = None
    for _, obj, field, body in changes:
        if obj != previous:
            lines += ["", "/".join(obj.split("/")[-3:])]
            previous = obj
        lines.append(f"  {field}")
        lines += [f"    {line}" for line in body.splitlines() if not line.startswith("! ±")]
    message = "\n".join(lines).strip()
    if len(message) > MESSAGE_LIMIT:
        message = message[:MESSAGE_LIMIT].rsplit("\n", 1)[0] + "\n… truncated, see the flate check"
    return message


def annotate(path, line, paths, rendered):
    owners = scope(path, paths)
    changes = [change for change in rendered if owners is None or change[0] in owners]
    count = len({change[1] for change in changes})
    if not count:
        title = "flate: no rendered change"
        message = "Nothing beyond version labels. Secrets and CRDs are not compared."
    elif owners is None:
        apps = Counter("/".join(change[0]) if change[0] else "unknown" for change in changes)
        title = f"flate: shared file, {count} rendered objects changed in this PR"
        message = "\n".join(f"{app}: {hits} field{'s' if hits > 1 else ''}" for app, hits in sorted(apps.items()))
    else:
        title = f"flate: {count} rendered object{'s' if count > 1 else ''} changed"
        message = describe(changes)
    return {
        "path": path, "start_line": line, "end_line": line,
        "annotation_level": "notice", "title": title, "message": message,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", required=True)
    parser.add_argument("--renders", required=True, type=Path)
    args = parser.parse_args()

    files = changed_lines(args.base, args.head)
    paths, rendered = collect(args.renders)
    annotations = [
        annotate(path, line, paths, rendered) for path, line in files.items() if line
    ]

    objects = len({change[1] for change in rendered})
    output = {
        "title": f"{objects} rendered objects changed by {len(files)} files",
        "summary": "Edits to HelmReleases themselves are left out; the PR diff shows them.",
    }
    if rendered:
        text = "\n\n".join(f"@@ {field} @@\n# {obj}\n{body}" for _, obj, field, body in rendered)
        if len(text) > TEXT_LIMIT:
            text = text[:TEXT_LIMIT].rsplit("\n", 1)[0]
            output["summary"] += " The diff below is truncated."
        output["text"] = f"``````diff\n{text}\n``````"

    for start in range(0, max(len(annotations), 1), BATCH):
        payload = {"output": output | {"annotations": annotations[start : start + BATCH]}}
        if start == 0:
            payload |= {"name": "flate render", "head_sha": args.head,
                        "status": "completed", "conclusion": "neutral"}
        print(json.dumps(payload))


if __name__ == "__main__":
    main()
