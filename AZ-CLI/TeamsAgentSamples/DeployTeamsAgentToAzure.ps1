# ============================================================
# Script: Creates a user-assigned managed identity + Azure Bot (Bot Channel Registration,
#         UserAssignedMSI) + Microsoft Teams channel with the Azure CLI, deploys the .NET
#         Agents SDK "bot-cards" Teams sample to Azure App Service (Windows) and builds a
#         Teams app package to upload in Teams
# ============================================================

# Summary:
# - Logs in and sets the subscription
# - Creates Resource Group, Windows App Service plan and Web App (.NET 10, WebSockets, Always On)
# - Creates a user-assigned managed identity and assigns it to the Web App
#   (no Entra app registration, no client secret, no Microsoft Graph calls - only Azure Resource Manager)
# - Creates Azure Bot (UserAssignedMSI) and enables the Microsoft Teams channel
# - Sets App Service settings for the Agents SDK (Connections AuthType=UserManagedIdentity / TokenValidation)
# - Clones the bot-cards sample, publishes and ZIP-deploys it to the Web App
# - Generates a Teams app package (manifest.json + icons) for sideloading / publishing in Teams
#
# Sample: https://github.com/microsoft/Agents/tree/main/samples/dotnet/teams/bot-cards
#
# Required parameters: SubscriptionId, RG, Location, Suffix
# Optional: TenantId (validated against the subscription's tenant)

# ============================================================
# 0) Fixed parameters. Edit ONLY subscription and suffix for uniqueness.
# ============================================================
$SubscriptionId = "d56dfcd4-be40-4b01-b555-e349bf60dc27"
$TenantId       = "1eb008e1-0504-428c-9444-5f9cc4fdce8b"   # Tenant of the subscription (identity + bot live here)

$RG             = "TeamsBotResourceGroup"
$Location       = "southindia"                     # Region for RG, App Service and the managed identity
$BotLocation    = "global"                         # Azure Bot only supports global/westeurope/westus/centralindia
$Suffix         = "2345"

$PlanName       = "botcards-win-plan" + $Suffix
$WebAppName     = "botcardsagent" + $Suffix         # MUST be globally unique; change if taken
$DotNetRuntime  = "dotnet:10"                       # Windows runtime stack; bot-cards targets net10.0
$DotNetFrameworkVersion = "v10.0"                   # Windows netFrameworkVersion for .NET 10

$BotName        = "botcards-bot" + $Suffix
$IdentityName   = "botcards-id" + $Suffix           # User-assigned managed identity = the bot's identity
$TeamsAppName   = "BotCards" + $Suffix              # Teams app display name (max 30 chars)

# ============================================================
# 1) Prerequisites + login + set subscription
# ============================================================
foreach ($tool in @("az", "dotnet", "git")) {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
    throw "Required tool '$tool' not found on PATH."
  }
}

# Use the Windows broker (WAM) like the other scripts - it carries the device identity that
# Conditional Access policies may require. Clear a leftover override from earlier versions of this script.
Remove-Item Env:AZURE_CORE_ENABLE_BROKER_ON_WINDOWS -ErrorAction SilentlyContinue

az login
az account set --subscription $SubscriptionId
if ($LASTEXITCODE -ne 0) { throw "Subscription $SubscriptionId is not accessible with the signed-in Azure CLI account." }

$SubTenantId = (az account show | ConvertFrom-Json).tenantId
if ($TenantId -and $SubTenantId -ne $TenantId) {
  throw "Subscription $SubscriptionId belongs to tenant $SubTenantId, not `$TenantId ($TenantId)."
}
$TenantId = $SubTenantId
Write-Host "Subscription: $SubscriptionId (tenant $TenantId)"

$ORIGINAL_WD = (Get-Location).Path

# Work folder: AZ-CLI\temporary (git-ignored). Falls back to the current directory
# when the script is pasted into a console instead of being run as a file.
$ScriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $ORIGINAL_WD }
$TempRoot   = Join-Path (Split-Path $ScriptRoot -Parent) "temporary"
New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
Write-Host "Work folder: $TempRoot"

