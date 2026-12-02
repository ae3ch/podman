# podman

Current Podman for Debian 13, built automatically from signed upstream release tags, tested in a
fresh Debian 13 VM, and published as a signed apt repository. Made because
Debian 13 ships Podman 5.4.2 and crun 1.21 and leaves their security fixes open for months.

One package, `podman`, contains:

| Component | From |
| --- | --- |
| Podman, Quadlet, rootlessport | `podman-container-tools/podman`, tag signed by a key of `containers/release-keys` |
| netavark, aardvark-dns | `containers/netavark`, `containers/aardvark-dns`, same keys |
| crun | `containers/crun`, tag signed by its maintainers (`keyring/crun/`) |
| `seccomp.json`, `containers.conf`, `storage.conf`, `policy.json`, `registries.conf` | the `go.podman.io/common`, `image` and `storage` module versions of Podman's `go.sum` |

It replaces Debian's `podman`, `netavark`, `aardvark-dns`, `crun` and
`golang-github-containers-common`. `conmon`, `catatonit` and the shared libraries stay Debian's,
`passt` comes from `trixie-backports`. Debian's open CVEs in those are watched (below).

## How a release happens

`release.yml`, every six hours:

1. `scripts/upstream.sh` looks for new stable releases. A new **major** version is not taken; it
   sends a notice, and a person runs the workflow with `allow_major` after reading the release notes.
2. `scripts/fetch-sources.sh` clones each tag and stops unless it is an annotated tag, signed by a
   key of `keyring/<component>/`, pointing at the commit `versions.env` names.
3. `scripts/build.sh` builds in `debian:trixie` (pinned by digest) with Go and Rust from
   `trixie-backports`, and packages the result. The package is checksummed before anything runs it.
4. `tests/vm.sh` boots a fresh Debian 13 cloud image under KVM and runs `tests/in-vm.sh`: an upgrade
   from Debian's Podman and from the last published release, versions, bridge and internal networks
   with DNS, Quadlet with the keys of the production files (`Memory=`, `Notify=healthy`, secrets,
   `UserNS=auto`), socket activation, the signature policy (signed accepted, unsigned and moved
   tags rejected), and everything again after a reboot.
5. Only then: build provenance attestation, a GitHub release tagged with the exact package version
   (`6.2.1-2`), signed apt indexes, push to `gh-pages`. The last five versions stay in the apt
   repository, so a host can go back; the [start page](https://ae3ch.github.io/podman/) lists every
   version with the day it was published (`versions.json`, written by `scripts/render-site.py`).

Any failure publishes nothing and sends an alert.

`watch.yml`, hourly: ntfy answers, the release workflow had a success within two days, the health
URLs answer, the apt signing key does not expire within 60 days, new open CVEs in Debian 13's
`conmon`, `passt`, `catatonit`, `libseccomp` and `shadow` (daily), and it keeps the scheduled
workflows from being disabled after 60 days without commits.

## On a host

```sh
git clone https://github.com/ae3ch/podman && cd podman
sudo install -m 0644 host/host-alert.conf.example /etc/host-alert.conf      # then edit
sudo install -m 0600 /dev/stdin /etc/host-alert.token <<<'<ntfy publish token>'
sudo install -m 0644 host/podman-upgrade-check.conf.example /etc/podman-upgrade-check.conf  # then edit
sudo host/install.sh
```

`install.sh` adds the repository with its key, pins `podman` to it, and turns on
unattended-upgrades for Debian's security and point releases, `trixie-backports` and this
repository, with a reboot at 03:30 when one is needed. After every apt run,
`podman-upgrade-check` looks whether the podman package changed; if so it runs
`podman system migrate` for the listed users, restarts their units and runs the health check. A
failed check installs the last good version again, holds it until a newer release is published,
and alerts. A failed apt run alerts too.

## Secrets and settings

| Name | Kind | What |
| --- | --- | --- |
| `APT_SIGNING_KEY_PRIVATE` | secret of the `release` environment | the private key of `keyring/apt/ae3ch-podman.asc`, no passphrase |
| `NTFY_TOKEN` | repository secret | ntfy access token that may only publish to the alert topic |
| `NTFY_URL` | repository variable | ntfy server and topic, e.g. `https://ntfy.example.com/alerts` |
| `HEALTH_URLS` | repository variable | URLs checked hourly, separated by spaces |

The `release` environment admits the branch `main` only.

## By hand

```sh
scripts/fetch-sources.sh src
scripts/build-in-container.sh src out            # Docker; CONTAINER_RUNTIME=podman works too
tests/vm.sh out/podman_*_amd64.deb               # on Linux with KVM
```

The packaging scripts are under the MIT license (`LICENSE`); Podman and the other components keep
their own licenses (Apache-2.0, GPL-2.0-or-later for crun).
