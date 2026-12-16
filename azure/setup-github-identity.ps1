<#
.SYNOPSIS
    Lets a GitHub repository deploy to the resources made by setup-azure.ps1.

.DESCRIPTION
    Creates a Microsoft Entra app registration that GitHub Actions logs in with
    through OpenID Connect (no passwords stored in GitHub). It may only push
    images to the container registry and deploy to the dev and staging web apps.

    Run after setup-azure.ps1, with `az login` done:
      ./azure/setup-github-identity.ps1 -GitHubRepo "your-github-user/your-repo"

.PARAMETER GitHubRepo
    The GitHub repository that will deploy, as owner/name.
.PARAMETER AppName
    The same AppName given to setup-azure.ps1.
.PARAMETER SubjectRepo
    How GitHub names the repository in its login token, if it differs from GitHubRepo.
    Newer repositories use IDs, e.g. owner@123/name@456: copy it from the
    "subject claim" line of the failed "Log in to Azure" step.
.PARAMETER Branch
    The branch whose pushes build and push the image.
#>
param(
    [Parameter(Mandatory = $true)][string]$GitHubRepo,
    [string]$AppName = "multienv",
    [string]$Branch = "main",
    [string]$SubjectRepo = $GitHubRepo
)

$ErrorActionPreference = "Stop"

if ($GitHubRepo -notmatch '^[\w.-]+/[\w.-]+$') {
    throw "GitHubRepo must look like owner/name, e.g. my-user/multipleEnviroment."
}

function Invoke-Az {
    $output = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed." }
    return $output
}

function Add-RoleAssignment($PrincipalId, $Role, $Scope) {
    # Failures are expected while the identity propagates: keep Windows PowerShell 5.1 from treating az's stderr as fatal.
    $ErrorActionPreference = "Continue"
    for ($i = 1; $i -le 10; $i++) {
        & az role assignment create --assignee-object-id $PrincipalId --assignee-principal-type ServicePrincipal `
            --role $Role --scope $Scope --output none 2>$null
        if ($LASTEXITCODE -eq 0) { return }
        Write-Host "  waiting for identity to propagate ($i/10)..."
        Start-Sleep -Seconds 10
    }
    throw "Could not assign role '$Role' on $Scope."
}

$resourceGroup = "rg-$AppName"

# Find what setup-azure.ps1 created.
$acrName = Invoke-Az acr list --resource-group $resourceGroup --query "[0].name" -o tsv
$acrId   = Invoke-Az acr show --name $acrName --query id -o tsv
$devApp     = Invoke-Az webapp list --resource-group $resourceGroup --query "[?tags.environment=='dev'].name | [0]" -o tsv
$stagingApp = Invoke-Az webapp list --resource-group $resourceGroup --query "[?tags.environment=='staging'].name | [0]" -o tsv
if (-not $acrName -or -not $devApp -or -not $stagingApp) {
    throw "Could not find the registry and both web apps in $resourceGroup. Run setup-azure.ps1 first."
}

$subscriptionId = Invoke-Az account show --query id -o tsv
$tenantId       = Invoke-Az account show --query tenantId -o tsv

Write-Host "Creating the identity GitHub Actions deploys with..."
$displayName = "github-$AppName-deploy"
$appId = Invoke-Az ad app list --display-name $displayName --query "[0].appId" -o tsv
if (-not $appId) { $appId = Invoke-Az ad app create --display-name $displayName --query appId -o tsv }
$ErrorActionPreference = "Continue"   # "not found" on stderr is expected here
$spId = & az ad sp show --id $appId --query id -o tsv 2>$null
$ErrorActionPreference = "Stop"
if (-not $spId) { $spId = Invoke-Az ad sp create --id $appId --query id -o tsv }

# GitHub may push images to the registry and deploy to the two web apps, nothing else.
Add-RoleAssignment $spId "AcrPush" $acrId
foreach ($webApp in @($devApp, $stagingApp)) {
    $webAppId = Invoke-Az webapp show --resource-group $resourceGroup --name $webApp --query id -o tsv
    Add-RoleAssignment $spId "Website Contributor" $webAppId
}

# Trust GitHub's OIDC tokens for: pushes to the branch (build job) and the dev/staging environments (deploy jobs).
$subjects = [ordered]@{
    "github-branch-$Branch" = "repo:$($SubjectRepo):ref:refs/heads/$Branch"
    "github-env-dev"        = "repo:$($SubjectRepo):environment:dev"
    "github-env-staging"    = "repo:$($SubjectRepo):environment:staging"
}
$existing = Invoke-Az ad app federated-credential list --id $appId --query "[].name" -o tsv
$tempFile = Join-Path ([IO.Path]::GetTempPath()) "federated-credential.json"
foreach ($name in $subjects.Keys) {
    if ($existing -contains $name) {
        Invoke-Az ad app federated-credential delete --id $appId --federated-credential-id $name --output none
    }
    @{
        name      = $name
        issuer    = "https://token.actions.githubusercontent.com"
        subject   = $subjects[$name]
        audiences = @("api://AzureADTokenExchange")
    } | ConvertTo-Json | Set-Content -Path $tempFile -Encoding ascii
    Invoke-Az ad app federated-credential create --id $appId --parameters "@$tempFile" --output none
}
Remove-Item $tempFile

Write-Host ""
Write-Host "=================================================================="
Write-Host " Done. Add these to GitHub: repo > Settings > Secrets and variables > Actions"
Write-Host "=================================================================="
Write-Host " Secrets tab:"
Write-Host "   AZURE_CLIENT_ID       = $appId"
Write-Host "   AZURE_TENANT_ID       = $tenantId"
Write-Host "   AZURE_SUBSCRIPTION_ID = $subscriptionId"
Write-Host " Variables tab:"
Write-Host "   ACR_NAME              = $acrName"
Write-Host "   DEV_WEBAPP_NAME       = $devApp"
Write-Host "   STAGING_WEBAPP_NAME   = $stagingApp"
Write-Host ""
Write-Host " Then create two environments (Settings > Environments): 'dev' and 'staging'."
Write-Host " On 'staging', tick 'Required reviewers' and add yourself."
Write-Host "=================================================================="
