# NetPulse

A lightweight network monitor for Windows, built from PowerShell and Task Scheduler. It needs no database, IIS, Node, or extra modules.

- **Checks:** Ping (ICMP), TCP port, HTTP/HTTPS (status code, keyword, certificate expiry) and DNS resolution
- **Dashboard:** live cards and a table view with sparklines, uptime, a health ring, an outage banner, and a timeline of every status change
- **Device management:** add, edit, pause, delete and bulk-edit devices in the browser, import CSV files (with a preview and validation), and export to CSV
- **Alerts:** one HTML email per sweep (a switch failure gives you one email, not 40), recovery alerts, reminders while a device stays down, and an optional Slack, Teams, or Discord webhook
- **Extras:** wall/NOC mode, desktop notifications, an alarm sound, a favicon and tab title that change color with status, keyboard shortcuts, and per-device maintenance pause

## Requirements

- Windows 10/11 or Windows Server 2016 or later (2012 R2 works too)
- Windows PowerShell 5.1 (built in)
- Administrator rights to install

## Install

1. Extract the zip anywhere.
2. Open **PowerShell as Administrator** in that folder and run:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\Install.ps1                       # dashboard on http://localhost:8088, checks every minute
.\Install.ps1 -BindAll              # ...and reachable from other PCs (adds a firewall rule)
.\Install.ps1 -Port 9000 -IntervalMinutes 2
```

The installer copies NetPulse to `C:\ProgramData\NetPulse`, creates two scheduled tasks, and opens the dashboard.

| Task | Runs | What it does |
|---|---|---|
| `NetPulse-Monitor` | every N minutes, as SYSTEM | runs `Monitor.ps1` once: checks all devices in parallel, updates state, and sends alerts |
| `NetPulse-Web` | at boot, as SYSTEM, restarts if it dies | runs `Server.ps1`: dashboard and JSON API on `HttpListener` |

Run the installer again at any time to upgrade or change the port. Your devices, settings, and history are kept.

## First steps

1. **Add devices:** use **Add device**, or **Import CSV** (press **Download template** for a sample file).
2. **Settings → Email:** enter your SMTP details and press **Send test email**.
3. **Settings → Security:** set a dashboard password if you used `-BindAll`.

## CSV format

```csv
name,host,type,port,group,expect,match,timeoutMs,latencyWarnMs,ignoreCert,paused,notes
Core Switch,10.0.0.2,ping,,Network,,,,50,,,Rack A
File Server SMB,fs01.corp.local,tcp,445,Servers,,,,,,,
Intranet,https://intranet.corp.local,http,,Web,200,Welcome,5000,800,true,,
Company DNS,corp.local,dns,,Infrastructure,,10.0.0.10,,,,,
```

Only `host` is required. `type` defaults to `ping`, and `name` defaults to the host.
Comma, semicolon, and tab delimiters all work. Headers are matched loosely, so `IP Address`, `Hostname`, `URL`, `Site`, and `Description` are all understood.
A file with no header row is read as `name,host,type,port,group`.

| Column | Meaning |
|---|---|
| `type` | `ping`, `tcp`, `http`, or `dns` |
| `port` | required for `tcp` |
| `expect` | HTTP status codes that count as up: `200`, `200-399`, `200,301` (default `200-399`) |
| `match` | HTTP: text the page must contain. DNS: the IP the name must resolve to |
| `timeoutMs` | per-device timeout (default 2000) |
| `latencyWarnMs` | the device turns **WARN** above this response time |
| `ignoreCert` | `true` to accept self-signed or invalid certificates |
| `paused` | `true` to add the device in maintenance mode |

## How states work

- **UP / WARN / DOWN / PENDING / PAUSED**
- A device turns **DOWN** only after *Fail threshold* failed checks in a row (default 2). This stops one dropped ping from paging you.
- **WARN** means the device is reachable but slower than `latencyWarnMs`, or its HTTPS certificate expires within *certWarnDays* (default 14).
- Alerts go out when a device turns DOWN or recovers, and optionally when it turns WARN. While a device stays down, a reminder goes out every *repeatAlertMinutes* (default 60, and 0 turns reminders off).
- Paused devices are not checked and never alert.

## Files

All data is plain JSON in `C:\ProgramData\NetPulse\data`. Only SYSTEM and Administrators can read this folder. To back up or move NetPulse, copy the folder.

| File | Contents |
|---|---|
| `devices.json` | your devices |
| `config.json` | settings (the SMTP password is encrypted with Windows DPAPI, machine scope, and the dashboard password is stored as a PBKDF2 hash) |
| `state.json` | the current status and the last 120 samples for each device |
| `events.jsonl` | the status-change timeline (trimmed automatically) |
| `netpulse.log` | log of each sweep, email, and error (rotates at 2 MB) |

## Keyboard shortcuts

`N` add device · `I` import · `/` search · `R` run now · `T` timeline · `W` wall mode · `Esc` close

## Email notes

- Office 365: `smtp.office365.com`, port 587, TLS on. The account needs *Authenticated SMTP* enabled. If your tenant has basic SMTP auth turned off, use a relay connector instead.
- Gmail: `smtp.gmail.com`, port 587, TLS on, with an App Password.
- Internal relay: port 25, TLS off, username empty.
- Port 465 (implicit TLS) is **not** supported by .NET's `SmtpClient`. Use 587.

## Troubleshooting

- **The "Monitor looks stalled" banner appears:** open Task Scheduler and check the **Last Run Result** of `NetPulse-Monitor`, then read `data\netpulse.log`. To see errors directly, run the monitor by hand from an elevated PowerShell: `& 'C:\ProgramData\NetPulse\Monitor.ps1'`
- **The dashboard won't load:** check that the `NetPulse-Web` task is running and that nothing else is using the port. To see errors directly, run `Server.ps1` by hand. Stop the task first.
- **Ping fails but the device is up:** the device or a firewall may block ICMP. Use a `tcp` check on a port the device has open instead.
- **Test email fails:** the dashboard shows the SMTP server's error message, and the same message is written to the log.

## Uninstall

```powershell
C:\ProgramData\NetPulse\Uninstall.ps1               # removes the tasks and firewall rule, keeps your data
C:\ProgramData\NetPulse\Uninstall.ps1 -RemoveFiles  # removes everything
```

## Footprint

- The web server is a single PowerShell process that is idle between requests (about 60–90 MB RAM).
- The monitor runs for a few seconds each sweep and then exits.
- Checks run in parallel, 32 at a time by default.
- Adding `?demo` to the dashboard URL (or opening `www\index.html` straight from disk) shows the UI with sample data.
