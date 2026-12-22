# Wikala

Daily cash sheets for a public-writer office: photo of the paper sheet, lines, review, then
caisse, savings and expenses. Arabic and French, made for phones first.

Python (FastAPI, SQLite) serves a JSON API and the built React app (TypeScript, Tailwind,
Radix, TanStack Query).

## Run with Docker

```bash
docker compose up -d --build                         # http://127.0.0.1:8000, also after a code change
docker compose exec app python -m app.create_admin   # first time, or to reset the owner password
docker compose logs -f                               # what it is doing
docker compose down                                  # stop
```

The database and photos stay in `data/`, outside the container. Do not run the Docker version and
the version below at the same time: both would write to the same database.

To allow phones on the same Wi-Fi, put `WIKALA_BIND=0.0.0.0` in a file named `.env`, run `up` again
and open the computer's IP address. This is plain HTTP: use it only on a network you trust.
Other settings, such as `ANTHROPIC_API_KEY`, go in `.env` too.

After changing `requirements.txt`: `uv pip compile --universal --python-version 3.12 requirements.txt -o requirements.lock`

## Run without Docker

```bash
.venv/bin/python -m app.create_admin                 # once: creates the owner account
.venv/bin/uvicorn app.main:app --reload              # http://127.0.0.1:8000
```

New machine, with Python 3.12:

```bash
python -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
nodeenv -p --node=lts --prebuilt                     # Node.js, inside .venv only
cd frontend && npm install && npm run build
```

To try it from a phone on the same Wi-Fi, add `--host 0.0.0.0` and open the computer's IP address.

## Change the frontend

Keep the server running, then in a second terminal:

```bash
source .venv/bin/activate && cd frontend
npm run dev                                          # http://localhost:5173, updates as you save
npm run build                                        # when done: what port 8000 serves
```

## Automatic photo reading (optional)

Needs a Claude Console account, which is billed per photo: run `ant auth login`, or set
`ANTHROPIC_API_KEY`, then restart. Photos are then sent to Anthropic when someone presses the
button. Without it the button is hidden and lines are typed next to the photo.

## Printer (Konica Minolta bizhub)

The office Windows computer reads the printer every 30 minutes and uploads what changed to a
Supabase Storage bucket; the app imports each new file once, within a minute. Installing it on
the office computer, step by step: [tools/windows/README.md](tools/windows/README.md).
The steps below use a bucket named `printer`; this office's bucket is `job list`.

1. In Supabase: Storage, create a **private** bucket named `printer`. In the SQL editor, let the
   office computer only add files, never read or list them:

   ```sql
   create policy "printer: upload only" on storage.objects
     for insert to anon with check (bucket_id = 'printer');
   ```

2. On the office computer, copy `tools/windows/` (for example to `C:\Wikala\`), rename
   `wikala-printer.config.example.json` to `wikala-printer.config.json` and fill in the printer
   address and the S3 keys (Storage, S3 access keys). S3 keys can read and delete everything in
   the project's storage: instead, `SupabaseUrl` with the **publishable** key and the upload-only
   policy above lets the office computer add files and nothing else. In PowerShell opened as administrator:

   ```powershell
   cd C:\Wikala
   powershell -ExecutionPolicy Bypass -File .\wikala-printer.ps1 -Once      # test: reads, uploads nothing
   powershell -ExecutionPolicy Bypass -File .\wikala-printer.ps1 -Install   # every 30 minutes, and after each start
   ```

   Its log is `C:\ProgramData\WikalaPrinter\log.txt`; files wait in `outbox\` while offline.

3. For the app, add the keys to `.env` (it stays on the server), then `docker compose up -d`:

   ```
   SUPABASE_S3_ENDPOINT=https://YOUR-PROJECT.storage.supabase.co/storage/v1/s3
   SUPABASE_S3_REGION=eu-west-2
   SUPABASE_S3_ACCESS_KEY=...
   SUPABASE_S3_SECRET_KEY=...
   PRINTER_BUCKET="job list"
   ```

   Or, without S3, `SUPABASE_URL` and the **secret** key as `SUPABASE_SECRET_KEY`.

Photocopies appear in the job list as user `COPY` with no name. A job's pages come from the
counters and are left blank when several jobs of the same kind finished between two readings. On a Mac,
`tools/printer_counters.sh` shows the same information once.

## Rules

- One sheet per day: draft → submitted → approved (or returned with a reason).
- Reste en caisse = opening + services + photocopies − expenses − put in savings + taken from savings.
- If the cash was counted, the counted amount is the closing amount, and any gap is shown.
- The balances and monthly figures count approved sheets only.
- Pay: each worker has rules that start on a given month: a monthly salary, plus a percentage of
  the office's daily total, opening cash included, above a threshold (700 DH in a day, 10% above 300 → 40 DH). Either
  can be 0. Payments are expenses linked to the worker; pay only counts as an expense once paid.
- Workers and managers each see their own pay on « أجرتي »: salary, percentage with the days that earned
  it, payments received and what is still owed. Nobody sees a colleague's there.
- Deactivating a worker ends their pay after the current month.
- Expenses paid from savings (electricity, wifi, salaries) have their own page, outside the daily
  sheets. They lower the savings, not the caisse. Anyone may enter one; it counts once a manager
  or the owner approves it. The owner's own entries count at once.

| | Worker | Manager | Owner |
|---|---|---|---|
| Create, fill and submit a sheet | own | all | all |
| Approve or return | | others' sheets | all |
| Withdraw from savings, see dashboard | | yes | yes |
| Reopen an approved sheet, staff, prices, starting savings | | | yes |

## Settings (environment)

| Variable | Meaning |
|---|---|
| `WIKALA_DATA` | Folder for the database, photos and session key (default `data/`). **Back this up.** |
| `DATABASE_URL` | Another database instead of SQLite |
| `WIKALA_HTTPS=1` | Required online: cookies are sent over HTTPS only |
| `WIKALA_SECRET` | Session key, instead of the generated file |
| `WIKALA_READER=0` | Turn photo reading off |
| `WIKALA_READER_MODEL` | Claude model used to read photos |
| `SUPABASE_S3_*`, or `SUPABASE_URL` and `SUPABASE_SECRET_KEY` | Import printer files (see Printer); off when unset |
| `PRINTER_BUCKET` | Bucket of the printer files (default `printer`) |

## Code

`app/ledger.py` holds the business rules, `app/main.py` the API, `app/reader.py` the photo
reading. In `frontend/src`, `pages/` holds one file per screen, `lib/draft.ts` the sheet being
edited, `lib/i18n.tsx` every text and `app.css` the colours. Tests: `.venv/bin/python -m pytest`.
