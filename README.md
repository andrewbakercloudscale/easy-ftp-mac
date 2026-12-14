# CloudScale Easy FTP

Written and designed by [Andrew Baker](https://github.com/andrewbakercloudscale), Group Chief Information Officer at [Capitec Bank](https://www.capitecbank.co.za/). Blog: [andrewbaker.ninja](https://andrewbaker.ninja/). LinkedIn: [andrew-baker-ninja](https://www.linkedin.com/in/andrew-baker-ninja/).

A free, native macOS file-transfer app for SFTP, SCP, FTPS, S3 and WebDAV: your Mac on the left, a server on the right, one workspace per tab, with safety on by default.

<a href="https://github.com/andrewbakercloudscale/easy-ftp-mac/releases/latest/download/CloudScale-Easy-FTP.zip"><img src="docs/download-button.svg" alt="Download for Mac" width="236" height="52"></a>

Signed and notarised by Apple. Unzip it and move **CloudScale Easy FTP** to Applications.

**Or install** (macOS 14+, Apple silicon) with one line in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/easy-ftp-mac/main/install.sh | bash
```

It runs [install.sh](install.sh): downloads the latest release, checks its signature, installs it to Applications and opens it. Run it again any time to update.

**User guide:** [cloudscale.consulting/easy-ftp](https://cloudscale.consulting/easy-ftp/)

**Read the story behind it:** [CloudScale Easy FTP: a free, native Mac SFTP and FTPS client](https://andrewbaker.ninja/2026/12/09/cloudscale-easy-ftp-free-native-mac-sftp-ftps-client/)

![Dark mode: a UAT tab and a PROD tab, Mac on the left, host on the right, favourite folders under each path bar, Folder Sync on, and the transfer queue](docs/screenshots/hero.png)

## Features

- **Protocols:**
  - SFTP
  - legacy SCP, including SCP-only servers
  - FTPS, explicit and implicit
  - plain FTP, only after you acknowledge it is unencrypted for that host
  - **S3-compatible storage**: AWS S3, Backblaze B2, Cloudflare R2, Wasabi, MinIO. Signed with SigV4 over HTTPS; buckets at the top level, folders as prefixes, large files uploaded in parts (an interrupted one is aborted so no parts are left billing)
  - **AWS profiles and SSO:** an S3 host can sign in with a profile from `~/.aws/config` instead of a key and secret:
    - IAM Identity Center (SSO): Easy FTP opens AWS's sign-in page in your browser and shows the code to check. It renews the sign-in and the short-lived role keys while you work, and uses an `aws sso login` sign-in while it lasts.
    - `credential_process`, and keys (with or without a session token) in `~/.aws/credentials`.
    - The sign-in is kept in your Keychain. Easy FTP never writes to `~/.aws`. Profiles that take on another role (`role_arn`) are not supported yet.
  - **WebDAV** over HTTPS: Nextcloud, ownCloud, Synology and other NAS boxes, Apache, IIS
  - **ProxyJump**: SSH aliases that jump through bastions (`ProxyJump a,b`) work, as do ProxyCommand aliases
- **Trust and sign-in:**
  - SSH host keys are pinned by SHA-256, and a changed key is blocked until you type REPLACE.
  - FTPS, S3 and WebDAV certificates and host names are always verified, with no fallback to plain FTP or HTTP. A private CA can be added per host.
  - ProxyJump hops are reached by your own `ssh` in batch mode, so their host keys are checked against `~/.ssh/known_hosts`.
  - Passwords and passphrases are kept in the Keychain only.
  - Production hosts (tag `PROD` or `LIVE`, or colour red) ask before every connect.
  - **Require Touch ID to connect** (Settings → Security): every sign-in to any server needs your fingerprint first. It is stored in the Keychain, and turning it off needs Touch ID too.
- **Transfers:**
  - Upload sits under the Mac pane, Download under the host pane.
  - Folder uploads are sized first. If a folder has subfolders, you choose **Upload with Subfolders** or **Top Level Only**.
  - You are warned before transfers above a size you choose (default 1 GB), and before downloads that will not fit on the Mac.
  - The queue has per-host limits, retries and resume.
  - When a file already exists you choose Skip, Keep Both or Replace.
  - **Temporary names (on by default):** uploads are written as a hidden `.name.easyftp-xxxx.part` file and renamed only once complete and size-checked, so web servers, file watchers and import scripts never pick up a half-written file. A replaced file is kept aside until the new one is in place. Turn it off in Settings → Transfers → Uploading for servers that refuse renames.
  - **SHA-256 verification (on by default):** after each SFTP or SCP transfer the host hashes its copy (`sha256sum` or `shasum`) and Easy FTP compares it with the Mac's, before the upload is renamed into place. A mismatch removes the copy and replaces nothing. Hosts without a hash tool, FTP(S), S3 and WebDAV are checked by size, and the queue says which check ran.
  - Optional: double-click a file to upload or download it.
  - **Drag to Finder:** drag files or folders from the host pane onto Finder or the Desktop. They download through the queue, then land where you dropped them.
- **Editing on a host:**
  - Right-click a host file → **Edit** (your default app) or **Edit With** (any app that opens it). Every save uploads it again, with a temporary name.
  - Before each upload Easy FTP checks the host copy has not changed since you opened it, and asks before replacing someone else's change.
  - Hosts tagged PROD ask before editing starts. Files over 50 MB are refused.
  - **Permissions…** sets owner, group and everyone-else read, write and execute, or an octal value such as 644 (SFTP and FTP servers with SITE CHMOD).
- **SSH tools** (SSH chip in the host header, or the Go menu; SFTP and SCP hosts):
  - **Open in Terminal** (⌃⌘T): a Terminal window signed in to the host with macOS's own `ssh`, already in the folder open on the host. SSH aliases, keys and ProxyJump from `~/.ssh/config` apply; a password is asked for in the terminal. Any app that runs `.command` scripts (iTerm, for one) can be chosen in Settings → General. ⇧⌃⌘T opens the Mac folder instead.
  - **Run Command** (⌃⌘E): keep commands with each host (restart a service, tail a log, check disk space) and run them with one click from the SSH menu. Output streams into a sheet, with the exit status, Copy and Stop. A command can run in the folder open on the host. Production hosts ask first. Commands run without a terminal, so anything that asks questions belongs in Open in Terminal.
  - **Tunnels:** saved port forwards per host, started and stopped from a sheet or whenever a tab connects: a Mac port through the host (`-L`), a host port back to this Mac (`-R`) or a SOCKS proxy (`-D`). They run with macOS's `ssh`, listen on 127.0.0.1 only, check the host key against `~/.ssh/known_hosts`, and say in plain words why one stopped. A password or key passphrase is handed over once through a private `SSH_ASKPASS` file, never on a command line. The SSH chip shows how many are running; quitting Easy FTP stops them.
- **Deleting on a host:**
  - Servers have no Bin. By default, what you delete is first downloaded to the macOS Bin, in a folder named after the host.
  - Nothing is deleted unless the copy is complete.
  - ⌃⌫ deletes the selection.
- **Workspace:**
  - Finder-style views: Icons, List, Columns and Gallery.
  - Quick Look.
  - Tabs with a colour and tag.
  - **Folder Sync** (per tab, ⌥⌘S): below the two folders open when it is turned on, opening a folder on either side opens the same folder on the other. If it does not exist there, that pane's status bar says so for a few seconds.
  - **Folder Mirroring** (Mirror chip in the host header, or the Go menu): make the host folder match the Mac folder, or the other way round. Changes come in three kinds, new, replaced and deleted, each reviewed and confirmed or set to run without asking in Settings → Transfers (new files run without asking by default). Anything replaced or deleted is copied to the Bin first, deletes run last and only if every copy succeeded, production hosts and large deletes are always reviewed, and an empty source folder never deletes anything.
  - `~/.ssh/config` aliases, including ProxyCommand (for example Cloudflare Access).
  - Right-click menus have icons.
- **Favourite folders, per host:**
  - Press ☆ in the path bar (or ⌘D) to bookmark a folder. It appears in a bar under the path, like a browser's bookmarks bar.
  - The Mac side and the host side each have their own bar.
  - Hover a favourite to see its full path.
  - ⌃1–⌃9 jump to the first nine.
  - Right-click a favourite to rename it, reorder it or remove it.
- **Looks:**
  - **System, Light, Dark and Be Dazzled** (Settings → Appearance). Dark and Be Dazzled apply to every window, Settings and the log included.
  - **Be Dazzled:** a drifting aurora behind the window, a neon seam under the tabs, glowing gradient buttons, rainbow progress bars with a travelling shine, and a burst of sparkles when a batch of transfers finishes. Text always sits on dark glass, so it stays readable.
  - An animated **splash** when the app opens (click to skip; can be turned off).
  - macOS **Reduce Motion** is respected; a switch lets the splash and Be Dazzled animate anyway.
  - Per-host colours and tags, window tint, row density, text size and optional columns.
- **Saved hosts:**
  - Sort by recently connected, by name, or by tag.
  - Tags such as `PROD` and `UAT`, and 27 colours.
  - A single click selects a host; Connect, Return or a double-click connects.
- **Keyboard:**
  - Almost every command has a shortcut, and all of them can be changed in Settings → Shortcuts.
  - For developers, they can also be changed in a JSON file (see below).
- **Permissions:** one **Grant Permissions** button on the home screen covers Desktop, Documents, Downloads, local network and (optionally) Full Disk Access.
- **Diagnostics:**
  - A structured log window with filters.
  - Share Logs produces a redacted zip, in which host names, user names and paths are replaced by tokens.
- **Updates:**
  - A pill appears in the tab bar when a new version is out.
  - Updates come from GitHub Releases, or from your own S3 bucket or web server (Settings → Logs & Updates).
  - A build installs only if it is signed by the same developer as the copy you are running.

Requires macOS 14 or later on Apple silicon.

## Install

The quickest way is the one-line installer above. To install by hand instead:

1. Press **Download for Mac** above, or download `CloudScale-Easy-FTP-<version>.zip` from [Releases](https://github.com/andrewbakercloudscale/easy-ftp-mac/releases).
2. Unzip it and move **CloudScale Easy FTP** to Applications.
3. Open it. The app is signed with an Apple Developer ID and notarised by Apple (since 2.6.0), so macOS only asks you to confirm that it came from the internet.
4. On first launch, press **Grant Permissions** on the home screen to give folder and local-network access in one place.

After the first open, updates install themselves from inside the app (About → Update).

**Coming from 2.5.1 or older?** Those copies were signed with a different certificate, so their built-in updater refuses 2.6.0. Run the one-line installer once, or replace the app by hand; updates work as usual from then on. Your hosts, settings and saved passwords stay. macOS may ask once for each saved password (choose **Always Allow**) and once more for folder access.

## Screenshots

| | |
|---|---|
| ![Home: saved hosts with tags, sorting and Grant Permissions](docs/screenshots/home.png) | ![Host editor](docs/screenshots/editor.png) |
| Home: saved hosts with tags and sorting. Nothing connects on a single click. | Host editor: connection, sign-in, colour and tag. |
| ![Folder Sync: the host follows the Mac](docs/screenshots/folder-sync.png) | ![Folder Sync notice in the status bar](docs/screenshots/sync-notice.png) |
| Folder Sync on: open photos on one side and the other side follows. | A folder missing on the other side is reported in that pane's status bar. |
| ![Right-click: Edit, Edit With, Permissions](docs/screenshots/edit-menu.png) | ![Permissions for a host file](docs/screenshots/chmod.png) |
| Right-click a host file: Edit (uploads on save), Edit With, Permissions. | Permissions: checkboxes or an octal value. |
| ![PROD asks first](docs/screenshots/prod-confirm.png) | ![Light mode](docs/screenshots/main.png) |
| Hosts tagged PROD ask before every connect. | Light mode. |
| ![Icon view on the host](docs/screenshots/views.png) | ![Permissions in one place](docs/screenshots/permissions.png) |
| List view on the Mac, Icons on the host (⌃⌘1–4 switch views). | Every macOS permission in one sheet. |
| ![Folder upload: with or without subfolders](docs/screenshots/subfolders.png) | ![Remote delete with a copy to the Bin](docs/screenshots/delete.png) |
| Folder uploads are sized first; choose subfolders or top level only. | ⌃⌫ deletes on the host, copying to the Mac's Bin first. |
| ![Settings → Shortcuts](docs/screenshots/shortcuts.png) | ![Settings → Security: Touch ID](docs/screenshots/security.png) |
| Every shortcut can be re-recorded, reset or exported. | Optional Touch ID before any sign-in, plus trusted host keys. |
| ![Settings → Transfers](docs/screenshots/transfer-settings.png) | ![Settings → Appearance](docs/screenshots/appearance.png) |
| Temporary upload names, double-click, large-transfer warning, Bin copies. | System, Light, Dark or Be Dazzled; splash; Reduce Motion. |
| ![Be Dazzled theme with sparkles](docs/screenshots/dazzle.png) | ![Dark mode](docs/screenshots/dark.png) |
| Be Dazzled: aurora, neon tabs and a sparkle burst as a batch finishes. | Dark mode. |
| ![Be Dazzled loading screen](docs/screenshots/dazzle-splash.png) | ![Splash screen](docs/screenshots/splash.png) |
| Be Dazzled loading screen: warp starfield, shockwaves, fireworks. | The standard splash as the app opens. |

## Keyboard shortcuts

All of these can be changed in **Settings → Shortcuts**: click a shortcut and press new keys. Esc cancels and ⌫ removes the shortcut. The same tab shows conflicts and can reset any shortcut.

| Command | Default |
|---|---|
| New tab / Close tab / Reopen closed tab | ⌘T / ⌘W / ⇧⌘T |
| Next / previous tab, tab 1–9 | ⇧⌘] / ⇧⌘[, ⌘1–⌘9 |
| New host / Edit host | ⌘N / ⌘E |
| Connect / Disconnect | ⌘K / ⇧⌘K |
| Go to path / Refresh / Home folder | ⌘L / ⌘R / ⇧⌘H |
| Back / Forward / Enclosing folder | ⌘[ / ⌘] / ⌘↑ |
| Focus Mac / host pane, switch pane | ⌥⌘1 / ⌥⌘2, ⌘\ |
| Add or remove favourite, favourites 1–9 | ⌘D, ⌃1–⌃9 |
| Upload / Download selection | ⌥⌘→ / ⌥⌘← |
| Delete selection | ⌃⌫ |
| New folder / Rename / Copy path | ⇧⌘N / ⌥⌘R / ⌥⌘C |
| Show hidden files | ⇧⌘. |
| Folder Sync on or off | ⌥⌘S |
| Open host / Mac folder in Terminal, Run command | ⌃⌘T / ⇧⌃⌘T, ⌃⌘E |
| Icons / List / Columns / Gallery | ⌃⌘1–⌃⌘4 |
| Show queue / Retry failed / Cancel all | ⌘J / ⌥⌘Y / ⌥⌘. |
| Log / Permissions / Shortcut settings | ⌥⌘L / ⌥⌘P / ⌥⌘K |

**For developers:** changes are saved to `~/Library/Application Support/CloudScale Easy FTP/shortcuts.json`. The file maps an action id to a shortcut such as `"cmd+shift+k"`; `null` turns a shortcut off. Only changed shortcuts are written to the file.

```json
{ "connect": "cmd+opt+c", "favorite1": "cmd+opt+1", "deleteSelection": null }
```

- Settings → Shortcuts → Developer has these commands:
  - **Reveal shortcuts.json**
  - **Reload from File**
  - **Export All**, which writes every id with its current shortcut
  - **Import**
- Lines the app cannot use are listed in Settings → Shortcuts and in the log. They are never fatal.

## Build

```bash
bash scripts/vendor-deps.sh          # once: copies libssh2 + OpenSSL static libs (brew install libssh2 openssl@3)
bash scripts/build-app.sh            # tests, release build, sign, install to ~/Applications, open
SKIP_TESTS=1 bash scripts/build-app.sh --zip   # release: notarised, writes dist/<zip> and dist/latest.json
```

## Tests

```bash
bash TestServers/setup.sh            # generates a throwaway CA, certificates and SSH keys; starts Docker servers
swift test                           # 123 tests: unit, security regressions, and live protocol round trips
```

Testing uses these local Docker containers only; nothing is tested against real servers. They bind to 127.0.0.1 only:

| Service | Port |
|---|---|
| SFTP | 2222 |
| SCP-only | 2223 |
| FTP | 2121 |
| explicit FTPS | 2122 |
| implicit FTPS | 2990 |
| bad certificate | 2123 |
| SSH jump host (ProxyJump) | 2224 |
| S3 (Versity gateway) | 2900 |
| WebDAV (rclone) | 2880 |

Without the servers running, the integration tests are skipped, not failed.

| Suite | Covers |
|---|---|
| `BackendIntegrationTests` | every protocol end to end, certificate refusal, changed and declined host keys, wrong password, permission errors |
| `QueueIntegrationTests` | folder round trip with hash comparison, top-level-only uploads, conflict policies, cancel never leaving a final file, path-escape refusal, waiting on one batch (edit on save, drag out) |
| `SecurityTests` | ProxyCommand injection, hostile file names (traversal, bidi, control characters), profile import sanitising, update feed and signature checks, log redaction |
| `UnitTests` | paths, listing parsers, ssh_config resolution, redaction, version comparison |
| `FavoritesTests` | per-host favourites: add, remove, rename, reorder, limits, unsafe paths, export and import sanitising |
| `RemoteBackupTests` | copying a host folder to the Bin before delete, size limit refusal, safe staging names |
| `LocalSizerTests` | sizing an upload, with subfolders and top level only |
| `KeyBindingTests` | shortcut parsing, display, and shortcuts.json problems |
| `LoginApprovalTests` | a refused Touch ID stops the connection before anything is sent |
| `TemporaryNameTests` | uploads are written only under a hidden `.part` name and renamed; with the option off, straight to the real name; on by default; SHA-256 match, mismatch (original kept) and hosts that cannot hash |
| `UnixModeTests`, `PermissionsIntegrationTests` | rwx and octal forms; chmod on SFTP and FTPS; SCP-only offers none |
| `AWSProfileTests` | `~/.aws` profiles, the SSO browser sign-in, renewal and sign-out against a stand-in for AWS, the AWS CLI's sign-in left untouched, `credential_process`; profiles and session tokens against the local S3 server |
| `CloudStorageTests` | S3 and WebDAV end to end: Unicode and `+&=` names, ranged reads, multipart uploads, rename, refusing to remove a non-empty folder, wrong secrets; S3 addressing and region guessing; WebDAV reply parsing |
| `ProxyJumpTests` | ProxyJump to `ssh -J/-W`, hostile hops refused, `ProxyJump none`, ProxyCommand precedence, and an SFTP session through the jump container |
| `SSHToolsTests` | ssh command lines with hostile hosts, users and folders refused or quoted (the Terminal script is run through `/bin/sh` to prove it), tunnel specs and validation, commands streaming stdout and stderr with exit status, Stop within a second, SCP-only refusal, a password tunnel through the jump container via `SSH_ASKPASS`, and an unknown host key refused before any password is sent |
| `MirrorPlanTests` | new, changed, extra and unchanged files; clock-skew tolerance; excludes; large-delete and missing-source guards; NFC and NFD names match |
| `MirrorIntegrationTests` | mirroring both ways against the SFTP container: new, replaced and deleted files, Bin copies of what was replaced or deleted |
| `FolderSyncTests` | which folders Folder Sync follows: below the base only, never `..` escapes |

## Self-hosted updates

1. Run `bash scripts/build-app.sh --zip`.
2. Upload `dist/latest.json` and the zip to one folder, for example `s3://bucket/easy-ftp/`. Both files must be publicly readable.
3. In the app, open Settings → Logs & Updates → Update source and enter `s3://bucket/easy-ftp/`, or any http(s) URL of that folder.

## Layout

`Sources/EasyFTPCore` holds the protocols, trust, queue, logging and the updater. It has no UI.

`Sources/EasyFTP` holds the SwiftUI app.

`Sources/CSSH2` and `Sources/CCurl` are thin C shims over libssh2 and libcurl.
