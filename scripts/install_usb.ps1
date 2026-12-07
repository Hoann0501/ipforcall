param(
    [string]$User = "mobile",
    [int]$LocalPort = 2222,
    [switch]$ForceDownload
)

$ErrorActionPreference = "Stop"
$rootDir = Split-Path $PSScriptRoot -Parent
$distDir = Join-Path $rootDir "dist"
$ipaPath = Join-Path $distDir "IPForCall.ipa"
$debPath = Join-Path $distDir "IPForCallBacklight.deb"
$deployEnvPath = Join-Path $rootDir "server\deploy\.deploy.env"

if ($ForceDownload -or -not (Test-Path $ipaPath) -or -not (Test-Path $debPath)) {
    Write-Host ">>> Đang tải IPForCall.ipa & IPForCallBacklight.deb mới nhất từ GitHub Releases..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null
    Invoke-WebRequest -Uri "https://github.com/Hoann0501/ipforcall/releases/latest/download/IPForCall.ipa" -OutFile $ipaPath
    Invoke-WebRequest -Uri "https://github.com/Hoann0501/ipforcall/releases/latest/download/IPForCallBacklight.deb" -OutFile $debPath
}

$uploadIpaPath = $ipaPath
$tempPatchedIpa = Join-Path $env:TEMP "IPForCall_patched_usb.ipa"

if (Test-Path $deployEnvPath) {
    $envMap = @{}
    Get-Content $deployEnvPath | ForEach-Object {
        $line = $_.Trim()
        if ($line -and -not $line.StartsWith("#") -and $line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $val = $matches[2].Trim()
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
            $envMap[$matches[1]] = $val
        }
    }

    $domain = $envMap["IPFORCALL_DOMAIN"]
    $deviceKey = $envMap["IPFORCALL_HOST_DEVICE_KEY"]
    if ($domain -or $deviceKey) {
        Write-Host ">>> Nhúng cấu hình server cục bộ từ .deploy.env vào bản IPA tạm..." -ForegroundColor Cyan
        $serverUrl = if ($domain) { if ($domain -match '^https?://') { $domain } else { "https://$domain" } } else { "" }
        $pyScript = @'
import sys, zipfile, plistlib

src_ipa, dst_ipa, server_url, dev_key = sys.argv[1:5]
with zipfile.ZipFile(src_ipa, "r") as zin, zipfile.ZipFile(dst_ipa, "w") as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename == "Payload/IPForCall.app/Info.plist":
            pl = plistlib.loads(data)
            if server_url:
                pl["IPForCallServerURL"] = server_url
            if dev_key:
                pl["IPForCallDeviceKey"] = dev_key
            data = plistlib.dumps(pl, fmt=plistlib.FMT_XML)
            item.file_size = len(data)
        zout.writestr(item, data, compress_type=zipfile.ZIP_DEFLATED)
'@
        $pyTemp = Join-Path $env:TEMP "ipforcall_patch_ipa.py"
        Set-Content -Path $pyTemp -Value $pyScript -Encoding UTF8
        try {
            $devKeyArg = if ($deviceKey) { $deviceKey } else { "" }
            & python $pyTemp $ipaPath $tempPatchedIpa $serverUrl $devKeyArg
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            $uploadIpaPath = $tempPatchedIpa
        } finally {
            Remove-Item -Path $pyTemp -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ">>> [1/3] Mở tunnel SSH qua dây USB (127.0.0.1:$LocalPort -> iPhone:22)..." -ForegroundColor Cyan
$fwdProc = Start-Process -FilePath "python" -ArgumentList @("-m", "pymobiledevice3", "usbmux", "forward", "$LocalPort", "22") -PassThru -WindowStyle Hidden

try {
    $connected = $false
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 400
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $ar = $client.BeginConnect("127.0.0.1", $LocalPort, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(500, $false) -and $client.Connected) {
                $client.EndConnect($ar)
                $connected = $true
                break
            }
        } catch {} finally {
            $client.Close()
        }
    }
    if (-not $connected) {
        throw "Không mở được tunnel USB tới OpenSSH của iPhone. Hãy kiểm tra dây USB + đã Jailbreak Dopamine + đã cài OpenSSH trong Sileo."
    }

    Write-Host ">>> [2/3] Đang đẩy IPForCall.ipa & IPForCallBacklight.deb qua dây USB (nhập mật khẩu SSH iPhone nếu được hỏi)..." -ForegroundColor Cyan
    $sshOpts = @("-P", "$LocalPort", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL")
    & scp @sshOpts "$uploadIpaPath" "${User}@127.0.0.1:/tmp/IPForCall.ipa"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & scp @sshOpts "$debPath" "${User}@127.0.0.1:/tmp/IPForCallBacklight.deb"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Write-Host ">>> [3/3] Đang cài Tweak + App vào iPhone qua TrollStoreHelper & dpkg (nhập mật khẩu SSH/sudo nếu được hỏi)..." -ForegroundColor Cyan
    $remoteCmd = 'export PATH="/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:$PATH"; set -e; echo ">> Cai IPForCallBacklight.deb..."; sudo /var/jb/usr/bin/dpkg -i /tmp/IPForCallBacklight.deb; rm -f /tmp/IPForCallBacklight.deb; HELPER=$(find /var/containers/Bundle/Application /Applications -name "trollstorehelper" 2>/dev/null | head -n1 || true); if [ -n "$HELPER" ]; then echo ">> Tim thay $HELPER — dang cai IPForCall.ipa..."; (sudo "$HELPER" install custom /tmp/IPForCall.ipa || sudo "$HELPER" install /tmp/IPForCall.ipa); rm -f /tmp/IPForCall.ipa; else echo ">> Khong thay trollstorehelper; da luu tai /var/mobile/Documents/IPForCall.ipa"; mv /tmp/IPForCall.ipa /var/mobile/Documents/IPForCall.ipa; fi; echo ">> Reload mediaserverd & SpringBoard..."; (sudo /var/jb/usr/bin/killall -9 mediaserverd 2>/dev/null || true); (sudo /var/jb/usr/bin/killall -9 cameracaptured 2>/dev/null || true); (sudo /var/jb/usr/bin/sbreload || sudo /var/jb/usr/bin/killall -9 SpringBoard); sleep 2; ps -o pid,lstart,command -C mediaserverd -C SpringBoard 2>/dev/null || ps -A | grep -E "mediaserverd|SpringBoard" | grep -v grep'
    & ssh -p $LocalPort -t -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL "${User}@127.0.0.1" $remoteCmd
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Write-Host ">>> HOÀN TẤT CÀI APP & TWEAK QUA DÂY USB!" -ForegroundColor Green
} finally {
    Remove-Item -Path $tempPatchedIpa -Force -ErrorAction SilentlyContinue
    if ($fwdProc -and -not $fwdProc.HasExited) {
        Stop-Process -Id $fwdProc.Id -Force -ErrorAction SilentlyContinue
    }
}
