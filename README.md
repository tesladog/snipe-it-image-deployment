# snipe-it-image-deployment

Renames freshly imaged Windows devices from their Snipe-IT asset name, runs pre/post-rename and
post-restart scripts, and reports back. Scripts are plain PowerShell so they stay easy to read and edit.

## Files in this repo

| File | What it is |
|---|---|
| `Server-Listener.ps1` | Server: listener + setup menu (configs, scripts, GitHub updates). Has `$ServerVersion`. |
| `Client-SyncName.ps1` | Client that runs on each device. Has `$ClientVersion`. |
| `Install-Client.ps1` | Installs the client + its config onto a device from the server share. |
| `Launcher.cs` / `Build-Launchers.ps1` | Tiny launcher exe: downloads the matching `.ps1` if missing, then runs it. |

Never commit real settings: `server-config.json`, `master.json`, device configs, `client-config.json`
or anything containing the Snipe-IT token or passwords.

```
# .gitignore
server-config.json
client-config.json
Install-Client.json
master.json
*.bak
dist/
```

## Private settings live outside the repo

Nothing about your network is stored in the scripts. Each machine keeps its own settings file:

| File | Where | Holds |
|---|---|---|
| `server-config.json` | next to the server script (made by the setup menu) | share path, Snipe-IT URL + token |
| `client-config.json` | on each device (see `client-config.example.json`) | server name, share, login |
| `Install-Client.json` | next to `Install-Client.ps1` / `.exe` (see `Install-Client.example.json`) | share path + login used by the installer |
| `master.json` / device configs | on the share (made by the setup menu) | behavior, scripts, auto-logon account |

## Releasing a version

1. Bump `$ServerVersion` and/or `$ClientVersion` inside the script(s) you changed.
2. Commit and push.
3. On GitHub: **Releases -> Draft a new release**, create a tag (for example `v1.5.0`), publish.
   Optionally attach `Server-Listener.exe` / `Install-Client.exe` as release assets.

The server menu lists these releases so you can pick one. If there is no release yet it can use `main`.

## The launcher exe

`Server-Listener.exe` looks for `Server-Listener.ps1` in its own folder. If it is missing it downloads
the newest release's copy from GitHub, then runs it. That is all it does. The script handles its own updates
(menu option 6, or press **U** while the listener runs). `Install-Client.exe` works the same way.

Build on any Windows PC (no SDK needed):

    powershell -ExecutionPolicy Bypass -File .\Build-Launchers.ps1

## Update flow

* **Server script:** startup check + `[U]` key + menu option 6 (latest or a version you pick).
* **Client script:** menu option 7 downloads the chosen version and publishes it to the share;
  devices then update themselves (`UpdateMode` = `Match` follows exactly what is published, `Newer` only moves forward).
