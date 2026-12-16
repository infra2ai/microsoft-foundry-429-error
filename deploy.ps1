<#
.SYNOPSIS
  Deploys the whole lab of the video "Azure OpenAI 429 Errors": a Foundry resource, a project, and one small chat deployment that is throttled on purpose.

.DESCRIPTION
  1. makes the resource group
  2. deploys bicep/main.bicep: a Foundry resource (AI Services, Entra sign-in only, no keys), a project, a Global Standard deployment of a small chat model with
     a capacity of 1 (1,000 tokens a minute), and the Foundry User role for you on the resource
  3. waits until your sign-in can call the model (a new role assignment takes a minute or two)

  One script for Windows and macOS: it runs in Windows PowerShell 5.1 and in PowerShell 7 (pwsh) on Windows, macOS and Linux.
  It needs Azure CLI 2.61 or later, signed in (az login), and the Owner role (or Contributor with User Access Administrator) on the resource group or subscription.
  Safe to run again: it updates what exists. Run it again with -Capacity 60 to watch the limit change.

.EXAMPLE
  ./deploy.ps1
  Deploys to East US 2 in the resource group rg-i2a-429 with a capacity of 1.

.EXAMPLE
  ./deploy.ps1 -Capacity 60
  The same lab with 60,000 tokens a minute (and, for this model, 60 requests a minute).

.PARAMETER Location
  Region of the Foundry resource. Pick one where your subscription has quota for the model (az cognitiveservices usage list --location <region>).
.PARAMETER Prefix
  Starts the name of the Foundry resource (a unique suffix is added; the name is the first part of the endpoint address).
.PARAMETER AccountName
  The exact name of the Foundry resource, when you want to choose it.
.PARAMETER Model
  The model to deploy, and ModelVersion its version.
.PARAMETER DeploymentName
  The name of the deployment: the name your code puts in the "model" field.
.PARAMETER Capacity
  Units of capacity of the deployment. For chat models one unit is 1,000 tokens a minute.
.PARAMETER SkipWait
  Do not wait for the role assignment to take effect.
#>
[CmdletBinding()]
param(
  [string]$SubscriptionId,
  [string]$ResourceGroup = 'rg-i2a-429',
  [string]$Location = 'eastus2',
  [ValidatePattern('^[a-z0-9]{2,12}$')][string]$Prefix = 'i2a429',
  [string]$AccountName = '',
  [string]$Model = 'gpt-5.4-mini',
  [string]$ModelVersion = '2026-03-17',
  [string]$DeploymentName = 'chat-small',
  [ValidateRange(1, 1000000)][int]$Capacity = 1,
  [switch]$SkipWait
)

$ErrorActionPreference = 'Stop'

$template = Join-Path $PSScriptRoot 'bicep/main.bicep'

function Say($message) { Write-Host "==> $message" -ForegroundColor Cyan }

# Runs az, keeps what it printed, and does not stop the script: the caller reads the exit code. (Windows PowerShell 5.1 turns anything a native program writes to stderr
# into an error when $ErrorActionPreference is 'Stop'.)
function Invoke-AzCapture([string[]]$AzArgs) {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $text = (& az @AzArgs 2>&1 | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text.Trim() }
  } finally { $ErrorActionPreference = $previous }
}

function Assert-Az($result, $what) { if ($result.Code -ne 0) { throw "$what failed (az exit code $($result.Code)):`n$($result.Text)" } }

