# ============================================================
# Script: Creates a Teams-managed bot (NO Azure) with the Teams CLI and runs the
#         teams.net "TeamsBot" sample locally over Socket Mode
# ============================================================

# Summary:
# - Verifies prerequisites (dotnet, git, node/npm) and installs the Teams CLI if missing
# - Logs in to the Teams CLI (Microsoft 365 account) - no Azure CLI / subscription needed
# - Runs "teams app create --teams-managed --messaging-mode socket" which, in one step:
#     * creates the Entra app registration + client secret (via Teams Developer Portal)
#     * creates the Teams app (manifest, bot ID = client ID)
#     * registers the bot in Teams Developer Portal (Teams-managed - no Azure Bot resource)
#     * enables Socket Mode, so Teams delivers activities over an outbound WebSocket
#       (no public messaging endpoint, no dev tunnel, no App Service)
# - Clones microsoft/teams.net, enables Socket Mode in samples/TeamsBot, writes credentials
#   to a launch profile and runs the bot locally
#
# Sample: https://github.com/microsoft/teams.net/tree/main/samples/TeamsBot
# Teams CLI docs: https://microsoft.github.io/teams-sdk/cli/commands/app/create/
#
# NOTE: Teams-managed bots don't support OAuth/SSO connections (those need an Azure Bot).
#       Socket Mode in teams.net is experimental.

# ============================================================
# 0) Parameters
# ============================================================
$Suffix         = "1234"
$TeamsAppName   = "TeamsBot" + $Suffix              # Teams app / bot display name (max 30 chars)

# Optional: Microsoft 365 tenant where the Teams app + Entra app are created. Leave empty to use the
# home tenant of the account you pick at 'teams login'.
$TeamsTenantId              = "5a37b959-dfdd-42f1-beda-db95e0336b04"

# 'teams login' always signs in via the /common authority (= your HOME tenant). When $true and
# $TeamsTenantId is set, a private copy of the Teams CLI (under AZ-CLI\temporary) is pinned to that
# tenant so guest accounts get tokens for it. The global install is not modified.
$PinTeamsCliToTenant = $false

# ServiceTree service ID (GUID) - required by tenants that enforce service attribution on new
# Entra app registrations (error "ServiceTreeValueMissing", e.g. the Microsoft corp tenant).
# Find yours at https://aka.ms/servicetree. Leave empty if not needed.
$ServiceManagementReference = ""

# Start the bot at the end of the script (blocks until Ctrl+C)
$RunBot = $true

# ============================================================
# 1) Prerequisites
# ============================================================
foreach ($tool in @("dotnet", "git", "npm", "node")) {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
    throw "Required tool '$tool' not found on PATH."
  }
}

$sdkMajor = (dotnet --list-sdks | ForEach-Object { [int](($_ -split '\.')[0]) } | Measure-Object -Maximum).Maximum
if ($sdkMajor -lt 10) { throw "The TeamsBot sample targets net10.0 - install the .NET 10 SDK." }

# Teams CLI requires Node.js 22.12+
if (-not (Get-Command teams -ErrorAction SilentlyContinue)) {
  Write-Host "Teams CLI not found. Installing @microsoft/teams.cli globally..."
  $npmArgs = @("install", "-g", "@microsoft/teams.cli")
  # npm 12+ blocks tarballs served from a different host than the registry (EALLOWREMOTE, common
  # with feed proxies) and blocks install scripts; keytar/msal-node-extensions need theirs for token caching.
  if ([int]((npm --version) -split '\.')[0] -ge 12) {
    $npmArgs += @("--allow-remote=all", "--allow-scripts=@azure/msal-node-extensions,keytar")
  }
  npm @npmArgs
  if ($LASTEXITCODE -ne 0) { throw "Failed to install @microsoft/teams.cli" }
}

$ORIGINAL_WD = (Get-Location).Path

# Work folder: AZ-CLI\temporary (git-ignored). Falls back to the current directory
# when the script is pasted into a console instead of being run as a file.
$ScriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $ORIGINAL_WD }
$TempRoot   = Join-Path (Split-Path $ScriptRoot -Parent) "temporary"
New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
Write-Host "Work folder: $TempRoot"

