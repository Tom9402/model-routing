# Standalone regression suite: powershell/pwsh -NoProfile -File tests/install.Tests.ps1
# No Pester, network, user configuration, or writes outside the unique temp sandbox.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$managed = @('SKILL.md', 'assets\AGENTS.md', 'agents\openai.yaml', 'scripts\install.ps1', 'scripts\verify.ps1', 'scripts\install-guard.ps1', 'scripts\model-routing-guard.py')
$start = '<!-- model-routing:start -->'
$end = '<!-- model-routing:end -->'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$engine = Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path -LiteralPath $engine)) { $engine = Join-Path $PSHOME 'powershell.exe' }
if (-not (Test-Path -LiteralPath $engine)) { $engine = Join-Path $PSHOME 'pwsh' }
$tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$sandbox = Join-Path $tempParent ('model-routing-tests-' + [Guid]::NewGuid().ToString('N'))
$results = New-Object 'System.Collections.Generic.List[object]'

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ($Expected -cne $Actual) { throw $Message }
}
function Assert-NoLinks([string]$Path) {
    $cursor = [IO.Path]::GetFullPath($Path)
    while ($cursor) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force
            Assert-True (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) "Unsafe reparse path: $cursor"
        }
        $parent = Split-Path -Parent $cursor
        if ($parent -eq $cursor) { break }
        $cursor = $parent
    }
}
function Assert-SandboxPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $prefix = $sandbox + [IO.Path]::DirectorySeparatorChar
    Assert-True ($full.Equals($sandbox, [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) "Path escapes test sandbox: $full"
    Assert-NoLinks $full
}
function Write-TestFile([string]$Path, [string]$Text) {
    Assert-SandboxPath $Path
    [IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null
    [IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Read-TestFile([string]$Path) { [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) }
function Get-FreeTcpPort {
    $listener = New-Object -TypeName System.Net.Sockets.TcpListener -ArgumentList ([Net.IPAddress]::Loopback), 0
    $listener.Start()
    try { return ([Net.IPEndPoint]$listener.LocalEndpoint).Port }
    finally { $listener.Stop() }
}
function Get-TestGuardProcessInfo([string]$TargetHome) {
    Assert-SandboxPath $TargetHome
    $pidPath = Join-Path $TargetHome 'run\model-routing-guard.pid'
    if (-not (Test-Path -LiteralPath $pidPath -PathType Leaf)) { return $null }
    Assert-SandboxPath $pidPath
    $guardPid = 0
    if (-not [int]::TryParse((Read-TestFile $pidPath).Trim(), [ref]$guardPid) -or $guardPid -le 0) { return $null }
    $process = Get-Process -Id $guardPid -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    Assert-True ($process.ProcessName -match '^python') "Unexpected process for guard PID ${guardPid}: $($process.ProcessName)"
    return [pscustomobject]@{
        ProcessId = $guardPid
    }
}
function Stop-TestGuard([string]$TargetHome) {
    $info = Get-TestGuardProcessInfo $TargetHome
    if ($null -eq $info) { return }
    Stop-Process -Id $info.ProcessId -Force -ErrorAction SilentlyContinue
    for ($attempt = 0; $attempt -lt 25; $attempt++) {
        if (-not (Get-Process -Id $info.ProcessId -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 100
    }
    throw "Test guard process $($info.ProcessId) did not stop."
}
function New-TestHome([string]$Name) {
    $path = Join-Path $sandbox $Name
    Assert-SandboxPath $path
    [IO.Directory]::CreateDirectory($path) | Out-Null
    return $path
}
function Get-TreeSnapshot([string]$Root) {
    Assert-SandboxPath $Root
    # Include directories, byte content and file timestamps (also catches backup creation).
    $rows = @(Get-ChildItem -LiteralPath $Root -Recurse -Force | Sort-Object FullName | ForEach-Object {
        Assert-SandboxPath $_.FullName
        $relative = $_.FullName.Substring($Root.Length)
        if ($_.PSIsContainer) { 'D|' + $relative }
        else { 'F|' + $relative + '|' + $_.LastWriteTimeUtc.Ticks + '|' + [Convert]::ToBase64String([IO.File]::ReadAllBytes($_.FullName)) }
    })
    return ($rows -join "`n")
}
function Invoke-PackageScript([string]$Name, [string]$TargetHome, [string]$ExtraArguments = '', [string]$PathOverride = '') {
    Assert-SandboxPath $TargetHome
    Assert-True (-not [string]::IsNullOrWhiteSpace($TargetHome)) 'Explicit test home is required.'
    $scriptPath = Join-Path $package ('scripts\' + $Name + '.ps1')
    # Child process isolates verify.ps1's exit and installer function definitions.
    # Explicit parameters and -NoProfile prevent fallback to the real Codex home.
    $extra = if ([string]::IsNullOrWhiteSpace($ExtraArguments)) { '' } else { ' ' + $ExtraArguments }
    $command = "`$ErrorActionPreference='Stop'; try { & '" + $scriptPath.Replace("'", "''") + "' -CodexHomePath '" + $TargetHome.Replace("'", "''") + "' -PackageRoot '" + $package.Replace("'", "''") + "'" + $extra + "; exit 0 } catch { [Console]::Error.WriteLine(`$_.Exception.Message); exit 1 }"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $engine
    $info.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $encoded
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    if (-not [string]::IsNullOrWhiteSpace($PathOverride)) {
        $info.EnvironmentVariables['PATH'] = $PathOverride
    }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $info
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) { $process.Kill(); $process.WaitForExit(); throw "$Name timed out" }
        return [pscustomobject]@{ Code = $process.ExitCode; Text = $stdout.Result + $stderr.Result }
    } finally { $process.Dispose() }
}
function Assert-Success($Result) { Assert-Equal 0 $Result.Code ("Unexpected script failure: " + $Result.Text) }
function Test-Case([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $results.Add([pscustomobject]@{ Name = $Name; Passed = $true })
        Write-Host "PASS $Name"
    } catch {
        $results.Add([pscustomobject]@{ Name = $Name; Passed = $false })
        Write-Host "FAIL $Name : $($_.Exception.Message)"
    }
}
function Assert-RejectedUnchanged([string]$Name, [string]$Text, [string]$Reason) {
    $targetHome = New-TestHome $Name
    Assert-Success (Invoke-PackageScript 'install' $targetHome)
    Write-TestFile (Join-Path $targetHome 'AGENTS.md') $Text
    # Force a pending installed-file update: rejection must happen before any write.
    Write-TestFile (Join-Path $targetHome 'skills\model-routing\SKILL.md') 'existing customized skill'
    $before = Get-TreeSnapshot $targetHome
    $result = Invoke-PackageScript 'install' $targetHome
    Assert-True ($result.Code -ne 0) 'Installer accepted invalid global rules.'
    Assert-True ($result.Text -match $Reason) ('Failure was not the expected validation: ' + $result.Text)
    Assert-Equal $before (Get-TreeSnapshot $targetHome) 'Rejected install changed target bytes, timestamps, directories or backups.'
}
function Remove-TestSandbox {
    $full = [IO.Path]::GetFullPath($sandbox)
    Assert-Equal $tempParent (Split-Path -Parent $full) 'Cleanup root is not directly under the temporary directory.'
    Assert-True ((Split-Path -Leaf $full) -match '^model-routing-tests-[0-9a-f]{32}$') 'Unexpected cleanup directory name.'
    Assert-SandboxPath $full
    if (-not (Test-Path -LiteralPath $full)) { return }
    # Inspect one level at a time before descending; never follow a junction/symlink.
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($full)
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        Assert-SandboxPath $directory
        foreach ($item in Get-ChildItem -LiteralPath $directory -Force) {
            Assert-SandboxPath $item.FullName
            if ($item.PSIsContainer) { $pending.Push($item.FullName) }
        }
    }
    Remove-Item -LiteralPath $full -Recurse -Force
    Assert-True (-not (Test-Path -LiteralPath $full)) 'Temporary sandbox was not removed.'
}

try {
    Assert-NoLinks $tempParent
    Assert-True (-not (Test-Path -LiteralPath $sandbox)) 'Test sandbox already exists.'
    $package = New-TestHome 'package snapshot'
    # Freeze only managed package inputs; concurrent edits by another task stay untouched.
    foreach ($relative in $managed) {
        $source = Join-Path $repo $relative
        Assert-NoLinks $source
        $destination = Join-Path $package $relative
        Assert-SandboxPath $destination
        [IO.Directory]::CreateDirectory((Split-Path -Parent $destination)) | Out-Null
        [IO.File]::Copy($source, $destination, $false)
    }
    $guardTestSource = Join-Path $repo 'tests\guard.Tests.py'
    $guardTestTarget = Join-Path $package 'tests\guard.Tests.py'
    Assert-NoLinks $guardTestSource
    Assert-SandboxPath $guardTestTarget
    [IO.Directory]::CreateDirectory((Split-Path -Parent $guardTestTarget)) | Out-Null
    [IO.File]::Copy($guardTestSource, $guardTestTarget, $false)
    $policy = Read-TestFile (Join-Path $package 'assets\AGENTS.md')
    $block = $start + "`r`n" + $policy.TrimEnd("`r", "`n") + "`r`n" + $end
    Write-Host "PowerShell $($PSVersionTable.PSVersion); sandbox: $sandbox"

    Test-Case 'Fresh empty home installs and verifies' {
        $h = New-TestHome 'fresh'
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Equal ($block + "`r`n") (Read-TestFile (Join-Path $h 'AGENTS.md')) 'Unexpected managed block.'
        Assert-Success (Invoke-PackageScript 'verify' $h)
    }
    Test-Case 'New installation preserves original global text and backup' {
        $h = New-TestHome 'preserve'
        $original = "# 用户全局指令`n保留 Unicode：中文 / café / 🚀`r`n最后一行无换行  "
        Write-TestFile (Join-Path $h 'AGENTS.md') $original
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Equal ($original + "`r`n`r`n" + $block + "`r`n") (Read-TestFile (Join-Path $h 'AGENTS.md')) 'Original global text was changed.'
        $backups = @(Get-ChildItem -LiteralPath (Join-Path $h 'backups') -Recurse -Filter AGENTS.md)
        Assert-Equal 1 $backups.Count 'Expected one original global backup.'
        Assert-Equal $original (Read-TestFile $backups[0].FullName) 'Backup differs from original.'
        Assert-Success (Invoke-PackageScript 'verify' $h)
    }
    Test-Case 'Repeated installation is a byte and timestamp no-op' {
        $h = New-TestHome 'idempotent'
        Write-TestFile (Join-Path $h 'AGENTS.md') "Existing instructions`n"
        Assert-Success (Invoke-PackageScript 'install' $h)
        $before = Get-TreeSnapshot $h
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Equal $before (Get-TreeSnapshot $h) 'Repeat install changed files or created backups.'
    }
    Test-Case 'Update replaces only managed block, preserving prefix and suffix' {
        $h = New-TestHome 'update'
        Assert-Success (Invoke-PackageScript 'install' $h)
        $prefix = "# 前置指令`nkeep leading content  `r`n"
        $suffix = "`n# 后置指令`r`nkeep trailing content  "
        Write-TestFile (Join-Path $h 'AGENTS.md') ($prefix + $start + "`nold tom-model-routing-v1 policy`n" + $end + $suffix)
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Equal ($prefix + $block + $suffix) (Read-TestFile (Join-Path $h 'AGENTS.md')) 'Update modified text outside the managed block.'
        Assert-Success (Invoke-PackageScript 'verify' $h)
    }
    Test-Case 'Missing end marker refuses without changes' { Assert-RejectedUnchanged 'missing-end' ($start + ' old policy') 'malformed or duplicate' }
    Test-Case 'Missing start marker refuses without changes' { Assert-RejectedUnchanged 'missing-start' ('old policy ' + $end) 'malformed or duplicate' }
    Test-Case 'Reversed markers refuse without changes' { Assert-RejectedUnchanged 'reversed' ($end + $start) 'invalid order' }
    Test-Case 'Duplicate blocks refuse without changes' { Assert-RejectedUnchanged 'duplicates' ($block + "`n" + $block) 'malformed or duplicate' }
    Test-Case 'Unmarked legacy policy refuses without changes' { Assert-RejectedUnchanged 'unmarked' "# Existing rules`ntom-model-routing-v1" 'unmarked' }
    Test-Case 'Legacy policy before block refuses without changes' { Assert-RejectedUnchanged 'legacy-before' ('tom-model-routing-v1' + $block) 'unmarked' }
    Test-Case 'Legacy policy after block refuses without changes' { Assert-RejectedUnchanged 'legacy-after' ($block + 'tom-model-routing-v1') 'unmarked' }
    Test-Case 'Verify detects managed block tampering without writes' {
        $h = New-TestHome 'tamper-block'
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Success (Invoke-PackageScript 'verify' $h)
        Write-TestFile (Join-Path $h 'AGENTS.md') ($start + "`n" + $policy + "`nUnauthorized instruction`n" + $end)
        $before = Get-TreeSnapshot $h
        $result = Invoke-PackageScript 'verify' $h
        Assert-True ($result.Code -ne 0 -and $result.Text -match 'differs from installed') ('Tampering not detected: ' + $result.Text)
        Assert-Equal $before (Get-TreeSnapshot $h) 'Verify modified target.'
    }
    Test-Case 'Verify detects installed file tampering without writes' {
        $h = New-TestHome 'tamper-file'
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Success (Invoke-PackageScript 'verify' $h)
        Write-TestFile (Join-Path $h 'skills\model-routing\SKILL.md') 'tampered'
        $before = Get-TreeSnapshot $h
        $result = Invoke-PackageScript 'verify' $h
        Assert-True ($result.Code -ne 0 -and $result.Text -match 'Different content SKILL.md') ('File tampering not detected: ' + $result.Text)
        Assert-Equal $before (Get-TreeSnapshot $h) 'Verify modified target.'
    }
    Test-Case 'Guard installer rewrites provider, disables ambient suggestions and backs up config' {
        $h = New-TestHome 'guard-install'
        $original = "model_provider = `"custom`" # active provider`n`n[model_providers.custom] # local CC Switch`nbase_url = `"http://localhost:15721/v1`" # managed upstream`nother_url = `"http://127.0.0.1:19999/v1`"`n`n[model_providers.other]`nbase_url = `"http://127.0.0.1:15721/v1`"`n`n[desktop] # desktop options`nshow-context-window-usage = true`n"
        Write-TestFile (Join-Path $h 'config.toml') $original
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Success (Invoke-PackageScript 'install-guard' $h '-NoStartup -NoStart')
        $updated = Read-TestFile (Join-Path $h 'config.toml')
        Assert-True ($updated.Contains('base_url = "http://127.0.0.1:15722/v1" # managed upstream')) 'Guard did not rewrite the active provider URL or preserve its comment.'
        $inactiveProvider = "[model_providers.other]`nbase_url = `"http://127.0.0.1:15721/v1`""
        Assert-True ($updated.Contains($inactiveProvider)) 'Guard modified an inactive provider.'
        Assert-True ($updated.Contains('# active provider') -and $updated.Contains('[desktop] # desktop options')) 'Guard did not preserve TOML comments.'
        Assert-True ($updated.Contains('http://127.0.0.1:19999/v1')) 'Unrelated URL was modified.'
        Assert-True ($updated.Contains('ambient-suggestions-enabled = false')) 'Ambient suggestions were not disabled.'
        Assert-True ($updated.Contains('[desktop]')) 'Desktop section was removed.'
        $backups = @(Get-ChildItem -LiteralPath (Join-Path $h 'backups') -Recurse -Filter config.toml)
        Assert-Equal 1 $backups.Count 'Expected one config backup.'
        Assert-Equal $original (Read-TestFile $backups[0].FullName) 'Config backup differs from original.'
        Assert-Equal (Read-TestFile (Join-Path $package 'scripts\model-routing-guard.py')) (Read-TestFile (Join-Path $h 'skills\model-routing\scripts\model-routing-guard.py')) 'Installed guard differs from package source.'
        Assert-Success (Invoke-PackageScript 'verify' $h)
    }
    Test-Case 'Guard installer resolves Python when PATH contains multiple python.exe entries' {
        $h = New-TestHome 'guard-multiple-python'
        Write-TestFile (Join-Path $h 'config.toml') "[model_providers.custom]`nbase_url = `"http://127.0.0.1:15721/v1`"`n"
        Assert-Success (Invoke-PackageScript 'install' $h)
        $shadow = Join-Path $h 'shadow-python'
        Write-TestFile (Join-Path $shadow 'python.exe') ''
        $shadowedPath = $shadow + [IO.Path]::PathSeparator + $env:PATH
        Assert-Success (Invoke-PackageScript 'install-guard' $h '-NoStartup -NoStart' $shadowedPath)
    }
    Test-Case 'Guard installer starts the guard and creates an isolated Startup shortcut' {
        $h = New-TestHome 'guard-start'
        $startup = Join-Path $h 'startup'
        $port = Get-FreeTcpPort
        Write-TestFile (Join-Path $h 'config.toml') "[model_providers.custom]`nbase_url = `"http://127.0.0.1:15721/v1`"`n"
        Assert-Success (Invoke-PackageScript 'install' $h)
        try {
            $result = Invoke-PackageScript 'install-guard' $h ("-ListenPort $port -UpstreamPort 15721 -StartupDirectory '" + $startup.Replace("'", "''") + "'")
            Assert-Success $result
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:$port/__model_routing_health" -TimeoutSec 3
            Assert-Equal 'ok' ([string]$health.status) 'Started guard health is not ok.'
            Assert-Equal $true ([bool]$health.disabled_luna) 'Started guard did not report Luna blocking.'
            $info = Get-TestGuardProcessInfo $h
            Assert-True ($null -ne $info) 'Started guard process is missing.'
            Assert-Equal $info.ProcessId ([int]$health.pid) 'Health endpoint PID does not match the guard PID file.'
            $shortcutPath = Join-Path $startup 'Model Routing Luna Guard.lnk'
            Assert-True (Test-Path -LiteralPath $shortcutPath -PathType Leaf) 'Installer did not create the Startup shortcut.'
            $shell = New-Object -ComObject WScript.Shell
            try {
                $shortcut = $shell.CreateShortcut($shortcutPath)
                try {
                    Assert-True ($shortcut.Arguments -match [regex]::Escape('model-routing-guard.py')) 'Shortcut does not launch the guard script.'
                    Assert-True ($shortcut.Arguments -match ("--listen-port\s+" + $port)) 'Shortcut does not use the requested port.'
                } finally {
                    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut)
                }
            } finally {
                [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
            }
            $log = Read-TestFile (Join-Path $h 'logs\model-routing-guard.log')
            Assert-True ($log.Contains('"event":"blocked"') -and $log.Contains('"model":"gpt-6-luna"')) 'Guard smoke test was not recorded as a blocked Luna request.'
        } finally {
            Stop-TestGuard $h
        }
    }
    Test-Case 'Failed guard restart restores prior state and restarts the previous guard' {
        $h = New-TestHome 'guard-rollback'
        $startup = Join-Path $h 'startup'
        $invalidStartup = Join-Path $h 'startup-is-a-file'
        $port = Get-FreeTcpPort
        Write-TestFile (Join-Path $h 'config.toml') "[model_providers.custom]`nbase_url = `"http://127.0.0.1:15721/v1`"`n"
        Write-TestFile $invalidStartup 'not a directory'
        Assert-Success (Invoke-PackageScript 'install' $h)
        try {
            $first = Invoke-PackageScript 'install-guard' $h ("-ListenPort $port -UpstreamPort 15721 -StartupDirectory '" + $startup.Replace("'", "''") + "'")
            Assert-Success $first
            $oldProcess = Get-TestGuardProcessInfo $h
            Assert-True ($null -ne $oldProcess) 'Initial guard process is missing.'
            $configBefore = Read-TestFile (Join-Path $h 'config.toml')
            $guardBefore = Read-TestFile (Join-Path $h 'skills\model-routing\scripts\model-routing-guard.py')
            $shortcutBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $startup 'Model Routing Luna Guard.lnk')))

            $failed = Invoke-PackageScript 'install-guard' $h ("-ListenPort $port -UpstreamPort 15721 -Restart -StartupDirectory '" + $invalidStartup.Replace("'", "''") + "'")
            Assert-True ($failed.Code -ne 0) 'Guard installer unexpectedly succeeded with a file as StartupDirectory.'
            Assert-Equal $configBefore (Read-TestFile (Join-Path $h 'config.toml')) 'Rollback did not restore the prior guarded config.'
            Assert-Equal $guardBefore (Read-TestFile (Join-Path $h 'skills\model-routing\scripts\model-routing-guard.py')) 'Rollback did not restore the installed guard script.'
            $shortcutAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $startup 'Model Routing Luna Guard.lnk')))
            Assert-Equal $shortcutBefore $shortcutAfter 'Rollback changed the pre-existing Startup shortcut.'

            $restoredProcess = Get-TestGuardProcessInfo $h
            Assert-True ($null -ne $restoredProcess) 'Rollback did not restart an old guard process.'
            Assert-True ($restoredProcess.ProcessId -ne $oldProcess.ProcessId) 'Rollback process was not freshly restarted.'
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:$port/__model_routing_health" -TimeoutSec 3
            Assert-Equal 'ok' ([string]$health.status) 'Restored guard is not healthy.'
            Assert-Equal $restoredProcess.ProcessId ([int]$health.pid) 'Restored guard PID does not match its health endpoint.'
        } finally {
            Stop-TestGuard $h
        }
    }
    Test-Case 'Guard installation is idempotent with unchanged config' {
        $h = New-TestHome 'guard-idempotent'
        Write-TestFile (Join-Path $h 'config.toml') "[model_providers.custom]`nbase_url = `"http://127.0.0.1:15721/v1`"`n[desktop]`nambient-suggestions-enabled = true`n"
        Assert-Success (Invoke-PackageScript 'install' $h)
        Assert-Success (Invoke-PackageScript 'install-guard' $h '-NoStartup -NoStart')
        $before = Get-TreeSnapshot $h
        Assert-Success (Invoke-PackageScript 'install-guard' $h '-NoStartup -NoStart')
        Assert-Equal $before (Get-TreeSnapshot $h) 'Repeat guard install changed bytes, timestamps or backups.'
    }
    Test-Case 'Guard installer refuses a config that does not target the expected upstream' {
        $h = New-TestHome 'guard-wrong-upstream'
        $original = "[model_providers.custom]`nbase_url = `"http://127.0.0.1:19999/v1`"`n"
        Write-TestFile (Join-Path $h 'config.toml') $original
        Assert-Success (Invoke-PackageScript 'install' $h)
        $before = Get-TreeSnapshot $h
        $result = Invoke-PackageScript 'install-guard' $h '-NoStartup -NoStart'
        Assert-True ($result.Code -ne 0 -and $result.Text -match 'refusing to install an ineffective guard') ('Unexpected guard rejection: ' + $result.Text)
        Assert-Equal $before (Get-TreeSnapshot $h) 'Rejected guard install modified the home.'
    }
    # Text-level contract guards, not a claim of semantic proof. Keep independent so
    # in-progress policy edits produce focused failures rather than hiding regressions.
    Test-Case 'Policy explicitly blocks Luna without routing to other legacy models' {
        Assert-True ($policy.Contains('`gpt-6-luna`')) 'Policy does not explicitly block gpt-6-luna.'
        Assert-True ($policy.Contains('`gpt-5.6-luna`')) 'Policy does not explicitly block gpt-5.6-luna.'
        Assert-True ($policy.Contains('未配置')) 'Policy does not reject unconfigured models.'
        Assert-True ($policy.Contains('缓存')) 'Policy does not reject cached models as authorization.'
        Assert-True ($policy.Contains('回退')) 'Policy does not constrain fallback away from blocked models.'
        Assert-True ($policy -notmatch '(?i)gpt-5\.6-(?:terra|sol)|gpt-6-astra') 'Policy still routes to fixed legacy model names.'
    }
    Test-Case 'Policy declares the dynamic routing contract version' {
        # dynamic-routing-v7 identifies the lookup-first cost gate, accepted user/host-confirmed
        # tier relationships, main-model-first execution, configured-model discovery, shared retry
        # limit and denylist enforcement. This is a version guard, not semantic proof.
        Assert-True ($policy -cmatch '(?<![A-Za-z0-9_-])dynamic-routing-v7(?![A-Za-z0-9_-])') 'Missing dynamic-routing-v7 policy contract.'
        Assert-True ($policy -cmatch '(?<![A-Za-z0-9_-])tom-model-routing-v1(?![A-Za-z0-9_-])') 'Missing stable installer policy identifier.'
    }
    Test-Case 'Policy researches unknown cost, accepts confirmed tiers, and fails closed after lookup' {
        Assert-True ($policy.Contains('委派成本闸门')) 'Policy does not define a delegation cost gate.'
        Assert-True ($policy.Contains('主模型是') -and $policy.Contains('默认执行路径')) 'Policy does not make the main agent the default execution path.'
        Assert-True ($policy.Contains('禁止启动子代理') -and $policy.Contains('不得记录') -and $policy.Contains('照常启动付费升级')) 'Policy does not explicitly prohibit unverified delegation after lookup.'
        Assert-True ($policy.Contains('先主动联网') -and $policy.Contains('供应商价格页') -and $policy.Contains('宿主计费元数据')) 'Policy does not require active lookup before treating cost as unknown.'
        Assert-True ($policy.Contains('不因尚未查询就直接禁止委派')) 'Policy still blocks delegation before attempting lookup.'
        Assert-True ($policy.Contains('Claude、GPT') -and $policy.Contains('DeepSeek') -and $policy.Contains('更强、更贵档位')) 'Policy does not accept the user-confirmed Claude/GPT versus DeepSeek tier relationship.'
        Assert-True ($policy.Contains('无需为') -and $policy.Contains('逐项 benchmark') -and $policy.Contains('完整价目对比')) 'Policy still requires redundant benchmarking or full price comparison to accept a confirmed tier.'
        Assert-True ($policy.Contains('精确价差') -and $policy.Contains('绝对成本') -and $policy.Contains('最便宜')) 'Policy does not prevent unsupported exact-cost claims from a confirmed tier.'
        Assert-True ($policy.Contains('完成主动查询后') -and $policy.Contains('仍无法核实') -and $policy.Contains('才改由主代理直接完成或先')) 'Policy does not keep the cost gate fail-closed after lookup still leaves cost unknown.'
        Assert-True ($policy.Contains('局部 E2E 测试') -and $policy.Contains('不表示当前任务需要升级')) 'Policy does not keep local E2E work from upgrading merely because a stronger tier exists.'
        Assert-True ($policy -notmatch '默认实际委派|默认交给子模型|即使主模型需要等待也可委派|不得仅因主代理能独立完成就跳过委派') 'Policy still forces delegation or waiting for delegation.'
    }
    Test-Case 'Policy names model and reasoning tool parameters' {
        Assert-True ($policy.Contains('`list_agent_models`')) 'Missing configured-model discovery tool.'
        Assert-True ($policy.Contains('`model`')) 'Missing model tool parameter contract.'
        Assert-True ($policy.Contains('`reasoning_effort`')) 'Missing reasoning_effort tool parameter contract.'
    }
    $pythonCommand = Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pythonCommand) {
        Test-Case 'Guard blocks Luna before upstream while preserving safe and streaming requests' {
            $guardTest = Join-Path $package 'tests\guard.Tests.py'
            $info = New-Object Diagnostics.ProcessStartInfo
            $info.FileName = $pythonCommand.Source
            $info.Arguments = '-B "' + $guardTest.Replace('"', '\"') + '"'
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.RedirectStandardOutput = $true
            $info.RedirectStandardError = $true
            $process = New-Object Diagnostics.Process
            $process.StartInfo = $info
            try {
                [void]$process.Start()
                $stdout = $process.StandardOutput.ReadToEndAsync()
                $stderr = $process.StandardError.ReadToEndAsync()
                if (-not $process.WaitForExit(60000)) {
                    $process.Kill()
                    $process.WaitForExit()
                    throw 'Guard tests timed out.'
                }
                $guardOutput = $stdout.Result + $stderr.Result
                if ($process.ExitCode -ne 0) {
                    throw ("Guard tests failed:`n" + $guardOutput)
                }
            } finally {
                $process.Dispose()
            }
        }
    } else {
        Write-Host 'SKIP Guard Python integration tests (python.exe not found)'
    }
} finally {
    Remove-TestSandbox
    Write-Host 'Temporary sandbox safely removed.'
}
$failed = @($results | Where-Object { -not $_.Passed }).Count
Write-Host ("Results: {0} passed, {1} failed, {2} total." -f ($results.Count - $failed), $failed, $results.Count)
if ($failed -gt 0) { exit 1 }
exit 0
