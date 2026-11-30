# Hangar

A Mac app that turns a fresh Apple Silicon Mac into a set of GitHub Actions self-hosted runners ("bays"), with Docker and caches, in one window instead of terminal windows.

## What it does

1. **Connect** – organization and a token that can manage self-hosted runners (kept in `~/.hangar/token`, mode 600).
2. **Hardware test** – CPU, disk and network benchmark, Xcode Command Line Tools check, and a recommended number of bays:
   one per 2 performance cores, 5 GB of memory per bay with Docker (6 GB kept for macOS), 25 GB of disk per bay.
3. **Name** – bays are `<mac-name>-1 … -N`. Names stay the same, so Docker volumes and caches stay warm.
4. **Docker** – Colima (downloaded into `~/.hangar/tools`), an existing Docker, or none. Bays with Docker get the `docker` label.
5. **Launch** – downloads the GitHub runner, registers each bay and starts it. Optionally keeps the Mac awake (also with the lid closed).

The dashboard shows each bay (current job, elapsed time, recent results, CPU and memory), host gauges, Docker usage, caches with clean buttons, and GitHub status. A menu bar item shows running bays.

## How it runs

| Part | Where |
|---|---|
| Runners | `~/.hangar/runners/<name>`, launchd agents `com.hangar.runner.<name>` (keep running when the app is closed, start at login) |
| Docker | Colima as launchd agent `com.hangar.colima` (`--vm-type vz --mount-type virtiofs`) |
| Shared caches | `~/.hangar/cache` (tool cache via `AGENT_TOOLSDIRECTORY`, Composer via `CI_COMPOSER_CACHE`) |
| Config | `~/.hangar/config.json` |
| Sleep | `pmset -c sleep 0` and `pmset -a disablesleep 1` (one admin prompt) |

Jobs run as the logged-in user, one job at a time per bay. Use it only for private repositories you trust, preferably on a Mac that is only for runners.

## Updates

Push a tag (`git tag v1.2.0 && git push origin v1.2.0`). The Release workflow builds `Hangar.zip` and publishes a GitHub Release. Installed apps check every 6 hours, verify the SHA-256 of the download, replace themselves and restart. The bays keep running during an update.

## Build

```bash
./build.sh          # dist/Hangar.app and dist/Hangar.zip
```

Requires Xcode / Swift 6 toolchain, Apple Silicon, macOS 14+. The app is ad-hoc signed: on another Mac, open it once via System Settings › Privacy & Security › Open Anyway. Set `HANGAR_SIGN_IDENTITY` to a Developer ID identity to avoid that.

Debug helpers: `HANGAR_DEMO=1` shows sample data, `HANGAR_SETUP_STEP=hardware|name|docker|launch` opens a setup step, `HANGAR_SNAPSHOT=out.png` saves a screenshot and quits.
