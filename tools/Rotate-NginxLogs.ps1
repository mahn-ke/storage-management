# Rotates NGINX's access.log and error.log: renames them into logs\archive with a timestamp, has
# NGINX reopen its logs, gzips the archives and deletes those older than -KeepDays.
# Safe to run again at any time.
#
# Renaming works while NGINX has the files open; it keeps writing to the renamed file until
# "nginx -s reopen". If that fails, the archives are left uncompressed so nothing is lost.
# Readers of access.log (Wazuh's logcollector, fah-break) pick up the new file by name.
param(
    [string]$NginxHome = $env:NGINX_HOME,
    [int]$KeepDays = 14
)
$ErrorActionPreference = 'Stop'
if (-not $NginxHome) { throw 'NGINX_HOME is not set' }

$logs = Join-Path $NginxHome 'logs'
$archive = Join-Path $logs 'archive'
New-Item -ItemType Directory -Force -Path $archive | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$rotated = @()
foreach ($name in 'access', 'error') {
    $log = Join-Path $logs "$name.log"
    if (-not (Test-Path $log) -or (Get-Item $log).Length -eq 0) { continue }
    $target = Join-Path $archive "$name-$stamp.log"
    Move-Item -Path $log -Destination $target
    $rotated += $target
    Write-Host ("Rotated {0}.log ({1:N0} MB)" -f $name, ((Get-Item $target).Length / 1MB))
}

if ($rotated) {
    Push-Location $NginxHome
    try { & .\nginx.exe -s reopen 2>&1 | ForEach-Object { Write-Host "$_" } } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "nginx -s reopen failed ($LASTEXITCODE); archives left uncompressed" }
    Start-Sleep -Seconds 5   # let the workers switch to the new files
}

# Compress every archive no longer written to, including ones a previous run couldn't delete.
# Workers left over from an earlier reload can keep the old file open for hours (long-lived
# connections), so read it with sharing and delete it later if it's still held.
Get-ChildItem $archive -Filter '*.log' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddSeconds(-5) } | ForEach-Object {
    $file = $_.FullName
    if (-not (Test-Path "$file.gz")) {
        $source = [System.IO.File]::Open($file, 'Open', 'Read', 'ReadWrite, Delete')
        $destination = [System.IO.File]::Create("$file.gz")
        $gzip = New-Object System.IO.Compression.GZipStream($destination, [System.IO.Compression.CompressionLevel]::Optimal)
        try { $source.CopyTo($gzip) } finally { $gzip.Dispose(); $destination.Dispose(); $source.Dispose() }
        Write-Host ("Compressed {0} to {1:N0} MB" -f $_.Name, ((Get-Item "$file.gz").Length / 1MB))
    }
    try { Remove-Item $file; Write-Host "Removed $($_.Name)" }
    catch { Write-Host "Kept $($_.Name) for the next run: still open ($($_.Exception.Message))" }
}

Get-ChildItem $archive -Filter '*.log.gz' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$KeepDays) } | ForEach-Object {
    Remove-Item $_.FullName
    Write-Host "Deleted $($_.Name) (older than $KeepDays days)"
}
