[CmdletBinding()]
param([ValidateRange(1024,65535)][int]$Port=18746,[switch]$NoBrowser,[switch]$Quiet)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$maxLen = 32MB
$utf8 = New-Object System.Text.UTF8Encoding($false)
$ascii = [System.Text.Encoding]::ASCII
$siteAddress = "127.0.0.1:$Port"
$siteUrl = "http://$siteAddress/"
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$rand = New-Object byte[] 32
try { $rng.GetBytes($rand) } finally { $rng.Dispose() }
$secret = [Convert]::ToBase64String($rand)

function Get-Roots {
    $config = Join-Path $PSScriptRoot 'save-folder.txt'
    $override = $env:SILKSONG_SAVE_DIR
    if (-not $override -and [IO.File]::Exists($config)) {
        $override = [IO.File]::ReadAllText($config).Trim()
    }
    if ($override) {
        $resolved = [Environment]::ExpandEnvironmentVariables($override.Trim().Trim('"'))
        @{ path=$resolved; mode='custom' }
        return
    }
    $profileRoot = $env:USERPROFILE
    if (-not $profileRoot) { $profileRoot = [Environment]::GetFolderPath('UserProfile') }
    $localRoot = $env:LOCALAPPDATA
    if (-not $localRoot) { $localRoot = Join-Path (Join-Path $profileRoot 'AppData') 'Local' }
    $low = Join-Path (Join-Path $profileRoot 'AppData') 'LocalLow'
    @{ path=(Join-Path (Join-Path $low 'Team Cherry') 'Hollow Knight Silksong'); mode='standard' }
    $pkg = Join-Path (Join-Path $localRoot 'Packages') 'TeamCherry.Silksong_y4jvztpgccj42'
    @{ path=(Join-Path (Join-Path $pkg 'SystemAppData') 'wgs'); mode='xbox' }
}

function Get-Candidates {
    $byId = @{}
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($root in Get-Roots) {
            $entry = Get-Item -LiteralPath $root.path -ErrorAction SilentlyContinue
            if ($null -eq $entry) { continue }
            $rootFile = -not $entry.PSIsContainer
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($rootFile) {
                if ($root.mode -ne 'custom') { continue }
                $files = @($entry)
            } else {
                $files = @(Get-ChildItem -LiteralPath $entry.FullName -File -Depth 2 -Recurse -ErrorAction SilentlyContinue)
            }
            foreach ($f in $files) {
                try {
                    if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $f.Length -le 0 -or $f.Length -gt $maxLen) { continue }
                    $n = [regex]::Match($f.Name, '^user([1-4])\.dat$', 'IgnoreCase')
                    $slot = $null
                    if ($n.Success) { $slot = [int]$n.Groups[1].Value }
                    else {
                        if ($root.mode -eq 'standard' -or (-not $rootFile -and $f.Name -notmatch '^[0-9a-f]{32}$')) { continue }
                        $peek = New-Object byte[] 256
                        $h = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite,Delete')
                        try { $count = $h.Read($peek,0,$peek.Length) } finally { $h.Dispose() }
                        $maybe = $utf8.GetString($peek,0,$count).TrimStart().TrimStart([char]0xFEFF).TrimStart()
                        $magic = $count -gt 22 -and $peek[0] -eq 0 -and $peek[1] -eq 1 -and $peek[5] -eq 255 -and $peek[17] -eq 6
                        if (-not $magic -and -not $maybe.StartsWith('{')) { continue }
                    }
                    $id = [BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($f.FullName))).Replace('-','').Substring(0,24).ToLowerInvariant()
                    $mtime = [long][Math]::Floor(($f.LastWriteTimeUtc - [datetime]'1970-01-01Z').TotalMilliseconds)
                    $name = if ($slot) { $f.Name } else { 'Local save' }
                    $byId[$id] = [pscustomobject]@{ file=$f.FullName; meta=[ordered]@{ id=$id; slot=$slot; mtime=$mtime; name=$name; source=$root.mode } }
                } catch { continue }
            }
        }
        $byId.Values | Sort-Object -Property @{Expression={$_.meta.mtime};Descending=$true},@{Expression={$_.meta.id};Descending=$true} | Select-Object -First 24
    } finally { $sha.Dispose() }
}

