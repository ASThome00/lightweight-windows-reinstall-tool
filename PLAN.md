# Windows Reinstall Prep — Design / Plan

A PowerShell tool that walks you through your PC before a wipe, gathering everything
that's irreplaceable or annoying to re-download into a single **staging folder** you
pick at runtime. You then copy that folder to the NAS (The Keep) yourself.

Guiding principle: **start as fresh as possible, keep only what can't be easily
reinstalled or re-downloaded.** Apps, OS, and anything cloud-synced are intentionally
*not* backed up — instead we capture a *list* so reinstalling them later is fast.

---

## How it works (run flow)

1. **Preflight** — check PowerShell version, detect admin rights (needed for Wi-Fi key
   export and reading other users' data), warn if missing.
2. **Pick destination** — prompt for a staging folder. The tool creates a timestamped
   subfolder inside it, e.g. `ReinstallBackup_2026-06-08_1430\`, so reruns don't collide.
3. **Load manifest** (`config/manifest.json`) — defines categories and special tasks.
4. **Process categories** (hybrid model):
   - **auto** — known, stable locations (Claude data, dev projects, dev config/keys,
     game saves). Scanned and copied automatically, with a size estimate first.
   - **interactive** — fuzzy folders (Documents, Downloads). Tool lists the top-level
     items and you multi-select which to keep.
   - **custom** — a free-form "anything else" step where you paste extra paths.
5. **Special handlers** — Wi-Fi profiles, Credential Manager target list, installed-app
   inventory, browser/password reminders (details below).
6. **Write outputs** — a JSON report, a human-readable `SUMMARY.txt`, and a generated
   `RESTORE-CHECKLIST.md` listing the manual steps for the stuff that can't be copied.
7. **Summary** — total size, file counts, any errors/skips, path to the staging folder.

A `-DryRun` switch reports exactly what *would* be copied (sizes included) without
writing anything, so you can sanity-check before the real run.

---

## What gets backed up (categories)

### Claude / Cowork data  *(auto)*
- `%APPDATA%\Claude` — projects, skills, MCP config, session data.
- `%USERPROFILE%\.claude` and `%USERPROFILE%\.claude.json` — Claude Code config.

### Dev projects  *(auto)*
- Your code roots (default `D:\Projects`).
- Excludes re-buildable junk: `node_modules`, `.venv`/`venv`, `__pycache__`, `dist`,
  `build`, `target`, `bin`, `obj`, `.next`, `.gradle`, `.cache`.
- Optional **git-dirty warning**: flags repos with uncommitted or unpushed changes so
  you can push instead of relying on a file copy. (The cleanest backup of a dev project
  is a pushed git remote; the copy is a safety net for uncommitted work and untracked
  files like `.env`.)

### Dev config & keys  *(auto)* — these are genuinely irreplaceable
- `%USERPROFILE%\.ssh` (private keys!), `.gitconfig`, `.npmrc`, `.aws`, `.kube`,
  VS Code user settings/keybindings/snippets (`%APPDATA%\Code\User`).

### Game saves  *(auto)*
- `%USERPROFILE%\Saved Games`, `%USERPROFILE%\Documents\My Games`,
  Steam `userdata`. Game-specific paths can be added to the manifest as you discover them.

### Documents  *(interactive)*
- Lists top-level items under `%USERPROFILE%\Documents`; you pick what to keep.

### Downloads  *(interactive)*
- Same picker for `%USERPROFILE%\Downloads` (mostly re-downloadable, so opt-in only).

### Anything else  *(custom)*
- Paste any extra files/folders. Use this for the "important docs I'm not thinking of"
  case once the prompts have jogged your memory.

---

## Special handlers (the non-file-copy stuff)

### Windows credentials — honest scope
Windows Credential Manager entries are encrypted with **DPAPI**, tied to your user
account + machine. After a wipe they **cannot be decrypted**, so copying the vault is
pointless. What the tool *can* usefully capture:
- **Wi-Fi profiles with passwords** via `netsh wlan export profile key=clear` — these
  *are* fully restorable. (Requires admin.)
- **Credential Manager target list** via `cmdkey /list` — names only (e.g. which sites
  and servers you have stored creds for), so you know what to re-enter.
- A checklist entry reminding you to export **browser/password-manager** vaults, which is
  where the recoverable secrets actually live (Bitwarden/1Password export, or browser sync).

### Installed-app inventory
- `winget export` produces a JSON of installed apps you can `winget import` on the fresh
  install. Captured so you can start clean but reinstall fast. (Chocolatey list too, if present.)
- **Installed-programs picker:** reads the registry uninstall keys (HKLM + WOW6432Node +
  HKCU) to list *every* installed program — name, publisher, version, homepage link, and
  its icon — filtering out updates/system components. A popup shows the list with icons and
  checkboxes (plus a filter box); you tick which to keep. Records only **name + link** (no
  files) to `AppInventory\installed-programs.json` / `.md`. This is the broad,
  non-winget-dependent reinstall list; winget export complements it with machine-readable IDs.

### Reminders / checklist
Generated `RESTORE-CHECKLIST.md` covers things that are manual by nature: browser sync
sign-in, password manager re-auth, re-entering app licenses, Wi-Fi re-import command,
SSH key permissions reset, etc.

---

## File layout

```
Windows Reinstall Prep/
  PLAN.md                    ← this doc
  README.md                  ← how to run
  Backup-ReinstallPrep.ps1   ← entry point (GUI default / -Console; STA relaunch guard)
  Backup-Engine.ps1          ← shared engine (no UI): copy, categories, special, reports
  Backup-UI.ps1              ← WinForms GUI
  Run-Backup.cmd             ← double-click launcher (opens GUI)
  config/
    manifest.json            ← what to back up (the GUI edits this; editable by hand too)
```

## UI architecture

The logic lives in **Backup-Engine.ps1** and knows nothing about the UI. Both
front-ends drive it through three script-scoped hooks:

- `$LogSink (text, level)` — all output is routed here. Console mode leaves it unset
  (writes colored host text); the GUI sets it to append to a RichTextBox.
- `$ItemPicker (items, title)` — interactive selection. Console uses Out-GridView or a
  numbered prompt; the GUI shows a WinForms checklist. Replacing Out-GridView with a
  WinForms dialog also means picking works on PowerShell 7 (Out-GridView isn't bundled
  there).
- `$AllowConsoleInput` — when false (GUI), the engine never calls `Read-Host`.

So adding a third front-end later (or scripting it) means reusing the engine, not
rewriting it — handy for a public repo.

**GUI = WinForms.** Chosen because it ships with Windows (zero dependencies, double-
clickable for anyone who clones the repo) and gives real Browse buttons / editable
lists for the "every path is configurable" requirement. It runs on the UI thread and
pumps `Application.DoEvents()` as the log streams — fine for a personal-scale tool;
a background runspace would be the upgrade if runs get very long. WinForms needs an STA
thread, so the launcher relaunches itself under `powershell.exe -STA` when started from
an MTA host (e.g. `pwsh`).

**Everything is configurable in-app:** destination, every source path (`path` + `into`),
interactive roots, exclude lists, enabled/disabled per category, and the special-task
toggles — all edited in the GUI and saved back to `manifest.json`. Nothing is hard-coded
in the scripts; the manifest is the single source of truth.

## Manifest schema (sketch)

```jsonc
{
  "version": 1,
  "backupName": "ReinstallBackup",
  "categories": [
    { "id": "claude", "label": "...", "mode": "auto",
      "sources": [ { "path": "%APPDATA%\\Claude", "into": "Claude" } ],
      "excludeDirs": [], "excludeFiles": [] },
    { "id": "documents", "label": "...", "mode": "interactive",
      "root": "%USERPROFILE%\\Documents", "into": "Documents" },
    { "id": "custom", "label": "...", "mode": "custom", "into": "Other" }
  ],
  "specialTasks": {
    "wifiProfiles": true, "credentialList": true,
    "wingetExport": true, "chocoExport": true, "browserReminder": true
  }
}
```

Each category writes into `<staging>\<into>\...`. Env vars in paths are expanded at
runtime, so the same manifest works across machines/users.

## Design choices
- **robocopy** does the heavy copying (long-path safe, retries, multithreaded, native
  exclude flags, logging). Single files use `Copy-Item`.
- **Out-GridView** is the multi-select picker when available (nice GUI checklist); falls
  back to a numbered console selector on systems without it.
- **Idempotent-ish**: timestamped run folders mean reruns never overwrite a prior backup.
- **Config-first**: stable categories live in the manifest so v2/v3 runs need zero code
  changes — you just tweak JSON.

## Out of scope for now (candidates for later)
- Auto-pushing dirty git repos.
- Direct copy to the NAS (you do this manually per your preference).
- Verifying/zipping/hashing the staging folder.
- Restoring (this tool only backs up; restore is the checklist + winget import).
- Background-runspace runs (current GUI runs on the UI thread with DoEvents pumping).
- Add/remove whole categories from the GUI (you can add categories by hand in JSON;
  the GUI edits paths/excludes/enabled within the existing set).
