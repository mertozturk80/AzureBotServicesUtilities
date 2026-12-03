# Teams Agent Samples

Two PowerShell scripts that deploy a Microsoft Teams bot in different ways.

| Script | Tooling | Bot hosting | Authentication | Sample |
|---|---|---|---|---|
| [`DeployTeamsAgentToAzure.ps1`](./DeployTeamsAgentToAzure.ps1) | Azure CLI (`az`) | Azure App Service (Windows) + Azure Bot | User-assigned managed identity (UAMI) | [Agents SDK `bot-cards`](https://github.com/microsoft/Agents/tree/main/samples/dotnet/teams/bot-cards) |
| [`DeployTeamsManagedAgent.ps1`](./DeployTeamsManagedAgent.ps1) | Teams CLI (`teams`) | Teams-managed bot, runs locally over Socket Mode | Entra app + client secret (created by the Teams CLI) | [teams.net `TeamsBot`](https://github.com/microsoft/teams.net/tree/main/samples/TeamsBot) |

Both scripts use `AZ-CLI\temporary` (git-ignored) as their work folder for cloned repos, build output and packages.

---

## DeployTeamsAgentToAzure.ps1 - Azure-hosted bot with a managed identity

Uses the **Azure CLI** to deploy the Microsoft 365 Agents SDK
[`bot-cards`](https://github.com/microsoft/Agents/tree/main/samples/dotnet/teams/bot-cards) sample to an
**Azure App Service**. The bot authenticates with a **user-assigned managed identity**, so no Entra app
registration, client secret or Microsoft Graph access is needed.

**What it creates:**
- Resource group, Windows App Service plan and Web App (.NET 10)
- User-assigned managed identity, assigned to the Web App
- Azure Bot (`UserAssignedMSI`) with the **Microsoft Teams channel** enabled
- Teams app package (`manifest.json` + icons) in `AZ-CLI\temporary\<TeamsAppName>-teamsapp.zip`

**Prerequisites:** Azure CLI, .NET 10 SDK, git, and an Azure subscription with App Service quota.

**Steps:**
1. Edit section 0 of the script: `$SubscriptionId`, `$TenantId`, `$RG`, `$Location`, `$Suffix`.
2. Run it:
   ```powershell
   .\AZ-CLI\TeamsAgentSamples\DeployTeamsAgentToAzure.ps1
   ```
3. Optional: test the bot in the Azure portal: **Azure Bot → Test in Web Chat**.
4. **Add the Teams app package to start using the bot in Teams** (the Teams channel alone is not enough):
   - Just for you: Teams → **Apps → Manage your apps → Upload an app → Upload a custom app** → pick the generated zip.
   - For the whole organization (Teams admin):
     ```powershell
     Connect-MicrosoftTeams -TenantId <tenant-id>
     New-TeamsApp -DistributionMethod organization -Path "<path-to>\<TeamsAppName>-teamsapp.zip"
     ```
5. Chat with the bot: `card actions`, `toggle visibility`.

> The bot must be used from the same tenant as the managed identity (`$TenantId`).

---

## DeployTeamsManagedAgent.ps1 - Teams-managed bot, no Azure

Uses the **Teams CLI** for everything. It creates a **Teams-managed** bot (registered in the Teams Developer
Portal, no Azure Bot or Azure subscription) and runs the teams.net
[`TeamsBot`](https://github.com/microsoft/teams.net/tree/main/samples/TeamsBot) sample (Microsoft.Teams.Apps)
**locally over Socket Mode**, so no public endpoint, tunnel or App Service is needed.

**What it does:**
- `teams app create --teams-managed --messaging-mode socket` creates the Entra app + secret, the Teams app and the Teams-managed bot in one step
- Clones teams.net, enables Socket Mode in `samples/TeamsBot`, writes the credentials to a local launch profile, builds and runs the bot

**Prerequisites:** Node.js 22.12+ and npm (the script installs `@microsoft/teams.cli` if missing), .NET 10 SDK, git, and a Microsoft 365 account that can create apps in its tenant.

**Steps:**
1. Edit section 0 of the script if needed: `$Suffix`, `$TeamsTenantId` (empty = your home tenant), `$ServiceManagementReference` (only for tenants that require a ServiceTree ID).
2. Run it and sign in when `teams login` opens the browser:
   ```powershell
   .\AZ-CLI\TeamsAgentSamples\DeployTeamsManagedAgent.ps1
   ```
3. Wait for `Socket Mode ready` in the bot log.
4. Open the **install link** printed by the script to add the app in Teams (no package upload needed - the Teams CLI already created the Teams app).
5. Chat with the bot: `help`, `hello`, `markdown`, `citation`, `feedback`, `/time`.

> The bot only answers while it runs on your machine. To start it again later:
> ```powershell
> dotnet run --project AZ-CLI\temporary\teams.net\samples\TeamsBot\TeamsBot.csproj --launch-profile TeamsBot
> ```
> Teams-managed bots don't support OAuth/SSO connections (those need an Azure Bot).
