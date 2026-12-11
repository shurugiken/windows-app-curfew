[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Run','SkipToday','Status','Install','Uninstall')][string]$Command,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.example.json'),
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'WindowsAppCurfew'),
    [switch]$Once
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Curfew.psm1')
try {
    $result = switch ($Command) {
        Run { Invoke-AppCurfew -ConfigPath $ConfigPath -StateDirectory $StateDirectory -Once:$Once }
        SkipToday { Skip-AppCurfewToday -StateDirectory $StateDirectory }
        Status { Get-AppCurfewStatus -ConfigPath $ConfigPath -StateDirectory $StateDirectory }
        Install { Install-AppCurfew -ConfigPath $ConfigPath -StateDirectory $StateDirectory }
        Uninstall { Uninstall-AppCurfew; [pscustomobject]@{Status='uninstalled'} }
    }
    $result | ConvertTo-Json -Depth 8 -Compress
} catch {
    [Console]::Error.WriteLine('Curfew failed. Check configuration and Windows task permissions.')
    exit 1
}
