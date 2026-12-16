<#
.SYNOPSIS
    Creates the Azure resources for the dev and staging environments.

.DESCRIPTION
    Creates:
      - 1 resource group
      - 1 Azure Container Registry (shared by both environments)
      - 1 Linux App Service Plan
      - 1 Web App for Containers per environment (dev, staging)

    Run once, after `az login`:
      ./azure/setup-azure.ps1

    Then, once the GitHub repository exists, run setup-github-identity.ps1
    to let GitHub Actions deploy to these resources.

.PARAMETER AppName
    Short lowercase name (letters and digits only) used to name the resources.
.PARAMETER Location
    Azure region.
#>
param(
    [string]$AppName = "multienv",
    [string]$Location = "austriaeast",
    [string]$PlanSku = "B1"
)

$ErrorActionPreference = "Stop"

if ($AppName -notmatch '^[a-z0-9]{3,20}$') {
    throw "AppName must be 3-20 lowercase letters or digits (it is used in the container registry name)."
}

function Invoke-Az {
    # Runs an az command and stops the script if it fails.
    $output = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed." }
    return $output
}

function Add-RoleAssignment($PrincipalId, $Role, $Scope) {
    # New identities can take a minute to reach Azure RBAC, so retry.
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
$planName      = "plan-$AppName"

$subscriptionId = Invoke-Az account show --query id -o tsv
Write-Host "Using subscription $subscriptionId"

# The script can be re-run: it reuses the resource group and registry from an earlier run.
if ((Invoke-Az group exists --name $resourceGroup) -eq "true") {
    Write-Host "Reusing resource group $resourceGroup."
} else {
    Write-Host "Creating resource group $resourceGroup..."
    Invoke-Az group create --name $resourceGroup --location $Location --output none
}

# Global names (registry, web apps) must be unique across Azure, so add a random suffix.
$acrName = Invoke-Az acr list --resource-group $resourceGroup --query "[0].name" -o tsv
if ($acrName) {
    Write-Host "Reusing container registry $acrName."
    $suffix = $acrName.Substring("$($AppName)acr".Length)
} else {
    $suffix  = Get-Random -Minimum 10000 -Maximum 99999
    $acrName = "$($AppName)acr$suffix"
    Write-Host "Creating container registry $acrName..."
    Invoke-Az acr create --resource-group $resourceGroup --name $acrName --sku Basic --location $Location --output none
}
$acrId = Invoke-Az acr show --name $acrName --query id -o tsv

$environments = [ordered]@{
    dev     = @{ WebApp = "$AppName-dev-$suffix";     AspNetEnv = "Development" }
    staging = @{ WebApp = "$AppName-staging-$suffix"; AspNetEnv = "Staging" }
}

if (Invoke-Az appservice plan list --resource-group $resourceGroup --query "[?name=='$planName'].name" -o tsv) {
    Write-Host "Reusing App Service plan $planName."
} else {
    Write-Host "Creating App Service plan $planName ($PlanSku, Linux, $Location)..."
    Invoke-Az appservice plan create --resource-group $resourceGroup --name $planName --is-linux --sku $PlanSku `
        --location $Location --output none
}

foreach ($envName in $environments.Keys) {
    $webApp    = $environments[$envName].WebApp
    $aspNetEnv = $environments[$envName].AspNetEnv
    if (Invoke-Az webapp list --resource-group $resourceGroup --query "[?name=='$webApp'].name" -o tsv) {
        Write-Host "Reusing web app $webApp ($envName)."
    } else {
        Write-Host "Creating web app $webApp ($envName, ASPNETCORE_ENVIRONMENT=$aspNetEnv)..."
        # Start with a public sample image; the pipeline replaces it with ours.
        Invoke-Az webapp create --resource-group $resourceGroup --plan $planName --name $webApp `
            --container-image-name "mcr.microsoft.com/dotnet/samples:aspnetapp" --https-only true `
            --tags "environment=$envName" --output none
    }

    Invoke-Az webapp config appsettings set --resource-group $resourceGroup --name $webApp `
        --settings "ASPNETCORE_ENVIRONMENT=$aspNetEnv" "WEBSITES_PORT=8080" --output none

    # Let the web app pull from the registry with its own managed identity (no registry passwords).
    $principalId = Invoke-Az webapp identity assign --resource-group $resourceGroup --name $webApp --query principalId -o tsv
    Add-RoleAssignment $principalId "AcrPull" $acrId
    $webAppId = Invoke-Az webapp show --resource-group $resourceGroup --name $webApp --query id -o tsv
    Invoke-Az resource update --ids "$webAppId/config/web" --set properties.acrUseManagedIdentityCreds=true --output none
}

Write-Host ""
Write-Host "=================================================================="
Write-Host " Azure resources created in $resourceGroup"
Write-Host "   Container registry : $acrName"
Write-Host "   Dev web app        : https://$($environments.dev.WebApp).azurewebsites.net"
Write-Host "   Staging web app    : https://$($environments.staging.WebApp).azurewebsites.net"
Write-Host ""
Write-Host " Next, once the GitHub repo exists:"
Write-Host "   ./azure/setup-github-identity.ps1 -GitHubRepo your-user/your-repo"
Write-Host "=================================================================="
