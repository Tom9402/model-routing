[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string]$CodexHomePath,
    [string]$PackageRoot,
    [ValidateRange(1, 65535)]
    [int]$ListenPort = 15722,
    [ValidateRange(1, 65535)]
    [int]$UpstreamPort = 15721,
    [string]$StartupDirectory,
    [switch]$NoStartup,
    [switch]$NoStart,
    [switch]$Restart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($PackageRoot)) {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { throw 'PackageRoot is required when install-guard.ps1 is invoked from a script block.' }
    $PackageRoot = Split-Path -Parent $PSScriptRoot
}
$PackageRoot = [System.IO.Path]::GetFullPath($PackageRoot)
$guardSource = Join-Path $PackageRoot 'scripts\model-routing-guard.py'
if (-not (Test-Path -LiteralPath $guardSource -PathType Leaf)) { throw "Guard source is missing: $guardSource" }
if ($ListenPort -eq $UpstreamPort) { throw 'ListenPort and UpstreamPort must be different.' }

if ([string]::IsNullOrWhiteSpace($CodexHomePath)) {
    $userProfile = if ($env:USERPROFILE) { $env:USERPROFILE } else { [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile) }
    $CodexHomePath = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $userProfile '.codex' }
}
$CodexHomePath = [System.IO.Path]::GetFullPath($CodexHomePath)
$installRoot = Join-Path $CodexHomePath 'skills\model-routing'
$guardTarget = Join-Path $installRoot 'scripts\model-routing-guard.py'
$configPath = Join-Path $CodexHomePath 'config.toml'
$runDirectory = Join-Path $CodexHomePath 'run'
$logDirectory = Join-Path $CodexHomePath 'logs'
$pidFile = Join-Path $runDirectory 'model-routing-guard.pid'
$logFile = Join-Path $logDirectory 'model-routing-guard.log'
$listenUrl = "http://127.0.0.1:$ListenPort/v1"
$directUpstreamUrl = "http://127.0.0.1:$UpstreamPort/v1"
$upstreamUrls = @(
    $directUpstreamUrl,
    "http://localhost:$UpstreamPort/v1"
)
$expectedUpstream = "127.0.0.1:$UpstreamPort"
$expectedGuardVersion = '4'
$expectedSourceHash = (Get-FileHash -LiteralPath $guardSource -Algorithm SHA256).Hash.ToLowerInvariant()

function Assert-NoReparsePath([string]$Path, [string]$Label) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "$Label is a reparse point and is refused: $Path"
    }
}

function Assert-SafeExistingAncestors([string]$Path, [string]$Label) {
    $cursor = [System.IO.Path]::GetFullPath($Path)
    while (-not (Test-Path -LiteralPath $cursor)) {
        $parent = Split-Path -Parent $cursor
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $cursor) { break }
        $cursor = $parent
    }
    while (Test-Path -LiteralPath $cursor) {
        Assert-NoReparsePath $cursor $Label
        $parent = Split-Path -Parent $cursor
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $cursor) { break }
        $cursor = $parent
    }
}

function Write-BytesAtomic([string]$Path, [byte[]]$Bytes) {
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { [System.IO.Directory]::CreateDirectory($directory) | Out-Null }
    $leaf = Split-Path -Leaf $Path
    $tempPath = Join-Path $directory ('.' + $leaf + '.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $replaceBackup = Join-Path $directory ('.' + $leaf + '.' + [Guid]::NewGuid().ToString('N') + '.old')
    try {
        [System.IO.File]::WriteAllBytes($tempPath, $Bytes)
        if ([System.IO.File]::Exists($Path)) {
            try {
                [System.IO.File]::Replace($tempPath, $Path, $replaceBackup, $true)
                if ([System.IO.File]::Exists($replaceBackup)) { [System.IO.File]::Delete($replaceBackup) }
            } catch [PlatformNotSupportedException] {
                [System.IO.File]::Copy($tempPath, $Path, $true)
            }
        } else {
            [System.IO.File]::Move($tempPath, $Path)
        }
    } finally {
        if ([System.IO.File]::Exists($tempPath)) { [System.IO.File]::Delete($tempPath) }
        if ([System.IO.File]::Exists($replaceBackup)) { [System.IO.File]::Delete($replaceBackup) }
    }
}

function Write-Utf8File([string]$Path, [string]$Content) {
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Content)
    Write-BytesAtomic $Path $bytes
}

