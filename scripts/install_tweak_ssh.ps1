param(
    [Parameter(Mandatory = $true)]
    [string]$PhoneIP,

    [string]$DebPath = "",
    [string]$User = "mobile",
    [int]$Port = 22
)

$ErrorActionPreference = "Stop"

if (-not $DebPath) {
    $candidates = @()
    $candidates += Get-ChildItem -Path (Join-Path $PSScriptRoot "..") -Filter "*ipforcall*backlight*.deb" -Recurse -ErrorAction SilentlyContinue
    $candidates += Get-ChildItem -Path (Join-Path $env:USERPROFILE "Downloads") -Filter "*ipforcall*backlight*.deb" -Recurse -ErrorAction SilentlyContinue
    $latest = $candidates | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) {
        Write-Error "Không tìm thấy file .deb nào. Hãy truyền tham số -DebPath '<đường dẫn file .deb>'."
        exit 1
    }
    $DebPath = $latest.FullName
}

if (-not (Test-Path $DebPath)) {
    Write-Error "File không tồn tại: $DebPath"
    exit 1
}

Write-Host ">>> Đang gửi tweak $(Split-Path $DebPath -Leaf) lên iPhone ($PhoneIP)..." -ForegroundColor Cyan
& scp -P $Port -o StrictHostKeyChecking=accept-new "$DebPath" "${User}@${PhoneIP}:/tmp/ipforcall_backlight.deb"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ">>> Đang cài đặt gói rootless và Respring SpringBoard (nhập mật khẩu SSH nếu được hỏi)..." -ForegroundColor Cyan
$cmd = "sudo dpkg -i /tmp/ipforcall_backlight.deb && rm -f /tmp/ipforcall_backlight.deb && (sudo sbreload || sudo killall -9 SpringBoard)"
& ssh -p $Port -t -o StrictHostKeyChecking=accept-new "${User}@${PhoneIP}" $cmd
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ">>> Cài đặt tweak thành công! SpringBoard đang khởi động lại." -ForegroundColor Green
