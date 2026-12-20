# Install vsh (or a fork: the name comes from profile.env) on Windows, in one command:
#
#   powershell -ExecutionPolicy Bypass -File .\install.ps1 [you@company.com] [-Tenant NAME] [-Projects a,b]
#
# Rerunnable; each step only redoes what changed. No admin rights. What it does:
#   1. the pinned toolchain (windows\toolchain.toml): claude, codex, MinGit, uv and Python for the
#      boxes; gcloud, git and gh for the host when you have none; pass-cli (optional);
#   2. varda and gcp-broker (uv tools);
#   3. a copy of bin\, box\, varda\, windows\, projects\, profile.env, fnox.toml and secrets.toml in %LOCALAPPDATA%\<NAME>
#      (what runs on the host never runs from a checkout a box can write) and the <NAME> command
#      (plus the profile's ALIASES) in %LOCALAPPDATA%\<NAME>\cmd, put on your PATH;
#   4. the fork's tenants\*.yaml, the varda block in %USERPROFILE%\.varda\config.toml;
#   5. the secrets the boxes need (Claude token, the profile's SECRETS), asked once, DPAPI-encrypted;
#   6. with an email: `<NAME> setup EMAIL` (gcloud login in its own config, the tenant).
#
# Boxes are MXC processcontainers: Windows 11 24H2/25H2, build 26100.9711 / 26200.9711 or later.
param(
    [Parameter(Position = 0)] [string]$Email = "",
    [string]$Tenant = "",
    [string]$Projects = "",
    [switch]$NoSecrets
)
$ErrorActionPreference = "Stop"

$Repo = Split-Path -Parent $MyInvocation.MyCommand.Path
$Profile_ = @{}
foreach ($line in Get-Content "$Repo\profile.env") {
    if ($line -match '^\s*([A-Z_]+)=(.*)$') { $Profile_[$Matches[1]] = $Matches[2].Trim() }
}
$Name = $Profile_["NAME"]
if (-not $Name) { throw "profile.env has no NAME" }
if (-not $env:VARDA_HOME) { $env:VARDA_HOME = "$env:USERPROFILE\.varda" }
if (-not [Environment]::GetEnvironmentVariable("VARDA_HOME", "User")) {
    [Environment]::SetEnvironmentVariable("VARDA_HOME", $env:VARDA_HOME, "User")
}
$Share = "$env:LOCALAPPDATA\$Name"
$CmdDir = "$Share\cmd"
$Manifest = "$Repo\windows\toolchain.toml"
$VardaVersion = "0.7.0"  # nillebco-varda on PyPI (a win_amd64 wheel carrying varda.exe)

# 0. MXC needs the October 2026 update (microsoft/mxc#1464): warn, the install itself still works.
$os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
if ([int]$os.CurrentBuild -lt 26100 -or (@('26100', '26200') -contains $os.CurrentBuild -and [int]$os.UBR -lt 9711)) {
    Write-Warning "Windows build $($os.CurrentBuild).$($os.UBR): boxes need 26100.9711 / 26200.9711 or later (Windows Update)."
}