function Read-HttpHeader([IO.Stream]$stream) {
    $buf = New-Object byte[] 16384
    $end = 0
    while ($end -lt $buf.Length) {
        $v = $stream.ReadByte()
        if ($v -lt 0) { return $null }
        $buf[$end++] = [byte]$v
        if ($end -ge 4 -and $buf[$end-4] -eq 13 -and $buf[$end-3] -eq 10 -and $buf[$end-2] -eq 13 -and $buf[$end-1] -eq 10) {
            return $ascii.GetString($buf,0,$end-4)
        }
    }
    return $null
}

function Write-Http([IO.Stream]$stream,[string]$code,[byte[]]$bytes=@(),[string]$mime='text/plain; charset=utf-8') {
    $header = "HTTP/1.1 $code`r`nContent-Type: $mime`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nX-Frame-Options: DENY`r`nCross-Origin-Resource-Policy: same-origin`r`nConnection: close`r`n`r`n"
    $encoded = $ascii.GetBytes($header)
    $stream.Write($encoded,0,$encoded.Length)
    if ($bytes.Length) { $stream.Write($bytes,0,$bytes.Length) }
}

function Send-LocalSave([IO.Stream]$stream,[string]$file) {
    try {
        $stamp = [IO.File]::GetLastWriteTimeUtc($file)
        $fs = [IO.File]::Open($file,'Open','Read','ReadWrite,Delete')
        try {
            $size = $fs.Length
            if ($size -le 0 -or $size -gt $maxLen) { Write-Http $stream '409 Conflict'; return }
            $bytes = New-Object byte[] ([int]$size)
            $read = 0
            while ($read -lt $bytes.Length) {
                $n = $fs.Read($bytes,$read,$bytes.Length-$read)
                if ($n -le 0) { break }
                $read += $n
            }
            if ($read -ne $bytes.Length -or $fs.Length -ne $size -or [IO.File]::GetLastWriteTimeUtc($file) -ne $stamp) {
                Write-Http $stream '409 Conflict'; return
            }
        } finally { $fs.Dispose() }
    } catch { Write-Http $stream '404 Not Found'; return }
    Write-Http $stream '200 OK' $bytes 'application/octet-stream'
}

