param(
    [string]$VpsHost = "",
    [string]$VpsUser = "",
    [string]$Domain = "",
    [string]$TurnDomain = "",
    [string]$HostDeviceKey = ""
)

$ErrorActionPreference = "Stop"
$serverDir = Split-Path $PSScriptRoot -Parent
$rootDir = Split-Path $serverDir -Parent
$sfuDir = Join-Path $rootDir "sfu"
$binDir = Join-Path $serverDir "bin"
$sfuBinPath = Join-Path $binDir "ipforcall-sfu"
$deployEnvPath = Join-Path $PSScriptRoot ".deploy.env"
$fileEnv = @{}

if (Test-Path $deployEnvPath) {
    Get-Content $deployEnvPath | ForEach-Object {
        $line = $_.Trim()
        if ($line -and -not $line.StartsWith("#") -and $line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $val = $matches[2].Trim()
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
            $fileEnv[$matches[1]] = $val
        }
    }
}

function Resolve-DeploySetting([string]$cliVal, [string]$envName, [string]$fallback = "") {
    if (-not [string]::IsNullOrWhiteSpace($cliVal)) { return $cliVal.Trim() }
    $procVal = [Environment]::GetEnvironmentVariable($envName)
    if (-not [string]::IsNullOrWhiteSpace($procVal)) { return $procVal.Trim() }
    if ($fileEnv.ContainsKey($envName) -and -not [string]::IsNullOrWhiteSpace($fileEnv[$envName])) {
        return $fileEnv[$envName].Trim()
    }
    return $fallback
}

$VpsHost = Resolve-DeploySetting $VpsHost "IPFORCALL_VPS_HOST"
$VpsUser = Resolve-DeploySetting $VpsUser "IPFORCALL_VPS_USER" "root"
$Domain = Resolve-DeploySetting $Domain "IPFORCALL_DOMAIN"
$TurnDomain = Resolve-DeploySetting $TurnDomain "IPFORCALL_TURN_DOMAIN"
$HostDeviceKey = Resolve-DeploySetting $HostDeviceKey "IPFORCALL_HOST_DEVICE_KEY"

if (-not $VpsHost -or -not $Domain -or -not $TurnDomain) {
    Write-Error "Missing deploy target config. Copy server\deploy\.deploy.env.example to server\deploy\.deploy.env and fill IPFORCALL_VPS_HOST, IPFORCALL_DOMAIN, IPFORCALL_TURN_DOMAIN (or pass CLI parameters)."
    exit 1
}

if (Get-Command go -ErrorAction SilentlyContinue) {
    Write-Host ">>> [0/4] Cross-compiling ipforcall-sfu (linux/amd64)..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    $prevGoos = $env:GOOS
    $prevGoarch = $env:GOARCH
    $prevCgo = $env:CGO_ENABLED
    try {
        $env:GOOS = "linux"
        $env:GOARCH = "amd64"
        $env:CGO_ENABLED = "0"
        Push-Location $sfuDir
        & go build -ldflags="-s -w" -o $sfuBinPath .
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } finally {
        Pop-Location
        $env:GOOS = $prevGoos
        $env:GOARCH = $prevGoarch
        $env:CGO_ENABLED = $prevCgo
    }
} elseif (-not (Test-Path $sfuBinPath)) {
    Write-Error "Go toolchain not found and $sfuBinPath does not exist."
    exit 1
}

$sshArgs = @("-o", "StrictHostKeyChecking=accept-new")
$deployKey = Join-Path $env:USERPROFILE ".hcore_keys\websp_deploy_ed25519"
if (Test-Path $deployKey) {
    $sshArgs += @("-i", $deployKey, "-o", "BatchMode=yes")
}

Write-Host ">>> [1/4] Preparing /var/www/ipforcall on ${VpsUser}@${VpsHost}..." -ForegroundColor Cyan
& ssh @sshArgs "${VpsUser}@${VpsHost}" "mkdir -p /var/www/ipforcall/public /var/www/ipforcall/deploy /var/www/ipforcall/data"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ">>> [2/4] Uploading IPForCall server, SFU binary & web client files (WebSP untouched)..." -ForegroundColor Cyan
& scp @sshArgs `
    "$serverDir\package.json" `
    "$serverDir\.env.example" `
    "$serverDir\env.js" `
    "$serverDir\configStore.js" `
    "$serverDir\sfuClient.js" `
    "$serverDir\signaling.js" `
    "$serverDir\server.js" `
    "$serverDir\ecosystem.config.js" `
    "${VpsUser}@${VpsHost}:/var/www/ipforcall/"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

& scp @sshArgs "$sfuBinPath" "${VpsUser}@${VpsHost}:/var/www/ipforcall/ipforcall-sfu.new"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

& scp -r @sshArgs "$serverDir\public" "$serverDir\deploy" "${VpsUser}@${VpsHost}:/var/www/ipforcall/"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ">>> [3/4] Configuring .env, SFU, Caddy + coturn and starting PM2..." -ForegroundColor Cyan
$remoteScript = @"
set -e
cd /var/www/ipforcall
mv -f ipforcall-sfu.new ipforcall-sfu
chmod +x ipforcall-sfu
tr -d '\r' < deploy/setup_caddy_coturn.sh > /tmp/ipforcall_setup.sh
chmod +x /tmp/ipforcall_setup.sh
/tmp/ipforcall_setup.sh "$Domain" "$TurnDomain" "$VpsHost" "$HostDeviceKey"
rm -f /tmp/ipforcall_setup.sh

set -a
[ -f /var/www/ipforcall/.env ] && . /var/www/ipforcall/.env
set +a

if id -u websp >/dev/null 2>&1; then
  chown -R websp:websp /var/www/ipforcall
  chmod 600 /var/www/ipforcall/.env
  su - websp -c "cd /var/www/ipforcall && set -a && . ./.env && set +a && pm2 startOrRestart ecosystem.config.js --update-env && pm2 save"
  su - websp -c "pm2 status"
else
  pm2 startOrRestart ecosystem.config.js --update-env
  pm2 save
  pm2 status
fi
"@
$remoteScript = $remoteScript -replace "`r`n", "`n"
$remoteScript | & ssh @sshArgs "${VpsUser}@${VpsHost}" "tr -d '\r' | bash -s"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ">>> [4/4] Verifying SFU (:8789), IPForCall (:8788), and WebSP (:8787)..." -ForegroundColor Cyan
& ssh @sshArgs "${VpsUser}@${VpsHost}" "curl -s http://127.0.0.1:8789/healthz && echo '' && curl -s http://127.0.0.1:8788/healthz && echo '' && curl -s -o /dev/null -w 'WebSP HTTP: %{http_code}\n' http://127.0.0.1:8787/healthz"
Write-Host ">>> DEPLOYMENT COMPLETED!" -ForegroundColor Green