# ============================================================
# 2) Create RG
# ============================================================
az group create --name $RG --location $Location | Out-Null

# ============================================================
# 3) Create Windows App Service Plan + WebApp (.NET 10)
# ============================================================
# Windows plan: az CLI now defaults to Linux, so --is-linux false is required. "reserved = true" means Linux.
$ExistingPlanIsLinux = az appservice plan show --resource-group $RG --name $PlanName --query reserved -o tsv 2>$null
if ($ExistingPlanIsLinux -eq "true") {
  throw "App Service plan '$PlanName' already exists as LINUX. Delete it or change `$Suffix/`$PlanName - this script deploys to Windows."
}

az appservice plan create `
  --resource-group $RG `
  --name $PlanName `
  --location $Location `
  --sku S1 `
  --is-linux false | Out-Null
if ($LASTEXITCODE -ne 0) { throw "az appservice plan create failed." }

if ((az appservice plan show --resource-group $RG --name $PlanName --query reserved -o tsv) -eq "true") {
  throw "App Service plan '$PlanName' is Linux; expected Windows."
}

$ExistingSiteKind = az webapp show --resource-group $RG --name $WebAppName --query kind -o tsv 2>$null
if ($ExistingSiteKind -match "linux") {
  throw "Web App '$WebAppName' already exists as LINUX ($ExistingSiteKind). Delete it or change `$Suffix/`$WebAppName - this script deploys to Windows."
}

# Web App names are globally unique - fail early if the name is owned by someone else
if (-not $ExistingSiteKind) {
  $NameCheck = az webapp list --query "[?name=='$WebAppName'] | length(@)" -o tsv 2>$null
  $DnsTaken  = $null -ne (Resolve-DnsName "$WebAppName.azurewebsites.net" -ErrorAction SilentlyContinue)
  if ($NameCheck -eq "0" -and $DnsTaken) {
    throw "Web App name '$WebAppName' is already taken globally (outside this subscription). Change `$Suffix and re-run."
  }
}

az webapp create `
  --resource-group $RG `
  --name $WebAppName `
  --plan $PlanName `
  --runtime $DotNetRuntime | Out-Null
if ($LASTEXITCODE -ne 0) { throw "az webapp create failed for '$WebAppName' (name may be taken globally - change `$Suffix)." }

# Pin the Windows .NET stack explicitly (in-process ASP.NET Core hosting on IIS, 64-bit)
az webapp config set `
  --resource-group $RG `
  --name $WebAppName `
  --net-framework-version $DotNetFrameworkVersion `
  --use-32bit-worker-process false `
  --web-sockets-enabled true `
  --always-on true | Out-Null
if ($LASTEXITCODE -ne 0) { throw "az webapp config set failed." }

Write-Host "Web App OS/kind: $(az webapp show --resource-group $RG --name $WebAppName --query kind -o tsv)"

$WebAppUrl   = "https://$WebAppName.azurewebsites.net"
$BotEndpoint = "$WebAppUrl/api/messages"

Write-Host "WebAppUrl:   $WebAppUrl"
Write-Host "BotEndpoint: $BotEndpoint"

# ============================================================
# 4) User-assigned managed identity (the bot's identity) + assign it to the Web App
#    Only Azure Resource Manager calls - no Entra app registration / Microsoft Graph needed.
# ============================================================
$Identity = az identity create `
  --resource-group $RG `
  --name $IdentityName `
  --location $Location | ConvertFrom-Json
if (-not $Identity.clientId) { throw "az identity create failed." }

$AppId              = $Identity.clientId     # Bot ID (msaAppId) = managed identity client ID
$IdentityResourceId = $Identity.id
$IdentityPrincipalId = $Identity.principalId

az webapp identity assign `
  --resource-group $RG `
  --name $WebAppName `
  --identities $IdentityResourceId | Out-Null
