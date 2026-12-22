# Installing the printer reader on the office computer

The script `wikala-printer.ps1` reads the photocopier (Konica Minolta bizhub C224e) every
30 minutes and sends what it read to the online storage. The Wikala app picks the files up by
itself within a minute, and the « آلة النسخ » page shows them.

It only reads the photocopier, it never changes anything on it. Nothing stays open on the
screen: Windows starts the script every 30 minutes, it works a few seconds, and stops. When
nothing was printed it sends nothing.

## Before you start

On the office computer:

- **Windows 10 or 11.** The script uses Windows PowerShell, which is already installed. Nothing
  to download.
- **An administrator account** for the installation only (to create the scheduled task).
- **Same network as the photocopier.** Check: open `http://192.168.11.21` in a browser on this
  computer; the photocopier's page (PageScope Web Connection) must open.
- **Internet access**, to send the files. Without internet the files wait on the computer and
  leave as soon as it is back.
- **The date and time of the computer must be correct** (Settings › Time & language › Set time
  automatically). The storage refuses uploads from a clock more than 15 minutes wrong.
- **The computer must be on during work hours.** It reads only while it is on: set it not to go to
  sleep (Settings › System › Power › Sleep: Never). When it was off or asleep, it reads as soon as
  it is back, and the totals of the day stay right.

On the photocopier (usually already the case, check once in its web page, administrator login):

- **A fixed address**: `192.168.11.21`. If it changes, put the new one in the settings file.
  The safest is to reserve the address for the photocopier in the internet box.
- **SNMP v1 on, read community `public`** (Network › SNMP Setting).
- **IPP on** (Network › IPP Setting).
- **Web page on** (PageScope Web Connection, `http://192.168.11.21`), with the job history open to the public user: it is the job's number of copies and pages of the original. It is on by default.

## Files to copy

Copy these two files into a folder on the office computer, for example `C:\Wikala\`:

- `wikala-printer.ps1`, the script
- `wikala-printer.config.json`, its settings, with the keys of the online storage

The settings file looks like `wikala-printer.config.example.json`:

```json
{
  "PrinterIp": "192.168.11.21",
  "S3Endpoint": "https://YOUR-PROJECT.storage.supabase.co/storage/v1/s3",
  "S3Region": "eu-west-2",
  "S3AccessKey": "...",
  "S3SecretKey": "...",
  "Bucket": "job list",
  "IntervalMinutes": 30
}
```

It holds the keys of the storage: do not share this file or this folder, and do not leave
another copy on a USB stick or in an email.

## Install

1. Start menu › type `PowerShell` › right click **Windows PowerShell** › **Run as administrator**.
2. Go to the folder:

   ```powershell
   cd C:\Wikala
   Unblock-File .\wikala-printer.ps1
   ```

   (`Unblock-File` is needed when the script came from the internet or an email.)
3. Test, without sending anything:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\wikala-printer.ps1 -Once
   ```

   It prints the counters and the last jobs, with document names, and ends with
   `Read only: nothing was saved or uploaded.` If it shows an error, see *Problems* below.
4. Send once, to check the upload:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\wikala-printer.ps1 -SendNow
   ```

   The last line of the log must be `Done: nothing waiting.` (see *Check that it works*), and
   within a minute the documents appear in the app's « آلة النسخ » page.
5. Install:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\wikala-printer.ps1 -Install
   ```

   It answers `Installed: reads every 30 min and 2 minutes after each start.`

That's all. The task runs even when nobody is logged in, and starts again by itself after a
restart of the computer, a power cut, or an update of Windows.

Do not move or rename the folder after installing: the task remembers where the script is. To
move it, uninstall, move, and install again.

## Check that it works

- **Log**: `C:\ProgramData\WikalaPrinter\log.txt`. Every 30 minutes a line `Saved …` when
  something was printed or copied, then `Sent …` and `Done: nothing waiting.`
- **Task Scheduler** (Start menu › *Task Scheduler*): task **Wikala printer**, *Last Run Result*
  `The operation completed successfully (0x0)`, and *Next Run Time* within 30 minutes.
- **The app**: « آلة النسخ » shows « آخر قراءة من الآلة » « آخر تشغيل للسكريبت في المكتب » with a time less than 30 minutes ago, and the name of the
  office computer. It turns orange when the script has not run for more than an hour.

## Change, stop, update

- **Another interval**: change `IntervalMinutes` in the settings file, then run `-Install` again.
  The printer does not record the paper size of each job, only how many A4 and A5 sheets it used:
  when several jobs share a reading, the app shows the likely size with a « ؟ ». A shorter interval
  gives more exact sizes. The totals of the day are exact either way. Do not go above 60: the photocopier only remembers its last 50 jobs, and a busy hour
  could go beyond.
- **Send now** without waiting: `-SendNow` (as in step 4), or right click the task › *Run*.
- **New version of the script**: replace `wikala-printer.ps1` in the same folder. Nothing else
  to do; the next run uses it.
- **Stop**: in PowerShell as administrator, `powershell -ExecutionPolicy Bypass -File .\wikala-printer.ps1 -Uninstall`.
  The files already read stay in `C:\ProgramData\WikalaPrinter`.

## Problems

| What you see | What to do |
|---|---|
| `running scripts is disabled on this system` | Write the command as above, with `powershell -ExecutionPolicy Bypass -File`. |
| `Open PowerShell as administrator` | Close PowerShell, open it again with *Run as administrator*. |
| `Missing settings file` | `wikala-printer.config.json` must be in the same folder as the script. |
| `The printer did not answer SNMP` | The photocopier is off, its address changed, or SNMP is off. Open `http://192.168.11.21` in a browser. |
| `Job list: …` in the log, or no jobs in the `-Once` result | IPP is off on the photocopier. |
| `Job history: …` in the log, or `"pages": null` on jobs in the `-Once` result | The photocopier's web page does not answer, or asks for a login. Jobs are still saved, without copies and pages. |
| `Upload of … refused (403)` or `SignatureDoesNotMatch` | Check the keys in the settings file and the computer's date and time. |
| `Upload of … failed` | No internet at that moment: the file waits and leaves at the next run. |
| `… file(s) still waiting to be sent` | No internet: they leave at the next run once it is back. Nothing to do. |

Files that wait are in `C:\ProgramData\WikalaPrinter\outbox`. Never delete them: they are the
readings not sent yet.
