<#
Backs up OpenClaw, proves the backup can be restored, and keeps a second copy somewhere else.

Started by the gateway watchdog when a scheduled backup is due (so it doesn't need the upgrade tool
to be open), and by the upgrade tool's Backups window. Lives next to gateway-watchdog.ps1 in
~\.openclaw. Settings: upgrade-tool-backup.json; results: upgrade-tool-backup-status.json, which the
watchdog reads to notify about failures.

What a run does:
1. `openclaw backup create --verify` into ~\OpenClawBackups. It copies the databases safely while the
   gateway runs. OpenClaw's own old copies of its databases are left out.
2. Restore test: unpacks the backup into a temporary folder, checks that every file is there and
   opens every database, then deletes the folder.
3. Copies the newest backups that aren't there yet to the second folder, and checks each copy's
   SHA-256.
4. Deletes the oldest backups beyond the number to keep, only after 1 (and 2) worked. The one from just
   before the last upgrade stays.

Why not `openclaw backup restore` for the test: without administrator rights it fails, and deletes
what it unpacked, as soon as the backup contains a linked skill folder (EPERM on symlink, seen with
OpenClaw 2026.12.16). So it's unpacked here instead, and the upgrade tool's Restore makes the links
as junctions, which need no rights.
#>
param(
    # Restore-test this backup only.
    [string]$Test = '',
    # Check this backup and unpack it into -To (the upgrade tool's Restore). Changes nothing else.
    [string]$Unpack = '',
    [string]$To = '',
    # List the backups in both folders as JSON.
    [switch]$List,
    # Write -List's or -Unpack's JSON to this file instead: a console's character set garbles names.
    [string]$Out = '',
    [string]$BackupDir = "$env:USERPROFILE\OpenClawBackups"
)
$ErrorActionPreference = 'Stop'
$oc = "$env:USERPROFILE\.openclaw"
$configFile = "$oc\upgrade-tool-backup.json"
$statusFile = "$oc\upgrade-tool-backup-status.json"
$logFile = "$oc\logs\backup.log"
$namePattern = '^\d{4}-\d\d-\d\dT[\w.+-]+-openclaw-backup\.tar\.gz$'

