<#
  Back up the RMS docker stack: the database and the uploaded files (expense receipts, report files), together.

  Usage (from this folder, PowerShell):
    .\backup.ps1                      # writes backups\<yyyyMMdd-HHmmss>\
    .\backup.ps1 -Keep 14             # also deletes backup folders older than the newest 14

  Each backup folder holds:
    db.dump        PostgreSQL custom-format dump (pg_restore reads it)
    uploads.tgz    the /app/uploads folder
    manifest.txt   when, which images, which database migration version

  The stack must be running (docker compose up -d). Nothing is stopped: pg_dump takes a consistent snapshot while
  people keep working. Copy the backups folder to another machine or cloud storage; a backup on the same disk is lost
  with the disk. .env (DB_PASSWORD, JWT_SECRET_KEY) is not included; keep a secure copy of it separately.
#>
param(
  [int]$Keep = 0
)
# Docker writes progress to stderr, which Windows PowerShell 5.1 turns into errors when output is redirected
# (e.g. a Task Scheduler log). So failures are detected from exit codes (Invoke-Checked) and explicit throws instead.
$ErrorActionPreference = "Continue"
Set-Location -Path $PSScriptRoot

function Invoke-Checked([string]$what, [scriptblock]$cmd) {
  & $cmd
  if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)." }
}

$running = docker compose ps --services --status running
if (-not ($running -contains "db") -or -not ($running -contains "api")) {
  throw "The db and api services must be running. Start the stack with: docker compose up -d"
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$dir = Join-Path $PSScriptRoot "backups\$stamp"
New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
Write-Host "Backing up to $dir"

# 1. Database: dump inside the container, then copy the file out (binary-safe; no PowerShell redirection).
Invoke-Checked "pg_dump" { docker compose exec -T db pg_dump -U postgres -d restaurant_management_db -Fc -f /tmp/rms-backup.dump }
$db = docker compose ps -q db
Invoke-Checked "copying the database dump" { docker cp "${db}:/tmp/rms-backup.dump" (Join-Path $dir "db.dump") }
docker compose exec -T db rm -f /tmp/rms-backup.dump | Out-Null

# 2. Uploaded files
Invoke-Checked "archiving uploads" { docker compose exec -T api tar czf /tmp/uploads.tgz -C /app/uploads . }
$api = docker compose ps -q api
Invoke-Checked "copying uploads" { docker cp "${api}:/tmp/uploads.tgz" (Join-Path $dir "uploads.tgz") }
docker compose exec -T api rm -f /tmp/uploads.tgz | Out-Null

# 3. Manifest: what this backup belongs to
$version = (docker compose exec -T db psql -U postgres -d restaurant_management_db -At -c "select version_num from alembic_version") -join ""
$images = docker compose images
$counts = (docker compose exec -T db psql -U postgres -d restaurant_management_db -At -F " " -c "select 'users=' || (select count(*) from users), 'orders=' || (select count(*) from orders), 'payments=' || (select count(*) from payments)") -join ""
@(
  "created=$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'))",
  "migration=$version",
  "rows=$counts",
  "images:",
  $images
) | Set-Content -Encoding utf8 (Join-Path $dir "manifest.txt")

$size = "{0:N1} MB" -f (((Get-ChildItem $dir | Measure-Object Length -Sum).Sum) / 1MB)
Write-Host "Done: $dir ($size, migration $version, $counts)"

# 4. Optional rotation
if ($Keep -gt 0) {
  $old = Get-ChildItem (Join-Path $PSScriptRoot "backups") -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending | Select-Object -Skip $Keep
  foreach ($o in $old) { Remove-Item -Recurse -Force $o.FullName; Write-Host "Removed old backup $($o.Name)" }
}