if ($LASTEXITCODE -ne 0) { throw "az webapp identity assign failed." }

Write-Host "Managed identity:  $IdentityResourceId"
Write-Host "Bot ID (clientId): $AppId"
Write-Host "TenantId:          $TenantId"

# ============================================================
# 5) Create Azure Bot (UserAssignedMSI) + Microsoft Teams channel
# ============================================================
az bot create `
  --resource-group $RG `
  --name $BotName `
  --location $BotLocation `
  --appid $AppId `
  --app-type UserAssignedMSI `
  --tenant-id $TenantId `
  --msi-resource-id $IdentityResourceId `
  --endpoint $BotEndpoint `
  --sku S1 | Out-Null
if ($LASTEXITCODE -ne 0) { throw "az bot create failed." }

$BotResourceId = "/subscriptions/$SubscriptionId/resourceGroups/$RG/providers/Microsoft.BotService/botServices/$BotName"
Write-Host "BotResourceId: $BotResourceId"

az bot msteams show --resource-group $RG --name $BotName -o none 2>$null
if ($LASTEXITCODE -ne 0) {
  Write-Host "Enabling Microsoft Teams channel..."
  az bot msteams create --resource-group $RG --name $BotName | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "az bot msteams create failed." }
}
Write-Host "Microsoft Teams channel is enabled on the Azure Bot."

# ============================================================
# 6) Set Web App settings (Agents SDK config via env vars)
#    These override the {{ClientId}}/{{TenantId}} placeholders in the sample's appsettings.json.
# ============================================================
az webapp config appsettings set `
  --resource-group $RG `
  --name $WebAppName `
  --settings `
  "ASPNETCORE_ENVIRONMENT=Production" `
  "ASPNETCORE_DETAILEDERRORS=true" `
  "TokenValidation__Audiences__0=$AppId" `
  "TokenValidation__TenantId=$TenantId" `
  "Connections__ServiceConnection__Settings__AuthType=UserManagedIdentity" `
  "Connections__ServiceConnection__Settings__ClientId=$AppId" `
  "Connections__ServiceConnection__Settings__AuthorityEndpoint=https://login.microsoftonline.com/$TenantId" `
  "Logging__LogLevel__Default=Information" `
  "Logging__LogLevel__Microsoft.Agents=Debug" | Out-Null

# Enable detailed error messages and logging
az webapp log config `
  --resource-group $RG `
  --name $WebAppName `
  --application-logging filesystem `
  --detailed-error-messages true `
  --failed-request-tracing true `
  --web-server-logging filesystem | Out-Null

# ============================================================
# 7) Clone + publish + deploy bot-cards sample
#    Repo:   https://github.com/microsoft/Agents
#    Sample: samples/dotnet/teams/bot-cards
# ============================================================
$RepoUrl    = "https://github.com/microsoft/Agents.git"
$LocalRepo  = Join-Path $TempRoot "Agents"

if (Test-Path $LocalRepo) {
  Write-Host "Repository folder exists, pulling latest changes..."
  git -C $LocalRepo pull
} else {
  Write-Host "Cloning repository..."
  git clone $RepoUrl $LocalRepo
}
if ($LASTEXITCODE -ne 0) { throw "git clone/pull failed." }

$BotPath     = Join-Path $LocalRepo "samples\dotnet\teams\bot-cards"
$ProjectFile = Join-Path $BotPath "BotCards.csproj"
if (-not (Test-Path $ProjectFile)) { throw "BotCards.csproj not found in: $BotPath" }

Write-Host "BotPath: $BotPath"

$PublishPath = Join-Path $TempRoot "botcards-publish"
if (Test-Path $PublishPath) { Remove-Item $PublishPath -Recurse -Force }

Write-Host "Publishing bot-cards (Release)..."
dotnet publish $ProjectFile --configuration Release --output $PublishPath
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (requires .NET 10 SDK)" }

$ZipPath = Join-Path $TempRoot "botcards.zip"
if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
Compress-Archive -Path (Join-Path $PublishPath "*") -DestinationPath $ZipPath -Force

Write-Host "Deploying to App Service..."
az webapp deploy --resource-group $RG --name $WebAppName --src-path $ZipPath --type zip
if ($LASTEXITCODE -ne 0) { throw "az webapp deploy failed" }

Write-Host "Restarting web app..."
az webapp restart --resource-group $RG --name $WebAppName

# ============================================================
# 8) Build the Teams app package (manifest.json + color.png + outline.png)
# ============================================================
$TeamsAppId      = $AppId   # Reusing the bot ID as the Teams app ID is the common convention
$TeamsPkgFolder  = Join-Path $TempRoot "teams-app-$Suffix"
$TeamsAppPackage = Join-Path $TempRoot "$TeamsAppName-teamsapp.zip"
if (Test-Path $TeamsPkgFolder) { Remove-Item $TeamsPkgFolder -Recurse -Force }
New-Item -ItemType Directory -Path $TeamsPkgFolder -Force | Out-Null

function New-TeamsIcon {
  param([string]$Path, [int]$Size, [bool]$Outline)
  Add-Type -AssemblyName System.Drawing
  $bmp = New-Object System.Drawing.Bitmap $Size, $Size
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
  if ($Outline) {
    # Outline icon: white on transparent
    $g.Clear([System.Drawing.Color]::Transparent)
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 2
    $g.DrawRectangle($pen, 2, 2, $Size - 5, $Size - 5)
    $brush = [System.Drawing.Brushes]::White
  } else {
    $g.Clear([System.Drawing.Color]::FromArgb(70, 71, 117))
    $brush = [System.Drawing.Brushes]::White
  }
  $font = New-Object System.Drawing.Font "Segoe UI", ([float]($Size * 0.45)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
  $fmt = New-Object System.Drawing.StringFormat
  $fmt.Alignment = [System.Drawing.StringAlignment]::Center
  $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
  $g.DrawString("BC", $font, $brush, (New-Object System.Drawing.RectangleF 0, 0, $Size, $Size), $fmt)
  $g.Dispose()
  $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
}

New-TeamsIcon -Path (Join-Path $TeamsPkgFolder "color.png")   -Size 192 -Outline $false
New-TeamsIcon -Path (Join-Path $TeamsPkgFolder "outline.png") -Size 32  -Outline $true

$manifest = [ordered]@{
  '$schema'       = "https://developer.microsoft.com/en-us/json-schemas/teams/v1.25/MicrosoftTeams.schema.json"
  manifestVersion = "1.25"
  version         = "1.0.0"
  id              = $TeamsAppId
  # Enables the app in standard, private and shared channels (v1.25+, replaces supportedChannelTypes)
  supportsChannelFeatures = "tier1"
  developer       = [ordered]@{
    name          = "Contoso"
    websiteUrl    = $WebAppUrl
    privacyUrl    = "$WebAppUrl/privacy"
    termsOfUseUrl = "$WebAppUrl/terms"
  }
  name            = [ordered]@{ short = $TeamsAppName; full = "$TeamsAppName (Agents SDK bot-cards sample)" }
  description     = [ordered]@{
    short = "Adaptive card actions sample bot"
    full  = "Microsoft 365 Agents SDK bot-cards sample: adaptive cards with OpenUrl, Execute, ShowCard and ToggleVisibility actions."
  }
  icons           = [ordered]@{ color = "color.png"; outline = "outline.png" }
  accentColor     = "#464775"
  bots            = @(
    [ordered]@{
      botId              = $AppId
      scopes             = @("personal", "team", "groupChat")
      supportsFiles      = $false
      isNotificationOnly = $false
      commandLists       = @(
        [ordered]@{
          scopes   = @("personal", "team", "groupChat")
          commands = @(
            [ordered]@{ title = "card actions";      description = "Adaptive card with OpenUrl, Execute and ShowCard actions" },
            [ordered]@{ title = "toggle visibility"; description = "Adaptive card demonstrating Action.ToggleVisibility" }
          )
        }
      )
    }
  )
  permissions     = @("identity", "messageTeamMembers")
  validDomains    = @("$WebAppName.azurewebsites.net", "*.botframework.com")
}
$manifestJson = $manifest | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText((Join-Path $TeamsPkgFolder "manifest.json"), $manifestJson, (New-Object System.Text.UTF8Encoding $false))

if (Test-Path $TeamsAppPackage) { Remove-Item $TeamsAppPackage -Force }
Compress-Archive -Path (Join-Path $TeamsPkgFolder "*") -DestinationPath $TeamsAppPackage -Force
Write-Host "Teams app package: $TeamsAppPackage"

Set-Location $ORIGINAL_WD

Write-Host ""
Write-Host "Deployment complete!"
Write-Host ""
Write-Host "Next steps:"
Write-Host "   1. Wait 30-60 seconds for the app to start"
Write-Host "   2. Check logs: az webapp log tail --resource-group $RG --name $WebAppName"
Write-Host "   3. Test in Web Chat from the Azure Bot resource in the Portal"
Write-Host "   4. Install in Teams (signed in to tenant $TenantId):"
Write-Host "        Teams -> Apps -> Manage your apps -> Upload an app -> Upload a custom app ->"
Write-Host "        $TeamsAppPackage"
Write-Host "      Or publish to the org catalog (Teams admin):"
Write-Host "        Connect-MicrosoftTeams; New-TeamsApp -DistributionMethod organization -Path `"$TeamsAppPackage`""
Write-Host ""
Write-Host "Bot Commands:"
Write-Host "   card actions       - Adaptive card with OpenUrl, Execute and ShowCard actions"
Write-Host "   toggle visibility  - Adaptive card demonstrating Action.ToggleVisibility"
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
$pairs += Build-AssignPair 'SubscriptionId' $SubscriptionId
$pairs += Build-AssignPair 'RG' $RG
$pairs += Build-AssignPair 'Location' $Location
$pairs += Build-AssignPair 'Suffix' $Suffix
$pairs += Build-AssignPair 'PlanName' $PlanName
$pairs += Build-AssignPair 'WebAppName' $WebAppName
$pairs += Build-AssignPair 'DotNetRuntime' $DotNetRuntime
$pairs += Build-AssignPair 'BotName' $BotName
$pairs += Build-AssignPair 'IdentityName' $IdentityName
$pairs += Build-AssignPair 'TeamsAppName' $TeamsAppName