# Optional tenant-pinned private copy of the Teams CLI (shares the token cache with the global install)
$TeamsCliEntry = $null
if ($PinTeamsCliToTenant -and $TeamsTenantId) {
  $TeamsCliSource = Join-Path (npm root -g) "@microsoft\teams.cli"
  $TeamsCliCopy   = Join-Path $TempRoot "teams-cli-$TeamsTenantId"
  $srcVersion = (Get-Content (Join-Path $TeamsCliSource "package.json") -Raw | ConvertFrom-Json).version
  $dstPackage = Join-Path $TeamsCliCopy "package.json"
  $dstVersion = if (Test-Path $dstPackage) { (Get-Content $dstPackage -Raw | ConvertFrom-Json).version }
  if ($srcVersion -ne $dstVersion) {
    Write-Host "Creating Teams CLI $srcVersion copy pinned to tenant $TeamsTenantId..."
    if (Test-Path $TeamsCliCopy) { Remove-Item $TeamsCliCopy -Recurse -Force }
    Copy-Item $TeamsCliSource $TeamsCliCopy -Recurse
  }
  $authConfig = Join-Path $TeamsCliCopy "dist\auth\config.js"
  $authJs = Get-Content $authConfig -Raw
  if ($authJs -notmatch [regex]::Escape("login.microsoftonline.com/$TeamsTenantId'")) {
    $authJs = $authJs -replace "login\.microsoftonline\.com/[^']+'", "login.microsoftonline.com/$TeamsTenantId'"
    $authJs | Set-Content $authConfig -Encoding utf8 -NoNewline
  }
  if ($authJs -notmatch [regex]::Escape("login.microsoftonline.com/$TeamsTenantId'")) {
    throw "Could not pin the Teams CLI authority in $authConfig (CLI layout may have changed)."
  }
  $TeamsCliEntry = Join-Path $TeamsCliCopy "dist\index.js"
}

function Invoke-TeamsCli {
  if ($TeamsCliEntry) { node $TeamsCliEntry --disable-auto-update @args } else { teams @args }
}

Invoke-TeamsCli --version

# ============================================================
# 2) Login: Teams CLI only (no Azure CLI needed)
# ============================================================
$TeamsStatus = (Invoke-TeamsCli status --json | Out-String | ConvertFrom-Json)
$needLogin = -not $TeamsStatus.loggedIn -or ($TeamsTenantId -and $TeamsStatus.tenantId -ne $TeamsTenantId)
if ($needLogin) {
  if ($TeamsStatus.loggedIn) {
    Write-Host "Teams CLI is signed in to tenant $($TeamsStatus.tenantId) as $($TeamsStatus.username); signing out..."
    Invoke-TeamsCli logout
  }
  Write-Host "Signing in to Teams CLI (Microsoft 365 account)..."
  Invoke-TeamsCli login
  $TeamsStatus = (Invoke-TeamsCli status --json | Out-String | ConvertFrom-Json)
}
if (-not $TeamsStatus.loggedIn) { throw "Teams CLI login failed." }
if ($TeamsTenantId -and $TeamsStatus.tenantId -ne $TeamsTenantId) {
  throw "Teams CLI account $($TeamsStatus.username) is in tenant $($TeamsStatus.tenantId), expected $TeamsTenantId. Set `$PinTeamsCliToTenant = `$true for guest accounts."
}
$TenantId = $TeamsStatus.tenantId
Write-Host "Teams CLI user: $($TeamsStatus.username) (tenant $TenantId)"

# ============================================================
# 3) Create Teams app + Entra app + secret + Teams-managed bot (Socket Mode)
# ============================================================
Write-Host "Creating Teams-managed app '$TeamsAppName' (Socket Mode)..."

$teamsArgs = @(
  "app", "create",
  "--name", $TeamsAppName,
  "--teams-managed",
  "--messaging-mode", "socket",
  "--json"
)
if ($ServiceManagementReference) {
  $teamsArgs += @("--service-management-reference", $ServiceManagementReference, "--sign-in-audience", "myOrg")
}
$TeamsCreateRaw = Invoke-TeamsCli @teamsArgs | Out-String

if ($LASTEXITCODE -ne 0) {
  Write-Host $TeamsCreateRaw
  if ($TeamsCreateRaw -match 'AADSTS53003') {
    throw "Conditional Access in tenant $TenantId blocked Teams Developer Portal from acquiring a token on your behalf (AADSTS53003). This is a tenant policy - ask the tenant admin or use another tenant."
  }
  if ($TeamsCreateRaw -match 'ServiceTreeValueMissing|ServiceManagementReference') {
    throw "Tenant $TenantId requires a ServiceTree service ID on new Entra apps. Set `$ServiceManagementReference (section 0) to your ServiceTree service GUID (https://aka.ms/servicetree) and re-run."
  }
  throw "teams app create failed."
}

