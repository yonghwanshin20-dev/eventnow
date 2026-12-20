# Daily local crawl for sources that GitHub's US runners cannot reach
# (culture.seoul.go.kr, www.ui4u.go.kr). Registered in Windows Task Scheduler
# as "EventNow Seoul Crawl". Log: %LOCALAPPDATA%\EventNow\crawl.log

$ErrorActionPreference = "Continue"
$repo = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $env:LOCALAPPDATA "EventNow"
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir "crawl.log"
$env:PYTHONIOENCODING = "utf-8"
$env:PYTHONUTF8 = "1"

function Log($msg) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg" | Out-File -Append -Encoding utf8 $log }

# Keep the log small (last ~2000 lines)
if ((Test-Path $log) -and (Get-Item $log).Length -gt 1MB) {
    Get-Content $log -Tail 2000 | Set-Content -Encoding utf8 $log
}

Set-Location $repo
Log "=== start ($repo)"

$python = Join-Path $repo "python\.venv\Scripts\python.exe"
if (-not (Test-Path $python)) { Log "python venv not found: $python"; exit 1 }

# Run a native command, appending its stdout+stderr to the log as UTF-8
function Run { $exe = $args[0]; $rest = @($args | Select-Object -Skip 1); & $exe @rest 2>&1 | ForEach-Object { "$_" } | Out-File -Append -Encoding utf8 $log }

function Test-Rebasing { (Test-Path ".git/rebase-merge") -or (Test-Path ".git/rebase-apply") }

# Bring main up to date with the remote. Returns "ok", "reset" or "fail".
# Crawl output is regenerated every run, so when a rebase conflicts (both this
# job and GitHub Actions rewrite events.json) the local data commits are dropped
# and main is reset to the remote instead of leaving the repo stuck mid-rebase.
# Commits that are not local crawl commits are never dropped; uncommitted
# edits are kept (reset --keep refuses rather than overwrite them).
function Sync-Remote {
    Run git pull --rebase --autostash
    if ($LASTEXITCODE -eq 0) { return "ok" }
    if (-not (Test-Rebasing)) { Log "git pull failed (no conflict: network?)"; return "fail" }
    Log "git pull conflicted; aborting rebase"
    Run git rebase --abort
    $own = @(git log --format=%s "@{u}..HEAD")
    $other = @($own | Where-Object { $_ -notlike "data: local crawl *" })
    if ($other.Count -gt 0) { Log "unpushed non-crawl commits, not resetting: $($other -join ' | ')"; return "fail" }
    Run git reset --keep "@{u}"
    if ($LASTEXITCODE -ne 0) { Log "git reset --keep failed"; return "fail" }
    Log "dropped $($own.Count) local crawl commit(s); main now matches the remote"
    return "reset"
}

if (Test-Rebasing) { Log "aborting leftover rebase"; Run git rebase --abort }
if ((Sync-Remote) -eq "fail") { exit 1 }

$data = @(
    "src/data/events.json", "src/data/events-meta.json",
    "python/data/seoul_detail_cache.json", "python/data/local_detail_cache.json", "python/data/osm_geocode_cache.json",
    "python/data/osm_reverse_cache.json"
)

# A conflict after committing drops our commit, so crawl again on top of the
# fresh remote data (at most twice in total).
for ($attempt = 1; $attempt -le 2; $attempt++) {
    Push-Location (Join-Path $repo "python")
    Run $python run.py --store json --parser rules --sources "seoulportal,city,local"
    $code = $LASTEXITCODE
    Pop-Location
    if ($code -ne 0) { Log "crawler failed (exit $code)"; exit $code }

    $present = @($data | Where-Object { Test-Path $_ })
    if (-not (git status --porcelain -- $present)) { Log "no data changes"; exit 0 }

    Run git add -- @present
    Run git commit -m "data: local crawl $(Get-Date -Format 'yyyy-MM-dd HH:mm') (seoulportal,city,local)"

    # Retry the push a few times in case GitHub Actions pushes in between.
    for ($try = 1; $try -le 3; $try++) {
        $sync = Sync-Remote
        if ($sync -eq "fail") { exit 1 }
        if ($sync -eq "reset") { break }
        Run git push
        if ($LASTEXITCODE -eq 0) { Log "=== pushed"; exit 0 }
        Log "git push failed (try $try)"
    }
    if ($sync -ne "reset") { Log "git push failed"; exit 1 }
    Log "re-crawling on top of the remote data (attempt $($attempt + 1))"
}
Log "gave up after repeated conflicts"
exit 1
