$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$HostName = "com.mpv_custom.web_bridge"
$ExtensionId = "godddfddfjdogiffdjkdgbbanaabehja"

$ScriptDir = $PSScriptRoot
$ProjectRoot = Split-Path -Parent $ScriptDir

$MpvExe = Join-Path $ProjectRoot "mpv.exe"
$PythonExe = Join-Path $ProjectRoot "python\python.exe"
$HostBat = Join-Path $ScriptDir "host\mpv_web_bridge.bat"
$ExtDir = Join-Path $ScriptDir "extension"
$ExtManifest = Join-Path $ExtDir "manifest.json"
$HostJson = Join-Path $ScriptDir "host\$HostName.json"

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  mpv-custom 網頁直播橋接 一鍵安裝程式" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

$RequiredFiles = @(
    @{ Label = "mpv.exe"; Path = $MpvExe },
    @{ Label = "web-bridge\host\mpv_web_bridge.bat"; Path = $HostBat },
    @{ Label = "web-bridge\extension\manifest.json"; Path = $ExtManifest }
)

$Missing = @()
foreach ($item in $RequiredFiles) {
    if (-not (Test-Path -LiteralPath $item.Path -PathType Leaf)) {
        $Missing += "$($item.Label) ($($item.Path))"
    }
}

$HasBundledPython = Test-Path -LiteralPath $PythonExe -PathType Leaf
$HasSystemPython = [bool](Get-Command python -ErrorAction SilentlyContinue)
if (-not $HasBundledPython -and -not $HasSystemPython) {
    $Missing += "python\python.exe（且系統 PATH 中未找到 python）"
} elseif (-not $HasBundledPython) {
    Write-Host "[提示] 未偵測到內建 python\python.exe，將自動改用系統 Python 執行橋接。" -ForegroundColor Yellow
}

if ($Missing.Count -gt 0) {
    Write-Host "[錯誤] 找不到以下必要檔案，安裝已中止：" -ForegroundColor Red
    foreach ($m in $Missing) {
        Write-Host "  - $m" -ForegroundColor Red
    }
    Write-Host ""
    exit 1
}

$ManifestObj = [ordered]@{
    name            = $HostName
    description     = "mpv-custom Web Bridge Native Messaging Host"
    path            = $HostBat
    type            = "stdio"
    allowed_origins = @("chrome-extension://$ExtensionId/")
}

$JsonText = $ManifestObj | ConvertTo-Json -Depth 4
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($HostJson, $JsonText + "`r`n", $Utf8NoBom)
Write-Host "[OK] 已生成本機橋接設定檔：$HostJson" -ForegroundColor Green

$RegPaths = @(
    "HKCU:\Software\Google\Chrome\NativeMessagingHosts\$HostName",
    "HKCU:\Software\Microsoft\Edge\NativeMessagingHosts\$HostName",
    "HKCU:\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\$HostName",
    "HKCU:\Software\Chromium\NativeMessagingHosts\$HostName",
    "HKCU:\Software\Vivaldi\NativeMessagingHosts\$HostName"
)

foreach ($regPath in $RegPaths) {
    New-Item -Path $regPath -Force | Out-Null
    Set-ItemProperty -Path $regPath -Name "(Default)" -Value $HostJson
}
Write-Host "[OK] 已註冊 5 個瀏覽器（Chrome / Edge / Brave / Chromium / Vivaldi）的 HKCU 本機橋接機碼（免系統管理員權限）。" -ForegroundColor Green

$ClipboardCopied = $false
try {
    Set-Clipboard -Value $ExtDir
    $ClipboardCopied = $true
} catch {
    $ClipboardCopied = $false
}

Write-Host ""
Write-Host "擴充功能資料夾路徑：" -ForegroundColor Yellow
Write-Host "  $ExtDir" -ForegroundColor White
if ($ClipboardCopied) {
    Write-Host "  （已自動複製到剪貼簿，等一下直接貼上即可）" -ForegroundColor Green
}

Write-Host ""
Write-Host "接下來只要 3 個步驟即可完成瀏覽器安裝：" -ForegroundColor Cyan
Write-Host "  1. 在瀏覽器網址列開啟 chrome://extensions（Edge 為 edge://extensions）並開啟右上角「開發人員模式」。"
Write-Host "  2. 點選「載入未封裝項目」，貼上上方路徑並選取該資料夾。"
Write-Host "  3. 安裝後固定圖示到工具列：單擊圖示、按 Alt+M 或在影片/連結按右鍵即可一鍵用 mpv 播放！"
Write-Host ""
