# Windows app curfew

Close configured Windows apps during focus hours, with a warning before the first close. A per-user scheduled task starts the watcher at warning time or logon, and a skip-today command leaves the apps alone for the rest of the local date.

This is a small endpoint policy example for a user's focus time. It shows how configuration and task scheduling can stay separate from the enforcement loop.

## Quick start

Use Windows PowerShell 5.1 on Windows with the ScheduledTasks module. Review `config.example.json` and copy it to your own config before installing. Its only example target is `game.exe`.

```powershell
powershell -NoProfile -File examples/demo.ps1
.\curfew.ps1 -Command Status -ConfigPath .\config.example.json
.\curfew.ps1 -Command Install -ConfigPath .\config.example.json
.\curfew.ps1 -Command SkipToday
.\curfew.ps1 -Command Uninstall
```

The demo injects fake clock and process operations, so it displays no warning and closes no real app. `Install` registers a task for the current user with limited rights. It runs the scripts from this checkout, so keep the checkout and config at stable paths. The default skip file goes under the current user's local application data directory. `Uninstall` removes the task and keeps configuration and skip state. It does not stop an already running watcher; use SkipToday first or wait until the configured end time.

## Example output

Captured from `powershell -NoProfile -File examples/demo.ps1`; see [examples/output.txt](examples/output.txt).

```text
{"Status":"active"}
```

## How it works

Full weekday names and same-day time windows come from JSON. The scheduled task has weekly warning triggers plus a current-user logon trigger. It uses an interactive token and `IgnoreNew` for overlapping task starts. Times follow the PC's local time zone.

The watcher polls every 20 seconds inside the warning span. At active-window startup it warns and waits the configured grace time. A failed warning stops enforcement. Target enumeration verifies the current user's SID, process creation time and executable basename before returning a retained process handle. The watcher rechecks the clock and skip state before closing each target. The skip marker stores only a local date.

Public PowerShell commands accept explicit clock and process adapters for tests. Production defaults use Windows operations; tests replace every process action and mock scheduled task cmdlets. No scheduled task was registered and no real app was closed during local verification.

## Tests

With Pester 5.7.1 available:

```powershell
Import-Module Pester -RequiredVersion 5.7.1
Invoke-Pester -Path tests -Output Detailed
```

CI runs all Pester cases on Windows. Ubuntu runs the six portable policy cases under PowerShell; the status and scheduler cases require Windows and run in the Windows job.

## Limits

This is a user-controlled policy, not tamper protection. The owner can skip it or remove the task. Closing an app can lose unsaved work. Warnings use Windows `msg.exe`, which may be unavailable in some sessions. Warnings cannot start on the previous date, and overnight windows are rejected. Polling can delay a close by about 20 seconds. Multiple manual watcher processes are not serialized; use the scheduled task. Process identity checks and scheduler registration are mocked in tests, so they still need a supervised installation review on the intended Windows machine.