function Get-FileSha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Quote-ProcessArgument([string]$Value) {
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            if ($backslashes -gt 0) { [void]$builder.Append('\', ($backslashes * 2 + 1)) }
            else { [void]$builder.Append('\') }
            [void]$builder.Append('"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) { [void]$builder.Append('\', $backslashes) }
        [void]$builder.Append($character)
        $backslashes = 0
    }
    if ($backslashes -gt 0) { [void]$builder.Append('\', ($backslashes * 2)) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Invoke-PythonProcess([string]$PythonExecutable, [string[]]$ArgumentList) {
    $quoted = @($ArgumentList | ForEach-Object { Quote-ProcessArgument ([string]$_) })
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $PythonExecutable
    $info.Arguments = $quoted -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $info
    try {
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) {
            try { $process.Kill() } catch { }
            throw 'Python helper timed out.'
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $stdoutTask.Result
            StdErr = $stderrTask.Result
        }
    } finally {
        $process.Dispose()
    }
}

function Resolve-PythonExecutables {
    $pythonCommands = @(Get-Command python.exe -All -CommandType Application -ErrorAction SilentlyContinue)
    if ($pythonCommands.Count -eq 0) {
        throw 'Python 3.11 or newer is required on PATH for the local request guard.'
    }
    $probeCode = 'import sys, tomllib; raise SystemExit(0 if sys.version_info >= (3, 11) else 2)'
    foreach ($pythonCommand in $pythonCommands) {
        $source = [string]$pythonCommand.Source
        if ([string]::IsNullOrWhiteSpace($source)) { continue }
        try {
            $pythonExeCandidate = [System.IO.Path]::GetFullPath($source)
            $candidateInfo = New-Object System.IO.FileInfo($pythonExeCandidate)
            if (-not $candidateInfo.Exists -or $candidateInfo.Length -le 0) { continue }
        } catch {
            continue
        }
        try {
            $probe = Invoke-PythonProcess $pythonExeCandidate @('-B', '-c', $probeCode)
        } catch {
            continue
        }
        if ($probe.ExitCode -ne 0) { continue }
        $pythonwCandidate = Join-Path (Split-Path -Parent $pythonExeCandidate) 'pythonw.exe'
        $backgroundExe = if ([System.IO.File]::Exists($pythonwCandidate)) { $pythonwCandidate } else { $pythonExeCandidate }
        return [pscustomobject]@{ Foreground = $pythonExeCandidate; Background = $backgroundExe }
    }
    throw 'Python 3.11 or newer is required on PATH because the guard uses the standard tomllib module.'
}

function Invoke-RenderConfig([string]$SourcePath, [string[]]$FromUrls, [string]$ToUrl) {
    $outputPath = Join-Path $CodexHomePath ('.config.toml.model-routing-render-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $arguments = New-Object 'System.Collections.Generic.List[string]'
        $arguments.Add('-B')
        $arguments.Add($guardSource)
        $arguments.Add('--config')
        $arguments.Add($SourcePath)
        $arguments.Add('--render-config-output')
        $arguments.Add($outputPath)
        foreach ($fromUrl in $FromUrls) {
            $arguments.Add('--rewrite-from')
            $arguments.Add($fromUrl)
        }
        $arguments.Add('--rewrite-to')
        $arguments.Add($ToUrl)
        $result = Invoke-PythonProcess $pythonExe $arguments.ToArray()
        if ($result.ExitCode -ne 0) {
            $detail = if ([string]::IsNullOrWhiteSpace($result.StdErr)) { $result.StdOut.Trim() } else { $result.StdErr.Trim() }
            throw "Guard config renderer failed: $detail"
        }
        $summary = $result.StdOut.Trim() | ConvertFrom-Json
        $text = [System.IO.File]::ReadAllText($outputPath, [System.Text.Encoding]::UTF8)
        return [pscustomobject]@{ Text = $text; Summary = $summary }
    } finally {
        if ([System.IO.File]::Exists($outputPath)) { [System.IO.File]::Delete($outputPath) }
    }
}

function Get-HttpErrorStatus($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    $responseProperty = $exception.PSObject.Properties['Response']
    if (-not $responseProperty -or $null -eq $responseProperty.Value) { return $null }
    $response = $responseProperty.Value
    $statusProperty = $response.PSObject.Properties['StatusCode']
    if (-not $statusProperty -or $null -eq $statusProperty.Value) { return $null }
    return [int]$statusProperty.Value
}

function Get-GuardHealth {
    try {
        $data = Invoke-RestMethod -Uri "http://127.0.0.1:$ListenPort/__model_routing_health" -TimeoutSec 1 -ErrorAction Stop
        return [pscustomobject]@{ Reachable = $true; Data = $data }
    } catch {
        if ($null -ne (Get-HttpErrorStatus $_)) {
            return [pscustomobject]@{ Reachable = $true; Data = $null }
        }
        return [pscustomobject]@{ Reachable = $false; Data = $null }
    }
}

function Get-GuardState($Health) {
    if (-not $Health.Reachable) { return 'Missing' }
    if ($null -eq $Health.Data) { return 'Incompatible' }
    $properties = $Health.Data.PSObject.Properties
    if (-not $properties['status'] -or [string]$Health.Data.status -ne 'ok') { return 'Incompatible' }
    if (-not $properties['upstream'] -or [string]$Health.Data.upstream -ne $expectedUpstream) { return 'Incompatible' }
    if (-not $properties['disabled_luna'] -or $Health.Data.disabled_luna -ne $true) { return 'Incompatible' }
    if (-not $properties['version'] -or [string]$Health.Data.version -ne $expectedGuardVersion) { return 'Outdated' }
    if (-not $properties['source_sha256'] -or [string]$Health.Data.source_sha256 -ne $expectedSourceHash) { return 'Outdated' }
    return 'Current'
}

function Build-GuardArgumentLine([string]$ScriptPath) {
    $argumentParts = @(
        '-B',
        (Quote-ProcessArgument $ScriptPath),
        '--listen-host', '127.0.0.1',
        '--listen-port', "$ListenPort",
        '--upstream', "http://127.0.0.1:$UpstreamPort",
        '--log-file', (Quote-ProcessArgument $logFile),
        '--pid-file', (Quote-ProcessArgument $pidFile),
        '--config', (Quote-ProcessArgument $configPath),
        '--rewrite-from', (Quote-ProcessArgument $upstreamUrls[0]),
        '--rewrite-from', (Quote-ProcessArgument $upstreamUrls[1]),
        '--rewrite-to', (Quote-ProcessArgument $listenUrl)
    )
    return $argumentParts -join ' '
}

function Split-CommandLineArguments([string]$CommandLine, [string]$ExecutablePath) {
    $trimmed = $CommandLine.TrimStart()
    if ($trimmed.StartsWith('"')) {
        $closingQuote = $trimmed.IndexOf('"', 1)
        if ($closingQuote -gt 1) {
            return $trimmed.Substring($closingQuote + 1).TrimStart()
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExecutablePath)) {
        $executableIndex = $trimmed.IndexOf($ExecutablePath, [StringComparison]::OrdinalIgnoreCase)
        if ($executableIndex -eq 0) {
            return $trimmed.Substring($ExecutablePath.Length).TrimStart()
        }
    }
    $spaceIndex = $trimmed.IndexOfAny([char[]]@(' ', "`t"))
    if ($spaceIndex -gt 0) {
        return $trimmed.Substring($spaceIndex + 1).TrimStart()
    }
    throw 'Could not separate the guard executable from its command-line arguments.'
}

function Get-ValidatedGuardProcessInfo([switch]$RequirePidFile) {
    if (-not (Test-Path -LiteralPath $pidFile -PathType Leaf)) {
        if ($RequirePidFile) {
            throw "A guard process is running, but its PID file is missing: $pidFile"
        }
        return $null
    }
    Assert-NoReparsePath $pidFile 'Guard PID file'
    $rawPid = [IO.File]::ReadAllText($pidFile, [Text.Encoding]::UTF8).Trim()
    $existingPid = 0
    if (-not [int]::TryParse($rawPid, [ref]$existingPid) -or $existingPid -le 0) {
        throw "The guard PID file is invalid: $pidFile"
    }
    $existing = Get-Process -Id $existingPid -ErrorAction SilentlyContinue
    if (-not $existing) { return $null }
    if ($existing.ProcessName -notmatch '^python') {
        throw "The PID file points to a non-Python process ($existingPid); refusing to manage it."
    }
    $processInfo = $null
    try {
        $processInfo = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $existingPid" -ErrorAction Stop
    } catch {
        $processInfo = $null
    }
    $commandLine = if ($processInfo) { [string]$processInfo.CommandLine } else { '' }
    $executablePath = ''
    if ($processInfo -and -not [string]::IsNullOrWhiteSpace([string]$processInfo.ExecutablePath)) {
        $executablePath = [string]$processInfo.ExecutablePath
    }
    if ([string]::IsNullOrWhiteSpace($executablePath)) {
        try {
            $pathProperty = $existing.PSObject.Properties['Path']
            if ($pathProperty -and -not [string]::IsNullOrWhiteSpace([string]$pathProperty.Value)) {
                $executablePath = [string]$pathProperty.Value
            }
        } catch {
            $executablePath = ''
        }
    }
    if ([string]::IsNullOrWhiteSpace($executablePath)) {
        throw "Could not resolve the executable for guard PID $existingPid; refusing to manage it."
    }
    if (-not [string]::IsNullOrWhiteSpace($commandLine)) {
        if ($commandLine.IndexOf('model-routing-guard.py', [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            throw "The PID file points to a Python process that is not the model-routing guard; refusing to manage it."
        }
        $argumentLine = Split-CommandLineArguments $commandLine $executablePath
    } else {
        $health = Get-GuardHealth
        $pidProperty = if ($health.Data) { $health.Data.PSObject.Properties['pid'] } else { $null }
        $healthPid = 0
        if (-not $health.Reachable -or -not $pidProperty -or -not [int]::TryParse([string]$pidProperty.Value, [ref]$healthPid) -or $healthPid -ne $existingPid) {
            throw "The PID file points to a Python process whose identity could not be verified as the model-routing guard."
        }
        $argumentLine = Build-GuardArgumentLine $guardTarget
    }
    return [pscustomobject]@{
        ProcessId = $existingPid
        ExecutablePath = $executablePath
        ArgumentLine = $argumentLine
    }
}

function Stop-GuardProcess($GuardInfo) {
    if ($null -eq $GuardInfo) { return }
    $guardPid = [int]$GuardInfo.ProcessId
    $existing = Get-Process -Id $guardPid -ErrorAction SilentlyContinue
    if (-not $existing) { return }
    if ($existing.ProcessName -notmatch '^python') {
        throw "Guard PID $guardPid changed to a non-Python process; refusing to stop it."
    }
    Stop-Process -Id $guardPid -Force -ErrorAction Stop
    for ($attempt = 0; $attempt -lt 25; $attempt++) {
        if (-not (Get-Process -Id $guardPid -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 200
    }
    throw "The existing model-routing guard process did not stop (PID $guardPid)."
}

function Stop-StartedProcess($Process) {
    if ($null -eq $Process) { return }
    try { $Process.Refresh() } catch { return }
    if (-not $Process.HasExited) {
        Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-GuardSmokeTest {
    $uri = "http://127.0.0.1:$ListenPort/v1/responses"
    $request = [System.Net.HttpWebRequest]::Create($uri)
    $request.Method = 'POST'
    $request.ContentType = 'application/json'
    $request.Proxy = $null
    $request.Timeout = 5000
    $request.ReadWriteTimeout = 5000
    $body = [Text.Encoding]::UTF8.GetBytes('{"model":"gpt-6-luna","input":"install-smoke-test"}')
    $request.ContentLength = $body.Length
    $requestStream = $request.GetRequestStream()
    try { $requestStream.Write($body, 0, $body.Length) } finally { $requestStream.Dispose() }
    $status = $null
    $responseText = ''
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        try {
            $status = [int]$response.StatusCode
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
            try { $responseText = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally {
            $response.Dispose()
        }
    } catch [System.Net.WebException] {
        $webResponse = $_.Exception.Response
        if ($null -eq $webResponse) { throw }
        try {
            $status = [int]$webResponse.StatusCode
            $reader = New-Object System.IO.StreamReader($webResponse.GetResponseStream(), [Text.Encoding]::UTF8)
            try { $responseText = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally {
            $webResponse.Dispose()
        }
    }
    $errorCode = $null
    if (-not [string]::IsNullOrWhiteSpace($responseText)) {
        try {
            $parsed = $responseText | ConvertFrom-Json
            if ($parsed.PSObject.Properties['error'] -and $parsed.error.PSObject.Properties['code']) {
                $errorCode = [string]$parsed.error.code
            }
        } catch { }
    }
    return [pscustomobject]@{ Status = $status; Code = $errorCode }
}

function Restore-ExactFile([string]$Path, [bool]$Existed, [byte[]]$PreviousBytes) {
    if ($Existed) {
        Write-BytesAtomic $Path $PreviousBytes
    } elseif ([System.IO.File]::Exists($Path)) {
        [System.IO.File]::Delete($Path)
    }
}

function Restart-PreviousGuard([hashtable]$State, $Errors) {
    $launch = $State.OldGuardLaunch
    if ($null -eq $launch) {
        $Errors.Add('restart previous guard: launch information is unavailable') | Out-Null
        return $false
    }
    $process = $null
    try {
        $process = Start-Process -FilePath $launch.ExecutablePath -ArgumentList $launch.ArgumentLine -WindowStyle Hidden -PassThru
        $State.StartedProcess = $process
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            Start-Sleep -Milliseconds 200
            if ($process.HasExited) { break }
            $health = Get-GuardHealth
            if (-not $health.Reachable) { continue }
            $healthState = Get-GuardState $health
            if ($healthState -in @('Current', 'Outdated')) {
                return $true
            }
        }
        Stop-StartedProcess $process
        $Errors.Add("restart previous guard: process did not become healthy on port $ListenPort") | Out-Null
        return $false
    } catch {
        Stop-StartedProcess $process
        $Errors.Add("restart previous guard: $($_.Exception.Message)") | Out-Null
        return $false
    }
}

function Invoke-InstallRollback([hashtable]$State) {
    $errors = New-Object 'System.Collections.Generic.List[string]'
    $configRestoreSucceeded = $true
    $oldGuardCanRestart = $State.OldGuardStopped
    try { Stop-StartedProcess $State.StartedProcess } catch { $errors.Add("stop new guard: $($_.Exception.Message)") }

    if ($State.GuardChanged) {
        try {
            Restore-ExactFile $State.GuardTarget $State.GuardExisted $State.GuardPreviousBytes
        } catch {
            $oldGuardCanRestart = $false
            $errors.Add("restore guard script: $($_.Exception.Message)")
        }
    }

    if ($State.OldGuardStopped) {
        try {
            Write-BytesAtomic $State.ConfigPath $State.ConfigPreviousBytes
        } catch {
            $configRestoreSucceeded = $false
            $oldGuardCanRestart = $false
            $errors.Add("restore previous config.toml: $($_.Exception.Message)")
        }
    } elseif ($State.ConfigWriteAttempted) {
        try {
            Write-Utf8File $State.ConfigPath $State.DirectFallbackText
        } catch {
            $configRestoreSucceeded = $false
            $errors.Add("restore direct provider URL: $($_.Exception.Message)")
        }
    }

    if ($State.ShortcutModified) {
        try {
            Restore-ExactFile $State.ShortcutPath $State.ShortcutExisted $State.ShortcutPreviousBytes
        } catch {
            $errors.Add("restore Startup shortcut: $($_.Exception.Message)")
        }
    }
    try {
        Restore-ExactFile $State.PidFile $State.PidExisted $State.PidPreviousBytes
    } catch {
        $errors.Add("restore guard PID file: $($_.Exception.Message)")
    }

    if ($State.OldGuardStopped) {
        if ($oldGuardCanRestart) {
            if (-not (Restart-PreviousGuard $State $errors)) {
                $oldGuardCanRestart = $false
            }
        }
        if (-not $oldGuardCanRestart) {
            try {
                Write-Utf8File $State.ConfigPath $State.DirectFallbackText
            } catch {
                $configRestoreSucceeded = $false
                $errors.Add("fallback to direct provider URL: $($_.Exception.Message)")
            }
            try {
                if ([System.IO.File]::Exists($State.PidFile)) { [System.IO.File]::Delete($State.PidFile) }
            } catch {
                $errors.Add("remove stale guard PID file: $($_.Exception.Message)")
            }
        }
    }
    try {
        if ($configRestoreSucceeded -and $State.BackupFile -and [System.IO.File]::Exists($State.BackupFile)) {
            [System.IO.File]::Delete($State.BackupFile)
        }
        if ($configRestoreSucceeded -and $State.BackupDirectory -and [System.IO.Directory]::Exists($State.BackupDirectory)) {
            [System.IO.Directory]::Delete($State.BackupDirectory, $false)
        }
    } catch {
        # Keeping a backup is harmless if cleanup is blocked by another process.
    }
    return $errors
}

Assert-SafeExistingAncestors $PackageRoot 'Package root'
Assert-SafeExistingAncestors $guardSource 'Guard source'
Assert-NoReparsePath $guardSource 'Guard source'
Assert-SafeExistingAncestors $CodexHomePath 'Codex home'
if (-not [IO.File]::Exists($configPath)) { throw "Codex config.toml does not exist: $configPath" }
Assert-SafeExistingAncestors $configPath 'Codex config.toml'
Assert-NoReparsePath $configPath 'Codex config.toml'
Assert-SafeExistingAncestors $guardTarget 'Installed guard'
if (Test-Path -LiteralPath $guardTarget) {
    if (-not (Test-Path -LiteralPath $guardTarget -PathType Leaf)) { throw "Installed guard target is not a file: $guardTarget" }
    Assert-NoReparsePath $guardTarget 'Installed guard'
}

$python = Resolve-PythonExecutables
$pythonExe = $python.Foreground
$pythonBackgroundExe = $python.Background

$guardExisted = [System.IO.File]::Exists($guardTarget)
$guardPreviousBytes = if ($guardExisted) { [System.IO.File]::ReadAllBytes($guardTarget) } else { $null }
$sameGuardPath = [string]::Equals(
    [System.IO.Path]::GetFullPath($guardSource),
    [System.IO.Path]::GetFullPath($guardTarget),
    [StringComparison]::OrdinalIgnoreCase
)
$guardChanged = (-not $guardExisted) -or (-not $sameGuardPath -and ((Get-FileSha256 $guardSource) -ne (Get-FileSha256 $guardTarget)))

$initialHealth = Get-GuardHealth
$initialState = Get-GuardState $initialHealth
if ($initialState -eq 'Incompatible') {
    throw "Port $ListenPort is occupied by an incompatible service."
}
$restartNeeded = ($initialState -eq 'Outdated') -or
    (($initialState -eq 'Current') -and ($Restart -or $guardChanged))
$existingGuardInfo = $null
if ($restartNeeded) {
    $existingGuardInfo = Get-ValidatedGuardProcessInfo -RequirePidFile
}

$shortcutPath = $null
$shortcutExisted = $false
$shortcutPreviousBytes = $null
if (-not $NoStartup) {
    if ([string]::IsNullOrWhiteSpace($StartupDirectory)) {
        $StartupDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)
        if ([string]::IsNullOrWhiteSpace($StartupDirectory)) { throw 'The Windows Startup folder could not be resolved.' }
    }
    $StartupDirectory = [System.IO.Path]::GetFullPath($StartupDirectory)
    $shortcutPath = Join-Path $StartupDirectory 'Model Routing Luna Guard.lnk'
    Assert-SafeExistingAncestors $shortcutPath 'Startup shortcut'
    if ([System.IO.File]::Exists($shortcutPath)) {
        Assert-NoReparsePath $shortcutPath 'Startup shortcut'
        $shortcutExisted = $true
        $shortcutPreviousBytes = [System.IO.File]::ReadAllBytes($shortcutPath)
    }
}

if (-not $PSCmdlet.ShouldProcess($CodexHomePath, "Install local Luna request guard on port $ListenPort")) { return }

$configBefore = [IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8)
$configPreviousBytes = [IO.File]::ReadAllBytes($configPath)
$normalRender = Invoke-RenderConfig $configPath $upstreamUrls $listenUrl
if (-not [bool]$normalRender.Summary.eligible) {
    throw "config.toml does not route the active model provider to http://127.0.0.1:$UpstreamPort/v1 or http://localhost:$UpstreamPort/v1; refusing to install an ineffective guard."
}
$configAfter = $normalRender.Text
$configChanged = $configAfter -cne $configBefore

$directRender = Invoke-RenderConfig $configPath @($listenUrl) $directUpstreamUrl
$directFallbackText = if ([bool]$directRender.Summary.eligible) { $directRender.Text } else { $configBefore }

$pidExisted = [System.IO.File]::Exists($pidFile)
$pidPreviousBytes = if ($pidExisted) { [System.IO.File]::ReadAllBytes($pidFile) } else { $null }
$state = @{
    ConfigPath = $configPath
    ConfigPreviousBytes = $configPreviousBytes
    ConfigWriteAttempted = $false
    DirectFallbackText = $directFallbackText
    GuardTarget = $guardTarget
    GuardExisted = $guardExisted
    GuardPreviousBytes = $guardPreviousBytes
    GuardChanged = $guardChanged
    ShortcutPath = $shortcutPath
    ShortcutModified = $false
    ShortcutExisted = $shortcutExisted
    ShortcutPreviousBytes = $shortcutPreviousBytes
    PidFile = $pidFile
    PidExisted = $pidExisted
    PidPreviousBytes = $pidPreviousBytes
    OldGuardStopped = $false
    OldGuardLaunch = $existingGuardInfo
    StartedProcess = $null
    BackupFile = $null
    BackupDirectory = $null
}

$backupPath = $null
try {
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $guardTarget)) | Out-Null
    [System.IO.Directory]::CreateDirectory($runDirectory) | Out-Null
    [System.IO.Directory]::CreateDirectory($logDirectory) | Out-Null
    if ($guardChanged) {
        Write-BytesAtomic $guardTarget ([System.IO.File]::ReadAllBytes($guardSource))
    }

    if ($restartNeeded) {
        Stop-GuardProcess $existingGuardInfo
        $state.OldGuardStopped = $true
        $initialState = 'Missing'
    }

    if ($configChanged) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupRoot = Join-Path $CodexHomePath ("backups\model-routing-guard-$stamp-" + [Guid]::NewGuid().ToString('N'))
        Assert-SafeExistingAncestors $backupRoot 'Config backup'
        [System.IO.Directory]::CreateDirectory($backupRoot) | Out-Null
        $backupPath = Join-Path $backupRoot 'config.toml'
        [System.IO.File]::Copy($configPath, $backupPath, $false)
        $state.BackupFile = $backupPath
        $state.BackupDirectory = $backupRoot
        $state.ConfigWriteAttempted = $true
        Write-Utf8File $configPath $configAfter
    }

    $argumentLine = Build-GuardArgumentLine $guardTarget

    if (-not $NoStart) {
        if ($initialState -eq 'Missing') {
            try {
                $startedProcess = Start-Process -FilePath $pythonBackgroundExe -ArgumentList $argumentLine -WindowStyle Hidden -PassThru
                $state.StartedProcess = $startedProcess
            } catch {
                throw "Failed to start the local request guard: $($_.Exception.Message)"
            }
            $stateName = 'Missing'
            for ($attempt = 0; $attempt -lt 30; $attempt++) {
                Start-Sleep -Milliseconds 200
                if ($startedProcess.HasExited) { break }
                $stateName = Get-GuardState (Get-GuardHealth)
                if ($stateName -eq 'Current') { break }
                if ($stateName -in @('Incompatible', 'Outdated')) { break }
            }
            if ($stateName -ne 'Current') {
                throw "The local model-routing guard did not become healthy on port $ListenPort (state: $stateName)."
            }
        } elseif ($initialState -ne 'Current') {
            throw "The local model-routing guard is not in a usable state ($initialState)."
        }
    }

    if (-not $NoStartup) {
        if (-not [System.IO.Directory]::Exists($StartupDirectory)) {
            [System.IO.Directory]::CreateDirectory($StartupDirectory) | Out-Null
        }
        $shortcutTemp = Join-Path $StartupDirectory ('.Model Routing Luna Guard.' + [Guid]::NewGuid().ToString('N') + '.lnk')
        $shell = New-Object -ComObject WScript.Shell
        try {
            $shortcut = $shell.CreateShortcut($shortcutTemp)
            $shortcut.TargetPath = $pythonBackgroundExe
            $shortcut.Arguments = $argumentLine
            $shortcut.WorkingDirectory = Split-Path -Parent $guardTarget
            $shortcut.WindowStyle = 7
            $shortcut.Description = 'Rejects disabled Luna model requests before CC Switch'
            $shortcut.Save()
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut)
            $state.ShortcutModified = $true
            Write-BytesAtomic $shortcutPath ([System.IO.File]::ReadAllBytes($shortcutTemp))
        } finally {
            if ([System.IO.File]::Exists($shortcutTemp)) { [System.IO.File]::Delete($shortcutTemp) }
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
        }
    }

    if (-not $NoStart) {
        $smoke = Invoke-GuardSmokeTest
        if ($smoke.Status -ne 403 -or $smoke.Code -cne 'model_disabled_by_local_guard') {
            throw "Guard smoke test expected HTTP 403 with code model_disabled_by_local_guard but received status $($smoke.Status), code $($smoke.Code)."
        }
    }
} catch {
    $failureMessage = $_.Exception.Message
    $rollbackErrors = @(Invoke-InstallRollback $state)
    if ($rollbackErrors.Count -gt 0) {
        throw "Guard installation failed: $failureMessage Rollback reported: $($rollbackErrors -join '; ')"
    }
    throw "Guard installation failed: $failureMessage The direct provider URL was restored and installer changes were rolled back."
}

Write-Output "Installed local Luna request guard at $guardTarget"
Write-Output "The active model provider now targets http://127.0.0.1:$ListenPort/v1, forwarding allowed requests to CC Switch at http://127.0.0.1:$UpstreamPort"
if ($backupPath) { Write-Output "Backed up config.toml to $backupPath" }
if (-not $NoStart) { Write-Output 'Guard health and HTTP 403 enforcement verified.' }
if (-not $NoStartup) { Write-Output "Added or updated Startup shortcut: $shortcutPath" }
Write-Output 'Restart Codex Desktop once so running processes reload the provider URL. Requests using this provider will then be checked before CC Switch.'
