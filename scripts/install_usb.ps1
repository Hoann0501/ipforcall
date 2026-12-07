param(
    [string]$User = "mobile",
    [int]$LocalPort = 2222
)

$ErrorActionPreference = "Stop"
$rootDir = Split-Path $PSScriptRoot -Parent
$distDir = Join-Path $rootDir "dist"
$ipaPath = Join-Path $distDir "IPForCall.ipa"
$debPath = Join-Path $distDir "IPForCallBacklight.deb"

if (-not (Test-Path $ipaPath) -or -not (Test-Path $debPath)) {
    Write-Host ">>> Chưa thấy file trong dist\, đang tải từ GitHub Releases..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null
    Invoke-WebRequest -Uri "https://github.com/Hoann0501/ipforcall/releases/latest/download/IPForCall.ipa" -OutFile $ipaPath
    Invoke-WebRequest -Uri "https://github.com/Hoann0501/ipforcall/releases/latest/download/IPForCallBacklight.deb" -OutFile $debPath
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
    & scp @sshOpts "$ipaPath" "$debPath" "${User}@127.0.0.1:/tmp/"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Write-Host ">>> [3/3] Đang cài Tweak + App vào iPhone qua TrollStoreHelper & dpkg (nhập mật khẩu SSH/sudo nếu được hỏi)..." -ForegroundColor Cyan
    $remoteCmd = 'export PATH="/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:$PATH"; set -e; echo ">> Cai IPForCallBacklight.deb..."; sudo /var/jb/usr/bin/dpkg -i /tmp/IPForCallBacklight.deb; rm -f /tmp/IPForCallBacklight.deb; HELPER=$(find /var/containers/Bundle/Application /Applications -name "trollstorehelper" 2>/dev/null | head -n1 || true); if [ -n "$HELPER" ]; then echo ">> Tim thay $HELPER — dang cai IPForCall.ipa..."; (sudo "$HELPER" install custom /tmp/IPForCall.ipa || sudo "$HELPER" install /tmp/IPForCall.ipa); rm -f /tmp/IPForCall.ipa; else echo ">> Khong thay trollstorehelper; da luu tai /var/mobile/Documents/IPForCall.ipa"; mv /tmp/IPForCall.ipa /var/mobile/Documents/IPForCall.ipa; fi; echo ">> Reload mediaserverd & SpringBoard..."; (sudo /var/jb/usr/bin/killall -9 mediaserverd 2>/dev/null || true); (sudo /var/jb/usr/bin/killall -9 cameracaptured 2>/dev/null || true); (sudo /var/jb/usr/bin/sbreload || sudo /var/jb/usr/bin/killall -9 SpringBoard); sleep 2; ps -o pid,lstart,command -C mediaserverd -C SpringBoard 2>/dev/null || ps -A | grep -E "mediaserverd|SpringBoard" | grep -v grep'
    & ssh -p $LocalPort -t -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL "${User}@127.0.0.1" $remoteCmd
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Write-Host ">>> HOÀN TẤT CÀI APP & TWEAK QUA DÂY USB!" -ForegroundColor Green
} finally {
    if ($fwdProc -and -not $fwdProc.HasExited) {
        Stop-Process -Id $fwdProc.Id -Force -ErrorAction SilentlyContinue
    }
}
