# Собирает jarvis-plugin.zip для установки через панель.
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$zip = Join-Path $PSScriptRoot 'jarvis-plugin.zip'
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path 'plugin.json', 'main.lua', 'icon.svg' -DestinationPath $zip
Get-Item $zip | Select-Object Name, Length
