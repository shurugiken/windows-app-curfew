Set-StrictMode -Version 2

function Read-CurfewConfig {
    param([string]$Path)
    $config = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if (-not $config.apps -or -not $config.windows) { throw 'Configure apps and windows.' }
    foreach ($name in $config.apps) {
        if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _.-]*\.exe$') { throw 'Apps must be executable basenames.' }
    }
    if (($config.warningMinutes -isnot [int] -and $config.warningMinutes -isnot [long]) -or $config.warningMinutes -lt 1 -or $config.warningMinutes -gt 120) { throw 'warningMinutes must be from 1 through 120.' }
    if (($config.graceSeconds -isnot [int] -and $config.graceSeconds -isnot [long]) -or $config.graceSeconds -lt 1 -or $config.graceSeconds -gt 300) { throw 'graceSeconds must be from 1 through 300.' }
    $validDays = [Enum]::GetNames([DayOfWeek])
    foreach ($window in $config.windows) {
        if (-not $window.days -or @($window.days | Where-Object { $_ -notin $validDays }).Count) { throw 'Use full weekday names.' }
        if ($window.start -notmatch '^([01][0-9]|2[0-3]):[0-5][0-9]$' -or $window.end -notmatch '^([01][0-9]|2[0-3]):[0-5][0-9]$') { throw 'Use HH:mm times.' }
        $start = [timespan]::ParseExact($window.start, 'hh\:mm', [cultureinfo]::InvariantCulture)
        $end = [timespan]::ParseExact($window.end, 'hh\:mm', [cultureinfo]::InvariantCulture)
        if ($start -ge $end -or $start.TotalMinutes -lt $config.warningMinutes) { throw 'Windows must end on the same day and warnings must not cross midnight.' }
    }
    return $config
}

function Get-CurfewPhase {
    param($Config, [datetime]$Now)
    $warning = $false
    foreach ($window in $Config.windows) {
        if ($Now.DayOfWeek.ToString() -notin $window.days) { continue }
        $start = [timespan]::Parse($window.start)
        $end = [timespan]::Parse($window.end)
        if ($Now.TimeOfDay -ge $start -and $Now.TimeOfDay -lt $end) { return 'active' }
        if ($Now.TimeOfDay -ge $start.Subtract([timespan]::FromMinutes($Config.warningMinutes)) -and $Now.TimeOfDay -lt $start) { $warning = $true }
    }
    if ($warning) { return 'warning' }
    return 'outside'
}

function Test-CurfewSkip {
    param([string]$StateDirectory, [datetime]$Now)
    $path = Join-Path $StateDirectory 'skip.txt'
    if (-not [IO.File]::Exists($path)) { return $false }
    return [IO.File]::ReadAllText($path).Trim() -eq $Now.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
}

function Get-CurfewOwnedProcesses {
    param([string]$Name)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    foreach ($candidate in @(Get-CimInstance Win32_Process -Filter ("Name = '" + $Name + "'") -ErrorAction Stop)) {
        $owner = Invoke-CimMethod -InputObject $candidate -MethodName GetOwnerSid -ErrorAction Stop
        if ($owner.ReturnValue -ne 0 -or $owner.Sid -ne $sid) { continue }
        $process = $null
        try {
            $process = [Diagnostics.Process]::GetProcessById([int]$candidate.ProcessId)
            $null = $process.Handle
            $created = ([datetime]$candidate.CreationDate).ToUniversalTime()
            if ($process.HasExited -or $process.ProcessName -ine [IO.Path]::GetFileNameWithoutExtension($Name) -or
                [Math]::Abs(($process.StartTime.ToUniversalTime() - $created).TotalMilliseconds) -gt 1) {
                $process.Dispose()
                continue
            }
            $process
        } catch [ArgumentException] {
            if ($null -ne $process) { $process.Dispose() }
        } catch [InvalidOperationException] {
            if ($null -ne $process) { $process.Dispose() }
        }
    }
}

function Send-CurfewNotice {
    param([string]$Message)
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    & "$env:SystemRoot\System32\msg.exe" ([string]$session) '/TIME:30' $Message | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'The warning could not be displayed. No app will be closed.' }
}

