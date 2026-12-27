# Windows PowerShell 5.1. Run_me.bat sets execution policy for this process only.
param([switch]$NoBrowser, [switch]$Stop)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path $PSScriptRoot
Set-Location -LiteralPath $root
$runtime = Join-Path $root '.runtime'
$backend = Join-Path $root 'backend'
$frontend = Join-Path $root 'frontend'
$python = Join-Path $backend '.venv\Scripts\python.exe'
$vite = Join-Path $frontend 'node_modules\vite\bin\vite.js'
$web = 'http://localhost:5173'
$api = 'http://127.0.0.1:8000'
$dbFile = Join-Path $runtime 'db.id'
$services = @(
    @{ Name='backend'; Port=8000; Dir=$backend; Exe=$python; Url="$api/health"
       Args="-m uvicorn app.main:app --app-dir `"$backend`" --host 127.0.0.1 --port 8000 --no-access-log" }
    @{ Name='frontend'; Port=5173; Dir=$frontend; Exe='node.exe'; Url=$web
       Args="`"$vite`" --host localhost --port 5173 --strictPort" }
)

function Enter-Launcher {
    [void][IO.Directory]::CreateDirectory($runtime)
    try {
        return [IO.File]::Open("$runtime\launcher.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    } catch { throw 'Another launcher is busy or .runtime is not writable. Try again shortly.' }
}

function Get-ServiceProcess($service) {
    $ports = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
    if ($ports.Port -notcontains $service.Port) { return }
    $ids = @(Get-NetTCPConnection -LocalPort $service.Port -State Listen |
        Select-Object -ExpandProperty OwningProcess -Unique)
    if ($ids.Count -eq 1) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$($ids[0])"
        if ($proc.CommandLine -and $proc.CommandLine.TrimEnd().EndsWith(" " + $service.Args)) {
            return Get-Process -Id $ids[0]
        }
    }
    throw "Port $($service.Port) is occupied by another application ($ids). Close it and retry."
}

function Confirm-Setup($message) {
    if ((Read-Host "$message [y/N]") -ne 'y') { throw 'Setup cancelled. No further steps taken.' }
}

function Assert-LocalDocker {
    $endpoint = if ($env:DOCKER_HOST) { $env:DOCKER_HOST }
                else { docker context inspect --format '{{.Endpoints.docker.Host}}' }
    if ($endpoint -notlike 'npipe:////./pipe/*') {
        throw 'Select a local Docker Desktop context before running Astral.'
    }
}

function Initialize-Environment {
    if (!(Test-Path -LiteralPath '.env' -PathType Leaf)) {
        throw 'Missing .env. Copy .env.example to .env and configure PostgreSQL and JWT_SECRET_KEY (README.md).'
    }
    foreach ($tool in 'docker.exe','node.exe','npm.cmd') {
        if (!(Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Missing $tool. Install Docker Desktop and Node.js (see README.md)." }
    }
    Assert-LocalDocker
    docker compose version --short | Out-Null
    if ($LASTEXITCODE) { throw 'Docker Compose is required.' }
    if (!(Test-Path -LiteralPath $python)) {
        Confirm-Setup 'Create backend\.venv with Python 3.12 and install dependencies?'
        python.exe -m venv backend\.venv
        if ($LASTEXITCODE) { throw 'Cannot create venv. Check Python 3.12.' }
        $install = $true
    } else {
        $ErrorActionPreference = 'Continue'
        & $python -c 'import uvicorn, fastapi, alembic, psycopg, dotenv, googleapiclient' 2>$null
        $ErrorActionPreference = 'Stop'
        if ($LASTEXITCODE) {
            Confirm-Setup 'Install missing backend dependencies?'
            $install = $true
        }
    }
    if ($install) {
        & $python -m pip install -r backend\requirements.txt
        if ($LASTEXITCODE) { throw 'pip install failed.' }
    }
    if (!(Test-Path -LiteralPath $vite)) {
        Confirm-Setup 'Install frontend dependencies using npm ci (replaces node_modules)?'
        npm.cmd ci --prefix frontend
        if ($LASTEXITCODE) { throw 'npm ci failed.' }
    }
    # Use the same settings parser as the API. Never echo database URLs or credentials.
    $config = @"
import os, sys
sys.path.insert(0, 'backend')
from app.core.config import settings
from dotenv import dotenv_values
from sqlalchemy.engine import make_url
env = {**dotenv_values('.env', encoding='utf-8-sig'), **os.environ}
url = make_url(settings.DATABASE_URL.get_secret_value())
port = int(env.get('POSTGRES_PORT') or 55432)
if not settings.JWT_SECRET_KEY or not settings.JWT_SECRET_KEY.get_secret_value():
    sys.exit('Missing JWT_SECRET_KEY in .env')
if (url.host not in ('localhost','127.0.0.1') or url.port != port or url.query or
    url.database != env.get('POSTGRES_DB') or url.username != env.get('POSTGRES_USER') or
    not url.password or url.password != env.get('POSTGRES_PASSWORD')):
    sys.exit('DATABASE_URL must match the local Compose POSTGRES_* settings in .env')
if '$web' not in settings.CORS_ORIGINS or settings.GOOGLE_FRONTEND_ORIGIN != '$web':
    sys.exit('Check CORS_ORIGINS and GOOGLE_FRONTEND_ORIGIN for $web')
print(port, settings.API_PREFIX)
"@
    $result = $config | & $python -
    if ($LASTEXITCODE) { throw 'Invalid backend configuration. Check .env and README.md.' }
    $script:dbPort, $prefix = $result -split ' ', 2
    $env:VITE_DATA_SOURCE = 'api'
    $env:VITE_API_BASE_URL = "$api$prefix"
}

function Start-Database {
    Write-Host '[2/6] Checking Docker Desktop...'
    $ErrorActionPreference = 'Continue'
    docker info --format '{{.ServerVersion}}' 2>$null | Out-Null
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE) {
        Write-Host 'Starting Docker Desktop (up to 120 seconds)...'
        docker desktop start --timeout 120
        if ($LASTEXITCODE) { throw 'Docker Desktop did not start. Check Docker Desktop and WSL.' }
    }
    Write-Host "[3/6] Waiting for PostgreSQL on port $dbPort..."
    $previous = docker compose ps -q db
    if ($LASTEXITCODE) { throw 'Cannot read Compose status. Check .env.' }
    docker compose up -d --no-recreate --wait --wait-timeout 60 db
    if ($LASTEXITCODE) { throw "PostgreSQL unavailable. Check Docker and port $dbPort." }
    $container = docker compose ps -q db
    if (!$container) { throw 'Database container not found.' }
    if (!$previous) {
        Set-Content -LiteralPath $dbFile -Value $container
        $script:startedDatabase = $true
    }
    $binding = docker compose port db 5432
    if ($binding -ne "127.0.0.1:$dbPort") { throw 'Existing database port does not match .env.' }

    Push-Location -LiteralPath $backend
    try {
        $env:PGCONNECT_TIMEOUT = '5'
        $check = @"
from alembic.config import Config
from alembic.runtime.migration import MigrationContext
from alembic.script import ScriptDirectory
from app.core.database import engine
with engine.connect() as connection:
    current = MigrationContext.configure(connection).get_current_heads()
    expected = ScriptDirectory.from_config(Config('alembic.ini')).get_heads()
    print('ready' if set(current) == set(expected) else 'upgrade')
"@
        $schema = $check | & $python -
        if ($LASTEXITCODE) { throw 'Cannot check database. Verify PostgreSQL credentials and migrations.' }
        if ($schema -eq 'upgrade') {
            Confirm-Setup 'Database migration needed. Back up existing data first. Run alembic upgrade head?'
            & $python -m alembic upgrade head
            if ($LASTEXITCODE) { throw 'Migration failed. Check database schema.' }
        }
    } finally { Pop-Location }
}

function Start-WebService($service) {
    $name = $service.Name
    $process = Get-ServiceProcess $service
    if (!$process) {
        $process = Start-Process -FilePath $service.Exe -ArgumentList $service.Args -WorkingDirectory $service.Dir`
            -WindowStyle Hidden -PassThru -RedirectStandardOutput "$runtime\$name.log" -RedirectStandardError "$runtime\$name.err.log"
        $started.Add($process)
    } else { Write-Host "Reusing $name (PID $($process.Id))" }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (!$process.HasExited -and $timer.Elapsed.TotalSeconds -lt 45) {
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $service.Url -TimeoutSec 3 -MaximumRedirection 0
            $ready = if ($name -eq 'backend') { ($response.Content | ConvertFrom-Json).status -eq 'ok' }
                     else { $response.Content -match '<title>Astral' }
        } catch { $ready = $false }
        if ($ready -and !$process.HasExited) {
            if (!(Get-ServiceProcess $service)) { throw "Lost $name listener." }
            return
        }
        Start-Sleep -Milliseconds 400
    }
    throw "Failed to start $name. Check $runtime\$name.err.log"
}

function Stop-Database {
    if (Test-Path -LiteralPath $dbFile) {
        Assert-LocalDocker
        $current = docker compose ps -q db
        if ($LASTEXITCODE) { throw 'Cannot check Docker status.' }
        if ($current -and $current -eq (Get-Content -LiteralPath $dbFile)) {
            docker stop $current | Out-Null
            if ($LASTEXITCODE) { throw 'Cannot stop PostgreSQL.' }
            Write-Host 'Stopped PostgreSQL. Data volume preserved.'
        }
        Remove-Item -LiteralPath $dbFile
    } else { Write-Host 'Leaving any pre-existing database running.' }
}

function Stop-Astral {
    foreach ($service in $services) {
        $process = Get-ServiceProcess $service
        if ($process) {
            $process.Kill()
            if (!$process.WaitForExit(5000)) { throw "Timeout stopping $($service.Name)." }
            Write-Host "Stopped $($service.Name)"
        }
    }
    Stop-Database
}

$started = [Collections.Generic.List[Diagnostics.Process]]::new()
try {
    Write-Host '========== ASTRAL | Schedule Management ==========' -ForegroundColor Cyan
    $lock = Enter-Launcher
    try {
        if ($Stop) { Stop-Astral; exit 0 }
        Write-Host '[1/6] Checking environment...'
        foreach ($service in $services) { $null = Get-ServiceProcess $service }
        Initialize-Environment
        Start-Database
        Write-Host '[4/6] Waiting for FastAPI...'
        Start-WebService $services[0]
        Write-Host '[5/6] Waiting for Vite...'
        Start-WebService $services[1]
    } catch {
        foreach ($process in $started) {
            if (!$process.HasExited) { taskkill.exe /PID $process.Id /T /F | Out-Null }
        }
        if ($startedDatabase) { Stop-Database }
        throw
    } finally { $lock.Dispose() }

    Write-Host '[6/6] All services are ready.' -ForegroundColor Green
    Write-Host "Website    $web"
    Write-Host "API docs   $api/docs"
    Write-Host "Database   localhost:$dbPort"
    if (!$NoBrowser) { Start-Process $web }
    while ($true) {
        Write-Host ' [1] Website   [2] API docs   [3] Logs   [4] Stop services   [0] Exit (keep running)'
        $choice = Read-Host 'Select'
        switch ($choice) {
            '1' { Start-Process $web }
            '2' { Start-Process "$api/docs" }
            '3' {
                foreach ($file in Get-ChildItem -LiteralPath $runtime -Filter '*.log') {
                    Write-Host "--- $($file.Name) ---"
                    Get-Content -LiteralPath $file.FullName -Tail 20
                }
            }
            '4' {
                $lock = Enter-Launcher
                try { Stop-Astral } finally { $lock.Dispose() }
                exit 0
            }
            '0' { exit 0 }
            default { if (!$choice -and [Console]::IsInputRedirected) { exit 0 } }
        }
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
