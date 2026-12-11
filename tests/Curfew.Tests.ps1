BeforeAll {
    $script:root = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $root 'Curfew.psm1') -Force
    function New-Fixture {
        $folder = Join-Path $root ('tests/work-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $config = Join-Path $folder 'config.json'
        $text = '{"apps":["game.exe"],"warningMinutes":10,"graceSeconds":5,"windows":[{"days":["Monday"],"start":"09:00","end":"10:00"}]}'
        [IO.File]::WriteAllText($config, $text)
        @{ Folder=$folder; Config=$config }
    }
}

Describe 'Public curfew commands' {
    BeforeEach {
        $script:f = New-Fixture
        $script:events = [Collections.Generic.List[string]]::new()
        $script:time = [datetime]'2030-01-07T09:30:00'
        $script:adapter = @{
            Now = { $script:time }.GetNewClosure()
            Notice = { param($message) $script:events.Add('notice') }.GetNewClosure()
            Processes = { param($name) @('fake-process') }
            Close = { param($process) $script:events.Add('close') }.GetNewClosure()
            Sleep = { param($seconds) $script:events.Add('sleep:' + $seconds) }.GetNewClosure()
        }
        # Scriptblocks close over this mutable object, not module state.
        $script:context = @{ Time=$script:time; Events=$script:events; Folder=$f.Folder }
        $c = $script:context
        $adapter.Now = { $c.Time }.GetNewClosure()
        $adapter.Notice = { param($message) $c.Events.Add('notice') }.GetNewClosure()
        $adapter.Close = { param($process) $c.Events.Add('close') }.GetNewClosure()
        $adapter.Sleep = { param($seconds) $c.Events.Add('sleep:' + $seconds) }.GetNewClosure()
    }
    AfterEach {
        $target = [IO.Path]::GetFullPath($f.Folder)
        $scope = [IO.Path]::GetFullPath((Join-Path $root 'tests')) + [IO.Path]::DirectorySeparatorChar
        if (-not $target.StartsWith($scope, [StringComparison]::OrdinalIgnoreCase)) { throw 'Refused cleanup outside test folder.' }
        Remove-Item -LiteralPath $target -Recurse -Force
    }
    It 'warns and waits before closing a configured app' {
        $result = Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter
        $result.Status | Should -Be 'active'
        ($events -join ',') | Should -Be 'notice,sleep:5,close'
    }
    It 'does nothing outside hours and at the end boundary' {
        foreach ($moment in @('2030-01-07T08:49:59','2030-01-07T10:00:00','2030-01-08T09:30:00')) {
            $context.Time = [datetime]$moment
            (Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter).Status | Should -Be 'outside'
        }
        $events.Count | Should -Be 0
    }
    It 'warns without closing before the start boundary' {
        $context.Time = [datetime]'2030-01-07T08:50:00'
        (Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter).Status | Should -Be 'warning'
        ($events -join ',') | Should -Be 'notice'
    }
    It 'skip today prevents closing and yesterday does not' {
        Skip-AppCurfewToday -StateDirectory $f.Folder -Now $context.Time | Out-Null
        (Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter).Status | Should -Be 'skipped'
        $events.Count | Should -Be 0
        [IO.File]::WriteAllText((Join-Path $f.Folder 'skip.txt'), '2030-01-06')
        (Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter).Status | Should -Be 'active'
    }
    It 'rechecks skip and end time after the warning grace' {
        $c = $context
        $adapter.Sleep = { param($seconds) Skip-AppCurfewToday -StateDirectory $c.Folder -Now $c.Time | Out-Null }.GetNewClosure()
        Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter | Out-Null
        $events | Should -Not -Contain 'close'
        Remove-Item -LiteralPath (Join-Path $f.Folder 'skip.txt')
        $adapter.Sleep = { param($seconds) $c.Time = [datetime]'2030-01-07T10:00:00' }.GetNewClosure()
        Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter | Out-Null
        $events | Should -Not -Contain 'close'
    }
    It 'accepts <Field> = <Value> as <Type>' -ForEach @(
        @{ Field='warningMinutes'; Value=[int]1; Type='Int32' }
        @{ Field='warningMinutes'; Value=[int]120; Type='Int32' }
        @{ Field='warningMinutes'; Value=[long]1; Type='Int64' }
        @{ Field='warningMinutes'; Value=[long]120; Type='Int64' }
        @{ Field='graceSeconds'; Value=[int]1; Type='Int32' }
        @{ Field='graceSeconds'; Value=[int]300; Type='Int32' }
        @{ Field='graceSeconds'; Value=[long]1; Type='Int64' }
        @{ Field='graceSeconds'; Value=[long]300; Type='Int64' }
    ) {
        # Keep real JSON parsing and substitute only the numeric type at its interface.
        Mock ConvertFrom-Json -ModuleName Curfew {
            param($InputObject)
            $parsed = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject
            $parsed.$Field = $Value
            $parsed
        }
        $result = Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter
        $result.Status | Should -Be 'active'
        $expectedGrace = if ($Field -eq 'graceSeconds') { $Value } else { 5 }
        ($events -join ',') | Should -Be ('notice,sleep:' + $expectedGrace + ',close')
        Should -Invoke ConvertFrom-Json -ModuleName Curfew -Times 1 -Exactly
    }
    It 'rejects <Field> JSON value <JsonValue> before process access' -ForEach @(
        foreach ($field in @('warningMinutes', 'graceSeconds')) {
            $maximum = if ($field -eq 'warningMinutes') { 120 } else { 300 }
            foreach ($jsonValue in @('1.5', '10.0', '"10"', 'true', 'false', 'null', '[]', '{}', '0', '-1', [string]($maximum + 1), '9223372036854775807')) {
                @{ Field=$field; JsonValue=$jsonValue; Maximum=$maximum }
            }
        }
    ) {
        $text = [IO.File]::ReadAllText($f.Config)
        $text = [regex]::Replace($text, ('"' + $Field + '":\d+'), ('"' + $Field + '":' + $JsonValue))
        [IO.File]::WriteAllText($f.Config, $text)
        { Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter } |
            Should -Throw -ExpectedMessage ($Field + ' must be from 1 through ' + $Maximum + '.')
        $events.Count | Should -Be 0
    }
    It 'bad configuration fails before process access' {
        [IO.File]::WriteAllText($f.Config, '{"apps":["../bad.exe"]}')
        { Invoke-AppCurfew -ConfigPath $f.Config -StateDirectory $f.Folder -Once -Adapter $adapter } | Should -Throw
        $events.Count | Should -Be 0
    }
    It 'status is read only and CLI JSON parses' -Tag 'Windows' {
        Mock Get-ScheduledTask -ModuleName Curfew { $null }
        $before = Get-FileHash -LiteralPath $f.Config
        $result = & (Join-Path $root 'curfew.ps1') -Command Status -ConfigPath $f.Config -StateDirectory $f.Folder
        ($result | ConvertFrom-Json).Apps[0] | Should -Be 'game.exe'
        (Get-FileHash -LiteralPath $f.Config).Hash | Should -Be $before.Hash
        @(Get-ChildItem -LiteralPath $f.Folder).Count | Should -Be 1
    }
}

