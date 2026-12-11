$ErrorActionPreference = 'Stop'
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'Curfew.psm1')
$config = Join-Path (Split-Path $PSScriptRoot -Parent) 'config.example.json'
$adapter = @{
    Now = { [datetime]'2030-01-07T09:15:00' }
    Notice = { param($message) }
    Sleep = { param($seconds) }
    Processes = { param($name) @('fake-process') }
    Close = { param($process) }
}
Invoke-AppCurfew -ConfigPath $config -StateDirectory $PSScriptRoot -Once -Adapter $adapter | ConvertTo-Json -Compress
