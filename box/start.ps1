# Runs INSIDE the Windows box (an MXC processcontainer; this folder is granted read-only). The
# counterpart of start.sh: wires the session's gcp-broker as an MCP server (git in both modes,
# Google Cloud in infra), then starts the agent picked by VSH_AGENT: claude (default), codex or sh
# (a PowerShell prompt). VSH_CONTINUE=1 continues the repo's last conversation.
# When varda wires its orchestration broker, its tools are exposed too via varda-mcp-bridge.py.
#
#   start.ps1 PROJECT [--batch]
param(
    [Parameter(Position = 0, Mandatory = $true)] [string]$Project,
    [Parameter(Position = 1)] [string]$Batch = ""
)
$ErrorActionPreference = "Continue"
$mode = if ($env:VSH_MODE) { $env:VSH_MODE } else { "dev" }
function Say([string]$Msg) { [Console]::Error.WriteLine("vsh: $Msg") }

$claudeHome = $env:CLAUDE_CONFIG_DIR
$codexHome = $env:CODEX_HOME
$piHome = $env:PI_CODING_AGENT_DIR
New-Item -ItemType Directory -Force $claudeHome, $codexHome, $piHome | Out-Null
# Skip claude's first-run screens; the box is the security boundary.
$claudeJson = Join-Path $claudeHome ".claude.json"
if (-not (Test-Path $claudeJson)) {
    '{"hasCompletedOnboarding":true,"bypassPermissionsModeAccepted":true,"theme":"dark"}' |
        Set-Content -NoNewline -Encoding ASCII $claudeJson
}
if ($env:CODEX_AUTH_B64) {
    [IO.File]::WriteAllBytes((Join-Path $codexHome "auth.json"), [Convert]::FromBase64String($env:CODEX_AUTH_B64))
}
Remove-Item Env:CODEX_AUTH_B64 -ErrorAction SilentlyContinue
Remove-Item (Join-Path $piHome "auth.json") -ErrorAction SilentlyContinue
if ($env:PI_AUTH_B64) {
    [IO.File]::WriteAllBytes((Join-Path $piHome "auth.json"), [Convert]::FromBase64String($env:PI_AUTH_B64))
}
Remove-Item Env:PI_AUTH_B64 -ErrorAction SilentlyContinue
$cfg = Join-Path $codexHome "config.toml"
if (-not (Test-Path $cfg)) { New-Item -ItemType File $cfg | Out-Null }
$text = [IO.File]::ReadAllText($cfg)
$trust = "[projects.'$Project']"
if (-not $text.Contains($trust)) { $text += "`n$trust`ntrust_level = `"trusted`"`n" }

# What the agent should know about this box (user-level instructions for claude and codex).
if ($mode -eq "infra") {
    $where = "the infra box: no internet but the model APIs. Google Cloud only through the gcp MCP tools (no gcloud, bq or terraform credentials here)."
} elseif ($mode -eq "office") {
    $where = "the office box: organisational work (meeting notes, the knowledge base). No internet but the model APIs. Google Drive only through the gcp MCP tools gdrive_pick, gdrive_list and gdrive_export, which reach just the files the human picks; no gdrive CLI or token here."
} else {
    $where = "the dev box: PyPI and GitHub (fetch) are reachable; no cloud access. For Google Cloud work the human moves this task to the infra box."
}
$instructions = @"
# vsh box

You run in $where
The box is a Windows processcontainer: the shell is PowerShell (no bash), and only the project,
the agent homes and the toolchain are visible.

git: the box holds no git credentials. Use the gcp MCP tools git_fetch, git_pull and git_push
instead of ``git fetch``, ``git pull`` and ``git push``; commit, branch, merge and rebase locally.
git_push publishes one branch and never main/master/release/* (unless the gcp MCP server's
instructions say this session may): otherwise work on a feature branch and ask the human to open the PR.
"@
# The profile's extra mounts (knowledge bases, vaults...): tell the agent they exist.
if ($env:VSH_MOUNTS) {
    $instructions += "`nAlso mounted (shared with the host, read them for context): $($env:VSH_MOUNTS -replace ';', ' ')`n"
}
$instructions += "`nNo password manager here: fnox and pass-cli have no session in this box. A command that`nwants fnox exec runs on the host (ask the human); an API key the box needs is declared as a`nproject secret on the host (below, when the project has some).`n"
# The npm registry tokens of this session (`npm = true` secrets): a reference to the placeholder in
# the user's npmrc, never a value; the block is rewritten every session (a stale `${NAME}` line
# would make every npm command fail once NAME is no longer set).
$npmrc = if ($env:NPM_CONFIG_USERCONFIG) { $env:NPM_CONFIG_USERCONFIG } else { Join-Path $HOME ".npmrc" }
$npmBegin = "# >>> vsh: npm registry tokens (rewritten every session) >>>"
$npmEnd = "# <<< vsh <<<"
if (Test-Path $npmrc) {
    $kept = @(); $block = $null
    foreach ($l in (Get-Content $npmrc)) {
        if ($null -eq $block -and $l -eq $npmBegin) { $block = @($l); continue }
        if ($null -ne $block -and $l -eq $npmEnd) { $block = $null; continue }
        if ($null -ne $block) { $block += $l } else { $kept += $l }
    }
    # A begin marker without its end is not our block: keep those lines.
    if ($null -ne $block) { $kept += $block }
    Set-Content -Encoding UTF8 $npmrc $kept
}
# The project's secrets (VSH_SECRETS="NAME:reverse NAME:mitm NAME:mitm:npm=host1,host2"): varda's
# injector adds the values on the host; the box only gets where to send requests, or a placeholder.
if ($env:VSH_SECRETS) {
    $instructions += "`nProject secrets: their values never enter this box; varda adds them on the host, per request,`nfor their declared hosts only. Never ask for, print or hard-code a value.`n"
    $npmLines = @()
    foreach ($s in ($env:VSH_SECRETS -split ' ' | Where-Object { $_ })) {
        $name, $kind, $extra = $s -split ':', 3
        if ($kind -eq "mitm") {
            $line = "`$env:$name holds a placeholder: use it as the token with the usual client (HTTPS_PROXY does the rest)."
        } else {
            $line = "send plain HTTP requests to `$env:${name}_BASE_URL (it stands for the API's base URL; no key needed)."
        }
        if ($kind -eq "mitm" -and $extra -like "npm=*") {
            $npmHosts = ($extra.Substring(4) -split ',' | Where-Object { $_ })
            foreach ($h in $npmHosts) { $npmLines += "//$h/:_authToken=`${$name}" }
            $line += " npm already sends it to $($npmHosts -join ', ') (user npmrc)."
        }
        $instructions += "- ${name}: $line`n"
    }
    if ($npmLines) {
        Add-Content -Encoding UTF8 $npmrc (@($npmBegin) + $npmLines + @($npmEnd))
        Say "npm registry tokens (placeholders) in $npmrc"
    }
    Say "project secrets (injected by varda): $($env:VSH_SECRETS)"
}
Remove-Item Env:VSH_SECRETS -ErrorAction SilentlyContinue
Set-Content -Encoding UTF8 (Join-Path $claudeHome "CLAUDE.md") $instructions
Set-Content -Encoding UTF8 (Join-Path $codexHome "AGENTS.md") $instructions
Set-Content -Encoding UTF8 (Join-Path $piHome "AGENTS.md") $instructions
$vardaBridge = Join-Path $PSScriptRoot "varda-mcp-bridge.py"
$vardaMcp = [bool]($env:VARDA_MCP_SOCKET -or $env:VARDA_MCP_PORT -or $env:VARDA_MCP_ADDR)

# The home persists: drop the last session's broker registration, then add this one's.
claude mcp remove --scope user gcp *> $null
claude mcp remove --scope user varda *> $null
$text = [regex]::Replace($text, '(?ms)^\[mcp_servers\.gcp\]\r?\n.*?^bearer_token_env_var[^\n]*\n?', '')
$text = [regex]::Replace($text, '(?ms)^\[mcp_servers\.varda\]\r?\n.*?^args = [^\n]*\n?', '')
if ($env:GCP_BROKER_URL -and $env:GCP_BROKER_TOKEN) {
    claude mcp add --scope user --transport http gcp $env:GCP_BROKER_URL --header "Authorization: Bearer $($env:GCP_BROKER_TOKEN)" *> $null
    if ($LASTEXITCODE -ne 0) { Say "could not register the gcp broker with claude" }
    $text += "`n[mcp_servers.gcp]`nurl = `"$($env:GCP_BROKER_URL)`"`nbearer_token_env_var = `"GCP_BROKER_TOKEN`"`n"
    if ($mode -eq "infra") { Say "infra box; cloud and git through the broker ($($env:GCP_BROKER_URL))" }
    elseif ($mode -eq "office") { Say "office box; picked Google Drive files and git through the broker ($($env:GCP_BROKER_URL))" }
    else { Say "dev box; git fetch/pull/push through the broker ($($env:GCP_BROKER_URL))" }
} else {
    Say "$mode box without a broker (no git push, no cloud): start sessions with the vsh command"
}
if ($vardaMcp) {
    claude mcp add --scope user varda -- python3 $vardaBridge *> $null
    if ($LASTEXITCODE -ne 0) { Say "could not register varda's MCP tools with claude" }
    $text += "`n[mcp_servers.varda]`ncommand = `"python3`"`nargs = [`"$vardaBridge`"]`n"
    Say "varda task/orchestration MCP tools available as mcp server 'varda'"
}
[IO.File]::WriteAllText($cfg, $text)
$mcpServers = @{}
if ($env:GCP_BROKER_URL -and $env:GCP_BROKER_TOKEN) {
    $mcpServers["gcp"] = @{ url = $env:GCP_BROKER_URL; headers = @{ Authorization = "Bearer `${GCP_BROKER_TOKEN}" };
                            description = "Host-side git, GitHub and cloud tools" }
}
if ($vardaMcp) {
    $vardaEnv = @{}
    foreach ($k in "VARDA_MCP_SOCKET", "VARDA_MCP_ADDR", "VARDA_MCP_PORT", "VARDA_MCP_HOST") {
        if (Get-Item -Path "Env:$k" -ErrorAction SilentlyContinue) { $vardaEnv[$k] = (Get-Item -Path "Env:$k").Value }
    }
    $mcpServers["varda"] = @{ command = "python3"; args = @($vardaBridge); env = $vardaEnv;
                              description = "Varda task board and orchestration tools" }
}
@{ mcpServers = $mcpServers } | ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 (Join-Path $piHome "mcp.json")

# MITM secrets: varda stages a per-task CA and points the OpenSSL variables at a bundle and
# NODE_EXTRA_CA_CERTS at the CA. schannel clients (git's default backend, .NET, PowerShell) read the
# Windows store only, so the CA goes into this user's Root store, and the CAs of earlier tasks (their
# keys died with them; varda names them O="varda (per-task, ephemeral)") leave it. Windows may ask to
# confirm a change to Root: certutil runs bounded, so a dialog nobody can answer does not hold the session.
function Invoke-Certutil([string]$Arguments) {
    # certutil's exit code; $null when it did not finish in 20 s (killed), -1 when it could not start.
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo "certutil.exe", $Arguments
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [Diagnostics.Process]::Start($psi)
        if (-not $proc.WaitForExit(20000)) { $proc.Kill(); return $null }
        return $proc.ExitCode
    } catch {
        Say "certutil could not run ($($_.Exception.Message))"
        return -1
    }
}
$ca = $env:NODE_EXTRA_CA_CERTS
$current = $null
if ($ca -and $ca.EndsWith("varda-task-ca.pem") -and (Test-Path -LiteralPath $ca)) {
    try { $current = (New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $ca).Thumbprint }
    catch { Say "varda's task CA: cannot read $ca ($($_.Exception.Message))" }
}
$stale = @()
try {
    $store = New-Object Security.Cryptography.X509Certificates.X509Store "Root", "CurrentUser"
    $store.Open("ReadOnly")
    $stale = @($store.Certificates | Where-Object { $_.Subject -match 'O="?varda \(per-task, ephemeral\)' -and $_.Thumbprint -ne $current } |
        ForEach-Object { $_.Thumbprint })
    $store.Close()
} catch {
    Say "cannot read this user's Root store ($($_.Exception.Message))"
}
$removed = 0
foreach ($thumb in $stale) {
    $code = Invoke-Certutil "-user -delstore Root $thumb"
    if ($code -eq 0) { $removed++ }
    else { Say "an earlier task's varda CA ($thumb) stays in the Root store (certutil: $(if ($null -eq $code) { 'no answer' } else { $code }))" }
}
if ($removed -gt 0) { Say "removed $removed earlier task CA(s) from this user's Root store" }
if ($current) {
    $code = Invoke-Certutil "-user -f -addstore Root `"$ca`""
    if ($code -eq -1) {
        Say "varda's task CA: not added; schannel clients will not trust the injector"
    } elseif ($null -eq $code) {
        Say "varda's task CA: certutil did not finish in 20s (a confirmation dialog?); schannel clients will not trust the injector"
    } elseif ($code -eq 0) {
        Say "varda's task CA trusted in this user's Root store (MITM secrets)"
    } else {
        Say "varda's task CA: certutil failed ($code); schannel clients will not trust the injector"
    }
}

# The project's [env], resolved on the host for this session only (secrets belong in [secrets]).
if ($env:VSH_ENV_B64) {
    $vars = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:VSH_ENV_B64)) | ConvertFrom-Json
    foreach ($p in $vars.PSObject.Properties) { Set-Item -Path "Env:$($p.Name)" -Value $p.Value }
    Say "project env: $(@($vars.PSObject.Properties.Name) -join ' ')"
}
Remove-Item Env:VSH_ENV_B64 -ErrorAction SilentlyContinue

Set-Location $Project
$agent = if ($env:VSH_AGENT) { $env:VSH_AGENT } else { "claude" }
if ($Batch -eq "--batch") {  # varda non-interactive run: the prompt arrives on stdin
    $prompt = [Console]::In.ReadToEnd()
    if ($agent -eq "codex") { $prompt | codex exec --cd $Project --sandbox danger-full-access --skip-git-repo-check - }
    elseif ($agent -eq "pi") { $prompt | pi -p }
    else { $prompt | claude -p --permission-mode bypassPermissions }
    exit $LASTEXITCODE
}
$prompt = ""
if ($env:VARDA_PROMPT_FILE -and (Test-Path $env:VARDA_PROMPT_FILE)) { $prompt = Get-Content -Raw $env:VARDA_PROMPT_FILE }
# The session ends with the agent: quitting claude/codex/pi closes the box (--agent sh for a shell).
if ($agent -eq "sh") { & powershell.exe -NoLogo -NoProfile; exit $LASTEXITCODE }
if ($env:VSH_CONTINUE) {
    # Continue only when there is a conversation to continue; otherwise start the task afresh.
    $slug = $Project -replace '[^a-zA-Z0-9]', '-'
    if ($agent -eq "codex") {
        if (Get-ChildItem -Force (Join-Path $codexHome "sessions") -ErrorAction SilentlyContinue) {
            Say "continuing the last codex conversation"
            codex resume --last --dangerously-bypass-approvals-and-sandbox -C $Project
            exit $LASTEXITCODE
        }
    } elseif ($agent -eq "pi") {
        if (Get-ChildItem -Force (Join-Path $piHome "sessions") -ErrorAction SilentlyContinue) {
            Say "continuing the last pi conversation"
            pi --continue
            exit $LASTEXITCODE
        }
    } elseif (Get-ChildItem (Join-Path $claudeHome "projects\$slug\*.jsonl") -ErrorAction SilentlyContinue) {
        Say "continuing the last conversation in $Project"
        claude --continue --permission-mode bypassPermissions
        exit $LASTEXITCODE
    }
    Say "no earlier conversation for $Project here: starting the task afresh"
}
$promptArgs = @(); if ($prompt) { $promptArgs = @($prompt) }
if ($agent -eq "codex") { codex --no-daemon --dangerously-bypass-approvals-and-sandbox -C $Project @promptArgs }
elseif ($agent -eq "pi") { pi @promptArgs }
else { claude @promptArgs --permission-mode bypassPermissions }
exit $LASTEXITCODE
