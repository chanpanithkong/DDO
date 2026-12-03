<#
  Restore the RMS docker stack from a folder made by backup.ps1 (database + uploaded files).

  Usage (from this folder, PowerShell):
    .\restore.ps1 -From backups\20261127-101500

  What it does, in order:
    1. Checks the backup folder and that the stack is running.
    2. Checks the backup's database migration version is one this API image knows. A backup made by a NEWER image is
       refused (restore it with that image); an older one is fine, the API upgrades it when it starts.
    3. Takes a fresh safety backup of the current state with backup.ps1 (skip only with -NoSafetyBackup).
    4. Asks you to type RESTORE (skip with -Yes for scheduled use).
    5. Stops web, worker and api; replaces everything in the database with the backup; starts api; replaces the
       uploaded files; starts worker and web.

  Everything currently in the database and uploads is replaced. The safety backup from step 3 is how you undo it.
#>
param(
  [Parameter(Mandatory = $true)][string]$From,
  [switch]$Yes,
  [switch]$NoSafetyBackup
)
# Docker writes progress to stderr, which Windows PowerShell 5.1 turns into errors when output is redirected
# (e.g. a Task Scheduler log). So failures are detected from exit codes (Invoke-Checked) and explicit throws instead.
$ErrorActionPreference = "Continue"
Set-Location -Path $PSScriptRoot

function Invoke-Checked([string]$what, [scriptblock]$cmd) {
  & $cmd
  if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)." }
}
function Wait-Healthy([string]$service) {
  for ($i = 0; $i -lt 60; $i++) {
    $h = (docker compose ps $service --format "{{.Health}}") -join ""
    if ($h -eq "healthy") { return }
    Start-Sleep -Seconds 2
  }
  throw "$service did not become healthy; check: docker compose logs $service"
}

# 1. Inputs and stack
$src = Resolve-Path $From -ErrorAction Stop
$dbDump = Join-Path $src "db.dump"
$uploads = Join-Path $src "uploads.tgz"
if (-not (Test-Path $dbDump)) { throw "No db.dump in $src" }
$running = docker compose ps --services --status running
if (-not ($running -contains "db") -or -not ($running -contains "api")) {
  throw "The db and api services must be running first: docker compose up -d"
}
$db = docker compose ps -q db
$api = docker compose ps -q api

# 2. Version check
Invoke-Checked "copying the dump" { docker cp $dbDump "${db}:/tmp/restore.dump" }
$copy = docker compose exec -T db pg_restore -a -t alembic_version -f - /tmp/restore.dump
$idx = [array]::IndexOf($copy, ($copy | Where-Object { $_ -like "COPY *alembic_version*" } | Select-Object -First 1))
if ($idx -lt 0) { throw "The backup has no alembic_version table; it isn't an RMS database dump." }
$backupVersion = $copy[$idx + 1].Trim()
$history = (docker compose exec -T api python -m alembic history) -join "`n"
$current = (docker compose exec -T db psql -U postgres -d restaurant_management_db -At -c "select version_num from alembic_version") -join ""
if ($history -notmatch [regex]::Escape($backupVersion)) {
  throw "The backup is at migration $backupVersion, which this API image doesn't know (it is newer). Restore it with the same or a newer rms-api image."
}
Write-Host "Backup: $src"
Write-Host "Backup migration: $backupVersion   current database: $current   (image knows it: yes)"
if (Test-Path (Join-Path $src "manifest.txt")) { Get-Content (Join-Path $src "manifest.txt") | Select-Object -First 3 | ForEach-Object { Write-Host "  $_" } }

# 3. Safety backup of the current state
if (-not $NoSafetyBackup) {
  Write-Host "Taking a safety backup of the current state first..."
  & (Join-Path $PSScriptRoot "backup.ps1")
}

# 4. Confirmation
if (-not $Yes) {
  $answer = Read-Host "This REPLACES everything in the database and uploads with the backup. Type RESTORE to continue"
  if ($answer -ne "RESTORE") { docker compose exec -T db rm -f /tmp/restore.dump | Out-Null; Write-Host "Cancelled. Nothing changed."; exit 1 }
}

# 5. Restore
Invoke-Checked "stopping web, worker and api" { docker compose stop web worker api }
Invoke-Checked "clearing the database" { docker compose exec -T db psql -U postgres -d restaurant_management_db -v ON_ERROR_STOP=1 -q -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;" }
Invoke-Checked "restoring the database" { docker compose exec -T db pg_restore -U postgres -d restaurant_management_db --no-owner --no-acl --exit-on-error /tmp/restore.dump }
docker compose exec -T db rm -f /tmp/restore.dump | Out-Null

Invoke-Checked "starting api" { docker compose start api }
Wait-Healthy "api"
if (Test-Path $uploads) {
  Invoke-Checked "copying uploads" { docker cp $uploads "${api}:/tmp/uploads.tgz" }
  # Extract as the app user so the files stay writable by the app; docker cp left the archive owned by root, so root removes it.
  Invoke-Checked "restoring uploads" { docker compose exec -T api sh -c "find /app/uploads -mindepth 1 -delete && tar xzf /tmp/uploads.tgz -C /app/uploads" }
  docker compose exec -T -u root api rm -f /tmp/uploads.tgz | Out-Null
} else {
  Write-Host "No uploads.tgz in the backup; uploaded files were left as they are."
}
Invoke-Checked "starting worker and web" { docker compose start worker web }

$counts = (docker compose exec -T db psql -U postgres -d restaurant_management_db -At -F " " -c "select 'users=' || (select count(*) from users), 'orders=' || (select count(*) from orders), 'payments=' || (select count(*) from payments)") -join ""
Write-Host "Restored from $src ($counts). Sign in and check recent orders."