function Write-Json($Value) {
    $j = ConvertTo-Json -InputObject $Value -Depth 6 -Compress
    if ($Out) { [IO.File]::WriteAllText($Out, $j) } else { $j }
}
function Say([string]$m) {
    Write-Output $m
    try { Add-Content -LiteralPath $logFile -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8 } catch {}
}
function Get-BackupConfig {
    $c = [ordered]@{ enabled = $false; every = 'weekly'; day = 'Monday'; hour = 4; keep = 8; test = $true; copyTo = '' }
    try { $j = Get-Content -LiteralPath $configFile -Raw -ErrorAction Stop | ConvertFrom-Json; foreach ($k in @($c.Keys)) { if ($j.PSObject.Properties[$k] -and $null -ne $j.$k) { $c[$k] = $j.$k } } } catch {}
    $c.keep = [math]::Max(2, [int]$c.keep)
    $c
}
# Before each change of its databases' format, OpenClaw saves a full copy next to them, and those stay. On the
# PC this was written on they were 211 of the 320 MB in a backup. Its manual says to leave them out if there's
# a separate backup from before each upgrade, and there is. Older versions don't know the option.
function Get-BackupOptions { try { if (Select-String -LiteralPath "$env:APPDATA\npm\node_modules\openclaw\docs\cli\backup.md" -Pattern '--exclude-migration-backups' -SimpleMatch -Quiet -ErrorAction Stop) { return ' --exclude-migration-backups' } } catch {}; '' }
function Get-Status { try { return (Get-Content -LiteralPath $statusFile -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return [pscustomobject]@{} } }
function Set-Status([hashtable]$Values) {
    $s = Get-Status
    foreach ($k in $Values.Keys) { $s | Add-Member -NotePropertyName $k -NotePropertyValue $Values[$k] -Force }
    ConvertTo-Json -InputObject $s -Depth 5 | Set-Content -LiteralPath $statusFile -Encoding UTF8
}
# rd copes with the long paths in agent workspaces; Remove-Item on Windows PowerShell doesn't.
function Remove-Tree([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    $full = [IO.Path]::GetFullPath($Path)
    if ($full.TrimEnd('\').Split('\').Count -lt 3) { throw "refusing to delete $full" }
    & cmd.exe /c rd /s /q "\\?\$full" 2>$null | Out-Null
    if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue }
}
# Runs openclaw with its output in files: it can leave a child process behind that would hold a pipe
# open for ever.
function Invoke-OpenClaw([string]$ArgsLine, [int]$TimeoutSec) {
    $base = Join-Path ([IO.Path]::GetTempPath()) "ocb-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', "/d /s /c `"openclaw $ArgsLine > `"$base.out`" 2> `"$base.err`"`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null
            return [pscustomobject]@{ ExitCode = -1; Out = ''; Err = "timed out after $([int]($TimeoutSec / 60)) minutes" }
        }
        $read = { param($f) if (Test-Path -LiteralPath $f) { [IO.File]::ReadAllText($f) } else { '' } }
        [pscustomobject]@{ ExitCode = $p.ExitCode; Out = (& $read "$base.out"); Err = (& $read "$base.err") }
    } finally { Remove-Item -LiteralPath "$base.out", "$base.err" -Force -ErrorAction SilentlyContinue }
}
# The reason in a failed command's output, without its progress lines.
function Get-Reason($r) {
    $m = [regex]::Match($r.Out, '"message":\s*"((?:[^"\\]|\\.)*)"')
    if ($m.Success) { return ($m.Groups[1].Value -replace '\\\\', '\' -replace '\\"', '"') }
    $l = @("$($r.Err)`n$($r.Out)" -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^(Backup progress:|openclaw: Retrying)' }) | Select-Object -Last 1
    if ($l) { "$l".Trim() } else { "exit code $($r.ExitCode)" }
}
function Get-NodeExe {
    $cmd = "$oc\gateway.cmd"
    if ((Test-Path -LiteralPath $cmd) -and (Get-Content -LiteralPath $cmd -Raw) -match '(?im)^\s*"([^"\r\n]+\\node\.exe)"' -and (Test-Path -LiteralPath $Matches[1])) { return $Matches[1] }
    $c = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { $c.Source } else { '' }
}
# Unpacks a backup and checks it, in Node.js, which OpenClaw needs anyway. Windows' tar.exe can't: it
# stops at file names outside the system's own character set, and doesn't check gzip's checksum.
# Links aren't created, only listed.
$unpackJs = @'
// node unpack.js <archive.tar.gz> <empty folder> <result.json>
const fs = require('fs'), path = require('path'), zlib = require('zlib');
const [archive, dir, resultFile] = process.argv.slice(2);
const real = p => path.toNamespacedPath(path.resolve(p));          // no 260-character limit
const text = (b, a, n) => { const s = b.subarray(a, a + n), e = s.indexOf(0); return s.subarray(0, e < 0 ? n : e).toString('utf8'); };
async function unpack() {
  const root = path.basename(archive).replace(/\.tar\.gz$/i, '');
  const gz = zlib.createGunzip(), rs = fs.createReadStream(archive);
  rs.on('error', e => gz.destroy(e)); rs.pipe(gz);
  const it = gz[Symbol.asyncIterator](); let queue = [], have = 0;
  const more = async () => { const r = await it.next(); if (r.done) return false; queue.push(r.value); have += r.value.length; return true; };
  const read = async n => {
    while (have < n) if (!await more()) throw new Error("it's cut short");
    const out = []; let left = n;
    while (left > 0) { const b = queue[0]; if (b.length <= left) { out.push(b); left -= b.length; queue.shift(); } else { out.push(b.subarray(0, left)); queue[0] = b.subarray(left); left = 0; } }
    have -= n; return out.length === 1 ? out[0] : Buffer.concat(out, n);
  };
  const place = name => {
    const parts = name.replace(/\/+$/, '').split('/');
    if (parts[0] !== root) throw new Error('its contents are under another name (was the file renamed?)');
    if (parts.some(p => p === '..' || p === '.' || p === '' || /[\\:]/.test(p))) throw new Error('it contains an unsafe path: ' + name);
    return path.join(dir, ...parts);
  };
  let files = 0, bytes = 0, manifest = null, pax = {}, longName = null, longLink = null; const links = [], made = new Set();
  const mkdir = d => { if (!made.has(d)) { fs.mkdirSync(real(d), { recursive: true }); made.add(d); } };
  for (;;) {
    const h = await read(512);
    if (h.every(b => b === 0)) break;                               // end of the archive
    let sum = 256; for (let i = 0; i < 512; i++) if (i < 148 || i > 155) sum += h[i];
    if (sum !== parseInt(text(h, 148, 8).trim(), 8)) throw new Error('it is damaged');
    let size = h[124] & 0x80 ? Number(h.readBigUInt64BE(128)) : parseInt(text(h, 124, 12).trim() || '0', 8);
    const type = String.fromCharCode(h[156]), pad = n => (512 - n % 512) % 512;
    if ('xgLK'.includes(type)) {
      const b = await read(size); await read(pad(size));
      if (type === 'L') longName = text(b, 0, b.length); else if (type === 'K') longLink = text(b, 0, b.length);
      else if (type === 'x') for (let o = 0; o < b.length;) { const sp = b.indexOf(32, o), len = parseInt(b.toString('latin1', o, sp), 10); if (!len) break; const kv = b.toString('utf8', sp + 1, o + len - 1), eq = kv.indexOf('='); pax[kv.slice(0, eq)] = kv.slice(eq + 1); o += len; }
      continue;
    }
    const prefix = h.toString('latin1', 257, 262) === 'ustar' ? text(h, 345, 155) : '';
    const name = pax.path || longName || (prefix ? prefix + '/' : '') + text(h, 0, 100), link = pax.linkpath || longLink || text(h, 157, 100);
    if (pax.size) size = Number(pax.size);
    const mtime = pax.mtime ? Number(pax.mtime) : parseInt(text(h, 136, 12).trim() || '0', 8);
    pax = {}; longName = longLink = null;
    const to = place(name);
    if (type === '5') { mkdir(to); continue; }
    if (type === '2') { links.push({ entry: name.replace(/\/+$/, ''), target: link }); continue; }
    if (type === '1') { mkdir(path.dirname(to)); fs.copyFileSync(real(place(link)), real(to)); files++; continue; }
    if (type !== '0' && type !== '\0' && type !== '7') throw new Error('it contains something unexpected (type ' + type + '): ' + name);
    mkdir(path.dirname(to));
    const fd = fs.openSync(real(to), 'wx'), keep = name === root + '/manifest.json' ? [] : null;
    try {
      for (let left = size; left > 0;) { const b = await read(Math.min(left, 1 << 20)); let o = 0; while (o < b.length) o += fs.writeSync(fd, b, o); if (keep) keep.push(Buffer.from(b)); left -= b.length; }
      if (mtime > 0) fs.futimesSync(fd, mtime, mtime);
    } finally { fs.closeSync(fd); }
    if (keep) manifest = JSON.parse(Buffer.concat(keep).toString('utf8'));
    await read(pad(size)); files++; bytes += size;
  }
  while (await more()) queue = [];                                  // to the end: gzip's own checksum is there
  if (!manifest || !Array.isArray(manifest.assets)) throw new Error('it has no list of its contents (manifest.json)');
  if ((manifest.postgresSnapshots || []).length) throw new Error('it contains PostgreSQL databases, which only OpenClaw itself can restore (openclaw backup restore)');
  const state = manifest.assets.find(a => a.kind === 'state');
  if (!state) throw new Error("it doesn't contain OpenClaw's own folder");
  // Where a file of the live install ends up in the unpacked folder.
  const under = (f, d) => f.toLowerCase().startsWith(d.toLowerCase() + '\\') || f.toLowerCase().startsWith(d.toLowerCase() + '/');
  const find = f => { const a = manifest.assets.filter(x => under(f, x.sourcePath)).sort((x, y) => y.sourcePath.length - x.sourcePath.length)[0]; return a && path.join(dir, a.archivePath, f.slice(a.sourcePath.length + 1)); };
  const cfg = manifest.paths && manifest.paths.configPath && find(manifest.paths.configPath);
  if (cfg && !(fs.existsSync(real(cfg)) && fs.statSync(real(cfg)).size > 1)) throw new Error('openclaw.json is missing or empty in it');
  let sqlite = null; try { sqlite = require('node:sqlite'); } catch {}   // needs Node.js 22.5+
  let databases = 0, checked = 0;
  for (const s of manifest.sqliteSnapshots || []) {
    const f = find(s.sourcePath); if (!f) continue; databases++;
    if (!fs.existsSync(real(f))) throw new Error('a database is missing from it: ' + s.sourcePath);
    if (!sqlite) continue;
    let r; try { const d = new sqlite.DatabaseSync(real(f), { readOnly: true }); try { r = d.prepare('PRAGMA quick_check').all().map(x => Object.values(x)[0]).join('; '); if (r === 'ok' && !d.prepare('select count(*) c from sqlite_master').get().c) r = 'empty'; } finally { d.close(); } } catch (e) { r = e.message; }
    if (r !== 'ok') throw new Error('a database in it is damaged: ' + path.basename(path.dirname(f)) + '\\' + path.basename(f) + ' (' + r.slice(0, 120) + ')');
    checked++;
  }
  return { ok: true, files, bytes, databases, databasesChecked: checked, stateDir: path.join(dir, state.archivePath), stateSource: state.sourcePath, version: manifest.runtimeVersion || '', createdAt: manifest.createdAt || '', workspaceDirs: (manifest.paths || {}).workspaceDirs || [], links, assets: manifest.assets.map(a => ({ kind: a.kind, source: a.sourcePath, path: a.archivePath })) };
}
unpack().catch(e => ({ ok: false, error: /unexpected end of file/.test(e.message) ? "it's cut short" : /incorrect data check|invalid (distance|block|code|stored|bit)|incorrect header/.test(e.message) ? 'it is damaged' : e.message }))
  .then(r => { fs.writeFileSync(resultFile, JSON.stringify(r)); process.exitCode = r.ok ? 0 : 1; });
'@
# Unpacks $Archive into $Dir (new or empty). Throws with a plain reason if anything is wrong with it.
function Expand-Backup([string]$Archive, [string]$Dir) {
    $node = Get-NodeExe
    if (-not $node) { throw "Node.js wasn't found, and it's needed to unpack a backup" }
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    if (@(Get-ChildItem -LiteralPath $Dir -Force).Count) { throw "$Dir isn't empty" }
    $base = Join-Path ([IO.Path]::GetTempPath()) "ocb-$PID-unpack"
    try {
        [IO.File]::WriteAllText("$base.js", $unpackJs)
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $msg = @(& $node "$base.js" $Archive $Dir "$base.json" 2>&1 | ForEach-Object { "$_" }); $ErrorActionPreference = $eap
        if (-not (Test-Path -LiteralPath "$base.json")) { throw "unpacking stopped: $(@($msg | Where-Object { $_ -match 'Error' })[0])" }
        $x = [IO.File]::ReadAllText("$base.json") | ConvertFrom-Json
        if (-not $x.ok) { throw "$($x.error)" }
        $x
    } finally { Remove-Item -LiteralPath "$base.js", "$base.json" -Force -ErrorAction SilentlyContinue }
}
function Test-Backup([string]$Archive) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) "openclaw-restore-test-$PID"
    try {
        Remove-Tree $dir
        $x = Expand-Backup $Archive $dir
        [pscustomobject]@{ Ok = $true; Detail = "$($x.files) files unpacked, $($x.databasesChecked) of $($x.databases) databases opened and checked" }
    } catch { [pscustomobject]@{ Ok = $false; Detail = "$($_.Exception.Message)" } }
    finally { Remove-Tree $dir }   # it holds credentials
}
function Get-Backups([string]$Dir) {
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
    Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $namePattern } | Sort-Object LastWriteTime -Descending
}
function Get-SecondFolderProblem([string]$Dir) {
    if (-not [IO.Path]::IsPathRooted($Dir)) { return "'$Dir' isn't a full path" }
    $full = [IO.Path]::GetFullPath($Dir).TrimEnd('\')
    if ($full -eq [IO.Path]::GetFullPath($BackupDir).TrimEnd('\')) { return 'the second folder is the same as the first' }
    if ("$full\".StartsWith("$oc\", [StringComparison]::OrdinalIgnoreCase)) { return "the second folder can't be inside .openclaw (every backup would contain the ones before it)" }
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { return "can't reach $full" }
    ''
}
# Copies what the second folder is missing among the newest $Keep, so one that was offline (or
# backups made by an upgrade) catch up on the next run.
function Copy-ToSecondFolder([string]$Dir, [int]$Keep) {
    $why = Get-SecondFolderProblem $Dir
    if ($why) { throw $why }
    $have = @{}; foreach ($f in @(Get-Backups $Dir)) { $have[$f.Name] = $f.Length }
    $n = 0
    foreach ($f in @(Get-Backups $BackupDir | Select-Object -First $Keep | Sort-Object LastWriteTime)) {
        if ($have.ContainsKey($f.Name) -and $have[$f.Name] -eq $f.Length) { continue }
        $dst = Join-Path $Dir $f.Name; $part = "$dst.part"
        try {
            Copy-Item -LiteralPath $f.FullName -Destination $part -Force
            if ((Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash) { throw "the copy of $($f.Name) doesn't match the original" }
            Move-Item -LiteralPath $part -Destination $dst -Force
            $n++
        } finally { if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue } }
    }
    $n
}
# The backup from just before the last upgrade: rolling that upgrade back may need it (the upgrade tool's list).
function Get-RollbackBackupName {
    $name = ''
    try { foreach ($l in [IO.File]::ReadAllLines("$oc\logs\upgrade-history.jsonl")) { try { $e = $l | ConvertFrom-Json; if ($e.kind -eq 'upgrade' -and $e.backup) { $name = [IO.Path]::GetFileName("$($e.backup)") } } catch {} } } catch {}
    $name
}
function Remove-OldBackups([string]$Dir, [int]$Keep) {
    $needed = Get-RollbackBackupName
    foreach ($f in @(Get-Backups $Dir | Select-Object -Skip $Keep)) {
        if ($f.Name -eq $needed) { Say "Keeping $($f.Name) too: it's from just before the last upgrade, for rolling back."; continue }
        try { Remove-Item -LiteralPath $f.FullName -Force; Say "Deleted the old backup $($f.Name) from $Dir (keeping the newest $Keep)." } catch { Say "Couldn't delete $($f.FullName): $($_.Exception.Message)" }
    }
}

if ($List) {
    $cfg = Get-BackupConfig; $s = Get-Status
    $tested = $(if ($s.PSObject.Properties['tested'] -and $s.tested) { $s.tested } else { [pscustomobject]@{} })
    $second = @{}; $reach = $null
    if ($cfg.copyTo) { $reach = -not (Get-SecondFolderProblem $cfg.copyTo); if ($reach) { foreach ($f in @(Get-Backups $cfg.copyTo)) { $second[$f.Name] = $f } } }
    $rows = New-Object System.Collections.ArrayList; $names = @{}
    $row = { param($f, $where) $t = $tested.PSObject.Properties[$f.Name]; [void]$rows.Add([pscustomobject]@{ Name = $f.Name; Path = $f.FullName; At = $f.LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ss'); Bytes = $f.Length; Where = $where; Tested = $(if ($t) { [bool]$t.Value.ok } else { $null }); Detail = $(if ($t) { "$($t.Value.detail)" } else { '' }) }) }
    foreach ($f in @(Get-Backups $BackupDir)) { $names[$f.Name] = 1; & $row $f $(if ($second.ContainsKey($f.Name)) { 'both' } else { 'here' }) }
    foreach ($f in $second.Values) { if (-not $names.ContainsKey($f.Name)) { & $row $f 'second' } }
    Write-Json ([pscustomobject]@{ backups = @($rows | Sort-Object At -Descending); secondReachable = $reach })
    exit 0
}

New-Item -ItemType Directory -Force -Path "$oc\logs" | Out-Null
try { if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 1MB) { Set-Content -LiteralPath $logFile -Value (Get-Content -LiteralPath $logFile -Tail 300) -Encoding UTF8 } } catch {}

if ($Unpack) {
    try { Write-Json (Expand-Backup $Unpack $To); exit 0 }
    catch { Remove-Tree $To; Write-Json ([pscustomobject]@{ ok = $false; error = "$($_.Exception.Message)" }); exit 1 }
}

# One at a time: a scheduled backup and "Back up now" would both write, copy and clean up.
$mutex = $null; $owned = $false
try {
    try { $mutex = New-Object System.Threading.Mutex($false, 'Global\OpenClawUpgradeToolBackup'); $owned = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $owned = $true } catch {}
    if (-not $owned) { Write-Output 'Another backup is already running.'; Write-Output '__BACKUP__:busy'; exit 0 }
    $remember = {
        param($name, $t)
        $s = Get-Status; $all = @{}
        if ($s.PSObject.Properties['tested'] -and $s.tested) { foreach ($p in $s.tested.PSObject.Properties) { if ((Test-Path -LiteralPath (Join-Path $BackupDir $p.Name)) -or $p.Name -eq $name) { $all[$p.Name] = $p.Value } } }
        $all[$name] = [pscustomobject]@{ ok = $t.Ok; at = (Get-Date).ToString('o'); detail = $t.Detail }
        Set-Status @{ tested = [pscustomobject]$all }
    }
    if ($Test) {
        Say "Testing $([IO.Path]::GetFileName($Test)): unpacking it into a temporary folder..."
        $t = Test-Backup $Test
        & $remember ([IO.Path]::GetFileName($Test)) $t
        Say $(if ($t.Ok) { "It can be restored: $($t.Detail)." } else { "It can't be restored: $($t.Detail)." })
        Write-Output "__BACKUP__:$(if ($t.Ok) { 'ok' } else { 'fail' })"
        exit 0
    }

    $cfg = Get-BackupConfig
    $start = Get-Date
    Set-Status @{ lastAttempt = $start.ToString('o') }
    try {
        if ((Test-Path -LiteralPath $BackupDir) -and -not (Test-Path -LiteralPath $BackupDir -PathType Container)) { throw "$BackupDir is a file, not a folder" }
        New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
        # A backup needs room for itself and, while it's checked, for its unpacked contents.
        $last = @(Get-Backups $BackupDir)[0]
        $need = [math]::Max(2GB, $(if ($last) { $last.Length * 8 } else { 0 }))
        $free = (New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($BackupDir))).AvailableFreeSpace
        if ($free -lt $need) { throw ("only {0:N1} GB free on {1}, and a backup needs about {2:N1} GB while it runs" -f ($free / 1GB), [IO.Path]::GetPathRoot($BackupDir).TrimEnd('\'), ($need / 1GB)) }
        Say 'Backing up OpenClaw (settings, credentials, chats and workspaces)...'
        $r = Invoke-OpenClaw "backup create --output `"$BackupDir`" --verify --json$(Get-BackupOptions)" 2700
        $m = [regex]::Match($r.Out, '"archivePath":\s*"((?:[^"\\]|\\.)*)"')
        $file = $(if ($m.Success) { $m.Groups[1].Value -replace '\\\\', '\' } else { '' })
        if ($r.ExitCode -ne 0 -or -not $file -or -not (Test-Path -LiteralPath $file)) { throw (Get-Reason $r) }
        $size = (Get-Item -LiteralPath $file).Length
        Say ("Saved {0} ({1:N0} MB)." -f $file, ($size / 1MB))
        if ($cfg.test) {
            Say 'Testing it: unpacking it into a temporary folder...'
            $t = Test-Backup $file
            & $remember ([IO.Path]::GetFileName($file)) $t
            if (-not $t.Ok) { throw "the backup was made but can't be restored: $($t.Detail)" }
            Say "It can be restored: $($t.Detail)."
        }
        Set-Status @{ lastOk = (Get-Date).ToString('o'); lastFile = $file; lastBytes = $size; seconds = [int]((Get-Date) - $start).TotalSeconds; error = '' }
    } catch {
        Set-Status @{ error = "$($_.Exception.Message)" }
        Say "FAILED: $($_.Exception.Message)"
        Write-Output '__BACKUP__:fail'
        exit 1
    }
    # From here the backup itself is safe; trouble with the second copy is reported separately.
    $copyOk = $true
    if ($cfg.copyTo) {
        try {
            Say "Copying to $($cfg.copyTo)..."
            $n = Copy-ToSecondFolder $cfg.copyTo $cfg.keep
            Set-Status @{ copyOk = $true; copyAt = (Get-Date).ToString('o'); copyError = '' }
            Say $(if ($n) { "Copied $n backup$(if ($n -ne 1) { 's' }) and checked $(if ($n -ne 1) { 'them' } else { 'it' })." } else { 'The second folder already has them all.' })
            Remove-OldBackups $cfg.copyTo $cfg.keep
        } catch { $copyOk = $false; Set-Status @{ copyOk = $false; copyError = "$($_.Exception.Message)" }; Say "The second copy FAILED: $($_.Exception.Message)" }
    } else { Set-Status @{ copyOk = $null; copyError = '' } }
    Remove-OldBackups $BackupDir $cfg.keep
    Say ("Done in {0}s." -f [int]((Get-Date) - $start).TotalSeconds)
    Write-Output "__BACKUP__:$(if ($copyOk) { 'ok' } else { 'copyfail' })"
    exit 0
} finally { if ($owned) { try { $mutex.ReleaseMutex() } catch {} }; if ($mutex) { $mutex.Dispose() } }
