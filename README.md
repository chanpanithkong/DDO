# RMS BMC

The repository is organized as a backend service, shared documentation, and a frontend app:

- `backend/` — FastAPI service, database migrations, and tests.
- `docs/` — project documentation.
- `frontend/` — Next.js application.

## Run the backend

See [backend/README.md](backend/README.md) for PostgreSQL setup, environment variables, migrations, tests and Docker. Quick start:

```bash
cd backend
python -m venv .venv && .venv/Scripts/activate
pip install -r requirements.txt
cp .env.example .env            # set DB_PASSWORD and JWT_SECRET_KEY
python -m alembic upgrade head
python -m scripts.seed --demo --admin-password "<10+ characters>"
python -m uvicorn app.main:app --reload --port 8000
```

Or the whole stack with Docker from this folder: `docker compose --env-file backend/.env up -d --build` (configure `backend/.env` first; see `backend/.env.example`).

Docs: [implementation plan](docs/IMPLEMENTATION_PLAN.md), [frontend integration](docs/FRONTEND_INTEGRATION.md), [requirements traceability](docs/TRACEABILITY.md).

## Run the frontend

```bash
cd frontend
npm ci
npm run dev
```

## Run the Docker

```bash
docker compose up -d –build
docker compose --env-file .env up --pull always -d
docker exec -it rms-api-1 python -m scripts.seed --admin-username admin --admin-password "<your new password>"
```
## Backup and restore

The database and the uploaded files (expense receipts, background report files in the `uploads` volume) are backed up together. Run from this folder in PowerShell while the stack is running:

```powershell
.\backup.ps1              # writes backups\<yyyyMMdd-HHmmss>\ (db.dump, uploads.tgz, manifest.txt)
.\backup.ps1 -Keep 14     # same, and keeps only the newest 14 backups
```

Nothing is stopped during a backup. To restore:

```powershell
.\restore.ps1 -From backups\20261127-151649
```

`restore.ps1` refuses a backup made by a newer API image than the one running, takes a safety backup of the current state first, asks you to type RESTORE, then replaces the database and uploads and restarts the services. Undo a restore by restoring the safety backup it made.

- Copy `backups\` to another machine or cloud storage; a backup on the same disk is lost with the disk. The backups contain customer and staff data: store them securely.
- `.env` (DB_PASSWORD, JWT_SECRET_KEY) is not in the backup. Keep a secure copy of it separately; a restored system needs it.
- Daily backup with Windows Task Scheduler: program `powershell.exe`, arguments `-NoProfile -ExecutionPolicy Bypass -File "<this folder>\backup.ps1" -Keep 14`, start in `<this folder>`.
- Test a restore now and then on a spare installation.
