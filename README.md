# Jellyfin Manager

A single Bash script to install and run a **Jellyfin** media server on
Docker: one menu (or one command) for the server, media storage,
hardware acceleration, backups and more.

## Requirements

- Debian, Fedora or Arch

## Installation

```bash
git clone https://github.com/miqcasrag/jellyfin-manager.git
cd jellyfin-manager
chmod +x jellyfin-manager.sh
./jellyfin-manager.sh
```

Then go to **Setup > Install**.

## Usage

```bash
./jellyfin-manager.sh              # main menu
./jellyfin-manager.sh server       # start/stop, status, logs, backup, restore
./jellyfin-manager.sh media        # media storage and library folders
./jellyfin-manager.sh hardware     # hardware acceleration
./jellyfin-manager.sh sleep        # AutoSleep
./jellyfin-manager.sh backup       # AutoBackup
./jellyfin-manager.sh setup        # install, update, uninstall
```

Run `./jellyfin-manager.sh <section> --help` for each section's commands.

## Features

### 1. Server
- Start, stop, restart, status (also shown on the main menu) and logs.
- Manual backup and restore.

### 2. Media
- Pick a partition and mount it automatically by UUID, or use a path
  that is already mounted. If the disk drops off and comes back, it is
  mounted again automatically.
- Change the folders of each library, keeping the rest of its settings.
- Refresh images: download posters and fanart again, or the
  missing actor photos (both offered after restoring a backup without
  artwork).

### 3. Hardware
Auto-detects the GPU (Intel, AMD or NVIDIA), sets up the container and
applies the best transcoding settings inside Jellyfin. Falls back to CPU
when no GPU is available. Includes diagnostics.

### 4. AutoSleep
Pauses Jellyfin when nobody is watching and wakes it up within a few
seconds when someone connects. It never pauses Jellyfin in the middle of
a scheduled task, and moves Jellyfin's daily tasks to right after the
backup, when it is awake.

### 5. AutoBackup
Scheduled backups (default daily at 08:30, last 30 kept) with optional
upload to the cloud through rclone (default folder `Jellyfin-Backups`,
last 10 kept).

### 6. Setup
- **Install** — a new install, or **restore from a backup** (from a file
  or from rclone).
- **Update** — the script itself (from GitHub) and the Jellyfin image,
  asking before each one, keeping your settings. The main menu checks
  for updates every time it opens (in the background) and shows what's
  new, also in Setup; without a connection the check is skipped.
- **Uninstall** — full removal that leaves nothing behind, with an
  optional final backup.

## Backups

Each backup is one file in `backups/`:

- `jellyfin-<date>.tar.gz` — users, libraries, watch history, settings
  and plugins

Downloaded artwork is not included by default (it can be enabled in
AutoBackup > Configure). The archive contains the Jellyfin API key: keep
it private. AutoSleep and AutoBackup settings and the hardware
acceleration are not included; on restore, the hardware is detected
again and the library folders can be changed from Media > Libraries.

## Disclaimer

This script was written with the help of an AI assistant. Review it
before running it on your system and use it at your own risk.
