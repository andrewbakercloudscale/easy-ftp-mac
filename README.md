# CloudScale Easy FTP

A native macOS file-transfer app: your Mac on the left, a server on the right, one workspace per tab.
It is a Swift rewrite of Easy FTP (2016, Visual Basic 6), built for modern, encrypted protocols.

- **Protocols:**
  - SFTP
  - legacy SCP, including SCP-only servers
  - FTPS, explicit and implicit
  - plain FTP, only after you acknowledge it is unencrypted for that host
- **Trust:**
  - SSH host keys are pinned by SHA-256, and a changed key is blocked until you type REPLACE.
  - FTPS certificates and host names are always verified, with no fallback to plain FTP.
  - Passwords and passphrases are kept in the Keychain only.
  - Production hosts (tag `PROD`) ask before every connect.
- **Transfers:**
  - a queue with per-host limits, retries and resume;
  - Skip, Keep Both or Replace when a file already exists;
  - files land under a temporary `.part` name and are moved into place only when complete, so a failed transfer never replaces a good file.
- **Workspace:**
  - Finder-style views: Icons, List, Columns and Gallery;
  - Quick Look;
  - tabs with a colour and tag;
  - linked navigation between the two panes;
  - `~/.ssh/config` aliases, including ProxyCommand (for example Cloudflare Access).
- **Diagnostics:**
  - a structured log window with filters;
  - Share Logs produces a redacted zip, in which host names, user names and paths are replaced by tokens.
- **Updates:**
  - from GitHub Releases or from your own S3 bucket or web server (Settings → Logs & Updates);
  - a build installs only if it is signed by the same developer as the copy you are running.

Requires macOS 14 or later on Apple silicon.

## Build

```bash
bash scripts/vendor-deps.sh          # once: copies libssh2 + OpenSSL static libs (brew install libssh2 openssl@3)
bash scripts/build-app.sh            # tests, release build, sign, install to ~/Applications, open
SKIP_TESTS=1 bash scripts/build-app.sh --zip   # also writes dist/<zip> and dist/latest.json
```

## Tests

```bash
bash TestServers/setup.sh            # generates a throwaway CA, certificates and SSH keys; starts Docker servers
swift test                           # 43 tests: unit, security regressions, and live protocol round trips
```

The Docker servers bind to 127.0.0.1 only:

| Service | Port |
|---|---|
| SFTP | 2222 |
| SCP-only | 2223 |
| FTP | 2121 |
| explicit FTPS | 2122 |
| implicit FTPS | 2990 |
| bad certificate | 2123 |

Without the servers running, the integration tests are skipped, not failed.

| Suite | Covers |
|---|---|
| `BackendIntegrationTests` | every protocol end to end, certificate refusal, changed and declined host keys, wrong password, permission errors |
| `QueueIntegrationTests` | folder round trip with hash comparison, conflict policies, cancel never leaving a final file, path-escape refusal |
| `SecurityTests` | ProxyCommand injection, hostile file names (traversal, bidi, control characters), profile import sanitising, update feed and signature checks, log redaction |
| `UnitTests` | paths, listing parsers, ssh_config resolution, redaction, version comparison |

## Self-hosted updates

1. Run `bash scripts/build-app.sh --zip`.
2. Upload `dist/latest.json` and the zip to one folder, for example `s3://bucket/easy-ftp/`. Both files must be publicly readable.
3. In the app, open Settings → Logs & Updates → Update source and enter `s3://bucket/easy-ftp/`, or any http(s) URL of that folder.

## Layout

`Sources/EasyFTPCore` holds the protocols, trust, queue, logging and the updater. It has no UI.

`Sources/EasyFTP` holds the SwiftUI app.

`Sources/CSSH2` and `Sources/CCurl` are thin C shims over libssh2 and libcurl.