# 1. uv, pinned (url + sha256) in the manifest: the one thing fetched by hand.
function Get-BootstrapUv {
    $text = Get-Content -Raw $Manifest
    $block = [regex]::Match($text, '(?s)\[\[toolchain\.tools\]\]\s*name = "uv"(.*?)(?=\[\[toolchain\.tools\]\]|\z)').Groups[1].Value
    $version = [regex]::Match($block, 'version = "([^"]+)"').Groups[1].Value
    $url = [regex]::Match($block, 'url = "([^"]+)"').Groups[1].Value
    $sha = [regex]::Match($block, 'sha256 = "([0-9a-f]{64})"').Groups[1].Value
    if (-not ($version -and $url -and $sha)) { throw "no pinned uv in $Manifest" }
    $dir = "$env:VARDA_HOME\toolchains\bootstrap\uv-$version"
    if (Test-Path "$dir\uv.exe") { return "$dir\uv.exe" }
    New-Item -ItemType Directory -Force $dir | Out-Null
    $zip = "$dir.zip"
    Write-Host "Bootstrapping uv $version"
    & curl.exe -fsSL --retry 3 -o $zip $url
    if ($LASTEXITCODE -ne 0) { throw "curl.exe failed to download $url" }
    $actual = (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower()
    if ($actual -ne $sha) { Remove-Item $zip; throw "uv sha256 mismatch: expected $sha, got $actual" }
    Expand-Archive -Force $zip $dir
    Remove-Item $zip
    return "$dir\uv.exe"
}
$Uv = Get-BootstrapUv
$UvDir = Split-Path -Parent $Uv
$env:UV_SYSTEM_CERTS = "1"  # TLS-inspecting proxies: trust the Windows certificate store

function Invoke-Toolchain([string[]]$ToolchainArgs) {
    & $Uv run --quiet --python 3.13 "$Repo\windows\toolchain.py" @ToolchainArgs
    if ($LASTEXITCODE -ne 0) { throw "toolchain.py $($ToolchainArgs -join ' ') failed" }
}
Invoke-Toolchain @("install", "--optional")
$HostDirs = @(Invoke-Toolchain @("paths"))
$UvToolBin = (& $Uv tool dir --bin).Trim()
# Your own tools first; the toolchain fills the gaps.
$env:PATH = (@($env:PATH) + $HostDirs + @($UvToolBin, $UvDir)) -join ";"

# 2. varda and gcp-broker. GCP_BROKER_SRC installs gcp-broker from elsewhere (a checkout).
$have = ""
if (Get-Command varda -ErrorAction SilentlyContinue) { $have = (& varda --version) -join "" }
if ($have -notmatch [regex]::Escape($VardaVersion)) {
    & $Uv tool install --quiet --force "nillebco-varda==$VardaVersion"
    if ($LASTEXITCODE -ne 0) { throw "could not install varda $VardaVersion" }
}
$BrokerSrc = if ($env:GCP_BROKER_SRC) { $env:GCP_BROKER_SRC } else { "git+https://github.com/nillebco/gcp-broker" }
& $Uv tool install --quiet --force $BrokerSrc
if ($LASTEXITCODE -ne 0) { throw "could not install gcp-broker from $BrokerSrc" }
# varda keeps its home (tasks, state) in git.
if (-not (Test-Path "$env:VARDA_HOME\.git")) {
    New-Item -ItemType Directory -Force $env:VARDA_HOME | Out-Null
    git -C $env:VARDA_HOME init -q
    git -C $env:VARDA_HOME -c user.name=varda -c user.email=varda@localhost commit -q --allow-empty -m init
}

# 3. The installed copy, replaced whole (secrets and state live elsewhere), and the commands.
Write-Host "$Name -> $Share"
$New = "$Share.new"
if (Test-Path $New) { Remove-Item -Recurse -Force $New }
New-Item -ItemType Directory -Force $New | Out-Null
foreach ($item in "bin", "box", "varda", "windows", "projects", "profile.env", "fnox.toml", "secrets.toml") {
    if (Test-Path "$Repo\$item") { Copy-Item -Recurse -Force "$Repo\$item" $New }
}
Get-ChildItem -Recurse -Directory -Filter __pycache__ $New | Remove-Item -Recurse -Force
if (Test-Path $Share) { Remove-Item -Recurse -Force $Share }
Move-Item $New $Share
New-Item -ItemType Directory -Force $CmdDir | Out-Null
$PathLine = (@($HostDirs) + @($UvToolBin, $UvDir)) -join ";"
function Write-Wrapper([string]$Command, [string]$Sub) {
    @(
        "@echo off",
        "rem installed by $Name install.ps1 ($Repo); edit there and rerun it.",
        "setlocal",
        "set ""PATH=%PATH%;$PathLine""",
        """$Uv"" run --quiet --no-project --python 3.13 python ""$Share\bin\vsh"" $Sub%*",
        "exit /b %ERRORLEVEL%"
    ) | Set-Content -Encoding ASCII "$CmdDir\$Command.cmd"
    Write-Host "  $CmdDir\$Command.cmd$(if ($Sub) { " (= $Name $($Sub.Trim()))" })"
}
Write-Wrapper $Name ""
foreach ($alias in ($Profile_["ALIASES"] -split '\s+' | Where-Object { $_ })) {
    $a, $sub = $alias -split '=', 2
    Write-Wrapper $a "$sub "
}
$UserPath = [Environment]::GetEnvironmentVariable("PATH", "User")
if (-not (@($UserPath -split ';') -contains $CmdDir)) {
    [Environment]::SetEnvironmentVariable("PATH", ((@($CmdDir) + @($UserPath -split ';' | Where-Object { $_ })) -join ';'), "User")
    Write-Host "$CmdDir added to your PATH (new windows)"
}
$env:PATH = "$CmdDir;$env:PATH"
$Vsh = "$CmdDir\$Name.cmd"

# 4. Tenants and the varda block.
if (Test-Path "$Repo\tenants") {
    $Tenants = "$env:USERPROFILE\.config\gcp-broker\tenants"
    New-Item -ItemType Directory -Force $Tenants | Out-Null
    Copy-Item -Force "$Repo\tenants\*.yaml" $Tenants
    Write-Host "tenants -> $Tenants"
}
& $Vsh render
if ($LASTEXITCODE -ne 0) { throw "$Name render failed" }

# 5. Secrets for the boxes, asked once (Enter skips one; later: <NAME> secret set NAME).
if (-not $NoSecrets -and [Environment]::UserInteractive) {
    $Root = (Invoke-Toolchain @("root")).Trim()
    foreach ($line in @(& $Vsh secret list)) {
        if ($line -notmatch '^--\s+(\S+)') { continue }
        $secret = $Matches[1]
        if ($secret -eq "CLAUDE_CODE_OAUTH_TOKEN") {
            Write-Host "Claude token for the boxes: run this in another window, then paste what it prints."
            Write-Host "  & ""$Root\bin\claude.exe"" setup-token"
        }
        $ErrorActionPreference = "Continue"
        & $Vsh secret set $secret
        $ErrorActionPreference = "Stop"
    }
}

# 6. The Google identity, when given.
if ($Email) {
    $setup = @("setup", $Email)
    if ($Tenant) { $setup += @("--tenant", $Tenant) }
    if ($Projects) { $setup += @("--projects", $Projects) }
    & $Vsh @setup
    if ($LASTEXITCODE -ne 0) { throw "$Name setup $Email failed" }
}

$ErrorActionPreference = "Continue"
& $Vsh doctor
& varda doctor
Write-Host ""
Write-Host "Done. In a new window: cd <a repo>; $Name ""<task>""   ($Name dev / $Name infra / $Name office, -a claude|codex|pi|sh)"
if (-not $Email -and -not (Test-Path "$Repo\tenants")) { Write-Host "For Google Cloud (infra box): $Name setup you@company.com" }
Write-Host "Rerun .\install.ps1 after pulling this repo."
