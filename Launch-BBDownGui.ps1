$ErrorActionPreference = 'Continue'
$log = 'D:\BBDown\gui\launch.log'
$runtime = 'D:\BBDown\gui\runtime.log'
try {
  "[{0}] launch requested" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | Add-Content -LiteralPath $runtime -Encoding UTF8
  & 'D:\BBDown\gui\BBDownGui.ps1'
} catch {
  $_ | Out-File -LiteralPath $log -Encoding utf8
  "[{0}] fatal: {1}" -f (Get-Date -Format 'HH:mm:ss'), $_.Exception.Message | Add-Content -LiteralPath $runtime -Encoding UTF8
}
