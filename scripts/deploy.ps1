<#
.SYNOPSIS
  Deploys the APIM gateway in the Fabric home tenant (tenant A). One deployment serves all data agents and all consumer tenants.

.DESCRIPTION
  Reads a config file (see config.sample.json) with the data agents and the tenants that may use them.
  1. Creates/updates the multi-tenant Entra app registration 'dataagent-gateway': the OAuth client Copilot signs users in with
     and the audience of the tokens APIM validates.
  2. Deploys infra/main.bicep: APIM with one route /dataagent/{agent}, a user-assigned managed identity, and the agent and tenant
     lists as APIM named values.
  3. Adds the managed identity as Contributor on every agent's Fabric workspace.
  4. Generates an OpenAPI file per agent for an optional Copilot Studio custom connector.
  To add an agent or tenant, edit the config file and run the script again.
#>
param(
  [Parameter(Mandatory)][string]$ConfigFile,
  [string]$ResourceGroup = 'rg-dataagent-apim',
  [string]$Location = 'westus3',
  [string]$SkuName = 'BasicV2',
  [string]$PublisherEmail
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$gatewayScopeId = '5b9f4d0e-6f0a-4a58-9c43-2b1f0d6f7a11'
$copilotRedirects = @('https://global.consent.azure-apim.net/redirect', 'https://teams.microsoft.com/api/platform/v1.0/oAuthRedirect')
$guid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

$config = Get-Content $ConfigFile -Raw | ConvertFrom-Json
$agents = @($config.agents)
$tenants = @($config.tenants)
foreach ($a in $agents) {
  if ($a.name -notmatch '^[a-z0-9-]{1,64}$') { throw "Agent name '$($a.name)' must be lowercase letters, digits and hyphens." }
  if ($a.workspaceId -notmatch $guid -or $a.dataAgentId -notmatch $guid) { throw "Agent '$($a.name)' needs a workspaceId and dataAgentId (GUIDs)." }
}
if (($agents.name | Select-Object -Unique).Count -ne $agents.Count) { throw 'Agent names must be unique.' }
foreach ($t in $tenants) {
  if ($t.tenantId -notmatch $guid) { throw "Tenant '$($t.tenantId)' is not a GUID." }
  foreach ($n in $t.agents) { if ($n -ne '*' -and $n -notin $agents.name) { throw "Tenant $($t.tenantId) refers to unknown agent '$n'." } }
}

function Invoke-Graph($method, $url, $body) {
  $tmp = New-TemporaryFile
  try {
    $body | ConvertTo-Json -Depth 10 | Set-Content $tmp -Encoding utf8
    az rest --method $method --url $url --headers 'Content-Type=application/json' --body "@$tmp" --output none
    if ($LASTEXITCODE) { throw "Graph $method $url failed" }
  } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
}

if (-not $PublisherEmail) { $PublisherEmail = az account show --query user.name -o tsv }
$homeTenantId = az account show --query tenantId -o tsv

Write-Host '== Entra app registration (multi-tenant gateway app)'
$name = 'dataagent-gateway'
$app = az ad app list --display-name $name --query "[0].{appId:appId,id:id}" -o json | ConvertFrom-Json
if (-not $app) { $app = az ad app create --display-name $name --sign-in-audience AzureADMultipleOrgs --query "{appId:appId,id:id}" -o json | ConvertFrom-Json }
if (-not (az ad sp list --filter "appId eq '$($app.appId)'" --query "[0].id" -o tsv)) { az ad sp create --id $app.appId --output none }
$scopeUri = "api://$($app.appId)/access_as_user"

Invoke-Graph PATCH "https://graph.microsoft.com/v1.0/applications/$($app.id)" @{
  signInAudience = 'AzureADMultipleOrgs'
  identifierUris = @("api://$($app.appId)")
  api = @{
    requestedAccessTokenVersion = 2
    oauth2PermissionScopes = @(@{
      id = $gatewayScopeId; value = 'access_as_user'; type = 'User'; isEnabled = $true
      adminConsentDisplayName = 'Access the Fabric data agents'
      adminConsentDescription = 'Allows the app to query Fabric data agents on behalf of the signed-in user.'
      userConsentDisplayName = 'Access the Fabric data agents'
      userConsentDescription = 'Allows the app to query Fabric data agents on your behalf.'
    })
  }
  web = @{ redirectUris = $copilotRedirects }
  publicClient = @{ redirectUris = @('https://login.microsoftonline.com/common/oauth2/nativeclient') }
}
# The scope must exist before the app can request it from itself
Invoke-Graph PATCH "https://graph.microsoft.com/v1.0/applications/$($app.id)" @{
  requiredResourceAccess = @(@{ resourceAppId = $app.appId; resourceAccess = @(@{ id = $gatewayScopeId; type = 'Scope' }) })
}

Write-Host '== Deploying APIM and managed identity (APIM can take several minutes)'
az group create -n $ResourceGroup -l $Location --output none
$paramsFile = New-TemporaryFile
@{
  '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
  contentVersion = '1.0.0.0'
  parameters = @{
    publisherEmail = @{ value = $PublisherEmail }
    skuName = @{ value = $SkuName }
    gatewayAppId = @{ value = $app.appId }
    agents = @{ value = @($agents | ForEach-Object { @{ name = $_.name; workspaceId = $_.workspaceId; dataAgentId = $_.dataAgentId } }) }
    tenants = @{ value = @($tenants | ForEach-Object { @{ tenantId = $_.tenantId; agents = @($_.agents) } }) }
  }
} | ConvertTo-Json -Depth 10 | Set-Content $paramsFile -Encoding utf8
try {
  $out = az deployment group create -g $ResourceGroup -n main -f (Join-Path $root 'infra\main.bicep') -p "@$paramsFile" --query properties.outputs -o json | ConvertFrom-Json
  if ($LASTEXITCODE) { throw 'Deployment failed' }
} finally { Remove-Item $paramsFile -ErrorAction SilentlyContinue }

Write-Host '== Fabric workspace access for the APIM managed identity'
# Prerequisite (Fabric admin portal > Tenant settings > Developer settings): "Service principals can call Fabric public APIs" must include the managed identity.
$fabricToken = az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv
$fh = @{ Authorization = "Bearer $fabricToken"; 'Content-Type' = 'application/json' }
foreach ($a in $agents) {
  try {
    Invoke-RestMethod -Method Post -Uri "https://api.fabric.microsoft.com/v1/workspaces/$($a.workspaceId)/roleAssignments" -Headers $fh `
      -Body (@{ principal = @{ id = $out.managedIdentityPrincipalId.value; type = 'ServicePrincipal' }; role = 'Contributor' } | ConvertTo-Json -Depth 5) | Out-Null
  } catch { Write-Warning "Could not add '$($out.managedIdentityName.value)' to the workspace of agent '$($a.name)' (it may already be a member; otherwise add it as Contributor manually): $($_.Exception.Message)" }
}

Write-Host '== Copilot Studio OpenAPI files'
$apimHost = ([uri]$out.gatewayUrl.value).Host
foreach ($a in $agents) {
  (Get-Content (Join-Path $root 'copilot-studio\dataagent-mcp.template.yaml') -Raw).
    Replace('__APIM_HOST__', $apimHost).Replace('__AGENT__', $a.name).Replace('__API_CLIENT_ID__', $app.appId) |
    Set-Content (Join-Path $root "copilot-studio\dataagent-mcp.$($a.name).yaml") -Encoding utf8
}

Write-Host ''
Write-Host "Home tenant      : $homeTenantId"
Write-Host "Gateway app      : $($app.appId)   scope $scopeUri"
Write-Host "Managed identity : $($out.managedIdentityName.value) (object ID $($out.managedIdentityPrincipalId.value))"
Write-Host 'Agent endpoints  :'
foreach ($a in $agents) { Write-Host "  $($out.mcpBaseUrl.value)/$($a.name)" }
Write-Host ''
Write-Host "Next: create a client secret for the gateway app: az ad app credential reset --id $($app.appId) --append"
Write-Host 'Each tenant admin must create the enterprise application and give admin consent, once per tenant:'
foreach ($t in $tenants) {
  Write-Host "  az login --tenant $($t.tenantId) --allow-no-subscriptions; az ad sp create --id $($app.appId)"
  Write-Host "  https://login.microsoftonline.com/$($t.tenantId)/adminconsent?client_id=$($app.appId)&redirect_uri=https://login.microsoftonline.com/common/oauth2/nativeclient"
}