$pairs += Build-AssignPair 'WebAppUrl' $WebAppUrl
$pairs += Build-AssignPair 'BotEndpoint' $BotEndpoint

$pairs += Build-AssignPair 'AppId' $AppId
$pairs += Build-AssignPair 'TenantId' $TenantId
$pairs += Build-AssignPair 'IdentityResourceId' $IdentityResourceId
$pairs += Build-AssignPair 'IdentityPrincipalId' $IdentityPrincipalId
$pairs += Build-AssignPair 'BotLocation' $BotLocation

$pairs += Build-AssignPair 'BotResourceId' $BotResourceId
$pairs += Build-AssignPair 'TeamsAppId' $TeamsAppId
$pairs += Build-AssignPair 'TeamsAppPackage' $TeamsAppPackage

$pairs += Build-AssignPair 'RepoUrl' $RepoUrl
$pairs += Build-AssignPair 'TempRoot' $TempRoot
$pairs += Build-AssignPair 'LocalRepo' $LocalRepo
$pairs += Build-AssignPair 'BotPath' $BotPath
$pairs += Build-AssignPair 'PublishPath' $PublishPath
$pairs += Build-AssignPair 'ZipPath' $ZipPath
$pairs += Build-AssignPair 'ORIGINAL_WD' $ORIGINAL_WD

Write-Output ($pairs -join '; ')