if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI was not found. Install it (https://aka.ms/installazurecli), run az login, and run this script again.' }
if ((Invoke-AzCapture @('account', 'show')).Code -ne 0) { throw 'You are not signed in to Azure CLI. Run az login, and run this script again.' }
if ($SubscriptionId) { Assert-Az (Invoke-AzCapture @('account', 'set', '--subscription', $SubscriptionId)) 'az account set' }
$subscriptionName = (Invoke-AzCapture @('account', 'show', '--query', 'name', '--output', 'tsv')).Text
Say "Subscription: $subscriptionName   Region: $Location   Resource group: $ResourceGroup"

# Quota: a deployment takes its capacity out of the quota of the subscription (per region, model and deployment type). Checked first, so a lack of quota is not found after a deployment fails.
$usage = Invoke-AzCapture @('cognitiveservices', 'usage', 'list', '--location', $Location, '--output', 'json')
if ($usage.Code -eq 0 -and $usage.Text.StartsWith('[')) {
  $row = ($usage.Text | ConvertFrom-Json) | Where-Object { $_.name.value -like "*.GlobalStandard.$Model" } | Select-Object -First 1
  if ($row) {
    $free = [double]$row.limit - [double]$row.currentValue
    Say "Quota for $Model, Global Standard, in ${Location}: $free of $($row.limit) units free (1 unit = 1,000 tokens a minute)"
    if ($free -lt $Capacity) { throw "Not enough quota: the deployment needs $Capacity units and $free are free. Pick another region or a smaller -Capacity, or request quota in the Foundry portal (Manage > Quota)." }
  } else {
    Write-Warning "No quota row for $Model (Global Standard) in $Location. If the deployment fails for lack of quota, pick another region or model."
  }
}

Say "Making the resource group $ResourceGroup"
Assert-Az (Invoke-AzCapture @('group', 'create', '--name', $ResourceGroup, '--location', $Location, '--output', 'none')) 'az group create'

# Who gets the Foundry User role: you. (A service principal signs in without a user: give it the role yourself.)
$principal = ''
$me = Invoke-AzCapture @('ad', 'signed-in-user', 'show', '--query', 'id', '--output', 'tsv')
if ($me.Code -eq 0 -and $me.Text -match '^[0-9a-fA-F-]{36}$') { $principal = $me.Text } else { Write-Warning 'Could not read your user id: the deployment will not give you the Foundry User role. Assign it to yourself on the Foundry resource.' }

$parameters = @("location=$Location", "prefix=$Prefix", "modelName=$Model", "modelVersion=$ModelVersion", "deploymentName=$DeploymentName", "capacity=$Capacity")
if ($AccountName) { $parameters += "accountName=$AccountName" }
if ($principal) { $parameters += "principalId=$principal" }
$deployArguments = @('deployment', 'group', 'create', '--name', 'lab-429', '--resource-group', $ResourceGroup, '--template-file', $template, '--parameters') + $parameters + @('--output', 'none')

# A Foundry resource that was deleted is kept for 48 hours ("soft-deleted") and blocks its own name: purge the ones of this resource group, then deploy again.
function Remove-DeletedAccounts {
  $deleted = Invoke-AzCapture @('cognitiveservices', 'account', 'list-deleted', '--output', 'json')
  if ($deleted.Code -ne 0 -or -not $deleted.Text.StartsWith('[')) { return }
  foreach ($d in ($deleted.Text | ConvertFrom-Json)) {
    if ($d.id -match "/resourceGroups/$ResourceGroup/deletedAccounts/(?<name>[^/]+)$" -or $d.id -match "/resourcegroups/$ResourceGroup/deletedaccounts/(?<name>[^/]+)$") {
      Say "Purging the deleted Foundry resource $($Matches['name'])"
      Invoke-AzCapture @('cognitiveservices', 'account', 'purge', '--location', $d.location, '--resource-group', $ResourceGroup, '--name', $Matches['name']) | Out-Null
    }
  }
}

Say "Deploying bicep/main.bicep: a Foundry resource, a project, and the deployment $DeploymentName ($Model, capacity $Capacity)"
$deployment = Invoke-AzCapture $deployArguments
if ($deployment.Code -ne 0 -and $deployment.Text -match 'soft-?delet|FlagMustBeSetForRestore|InUseSubdomain') {
  Remove-DeletedAccounts
  $deployment = Invoke-AzCapture $deployArguments
}
Assert-Az $deployment 'az deployment group create'

$outputs = (Invoke-AzCapture @('deployment', 'group', 'show', '--name', 'lab-429', '--resource-group', $ResourceGroup, '--query', 'properties.outputs', '--output', 'json')).Text | ConvertFrom-Json
$endpoint = $outputs.endpoint.value
$account = $outputs.accountName.value
Write-Host ''
Write-Host "  Foundry resource : $account"
Write-Host "  Project          : $($outputs.projectName.value)"
Write-Host "  Deployment       : $($outputs.deployment.value)   (capacity $Capacity = $($Capacity * 1000) tokens a minute)"
Write-Host "  Endpoint         : $endpoint/openai/v1/chat/completions"
Write-Host ''

if (-not $SkipWait) {
  Say 'Waiting until your sign-in can call the model (a new role assignment takes a minute or two)'
  $url = "$endpoint/openai/v1/chat/completions"
  $body = (@{ model = $DeploymentName; messages = @(@{ role = 'user'; content = 'Say hello in five words.' }); max_completion_tokens = 50 } | ConvertTo-Json -Depth 5 -Compress)
  $ready = $false
  for ($attempt = 1; $attempt -le 24 -and -not $ready; $attempt++) {
    $token = (Invoke-AzCapture @('account', 'get-access-token', '--resource', 'https://cognitiveservices.azure.com', '--query', 'accessToken', '--output', 'tsv')).Text
    $status = 0
    try {
      $status = [int](Invoke-WebRequest -Uri $url -Method Post -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body $body -UseBasicParsing).StatusCode
    } catch {
      if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
    }
    # 200 and 429 both mean that the sign-in is allowed in: 429 is the limit of this lab doing its job.
    if ($status -eq 200 -or $status -eq 429) { $ready = $true } else { Start-Sleep -Seconds 15 }
  }
  if ($ready) { Say 'Ready.' } else { Write-Warning 'The model did not answer yet (the role assignment can take a few minutes). Try the commands below again in a moment.' }
}

Write-Host ''
Say 'Try it (bash, zsh or Git Bash):'
Write-Host "  TOKEN=`$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)"
Write-Host "  curl -si $endpoint/openai/v1/chat/completions -H `"Authorization: Bearer `$TOKEN`" -H 'Content-Type: application/json' \"
Write-Host "    -d '{`"model`":`"$DeploymentName`",`"messages`":[{`"role`":`"user`",`"content`":`"Say hello in five words.`"}],`"max_completion_tokens`":50}'"
Write-Host ''
Say "Done. Remove everything with:  ./cleanup.ps1 -ResourceGroup $ResourceGroup"