# Extract the JSON object (ignore any non-JSON lines such as update notices)
$jsonStart = $TeamsCreateRaw.IndexOf('{')
$jsonEnd   = $TeamsCreateRaw.LastIndexOf('}')
if ($jsonStart -lt 0 -or $jsonEnd -le $jsonStart) {
  Write-Host $TeamsCreateRaw
  throw "Could not parse JSON output from 'teams app create'."
}
$TeamsApp = $TeamsCreateRaw.Substring($jsonStart, $jsonEnd - $jsonStart + 1) | ConvertFrom-Json

$TeamsAppId  = $TeamsApp.teamsAppId
$AppId       = $TeamsApp.credentials.CLIENT_ID
$AppSecret   = $TeamsApp.credentials.CLIENT_SECRET
$InstallLink = $TeamsApp.installLink
$PortalLink  = $TeamsApp.portalLink
if ($TeamsApp.credentials.TENANT_ID) { $TenantId = $TeamsApp.credentials.TENANT_ID }

if (-not $AppId -or -not $AppSecret) { throw "teams app create did not return CLIENT_ID/CLIENT_SECRET." }

Write-Host "Teams App ID: $TeamsAppId"
Write-Host "Bot/App ID:   $AppId"
Write-Host "TenantId:     $TenantId"
Write-Host "AppSecret:    $AppSecret"
Write-Host "Bot location: $($TeamsApp.botLocation)"

if (-not $TeamsApp.socketMode) {
  Write-Host "WARN: Socket Mode was not enabled: $($TeamsApp.socketModeError)"
  Write-Host "      Retrying: teams app update $TeamsAppId --messaging-mode socket"
  Invoke-TeamsCli app update $TeamsAppId --messaging-mode socket
  if ($LASTEXITCODE -ne 0) { throw "Could not enable Socket Mode for $TeamsAppId." }
}

# ============================================================
# 4) Clone teams.net + configure the TeamsBot sample for Socket Mode
#    Repo:   https://github.com/microsoft/teams.net
#    Sample: samples/TeamsBot (references src/ projects, so the full repo is needed)
# ============================================================
$RepoUrl   = "https://github.com/microsoft/teams.net.git"
$LocalRepo = Join-Path $TempRoot "teams.net"

if (Test-Path $LocalRepo) {
  Write-Host "Repository folder exists, resetting sample files and pulling latest changes..."
  git -C $LocalRepo checkout -- samples/TeamsBot
  git -C $LocalRepo pull
} else {
  Write-Host "Cloning repository..."
  git clone $RepoUrl $LocalRepo
}
if ($LASTEXITCODE -ne 0) { throw "git clone/pull failed." }

$BotPath     = Join-Path $LocalRepo "samples\TeamsBot"
$ProjectFile = Join-Path $BotPath "TeamsBot.csproj"
$ProgramFile = Join-Path $BotPath "Program.cs"
if (-not (Test-Path $ProjectFile)) { throw "TeamsBot sample not found: $BotPath" }

# Program.cs: receive activities over Socket Mode instead of the HTTP /api/messages endpoint
$program = Get-Content $ProgramFile -Raw
$httpRegistration   = 'webAppBuilder.Services.AddTeamsBotApplication();'
$socketRegistration = 'webAppBuilder.Services.AddTeamsBotApplication(options => options.UseSocketMode());'
if ($program.Contains($httpRegistration)) {
  $program = $program.Replace($httpRegistration, $socketRegistration)
  $program | Set-Content $ProgramFile -Encoding utf8 -NoNewline
  Write-Host "Patched Program.cs: Socket Mode enabled"
} elseif (-not $program.Contains('UseSocketMode(')) {
  throw "Could not find '$httpRegistration' in $ProgramFile - the sample may have changed."
}

# TeamsBot.csproj: Socket Mode is experimental - suppress the analyzer error
$csproj = Get-Content $ProjectFile -Raw
if ($csproj -notmatch 'ExperimentalTeamsSocketMode') {
  $csproj = $csproj -replace '</TargetFramework>', "</TargetFramework>`r`n`t`t<NoWarn>`$(NoWarn);ExperimentalTeamsSocketMode</NoWarn>"
  $csproj | Set-Content $ProjectFile -Encoding utf8 -NoNewline
  Write-Host "Patched TeamsBot.csproj: ExperimentalTeamsSocketMode suppressed"
}

