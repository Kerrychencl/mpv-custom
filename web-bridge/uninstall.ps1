$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$HostName = "com.mpv_custom.web_bridge"
$ScriptDir = $PSScriptRoot
$HostJson = Join-Path $ScriptDir "host\$HostName.json"

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  mpv-custom 網頁直播橋接 一鍵移除程式" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

$RegPaths = @(
    "HKCU:\Software\Google\Chrome\NativeMessagingHosts\$HostName",
    "HKCU:\Software\Microsoft\Edge\NativeMessagingHosts\$HostName",
    "HKCU:\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\$HostName",
    "HKCU:\Software\Chromium\NativeMessagingHosts\$HostName",
    "HKCU:\Software\Vivaldi\NativeMessagingHosts\$HostName"
)

$RemovedKeys = 0
foreach ($regPath in $RegPaths) {
    if (Test-Path -LiteralPath $regPath) {
        Remove-Item -LiteralPath $regPath -Recurse -Force
        $RemovedKeys++
    }
}

if ($RemovedKeys -gt 0) {
    Write-Host "[OK] 已移除 $RemovedKeys 個瀏覽器的 HKCU 本機橋接機碼。" -ForegroundColor Green
} else {
    Write-Host "[略過] 未發現任何已註冊的 HKCU 本機橋接機碼。" -ForegroundColor Yellow
}

if (Test-Path -LiteralPath $HostJson -PathType Leaf) {
    Remove-Item -LiteralPath $HostJson -Force
    Write-Host "[OK] 已刪除本機橋接設定檔：$HostJson" -ForegroundColor Green
} else {
    Write-Host "[略過] 本機橋接設定檔不存在：$HostJson" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "本機橋接已完整移除。如不再需要，請於瀏覽器的擴充功能頁面手動移除「mpv-custom 網頁直播」。" -ForegroundColor Cyan
Write-Host ""
