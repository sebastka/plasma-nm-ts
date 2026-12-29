# plasma-nm-ts

> [!NOTE]
> This project was created with [Anthropic Claude Opus](https://www.anthropic.com/claude).

Tailscale profiles as NetworkManager VPN connections, so they show up in the KDE Plasma network applet (plasma-nm), one connection per Tailscale profile.

tailscaled keeps owning the tunnel, routes and DNS. The NetworkManager service plugin only switches profiles and toggles `WantRunning` through the tailscaled LocalAPI, then reports the `tailscale0` addresses to NetworkManager, with no routes, no DNS and `never-default`.

Two parts:

- `service/`: the NetworkManager VPN service plugin.
- `ui/`: the plasma-nm VPN plugin. The applet refuses to connect VPN types it has no plugin for, and the connection editor uses it to pick the account.

Status: prototype.

The plasma-nm plugin uses plasma-nm's private editor library (plasma-nm installs no headers for it), so it must be built against the plasma-nm source of the exact installed version. The NixOS module takes care of this by building the package from the system's nixpkgs.

## NixOS

```nix
# flake.nix
inputs.plasma-nm-ts = {
  url = "github:sebastka/plasma-nm-ts";
  inputs.nixpkgs.follows = "nixpkgs";
};

# configuration
imports = [ inputs.plasma-nm-ts.nixosModules.default ];
services.plasma-nm-ts.enable = true;
```

## Creating connections

In the Plasma network settings: add a connection, pick *Tailscale* under VPN and select the account. Accounts are added with `tailscale login`.

Or with `nmcli`, where `profile` accepts a profile ID, a profile name, a login name or a tailnet name (see `tailscale switch --list`):

```sh
nmcli connection add type vpn vpn-type tailscale con-name "Tailscale (private)" \
  vpn.data profile=karlsen.fr vpn.persistent yes
nmcli connection up "Tailscale (private)"
```

Optional `vpn.data` key: `interface` (default `tailscale0`).

tailscaled runs one profile at a time. Connecting another Tailscale connection switches tailscaled to its profile, and the previous connection disconnects itself without stopping Tailscale. Changes made outside NetworkManager (`tailscale down`, `tailscale switch`, an expired login) also disconnect the connection in NetworkManager.

The `nm-tailscale-sync` service covers the other direction: when Tailscale runs a profile whose connection is not active (`tailscale up`, `tailscale switch`, at boot), it activates that connection. The NixOS module enables it; set `services.plasma-nm-ts.sync = false` to disable it.

## Known limitations

- The account of an existing connection can still be changed in the editor, although creating a new connection is the intended way. plasma-nm doesn't tell VPN plugins whether a connection is new, so the plugin can't make the account read-only without also locking it in duplicated connections.
- The editor shows an IPv4 tab, which has no effect: Tailscale manages the addresses. plasma-nm adds it to every VPN connection, and plugins can't opt out.
- Logging in to a new Tailscale account isn't possible from the editor: use `tailscale login`.

## Development

```sh
nix build   # or, in the dev shell (nix develop, or direnv):
cmake -B build -DPLASMA_NM_SOURCE_DIR="$PLASMA_NM_SOURCE_DIR" && cmake --build build

# Service only, without the plasma-nm plugin
cmake -B build -DBUILD_PLASMA_NM_PLUGIN=OFF

# Exercise the LocalAPI path without NetworkManager (needs root or --operator)
./build/service/nm-tailscale-service --test-up <profile>
./build/service/nm-tailscale-service --test-down
./build/service/nm-tailscale-service --test-watch <profile>   # reports when a connection would drop

# Plugin logs
journalctl -u NetworkManager -f
journalctl -u nm-tailscale-sync -f
```

## CI and updates

[ci.yaml](.github/workflows/ci.yaml) lints (yamllint, actionlint, zizmor, shellcheck) and builds the package on x86_64 and aarch64, with warnings as errors and only if its derivation changed, on every pull request and every push to `master`. CodeQL analyses the C and C++ code and the workflows nightly.

[Renovate](renovate.json5) keeps the actions, linters and `flake.lock` current. It merges everything but majors by itself, at any time, once the required checks pass. Releases must be 3 days old, except security fixes.

## Repository settings

GitHub's settings for this repository are files: [settings.json](.github/repository/settings.json) (merge options, security features, Actions permissions) and [rulesets/](.github/repository/rulesets/) (pull requests, signed and linear history, the required checks, immutable release tags). They are applied by hand, with admin rights:

```sh
scripts/repo-settings.sh check   # what differs from the files
scripts/repo-settings.sh apply   # make GitHub match them
```

[repository.yaml](.github/workflows/repository.yaml) checks the rulesets nightly, and fails when GitHub no longer matches the files. The other settings need admin rights to read, so only `scripts/repo-settings.sh check` sees them.

## Releases

Releases are tags with release notes, without files: the plasma-nm plugin has to be built against the exact plasma-nm it runs with, which the NixOS module does.

Every commit on `master` that passes CI is published as a pre-release `v<version>-rc-<yyyymmdd.hhmm>-<commit>` (UTC). The 10 newest are kept, plus the promoted one. One of them is promoted to `stable` by hand:

```sh
gh workflow run promote.yaml                 # the newest candidate
gh workflow run promote.yaml -f tag=<tag>    # a given one, also to roll back
```

The flake input can follow either: `github:sebastka/plasma-nm-ts/stable`, or `github:sebastka/plasma-nm-ts/<tag>` to try a candidate. Without a tag, it follows `master`.

The version is declared in several files, which must agree: `scripts/check-version.sh` checks them.

## License

GPL-2.0-or-later, like plasma-nm. See [LICENSE](LICENSE).