function Show-LaunchError([string]$message) {
    Write-Host $message
    if ($Quiet -and -not $NoBrowser) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [void][Windows.Forms.MessageBox]::Show($message, 'Silksong Local Map')
        } catch {}
    }
}
function Test-ExistingMap {
    try {
        $req = [Net.HttpWebRequest]::Create($siteUrl + 'health')
        $req.Proxy = $null
        $req.AllowAutoRedirect = $false
        $req.Timeout = 1000
        $req.ReadWriteTimeout = 1000
        $reply = $req.GetResponse()
        try {
            if ([int]$reply.StatusCode -ne 200 -or $reply.ContentLength -ne 23) { return $false }
            $reader = [IO.StreamReader]::new($reply.GetResponseStream())
            try { return $reader.ReadToEnd() -ceq 'silksong-local-map-v080' } finally { $reader.Dispose() }
        } finally { $reply.Dispose() }
    } catch { return $false }
}
try {
    $page = $utf8.GetBytes([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'index.html')).Replace('__SILK_LOCAL_TOKEN__',$secret))
} catch {
    Show-LaunchError 'Could not read index.html. Extract the whole zip to one folder.'
    exit 1
}
$server = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$Port)
try { $server.Start() }
catch {
    if (Test-ExistingMap) {
        if (-not $NoBrowser) { Start-Process $siteUrl }
        exit 0
    }
    Show-LaunchError "Cannot open port $Port. Close all older map tabs and wait for their server to exit. For version 0.6, use its Stop button."
    exit 1
}
try {
    Write-Host "Silksong Local Map: $siteUrl  (close this window to stop)"
    if (-not $NoBrowser) {
        try { Start-Process $siteUrl } catch { Show-LaunchError "Open $siteUrl in your browser." }
    }
    $tabs = @{}
    $ended = @{}
    $closeAt = [DateTime]::UtcNow.AddSeconds(90)
    while ($true) {
        $now = [DateTime]::UtcNow
        foreach ($tabId in @($tabs.Keys)) {
            if ($tabs[$tabId] -le $now) { $tabs.Remove($tabId) }
        }
        foreach ($tabId in @($ended.Keys)) {
            if ($ended[$tabId] -le $now) { $ended.Remove($tabId) }
        }
        if ($tabs.Count -eq 0 -and $now -ge $closeAt) { break }
        if (-not $server.Pending()) { Start-Sleep -Milliseconds 150; continue }
        $client = $server.AcceptTcpClient()
        $head = $null
        try {
            $client.ReceiveTimeout = 1500
            $client.SendTimeout = 4000
            $stream = $client.GetStream()
            $head = Read-HttpHeader $stream
            if (-not $head) { continue }
            $lines = $head -split "`r`n"
            $request = [regex]::Match($lines[0], '^(GET|POST) (/[^ ]*) HTTP/1\.[01]$')
            if (-not $request.Success) { Write-Http $stream '405 Method Not Allowed'; continue }
            $headers = @{}
            foreach ($line in ($lines | Select-Object -Skip 1)) {
                $sep = $line.IndexOf(':')
                if ($sep -gt 0) { $headers[$line.Substring(0,$sep).Trim()] = $line.Substring($sep+1).Trim() }
            }
            if ($headers['Host'] -cne $siteAddress) { Write-Http $stream '403 Forbidden'; continue }
            $method = $request.Groups[1].Value
            $requestPath = $request.Groups[2].Value.Split('?')[0]
            if ($method -ceq 'GET' -and $requestPath -ceq '/health') {
                Write-Http $stream '200 OK' ($ascii.GetBytes('silksong-local-map-v080')); continue
            }
            if ($method -ceq 'POST' -and $requestPath -cmatch '^/api/tab/([a-z0-9-]{12,64})/(hold|leave)$') {
                $tabId = $Matches[1]
                $action = $Matches[2]
                if ($headers['Origin'] -cne ("http://" + $siteAddress)) {
                    Write-Http $stream '403 Forbidden'; continue
                }
                $token = $headers['X-Silksong-Local']
                if (-not $token -and $action -ceq 'leave' -and $headers['Content-Length'] -ceq [string]$secret.Length -and $headers['Content-Type'] -match '^text/plain(?:;|$)') {
                    $body = New-Object byte[] $secret.Length
                    $read = 0
                    while ($read -lt $body.Length) {
                        $n = $stream.Read($body,$read,$body.Length-$read)
                        if ($n -le 0) { break }
                        $read += $n
                    }
                    if ($read -eq $body.Length) { $token = $ascii.GetString($body) }
                }
                if ($token -cne $secret) { Write-Http $stream '403 Forbidden'; continue }
                $now = [DateTime]::UtcNow
                if ($action -ceq 'hold' -and -not $ended.ContainsKey($tabId)) {
                    if ($tabs.Count -ge 64 -and -not $tabs.ContainsKey($tabId)) {
                        Write-Http $stream '429 Too Many Requests'; continue
                    }
                    $tabs[$tabId] = $now.AddSeconds(180)
                    $closeAt = $now.AddSeconds(180)
                } elseif ($action -ceq 'leave') {
                    if ($ended.Count -lt 256) { $ended[$tabId] = $now.AddSeconds(30) }
                    $tabs.Remove($tabId)
                    if ($tabs.Count -eq 0) { $closeAt = $now.AddSeconds(6) }
                }
                Write-Http $stream '204 No Content'; continue
            }
            if ($method -cne 'GET') { Write-Http $stream '405 Method Not Allowed'; continue }
            if ($requestPath -ceq '/') { Write-Http $stream '200 OK' $page 'text/html; charset=utf-8'; continue }
            if ($headers['X-Silksong-Local'] -cne $secret) { Write-Http $stream '403 Forbidden'; continue }
            if ($requestPath -ceq '/api/saves') {
                $meta = @(Get-Candidates | ForEach-Object { $_.meta })
                $json = ConvertTo-Json -InputObject $meta -Depth 4 -Compress
                Write-Http $stream '200 OK' ($utf8.GetBytes($json)) 'application/json; charset=utf-8'
            } elseif ($requestPath -cmatch '^/api/save/([0-9a-f]{24})$') {
                $id = $Matches[1]
                $chosen = Get-Candidates | Where-Object { $_.meta.id -ceq $id } | Select-Object -First 1
                if ($null -eq $chosen) { Write-Http $stream '404 Not Found' }
                else { Send-LocalSave $stream $chosen.file }
            } else { Write-Http $stream '404 Not Found' }
        } catch {
            if ($head) { try { Write-Http $stream '500 Internal Server Error' } catch {} }
        } finally { $client.Dispose() }
    }
} finally { $server.Stop() }
