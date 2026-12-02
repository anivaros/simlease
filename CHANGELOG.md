# Changelog

Each release lists the changes to what other tools depend on: config keys, exit codes, command names and flags, environment variables, and the text of `status` output and other messages that scripts or agents read. Internal changes are listed only when they change behaviour.

The release workflow copies the section of a version into its GitHub release notes, and it refuses a tag whose version has no section here. Collect changes under `Unreleased`; when you cut a release, rename that heading to `## X.Y.Z` and start a new, empty `## Unreleased` above it (see "Releases" in the README). A tag is refused while `## Unreleased` lists anything.

## Unreleased

## 0.3.0

### Changed

- `update` (and `upgrade`) installs the latest GitHub release instead of the `main` branch: the default `SIMLEASE_UPDATE_URL` is now `https://github.com/anivaros/simlease/releases/latest/download/simlease`.
- `update` requires a checksum file at `$SIMLEASE_UPDATE_URL.sha256` (the first word is the hex SHA-256, in upper or lower case) and refuses, with exit 1, a download that does not match it. An override such as the old `raw.githubusercontent.com/.../main/bin/simlease` now fails, because the branch has no `.sha256` file. The URL must not end in a query string, since `.sha256` is appended to it.
- `reclaim-unleased` reports a failed shutdown instead of claiming success. When `simctl shutdown` fails or times out, or the device is not `Shutdown` afterwards, it prints `simlease: could not shut down <udid>; gc will try again`, does not print `simlease: reclaimed unleased <purpose> device <udid>`, keeps the boot marker and the device's logs, and exits non-zero: with `simctl`'s own exit status, `124` when the shutdown timed out, or `1` when `simctl` succeeded but the device is still running. Before, it printed the `reclaimed unleased` line and exited 0 in every case. `release` and `gc` are unchanged: they print the same warning, leave the device to a later `gc` and exit 0.

### Added

- Tagged releases. Each tag `vX.Y.Z` has a GitHub release with the assets `simlease`, `simlease.sha256`, `LICENSE` and `LICENSE.sha256`.

## 0.2.0

Never tagged. Two different scripts report 0.2.0: commit `4b26476` (merge of pull request #1) and the later `a5ca7fa`, which adds the `reclaim-unleased` change listed under 0.3.0. Changes since 0.1.0:

### Added

- Commands `resume <udid>` and `reboot <udid>` for a device held by the current session's live lease; both require an explicit `SIMLEASE_SESSION`.
- `update` (alias `upgrade`), which replaces the installed script, and `SIMLEASE_UPDATE_URL`.
- `heartbeat --all-mine [--purpose P]`; exits 4 when a lease is locked by another command.
- `status [--mine] [--purpose P]` filters, and `status --mine --print udid`, which prints the UDIDs of your live leases, one per line.
- Pool keys `sticky`, `on_owner_change` (`none` or `erase`) and `prepare`. A sticky pool without erase prints `simlease: note: <name> (<udid>) is yours now. <session> used it before and no longer holds it, so it may have leftover apps, logins and settings. Change or remove whatever you need.` on stderr. A sticky pool hands out other sessions' free devices least recently used first.
- Environment variables `SIMLEASE_PREPARE_TIMEOUT`, `SIMLEASE_RESTART_PAUSE_SECONDS`, `SIMLEASE_SIM_DEVICES_DIR`, `SIMLEASE_SIM_LOGS_DIR`.
- Exit code 1: update failed. A failed tool such as `jq` or `simctl` can also end a run with its own exit code.

### Changed

- A pool owns only devices named `<name_prefix> <N>`, not every name that starts with the prefix.
- The health probe is `simctl listapps` instead of `spawn`.
- Shutting a device down (release in a `shutdown` pool, `restore` for devices simlease booted, the `gc` sweep, `reclaim-unleased`) also removes its logs and temp files.
- `gc`: a stale lease whose app still runs is kept for one more TTL; auto-created devices are deleted only when shut down, and their TTL counts from the last release.
- `config.example.json`: the `visual` pool releases with `shutdown` instead of `keep-booted`.

## 0.1.0

First version.
