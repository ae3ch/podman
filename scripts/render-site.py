#!/usr/bin/env python3
"""Records a published version and renders the start page and the GitHub release notes.

Usage: scripts/render-site.py <site dir> <version> <components file> <release notes file>

<site dir>/versions.json is the history: every version with the day it was published. It grows by
one entry per version; the page shows all of them, also those the apt repository no longer keeps.
"""
import datetime
import html
import json
import pathlib
import sys

REPO = "https://github.com/ae3ch/podman"
UPSTREAM = {
    "podman": "https://github.com/podman-container-tools/podman",
    "netavark": "https://github.com/containers/netavark",
    "aardvark-dns": "https://github.com/containers/aardvark-dns",
    "crun": "https://github.com/containers/crun",
}

site, version, components_file, notes_file = sys.argv[1:5]
site = pathlib.Path(site)
components = {}
for line in pathlib.Path(components_file).read_text().splitlines():
    name, tag = line.split()[:2]
    components[name] = tag

history_file = site / "versions.json"
history = json.loads(history_file.read_text()) if history_file.exists() else []
if all(entry["version"] != version for entry in history):
    today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    history.insert(0, {"version": version, "date": today, "components": components})
    history_file.write_text(json.dumps(history, indent=2) + "\n")


def day(iso):
    d = datetime.date.fromisoformat(iso)
    return f"{d.day} {d:%B %Y}"


def release(v):
    return f"{REPO}/releases/tag/{v}"


rows = []
for entry in history:
    v = entry["version"]
    cells = [f'<a href="{html.escape(release(v))}">{html.escape(v)}</a>',
             f'<time datetime="{entry["date"]}">{day(entry["date"])}</time>']
    cells += [html.escape(entry["components"][name].removeprefix("v")) for name in UPSTREAM]
    in_apt = any((site / "pool/main/p/podman").glob(f"podman_{v}_*.deb"))
    cells.append("yes" if in_apt else "no")
    rows.append("<tr>" + "".join(f"<td>{c}</td>" for c in cells) + "</tr>")

latest = history[0]
template = (pathlib.Path(__file__).parent.parent / "pages/index.html").read_text()
for key, value in {
    "@LATEST@": html.escape(latest["version"]),
    "@LATEST_URL@": html.escape(release(latest["version"])),
    "@LATEST_DATE@": day(latest["date"]),
    "@VERSIONS@": "\n".join(rows),
}.items():
    if key not in template:
        sys.exit(f"pages/index.html has no {key}")
    template = template.replace(key, value)
(site / "index.html").write_text(template)

notes = ["| Component | Version |", "| --- | --- |"]
for name, tag in components.items():
    url = UPSTREAM.get(name)
    notes.append(f"| {name} | " + (f"[{tag}]({url}/releases/tag/{tag})" if url else tag) + " |")
notes += [
    "",
    "Built from the signed upstream tags and tested in a fresh Debian 13 VM. Install it from the "
    "[apt repository](https://ae3ch.github.io/podman/):",
    "",
    "```sh",
    f"sudo apt install podman={version}",
    "```",
    "",
    "Check where a downloaded package was built:",
    "",
    "```sh",
    f"gh attestation verify podman_{version}_amd64.deb -R ae3ch/podman",
    "```",
]
pathlib.Path(notes_file).write_text("\n".join(notes) + "\n")