function Invoke-AppCurfew {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$StateDirectory,
          [switch]$Once, [hashtable]$Adapter = @{})
    $config = Read-CurfewConfig $ConfigPath
    $defaults = @{
        Now = { Get-Date }
        Notice = { param($message) Send-CurfewNotice $message }
        Processes = { param($name) Get-CurfewOwnedProcesses $name }
        Close = { param($process) if (-not $process.HasExited) { $process.Kill() }; $process.Dispose() }
        Sleep = { param($seconds) Start-Sleep -Seconds $seconds }
    }
    $io = @{}
    foreach ($key in $defaults.Keys) {
        $io[$key] = if ($Adapter.ContainsKey($key)) { $Adapter[$key] } else { $defaults[$key] }
        if ($io[$key] -isnot [scriptblock]) { throw 'Adapters must be scriptblocks.' }
    }
    $warned = $false
    do {
        $now = [datetime](& $io.Now)
        if (Test-CurfewSkip $StateDirectory $now) { return [pscustomobject]@{Status='skipped'} }
        $phase = Get-CurfewPhase $config $now
        if ($phase -eq 'outside') { return [pscustomobject]@{Status='outside'} }
        if (-not $warned) {
            & $io.Notice 'App curfew begins soon or is active. Save your work.' | Out-Null
            $warned = $true
            if ($phase -eq 'active') { & $io.Sleep $config.graceSeconds | Out-Null }
        }
        foreach ($app in $config.apps) {
            $now = [datetime](& $io.Now)
            if ((Get-CurfewPhase $config $now) -ne 'active' -or (Test-CurfewSkip $StateDirectory $now)) { break }
            foreach ($process in @(& $io.Processes $app)) {
                $now = [datetime](& $io.Now)
                if ((Get-CurfewPhase $config $now) -eq 'active' -and -not (Test-CurfewSkip $StateDirectory $now)) {
                    & $io.Close $process | Out-Null
                } elseif ($process -is [IDisposable]) { $process.Dispose() }
            }
        }
        if ($Once) { return [pscustomobject]@{Status=$phase} }
        & $io.Sleep 20 | Out-Null
    } while ($true)
}

function Skip-AppCurfewToday {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$StateDirectory, [datetime]$Now = (Get-Date))
    $null = New-Item -ItemType Directory -Path $StateDirectory -Force
    [IO.File]::WriteAllText((Join-Path $StateDirectory 'skip.txt'), $Now.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture), [Text.UTF8Encoding]::new($false))
    [pscustomobject]@{Status='skipped'; Date=$Now.ToString('yyyy-MM-dd')}
}

function Get-CurfewTaskName {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        'WindowsAppCurfew-' + [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))).Replace('-', '').Substring(0, 12)
    } finally { $hash.Dispose() }
}

function Install-AppCurfew {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$StateDirectory)
    $config = Read-CurfewConfig $ConfigPath
    $configFull = [IO.Path]::GetFullPath($ConfigPath)
    $stateFull = [IO.Path]::GetFullPath($StateDirectory)
    if ($configFull.Contains('"') -or $stateFull.Contains('"')) { throw 'Paths cannot contain quotes.' }
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $taskName = Get-CurfewTaskName
    if ($PSCmdlet.ShouldProcess($taskName, 'Register app curfew for the current user')) {
        $triggers = @()
        foreach ($window in $config.windows) {
            $at = [datetime]::Today.Add([timespan]::Parse($window.start)).AddMinutes(-$config.warningMinutes)
            $triggers += New-ScheduledTaskTrigger -Weekly -WeeksInterval 1 -DaysOfWeek $window.days -At $at
        }
        $triggers += New-ScheduledTaskTrigger -AtLogOn -User $user
        $entry = Join-Path $PSScriptRoot 'curfew.ps1'
        $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -File "' + $entry + '" -Command Run -ConfigPath "' + $configFull + '" -StateDirectory "' + $stateFull + '"'
        $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $arguments -WorkingDirectory $PSScriptRoot
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit ([timespan]::Zero)
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Description 'Current user app curfew for endpoint focus time.' | Out-Null
        [pscustomobject]@{Status='installed'; Task=$taskName}
    }
}

function Uninstall-AppCurfew {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    $name = Get-CurfewTaskName
    if ($PSCmdlet.ShouldProcess($name, 'Remove app curfew task')) {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
    }
}

function Get-AppCurfewStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$StateDirectory)
    $config = Read-CurfewConfig $ConfigPath
    $taskName = Get-CurfewTaskName
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    [pscustomobject]@{Apps=@($config.apps); Phase=(Get-CurfewPhase $config (Get-Date));
        Skipped=(Test-CurfewSkip $StateDirectory (Get-Date)); Installed=($null -ne $task); Task=$taskName}
}

Export-ModuleMember -Function Invoke-AppCurfew, Skip-AppCurfewToday, Install-AppCurfew, Uninstall-AppCurfew, Get-AppCurfewStatus
