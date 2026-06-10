# Barebones Backup

A small Windows tool that walks you through your PC before a wipe and gathers everything
that's irreplaceable or annoying to re-download into one **staging folder** you choose.
You then copy that folder to your NAS / backup drive yourself.

It deliberately does **not** back up apps or the OS — instead it captures a *list* so
reinstalling is fast (`winget import`). The goal: start as fresh as possible while
keeping only what you can't easily get back.

Two front-ends share one engine:

- **GUI** (default) — a WinForms window. Every path is editable in the app and saved
  back to the config; a Run tab streams a live log.
- **Console** — the same flow as keyboard prompts, for power users / headless runs.

## Run it

Easiest: **double-click `Run-BarebonesBackup.cmd`** (opens the GUI).

Or from PowerShell:

```powershell
.\BarebonesBackup.ps1            # GUI
.\BarebonesBackup.ps1 -Console   # console flow
.\BarebonesBackup.ps1 -Console -DryRun -Destination "E:\Backups"
```

First time, you may need to allow scripts to run:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

**Run as Administrator** to capture Wi-Fi passwords (`netsh ... key=clear` needs
elevation). The GUI/console will warn and still run without it.

> No installs required — WinForms and robocopy ship with Windows. Nothing executes
> automatically; the script only acts when you click **Run** / confirm.

## The GUI

**Setup tab**
- **Backup destination** + Browse (defaults to `C:\Backup`; pick an external
  drive or any folder you like).
- **Categories** list — click one to edit it; the checkbox toggles whether it's included.
- **Paths & options** — for normal categories, an editable list of source paths with
  *Add folder / Add file / Edit / Remove* (each opens a path + "into subfolder" dialog).
  For Documents/Downloads it's a single "folder to pick from". Exclude-folder and
  exclude-file lists are editable too.
- **Also capture** — toggles for Wi-Fi profiles, Credential Manager list, winget/choco
  inventory, **installed programs (pick)**, browser reminder, and the restore wizard.
- **Save configuration** writes everything back to `config/manifest.json`.

**Run tab**
- **Dry run** checkbox previews what would copy (with sizes) without writing.
- **Run backup** streams a colored log. For Documents/Downloads a checklist window pops
  up so you tick what to keep.
- **Open backup folder** opens the result in Explorer when done.

## What it backs up

- **Claude / Cowork data** — `%APPDATA%\Claude`, `~/.claude`, `.claude.json`.
- **Dev projects** — your code roots, minus `node_modules`/`.venv`/`dist`/etc., with a
  warning for git repos that have uncommitted or unpushed work.
- **Dev config & keys** — `.ssh`, `.gitconfig`, `.npmrc`, `.aws`, `.kube`, VS Code user
  settings.
- **Game saves** — `Saved Games`, `Documents\My Games`, Steam `userdata`.
- **Photos and Videos (all users)** — for every user profile on the PC: media
  libraries (`Pictures`, `OneDrive\Pictures`, `Videos`) plus **photo/video
  files only** (by extension) pulled out of Desktop, Documents, and Downloads.
  In the GUI a **preview grid** pops up with real thumbnails, grouped by
  folder, everything checked by default — uncheck what you don't want, click
  a folder header to toggle the whole folder (Cancel keeps everything).
  Folders and the extension list are editable on the Setup tab. Run as admin
  to read other users' profiles; results land in `Photos and Videos\<user>\...`.
- **Documents / Downloads** — you pick which top-level items to keep.
- **Anything else** — add extra paths in the GUI (custom category) or paste them in
  console mode.
- **Installed programs** — a popup lists every installed program with its icon; you
  tick which to keep. Records just the **name + link** (and publisher/version) to
  `AppInventory\installed-programs.json` / `.md` for reinstalling later — no program
  files are copied.
- **Special** — Wi-Fi profiles, a Credential Manager name list, a winget/choco app
  inventory, plus a generated `RESTORE-CHECKLIST.md`.

Each run writes to a timestamped subfolder (`BarebonesBackup_YYYY-MM-DD_HHmm`) and
produces `_SUMMARY.txt`, `_report.json`, `_transcript.log`, and `RESTORE-CHECKLIST.md`.
A copy of the **restore wizard** (`Restore-BarebonesBackup.ps1` + `Run-Restore.cmd`)
is also dropped into the folder so the backup is self-contained.

## Files

```
BarebonesBackup.ps1          entry point (GUI default, -Console flag, STA relaunch guard)
Barebones-Engine.ps1         shared engine: copy, categories, special tasks, reports
Barebones-UI.ps1             WinForms GUI
Run-BarebonesBackup.cmd      double-click launcher (GUI)
Restore-BarebonesBackup.ps1  restore wizard (copied into every backup folder)
Run-Restore.cmd              double-click launcher for the restore wizard
config/manifest.json         what to back up (the GUI edits this; you can too)
```

## Editing config by hand

You don't have to use the GUI — `config/manifest.json` is plain JSON. Each category has
a `mode` (`auto`, `interactive`, `custom`), `sources` (`path` + `into`), optional
`excludeDirs`/`excludeFiles`, and `enabled`. Paths support env vars like `%APPDATA%`,
`%USERPROFILE%`, `%PROGRAMFILES(X86)%`. `specialTasks` toggles the extras.

## Honest limits

- **Credential Manager passwords can't be migrated** — DPAPI-encrypted, tied to this
  machine/account. The tool saves the *names* so you know what to re-enter, and the
  checklist points you at your password manager (where recoverable secrets live). Wi-Fi
  passwords *are* exportable and restorable.
- **Dev projects** — the cleanest backup is a pushed git remote. The file copy is a
  safety net for uncommitted/untracked work (like `.env`).

## Restoring

On the new machine, open your backup folder and **double-click `Run-Restore.cmd`** —
a wizard walks you through reinstalling apps (winget/choco), copying files back to their
original locations, Wi-Fi profile import, SSH/dev config, and a final checklist.

Or do it by hand:

- Apps: `winget import -i AppInventory\winget-packages.json --accept-package-agreements --accept-source-agreements`
- Wi-Fi: for each XML, `netsh wlan add profile filename="<file>"`
- Everything else: follow `RESTORE-CHECKLIST.md` in the backup folder.

## License

MIT - see [LICENSE](LICENSE). Provided as-is, with no warranty.

## A note on defaults

The paths in `config/manifest.json` (and any scan folders) are **examples** - edit
them for your own machine from the Setup tab or by hand. Nothing personal ships in
the config by default.
