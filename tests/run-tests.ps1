# Runs every *.test.ps1 in this folder under Windows PowerShell and, if it's there, PowerShell 7: the
# scripts have to work under both. Needs Node.js 22.5 or later. Doesn't touch the real OpenClaw.
#   powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1 [-Only backup] [-Jobs 2]
# -Jobs: how many test files run at the same time (default: half the cores, 4 at most). Never the same file twice at once: each has its own
# ports and its own temp folder. They run at below-normal priority, so a gateway on the same PC goes first.
param([string]$Only = '', [int]$Jobs = 0)
if ($Jobs -lt 1) { $Jobs = [math]::Max(1, [math]::Min(4, [math]::Floor([Environment]::ProcessorCount / 2))) }
$hosts = @("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
$p7 = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($p7) { $hosts += $p7.Source }
$bad = @(); $n = 0; $script:k = 0
# Slowest first, so that none of them is left for the end.
$slow = 'upgrade-back', 'upgrade-fails', 'upgrade', 'restore', 'restore-back', 'watchdog-outages', 'watchdog-backups', 'backup', 'watchdog-speed'
$files = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter "*$Only*.test.ps1" | Sort-Object { $i = [array]::IndexOf($slow, ($_.BaseName -replace '\.test$', '')); $(if ($i -lt 0) { 99 } else { $i }) }, Name)
$out = Join-Path $(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }) "ocut-r$PID"; New-Item -ItemType Directory -Force $out | Out-Null
# A program a test had started, or a virus scanner, can still have the file open.
function Read-Shared([string]$Path) {
    for ($i = 0; ; $i++) {
        try { $s = New-Object IO.FileStream($Path, 'Open', 'Read', 'ReadWrite, Delete'); $r = New-Object IO.StreamReader($s, $true); try { return $r.ReadToEnd().TrimEnd() } finally { $r.Dispose() } }
        catch { if ($i -ge 20) { return "(its output can't be read: $($_.Exception.Message))" }; Start-Sleep -Milliseconds 250 }
    }
}
foreach ($h in $hosts) {
    $hn = [IO.Path]::GetFileNameWithoutExtension($h)
    # Windows PowerShell can't load its own modules with PowerShell 7's module path.
    $old = $env:PSModulePath; $oldTemp = $env:TEMP
    if ($h -like '*\WindowsPowerShell\*') { $env:PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules;$env:ProgramFiles\WindowsPowerShell\Modules" }
    try {
        $todo = New-Object System.Collections.Queue; foreach ($t in $files) { $todo.Enqueue($t) }
        $running = @()
        while ($todo.Count -or $running.Count) {
            while ($todo.Count -and $running.Count -lt $Jobs) {
                $t = $todo.Dequeue(); $name = $t.BaseName -replace '\.test$', ''; $f = Join-Path $out "$hn-$name.txt"
                $env:TEMP = $env:TMP = (New-Item -ItemType Directory -Force (Join-Path $out ($script:k++))).FullName
                $p = Start-Process $h -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($t.FullName)`"" -PassThru -NoNewWindow -RedirectStandardOutput $f -RedirectStandardError "$f.err"
                $null = $p.Handle   # or ExitCode stays empty
                try { $p.PriorityClass = 'BelowNormal' } catch {}
                $running += [pscustomobject]@{ P = $p; Name = $name; File = $f; At = Get-Date }
            }
            Start-Sleep -Milliseconds 300
            $done = @($running | Where-Object { $_.P.HasExited })   # looked at once: another one can end while these are printed
            foreach ($r in $done) {
                $r.P.WaitForExit()
                Write-Host ("{0}  ({1}, {2:N0} s)" -f $r.Name, $hn, ((Get-Date) - $r.At).TotalSeconds)
                foreach ($x in $r.File, "$($r.File).err") { if (Test-Path -LiteralPath $x) { $o = Read-Shared $x; if ($o) { Write-Host $o } } }
                $n++; if ($r.P.ExitCode) { $bad += "$($r.Name) under $hn" }
            }
            $running = @($running | Where-Object { $done -notcontains $_ })
        }
    } finally { $env:PSModulePath = $old; $env:TEMP = $env:TMP = $oldTemp }
}
Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
if ($n -ne $files.Count * $hosts.Count) { $bad += "only $n of $($files.Count * $hosts.Count) test runs finished" }
Write-Host $(if ($bad.Count) { "FAILED: $($bad -join ', ')" } else { "All $n test runs passed" })
exit $(if ($bad.Count -or -not $n) { 1 } else { 0 })