# Credentials go into a launch profile (Properties\launchSettings.json is git-ignored in teams.net)
$PropertiesDir = Join-Path $BotPath "Properties"
New-Item -ItemType Directory -Path $PropertiesDir -Force | Out-Null
$LaunchSettingsFile = Join-Path $PropertiesDir "launchSettings.json"
$launchSettings = [ordered]@{
  profiles = [ordered]@{
    TeamsBot = [ordered]@{
      commandName          = "Project"
      launchBrowser        = $false
      applicationUrl       = "http://localhost:3978"
      environmentVariables = [ordered]@{
        ASPNETCORE_ENVIRONMENT                         = "Development"
        AzureAd__Instance                              = "https://login.microsoftonline.com/"
        AzureAd__TenantId                              = $TenantId
        AzureAd__ClientId                              = $AppId
        AzureAd__ClientCredentials__0__SourceType      = "ClientSecret"
        AzureAd__ClientCredentials__0__ClientSecret    = $AppSecret
      }
    }
  }
}
$launchSettings | ConvertTo-Json -Depth 5 | Set-Content $LaunchSettingsFile -Encoding utf8
Write-Host "Wrote credentials to: $LaunchSettingsFile"

Write-Host "Building TeamsBot..."
dotnet build $ProjectFile --configuration Debug
if ($LASTEXITCODE -ne 0) { throw "dotnet build failed." }

Write-Host ""
Write-Host "Setup complete!"
Write-Host ""
Write-Host "Next steps:"
Write-Host "   1. Install the app in Teams: $InstallLink"
Write-Host "   2. Teams Developer Portal:   $PortalLink"
Write-Host "   3. Run the bot (if not started below):"
Write-Host "        dotnet run --project `"$ProjectFile`" --launch-profile TeamsBot"
Write-Host "      Wait for 'Socket Mode ready' in the log, then chat with the bot in Teams."
Write-Host ""
Write-Host "Bot Commands:"
Write-Host "   help, hello, markdown, extendedMarkdown, citation, feedback, /help, /about, /time"
Write-Host ""
Write-Host "NOTES:"
Write-Host "   - No Azure resources were created. The bot is Teams-managed (Teams Developer Portal)."
Write-Host "   - The bot only responds while it runs on this machine (outbound WebSocket, no endpoint)."
Write-Host "   - Rotate the client secret with: teams app auth secret create"
Write-Host ""

# ============================================================
# ===== REPLAY VARS OUTPUT (single one-liner for copy/paste) =====
# ============================================================
function Build-AssignPair {
  param(
    [Parameter(Mandatory=$true)][string]$Name,
    [Parameter()][object]$Value
  )
  $text = [string]$Value
  $escaped = $text -replace "'", "''"
  return ("`$" + $Name + "='" + $escaped + "'")
}

$pairs = @()
$pairs += Build-AssignPair 'Suffix' $Suffix
$pairs += Build-AssignPair 'TeamsAppName' $TeamsAppName
$pairs += Build-AssignPair 'TeamsAppId' $TeamsAppId
$pairs += Build-AssignPair 'AppId' $AppId
$pairs += Build-AssignPair 'TenantId' $TenantId
$pairs += Build-AssignPair 'AppSecret' $AppSecret   # Sensitive
$pairs += Build-AssignPair 'InstallLink' $InstallLink
$pairs += Build-AssignPair 'PortalLink' $PortalLink
$pairs += Build-AssignPair 'TempRoot' $TempRoot
$pairs += Build-AssignPair 'LocalRepo' $LocalRepo
$pairs += Build-AssignPair 'BotPath' $BotPath
$pairs += Build-AssignPair 'ProjectFile' $ProjectFile
$pairs += Build-AssignPair 'ORIGINAL_WD' $ORIGINAL_WD

Write-Output ($pairs -join '; ')
Write-Host ""

# ============================================================
# 5) Run the bot locally (Socket Mode)
# ============================================================
if ($RunBot) {
  Write-Host "Starting TeamsBot (Ctrl+C to stop)..."
  dotnet run --project $ProjectFile --launch-profile TeamsBot --no-build
}
