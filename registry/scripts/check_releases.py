"""Compare GitHub releases with the local registry. Read-only unless --sync-issue."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess

PROJECTS = {
    "valkey": "valkey-io/valkey",
    "json": "valkey-io/valkey-json",
    "bloom": "valkey-io/valkey-bloom",
    "search": "valkey-io/valkey-search",
}
TITLE = "Stable releases missing from the Valkey.app registry"
MARKER = "<!-- valkey-app:release-tracker -->"
REGISTRY = Path(__file__).resolve().parents[1] / "registry.json"


def pages(endpoint):
    result = subprocess.check_output([
        "gh", "api", "--paginate", "--slurp", endpoint
    ])
    return [item for page in json.loads(result) for item in page]


def version(tag):
    match = re.fullmatch(r"v?([0-9]+\.[0-9]+\.[0-9]+)", tag)
    if not match:
        raise ValueError(f"Invalid version: {tag}")
    return tuple(map(int, match[1].split(".")))


def missing(project, entries, releases):
    known = {version(entry["version"]) for entry in entries}
    if not known:
        raise ValueError(f"No registry baseline for {project}")
    latest = max(known)
    floors = {}
    for number in known:
        line = number[:2]
        floors[line] = min(number, floors.get(line, number))

    candidates = {}
    for release in releases:
        if release["draft"] or release["prerelease"]:
            continue
        tag = release["tag_name"]
        try:
            number = version(tag)
        except ValueError:
            continue
        # Keep internal gaps even after a later patch ships. Unknown older
        # lines and patches below a line's first packaged version are history.
        floor = floors.get(number[:2], latest) if project == "valkey" else latest
        if number > floor and number not in known:
            if number not in candidates or not tag.startswith("v"):
                candidates[number] = tag
    return [candidates[key] for key in sorted(candidates)]


def report(registry, repo):
    rows = []
    for project, upstream in PROJECTS.items():
        if project == "valkey":
            entries = registry["versions"]
            workflow = "publish-valkey"
        else:
            entries = [m for m in registry["modules"] if m["name"] == project]
            workflow = "publish-module"
        releases = pages(f"repos/{upstream}/releases?per_page=100")
        for tag in missing(project, entries, releases):
            source = f"https://github.com/{upstream}/releases/tag/{tag}"
            action = f"https://github.com/{repo}/actions/workflows/{workflow}.yml"
            rows.append(f"| {project} | [{tag}]({source}) | [{workflow}]({action}) |")
    if not rows:
        return ""
    return "\n".join([
        MARKER, "Review each release before running its publish workflow manually.",
        "Use the numeric version without a leading v. This issue is maintained automatically.",
        "", "| Project | Upstream release | Workflow |", "| --- | --- | --- |", *rows
    ])


def write(endpoint, method, **fields):
    subprocess.run(["gh", "api", "--silent", "--method", method, endpoint, "--input", "-"],
                   input=json.dumps(fields), text=True, check=True)


def sync_issue(repo, body):
    endpoint = f"repos/{repo}/issues"
    issues = pages(f"{endpoint}?state=all&per_page=100")
    tracker = next((i for i in issues if "pull_request" not in i
                    and i["user"]["login"] == "github-actions[bot]"
                    and (i["body"] or "").startswith(MARKER)), None)
    if not tracker:
        if body:
            write(endpoint, "POST", title=TITLE, body=body)
        return

    target = f'{endpoint}/{tracker["number"]}'
    if not body:
        if tracker["state"] == "open":
            write(target, "PATCH", state="closed", body=MARKER + "\nRegistry up to date.")
    elif tracker["state"] != "open" or tracker["body"] != body:
        write(target, "PATCH", state="open", body=body)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sync-issue", action="store_true")
    args = parser.parse_args()
    repo = os.environ.get("GITHUB_REPOSITORY", "alhassanaraouf/Valkey.app")
    body = report(json.loads(REGISTRY.read_text()), repo)
    print(body or "Registry up to date.")
    if args.sync_issue:
        sync_issue(os.environ["GITHUB_REPOSITORY"], body)
