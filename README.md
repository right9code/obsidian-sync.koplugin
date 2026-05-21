# KOReader Obsidian Sync Plugin

A premium, full-featured bidirectional synchronization plugin for [KOReader](https://github.com/koreader/koreader) to sync your Obsidian vaults with a WebDAV cloud storage server (such as Koofr, Nextcloud, ownCloud, etc.).

## Features

- 📂 **Multi-Vault Support**: Manage and configure multiple independent vaults. Each vault maintains its own local path, remote WebDAV credentials, excluded folders, and sync direction (Bidirectional, Download only, or Upload only).
- 🧹 **Automatic SDR Exclusion**: Intentionally filters and ignores all KOReader `.sdr` sidecar files/directories during sync cycles, keeping your Obsidian vault clean.
- ⚡ **Gesture Support**: Automatically registers global gesture actions for each configured vault so you can trigger a sync with a simple swipe, tap, or gesture combination.
- 🔄 **Automated & Interactive Conflict Strategy**:
  - **Interactive (Prompt)**: Ask what to do for each conflict.
  - **Prefer Local**: Local version overwrites remote.
  - **Prefer Remote**: Remote version overwrites local.
  - **Keep Both**: Renames the local file with a conflict timestamp and downloads the remote copy.
- 🔋 **Battery Safety Gate**: Skip automatic triggers if battery capacity falls below a configurable percentage (e.g., 15%) to preserve battery life. Manual syncs always bypass this check.
- 📁 **Max File Size Limit**: Set a size limit (in MB) to filter out large binary assets (such as heavy PDFs or images) from syncing.
- ⏱️ **Auto Sync Triggers**:
  - **Sync on Startup**: Trigger sync automatically when KOReader launches.
  - **Sync on Wake**: Trigger sync automatically when the device wakes up, with a configurable settle delay.
- 🔍 **WebDAV Account Import**: Instantly import URL and login credentials from KOReader's globally configured Cloud Storage services.
- 📜 **Sync History Viewer**: View detailed success, failure, download/upload counts, and timestamps of the last 5 sync cycles directly inside KOReader.

## Installation

1. Clone or download this repository.
2. Copy the `obsidian-sync.koplugin` folder into the `plugins/` directory of your KOReader installation:
   - **Kobo/Kindle/Android**: `<koreader-installation-dir>/plugins/obsidian-sync.koplugin/`
3. Restart KOReader.

## Configuration & Usage

1. Open KOReader's main menu, go to **Tools** (represented by the screwdriver/wrench icon), and select **Obsidian Sync**.
2. Go to **Manage vaults** -> **New Vault**.
3. Select **WebDAV Settings** to input your server credentials, or click **Import** to select from your preconfigured KOReader Cloud Storage accounts.
4. Set the **Local folder** to your Obsidian vault directory on your device.
5. Customize folders to exclude (e.g. `.obsidian`, `templates`), conflict strategies, and sync directions.
6. Configure automated triggers under **Auto sync triggers**.
7. Go to **Settings -> Device -> Gesture manager** inside KOReader to bind specific gesture actions (e.g., `obsidian_sync_vault_<vault_name>`) for fast manual triggers.

## License

This project is licensed under the Creative Commons Attribution-NonCommercial 4.0 International License (CC BY-NC 4.0). See the [LICENSE](LICENSE) file for details.
