#!/usr/bin/env python3
"""Lists the open CVEs of Debian 13 in the packages the hosts take from Debian for containers.

Reads the Debian security tracker's JSON and prints one line per open issue, sorted, as
"<source package> <CVE> <urgency>". The watch workflow compares this with watch/debian-open.txt
and alerts on new lines. Usage: scripts/debian-open.py [tracker.json]
"""

import json
import sys
import urllib.request

# Container pieces the package takes from Debian: conmon, passt, catatonit, libseccomp and the
# subordinate ID tools (shadow). Podman, netavark, aardvark-dns and crun are built here. The rest
# of the system (kernel, systemd, libc, ...) is Debian's job: its fixes come as security updates,
# which unattended-upgrades installs, and the kernel always has hundreds of open entries.
PACKAGES = ["conmon", "passt", "catatonit", "libseccomp", "shadow"]
RELEASE = "trixie"
URL = "https://security-tracker.debian.org/tracker/data/json"


def main() -> int:
    if len(sys.argv) > 1:
        with open(sys.argv[1], "rb") as f:
            data = json.load(f)
    else:
        with urllib.request.urlopen(URL, timeout=120) as response:
            data = json.load(response)
    lines = []
    for package in PACKAGES:
        for cve, issue in data.get(package, {}).items():
            release = issue.get("releases", {}).get(RELEASE)
            if not release or release.get("status") != "open":
                continue
            urgency = release.get("urgency", "not yet assigned")
            if urgency in ("unimportant", "end-of-life"):
                continue
            lines.append(f"{package} {cve} {urgency.replace(' ', '-')}")
    print("\n".join(sorted(lines)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