Describe 'Scheduled task commands with mocks' -Tag 'Windows' {
    BeforeAll {
        # Provide mock targets on systems without the ScheduledTasks module.
        if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) {
            function global:Register-ScheduledTask { param($TaskName,$Action,$Trigger,$Principal,$Settings,$Description) }
            function global:New-ScheduledTaskTrigger { param([switch]$Weekly,$WeeksInterval,$DaysOfWeek,$At,[switch]$AtLogOn,$User) }
            function global:New-ScheduledTaskAction { param($Execute,$Argument,$WorkingDirectory) }
            function global:New-ScheduledTaskPrincipal { param($UserId,$LogonType,$RunLevel) }
            function global:New-ScheduledTaskSettingsSet { param($MultipleInstances,[switch]$StartWhenAvailable,$ExecutionTimeLimit) }
            function global:Unregister-ScheduledTask { param($TaskName,[switch]$Confirm) }
        }
    }
    It 'registers a limited task for the current user using mocked cmdlets' {
        Mock New-ScheduledTaskTrigger -ModuleName Curfew {
            $value = [Microsoft.Management.Infrastructure.CimInstance]::new('MSFT_TaskTrigger')
            $value.PSObject.TypeNames.Insert(0, 'Microsoft.Management.Infrastructure.CimInstance#MSFT_TaskTrigger')
            $value
        }
        Mock New-ScheduledTaskAction -ModuleName Curfew {
            $value = [Microsoft.Management.Infrastructure.CimInstance]::new('MSFT_TaskAction')
            $value.PSObject.TypeNames.Insert(0, 'Microsoft.Management.Infrastructure.CimInstance#MSFT_TaskAction')
            $value
        }
        Mock New-ScheduledTaskPrincipal -ModuleName Curfew {
            $value = [Microsoft.Management.Infrastructure.CimInstance]::new('MSFT_TaskPrincipal')
            $value.PSObject.TypeNames.Insert(0, 'Microsoft.Management.Infrastructure.CimInstance#MSFT_TaskPrincipal')
            $value
        }
        Mock New-ScheduledTaskSettingsSet -ModuleName Curfew {
            $value = [Microsoft.Management.Infrastructure.CimInstance]::new('MSFT_TaskSettings')
            $value.PSObject.TypeNames.Insert(0, 'Microsoft.Management.Infrastructure.CimInstance#MSFT_TaskSettings')
            $value
        }
        Mock Register-ScheduledTask -ModuleName Curfew { }
        Install-AppCurfew -ConfigPath (Join-Path $root 'config.example.json') -StateDirectory (Join-Path $root 'state') | Out-Null
        Should -Invoke Register-ScheduledTask -ModuleName Curfew -Times 1 -Exactly
        Should -Invoke New-ScheduledTaskPrincipal -ModuleName Curfew -Times 1 -ParameterFilter { $LogonType -eq 'Interactive' -and $RunLevel -eq 'Limited' -and $UserId -eq [Security.Principal.WindowsIdentity]::GetCurrent().Name }
    }
    It 'unregisters only its own task using a mocked cmdlet' {
        Mock Unregister-ScheduledTask -ModuleName Curfew { }
        Uninstall-AppCurfew
        Should -Invoke Unregister-ScheduledTask -ModuleName Curfew -Times 1 -ParameterFilter { $TaskName -like 'WindowsAppCurfew-*' }
    }
}
