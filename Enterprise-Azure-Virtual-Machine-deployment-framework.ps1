<#
.SYNOPSIS
    Enterprise Azure Virtual Machine deployment framework.

.DESCRIPTION
    Interactive, modular Azure VM deployment using Az PowerShell. Performs first-run Azure CLI setup/version checks.
    Numbered workflow:
      1. First-run detection and local setup-state management
      2. Azure CLI installation, version comparison and optional upgrade
      3. Az PowerShell module detection, installation/update and validation
      4. Required dependency validation
      5. Azure sign-in and subscription selection
      6. Azure region/location discovery
      7. Mandatory governance tags
      8. Resource Group selection/creation
      9. VNet selection/creation
     10. Subnet selection/creation
     11. NSG selection/creation
     12. Public IP selection/creation (or none)
     13. NIC selection/creation
     14. VM identity and administrator credentials
     15. Marketplace image discovery (vendor category, offers, SKUs; latest version automatically selected)
     16. VM size discovery for the selected region
     17. Availability Set or Availability Zone selection
     18. Guest OS selection
     19. Deployment review and approval
     20. VM configuration and deployment
     21. Governance tagging
     22. Optional Windows AD domain join
     23. Optional OS-specific Custom Script Extension
     24. Post-deployment validation
     25. Deployment summary and report export

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Path\To\Azure_VM_Deployment_Framework_v3_Complete_FINAL.ps1"

    Replace the example path with the full path where you saved this script.

.NOTES
    Developed by: Ashadeep Parida
    Development basis: Prepared based on the project requirements.

    DISCLAIMER / USE AT YOUR OWN RISK:
    This script is provided as-is. If you use this script, you do so at your own risk.
    Test it thoroughly in a non-production/test environment before using it in your
    organization or any production environment. Review and validate all operations,
    permissions, security settings, Azure costs, policies and deployment choices first.
    The author is not responsible for any loss, damage, outage, unexpected charges,
    data loss or other consequences resulting from use or modification of this script.

    PowerShell 5.1+; PowerShell 7 recommended.
    Required tools: Azure CLI and Az.Accounts, Az.Resources, Az.Compute, Az.Network, Az.Storage.
    Run using an identity with permissions on the target subscription/resources.
    The script does not bypass Azure Policy or create RBAC role assignments.
    Marketplace image discovery is regional and grouped by Microsoft, Red Hat, and other publishers.
    Third-party offers can include licensed appliances that require vendor-specific configuration,
    Marketplace plan acceptance, or multiple NICs; this generic workflow does not guarantee support
    for every appliance image. Review the publisher's deployment requirements before production use.
    The selected image version is set to latest and resolved by Azure at deployment time.
    Boot diagnostics uses a dedicated Standard_LRS StorageV2 account named
    bootdignostic + normalized VM name (subject to Azure's 24-character limit).
    AD DS domain join and OS-specific Custom Script Extension are optional and default to No.
    VNet/subnet CIDR validation in this framework currently supports IPv4 prefixes.
    Marketplace image and VM size availability varies by region, subscription,
    quota, offer eligibility and Azure capacity. The lists are live API results,
    not a guarantee that deployment will succeed.
#>

$ErrorActionPreference = "Stop"

# Reports are written beside the script in a Reports folder.
$ScriptRootDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
$ReportFolder = Join-Path -Path $ScriptRootDir -ChildPath "Reports"
$SkipAzModuleUpdatePrompt = $false

# ------------------------------ Helpers ------------------------------

function Write-Section {
    param([Parameter(Mandatory)][string]$Title)
    Write-Host "`n============================================================" -ForegroundColor Cyan
    Write-Host " $Title" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
}

function Read-RequiredString {
    param([Parameter(Mandatory)][string]$Prompt)
    do {
        $value = (Read-Host $Prompt).Trim()
        if ([string]::IsNullOrWhiteSpace($value)) { Write-Warning 'This value is required.' }
    } while ([string]::IsNullOrWhiteSpace($value))
    return $value
}

function Read-YesNo {
    param([Parameter(Mandatory)][string]$Prompt, [bool]$DefaultNo = $true)
    $hint = if ($DefaultNo) { '[y/N]' } else { '[Y/n]' }
    while ($true) {
        $answer = (Read-Host "$Prompt $hint").Trim()
        if ([string]::IsNullOrWhiteSpace($answer)) { return (-not $DefaultNo) }
        if ($answer -match '^(y|yes)$') { return $true }
        if ($answer -match '^(n|no)$') { return $false }
        Write-Warning 'Please enter Y or N.'
    }
}

function Get-ValidatedAdminPassword {
    param([string]$OperatingSystem = 'Windows')

    while ($true) {
        $secure = Read-Host 'Enter local administrator password' -AsSecureString
        $ptr = [IntPtr]::Zero
        try {
            $ptr = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($secure)
            $length = $secure.Length
            $hasUpper = $false
            $hasLower = $false
            $hasDigit = $false
            $hasSpecial = $false
            $hasControl = $false

            for ($i = 0; $i -lt $length; $i++) {
                $code = [Runtime.InteropServices.Marshal]::ReadInt16($ptr, $i * 2)
                $ch = [char]$code
                if ([char]::IsControl($ch)) { $hasControl = $true }
                if ([char]::IsUpper($ch)) { $hasUpper = $true }
                elseif ([char]::IsLower($ch)) { $hasLower = $true }
                elseif ([char]::IsDigit($ch)) { $hasDigit = $true }
                elseif (-not [char]::IsControl($ch)) { $hasSpecial = $true }
            }

            $complexity = 0
            foreach ($flag in @($hasUpper, $hasLower, $hasDigit, $hasSpecial)) { if ($flag) { $complexity++ } }
            # Azure VM password policy: 8-123 characters, at least 3 of 4 classes, no controls.
            $valid = ($length -ge 8 -and $length -le 123 -and $complexity -ge 3 -and -not $hasControl)
            if ($valid) {
                Write-Host '[PASS] Administrator password length and complexity validated.' -ForegroundColor Green
                return $secure
            }

            Write-Warning 'Password rejected. Use 8-123 characters, at least 3 of uppercase/lowercase/digit/special, and no control characters.'
            $secure.Dispose()
        }
        finally {
            if ($ptr -ne [IntPtr]::Zero) {
                [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr)
            }
        }
    }
}

function Test-AdminUsername {
    param([Parameter(Mandatory)][string]$Username, [string]$OperatingSystem = 'Windows')
    if ([string]::IsNullOrWhiteSpace($Username)) { throw 'Administrator username cannot be empty.' }
    if ($Username.Length -gt 20) { throw 'VM administrator username must not exceed 20 characters.' }
    if ($Username -notmatch '^[A-Za-z][A-Za-z0-9_-]*$') { throw 'Administrator username must start with a letter and contain only letters, numbers, underscore or hyphen.' }
    $blocked = @('administrator','admin','admin1','admin2','guest','root','user','user1','user2','user3','user4','user5','test','test1','test2','test3','owner','backup','support','sys','sql','server','console','aspnet','actuser','adm','david','john','video','1','123','a','support_388945a0')
    if ($OperatingSystem -eq 'Windows' -and $blocked -contains $Username.ToLowerInvariant()) {
        throw "The administrator username '$Username' is blocked by Azure/Windows VM provisioning policy. Choose a different username."
    }
    Write-Host "[PASS] Administrator username '$Username' validated." -ForegroundColor Green
}

function Get-BootDiagnosticsStorageAccountName {
    param([Parameter(Mandatory)][string]$VMName)
    $prefix = 'bootdignostic'
    $normalizedVmName = ($VMName.ToLowerInvariant() -replace '[^a-z0-9]', '')
    if ([string]::IsNullOrWhiteSpace($normalizedVmName)) {
        throw "VM name '$VMName' cannot be converted into a valid storage-account suffix."
    }
    if ($normalizedVmName.Length -gt (24 - $prefix.Length)) {
        throw "VM name '$VMName' normalizes to '$normalizedVmName' ($($normalizedVmName.Length) characters). The required storage account name '$prefix' + VMName exceeds Azure's 24-character limit. Use a VM name whose normalized form is at most $((24 - $prefix.Length)) characters."
    }
    return "$prefix$normalizedVmName"
}

function Get-BootDiagnosticsStorageAccount {
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$Location,
        [hashtable]$Tags = @{}
    )

    $storageName = Get-BootDiagnosticsStorageAccountName -VMName $VMName
    Write-Host "Required boot diagnostics storage account: $storageName" -ForegroundColor Cyan

    # Reuse an account with the exact name only if it belongs to this subscription and is compatible.
    $existing = @(Get-AzStorageAccount -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue | Where-Object { $_.StorageAccountName -eq $storageName })
    if ($existing.Count -eq 0) {
        $existing = @(Get-AzStorageAccount -ErrorAction Stop | Where-Object { $_.StorageAccountName -eq $storageName })
    }
    if ($existing.Count -gt 0) {
        $account = $existing | Select-Object -First 1
        if ($account.Location -ne $Location) {
            throw "Storage account '$storageName' already exists in '$($account.Location)', but the VM is being deployed in '$Location'. Boot diagnostics custom storage must be in the same region."
        }
        if ($account.Sku.Name -notlike 'Standard_*' -or $account.Kind -notin @('StorageV2','Storage')) {
            throw "Existing storage account '$storageName' is not a compatible Standard StorageV2/Storage account for boot diagnostics."
        }
        Write-Host "Reusing existing compatible boot diagnostics storage account: $storageName" -ForegroundColor Green
        return $account
    }

    try {
        $account = New-AzStorageAccount -ResourceGroupName $ResourceGroupName -Name $storageName `
            -Location $Location -SkuName Standard_LRS -Kind StorageV2 `
            -EnableHttpsTrafficOnly $true -MinimumTlsVersion TLS1_2 `
            -AllowBlobPublicAccess $false -Tag $Tags -ErrorAction Stop
        Write-Host "Created boot diagnostics storage account: $storageName" -ForegroundColor Green
        return $account
    }
    catch {
        throw "Could not create required boot diagnostics storage account '$storageName'. Azure storage names are globally unique; the name may already be taken, or your identity may lack storage-account permissions. Azure error: $($_.Exception.Message)"
    }
}

function Read-MenuSelection {
    param(
        [Parameter(Mandatory)][int]$Minimum,
        [Parameter(Mandatory)][int]$Maximum,
        [Parameter(Mandatory)][string]$Prompt
    )
    while ($true) {
        $raw = Read-Host $Prompt
        $number = 0
        if ([int]::TryParse($raw, [ref]$number) -and $number -ge $Minimum -and $number -le $Maximum) {
            return $number
        }
        Write-Warning "Enter a number from $Minimum to $Maximum."
    }
}

function Select-FromList {
    param(
        [Parameter(Mandatory)][array]$Items,
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][scriptblock]$Display
    )
    if ($Items.Count -eq 0) { throw "No items available for selection: $Prompt" }
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ("{0,4}. {1}" -f ($i + 1), (& $Display $Items[$i]))
    }
    $index = Read-MenuSelection -Minimum 1 -Maximum $Items.Count -Prompt $Prompt
    return $Items[$index - 1]
}

function Test-ResourceLocation {
    param([Parameter(Mandatory)]$Resource, [Parameter(Mandatory)][string]$Location, [string]$Type = 'Resource')
    if ($Resource.Location -and $Resource.Location -ne $Location) {
        throw "$Type '$($Resource.Name)' is in '$($Resource.Location)', not '$Location'."
    }
}

function Add-OrMergeTags {
    param([string]$ResourceId, [hashtable]$Tags)
    if (-not [string]::IsNullOrWhiteSpace($ResourceId)) {
        Update-AzTag -ResourceId $ResourceId -Tag $Tags -Operation Merge -ErrorAction Stop | Out-Null
    }
}

function Get-CurrentAzModuleVersion {
    $m = Get-Module -ListAvailable -Name Az -ErrorAction SilentlyContinue |
        Sort-Object Version -Descending | Select-Object -First 1
    if ($m) { return $m.Version.ToString() }
    $components = @(Get-Module -ListAvailable -Name Az.* -ErrorAction SilentlyContinue)
    if ($components.Count -gt 0) {
        $versions = ($components | Select-Object -ExpandProperty Version -Unique | ForEach-Object { $_.ToString() }) -join ', '
        return "Az rollup not installed; Az component modules detected (versions: $versions)"
    }
    return 'Not installed'
}

function Get-SetupStatePath {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $HOME }
    $folder = Join-Path $base 'AzureVMDeploymentFramework'
    if (-not (Test-Path $folder)) { New-Item -Path $folder -ItemType Directory -Force | Out-Null }
    return (Join-Path $folder 'setup.json')
}

function Get-SetupState {
    $path = Get-SetupStatePath
    if (Test-Path $path) {
        try { return (Get-Content -Path $path -Raw | ConvertFrom-Json) } catch {
            Write-Warning "Setup-state file exists but cannot be read. It will be recreated after successful checks. Path: $path"
        }
    }
    return $null
}

function Save-SetupState {
    param([string]$CliVersion, [string]$AzVersion)
    $path = Get-SetupStatePath
    [pscustomobject]@{
        SetupCompleted = $true
        CompletedOn = (Get-Date).ToString('o')
        ComputerName = $env:COMPUTERNAME
        PowerShellVersion = $PSVersionTable.PSVersion.ToString()
        AzureCliVersion = $CliVersion
        AzPowerShellVersion = $AzVersion
    } | ConvertTo-Json -Depth 4 | Set-Content -Path $path -Encoding UTF8
    Write-Host "Initial setup state saved: $path" -ForegroundColor Green
}

function Get-AzureCliVersion {
    $command = Get-Command az -ErrorAction SilentlyContinue
    if (-not $command) { return $null }
    try {
        $json = (& az version --output json 2>$null | Out-String) | ConvertFrom-Json
        if ($json.'azure-cli') { return [string]$json.'azure-cli' }
    } catch { }
    return 'Installed; version could not be parsed'
}

function Install-AzureCli {
    Write-Host 'Azure CLI is not detected. The first-run setup will attempt installation.' -ForegroundColor Cyan
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) {
        throw 'Azure CLI is missing and WinGet is unavailable. Install Azure CLI using Microsoft''s official Windows installer, reopen PowerShell, and rerun this script: https://learn.microsoft.com/cli/azure/install-azure-cli-windows'
    }
    & $winget.Source install --id Microsoft.AzureCLI --exact --source winget --accept-package-agreements --accept-source-agreements
    if ($LASTEXITCODE -ne 0) { throw "WinGet Azure CLI installation failed with exit code $LASTEXITCODE." }
    Write-Warning 'Azure CLI installation was requested. Close and reopen PowerShell so PATH changes are loaded, then rerun the script.'
    exit
}

function Get-LatestAzureCliVersion {
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) { return $null }
    try {
        $output = & $winget.Source show --id Microsoft.AzureCLI --exact --source winget 2>$null | Out-String
        $match = [regex]::Match($output, '(?im)^\s*Version:\s*([0-9]+(?:\.[0-9]+){1,3})\s*$')
        if ($match.Success) { return $match.Groups[1].Value }
    } catch { }
    return $null
}

function Test-AndPrepareAzureCli {
    Write-Section 'STEP 2 - AZURE CLI INSTALLATION AND VERSION CHECK'
    $version = Get-AzureCliVersion
    if (-not $version) {
        Install-AzureCli
    }
    Write-Host "Installed Azure CLI version: $version"
    $latestVersion = Get-LatestAzureCliVersion
    if ($latestVersion) {
        Write-Host "Latest Azure CLI version reported by WinGet: $latestVersion"
        try {
            $installedComparable = [version]($version -replace '[^0-9.]','')
            $latestComparable = [version]$latestVersion
        } catch {
            $installedComparable = $null
            $latestComparable = $null
        }
        if ($installedComparable -and $latestComparable -and $latestComparable -gt $installedComparable) {
            Write-Warning "Azure CLI update recommended: installed $version; available $latestVersion."
            $updateNeeded = $true
        } else {
            Write-Host 'Azure CLI is at the latest version reported by WinGet; no update is currently required.' -ForegroundColor Green
            $updateNeeded = $false
        }
    } else {
        Write-Warning 'Could not determine the latest Azure CLI version automatically. The installed version was detected, but update availability could not be confirmed.'
        $updateNeeded = $true
    }

    if ($updateNeeded) {
        if (Read-YesNo -Prompt 'Update Azure CLI now? Select N to skip the update and continue with the installed version.' -DefaultNo:$true) {
            & az upgrade --yes
            if ($LASTEXITCODE -ne 0) { throw "Azure CLI upgrade failed with exit code $LASTEXITCODE. Resolve the CLI update or rerun and skip only if the installed CLI is acceptable." }
            Write-Host 'Azure CLI upgrade completed. Restart PowerShell if the CLI executable was replaced.' -ForegroundColor Green
            if (Read-YesNo -Prompt 'Exit now and reopen PowerShell to use the updated Azure CLI?' -DefaultNo:$false) { exit }
            $version = Get-AzureCliVersion
            Write-Host "Azure CLI version detected after upgrade: $version"
        } else {
            Write-Warning 'Azure CLI update skipped by user. Continuing with the installed CLI version.'
        }
    }
    return $version
}

function Update-AzModulesIfRequested {
    Write-Section 'STEP 3 - AZURE POWERSHELL (AZ) MODULE READINESS'
    $installedVersion = Get-CurrentAzModuleVersion
    Write-Host "Installed Az module status: $installedVersion"
    Write-Host 'RECOMMENDATION: Use a consistent, current Az module installation. Test module updates in a controlled workstation/automation image before enterprise rollout.' -ForegroundColor Cyan

    $loadedAz = @(Get-Module -Name Az,Az.* -ErrorAction SilentlyContinue)
    if ($loadedAz.Count -gt 0) {
        Write-Warning 'One or more Az modules are already loaded in this PowerShell process. The script will not attempt an in-session module update.'
        $loadedAz | Select-Object Name, Version, Path | Format-Table -AutoSize | Out-Host
        throw 'Close all PowerShell/Windows Terminal/VS Code sessions that have Az modules loaded. Start a fresh PowerShell session and rerun this script.'
    }

    $required = @('Az.Accounts','Az.Resources','Az.Compute','Az.Network','Az.Storage')
    $missing = @($required | Where-Object { -not (Get-Module -ListAvailable -Name $_ -ErrorAction SilentlyContinue) })
    if ($missing.Count -gt 0) {
        Write-Host "Missing required Az modules: $($missing -join ', ')" -ForegroundColor Cyan
        if (-not (Read-YesNo -Prompt 'Install the required Az PowerShell modules now?' -DefaultNo:$false)) {
            throw 'Required Az PowerShell modules are missing. Cannot continue with VM deployment.'
        }
        foreach ($name in $missing) {
            Install-Module -Name $name -Repository PSGallery -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        }
        Write-Warning 'Required modules were installed. Restart PowerShell and rerun the script to ensure a clean module load.'
        exit
    }

    if ($SkipAzModuleUpdatePrompt) {
        Write-Host 'Az module update prompt skipped by parameter. Existing required modules will still be validated.' -ForegroundColor Cyan
        return $installedVersion
    }

    if (Read-YesNo -Prompt 'Check for and install the latest Az rollup module now? (Optional; takes longer)' -DefaultNo:$true) {
        if (-not (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force -ErrorAction Stop | Out-Null
        }
        Install-Module -Name Az -Repository PSGallery -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        Write-Host "Az PowerShell installation/update completed. Detected status: $(Get-CurrentAzModuleVersion)" -ForegroundColor Green
        Write-Warning 'Restart PowerShell before deployment so the newly installed Az components are loaded consistently.'
        if (Read-YesNo -Prompt 'Exit now and reopen PowerShell before continuing?' -DefaultNo:$false) { exit }
        throw 'A module installation/update was performed. For safety, restart PowerShell and rerun this script; deployment is stopped in this session.'
    }
    Write-Warning 'Az rollup update skipped by user. Continuing with required Az modules.'
    return $installedVersion
}

function Import-RequiredModules {
    Write-Section 'STEP 4 - REQUIRED AZ MODULE VALIDATION'
    $required = @('Az.Accounts','Az.Resources','Az.Compute','Az.Network','Az.Storage')
    foreach ($name in $required) {
        $available = @(Get-Module -ListAvailable -Name $name -ErrorAction SilentlyContinue)
        if ($available.Count -eq 0) {
            throw "Required module '$name' is missing. Install it using: Install-Module $name -Scope CurrentUser -Repository PSGallery"
        }
        $selected = $available | Sort-Object Version -Descending | Select-Object -First 1
        Import-Module $name -RequiredVersion $selected.Version -ErrorAction Stop
        Write-Host ("{0} : {1}" -f $name, $selected.Version)
    }
    $cliVersion = Get-AzureCliVersion
    if (-not $cliVersion) { throw 'Azure CLI is not available in PATH. Close and reopen PowerShell after installing Azure CLI, then rerun.' }
    Write-Host "Azure CLI validated: $cliVersion" -ForegroundColor Green
}

function Initialize-DeploymentPrerequisites {
    Write-Section 'STEP 1 - FIRST-RUN DETECTION AND INITIAL SETUP'
    $state = Get-SetupState
    if ($state -and $state.SetupCompleted) {
        Write-Host "Previous setup completed on: $($state.CompletedOn)"
    } else {
        Write-Host 'No completed setup record was found on this workstation.' -ForegroundColor Cyan
    }

    $firstRun = Read-YesNo -Prompt 'Is this the first time you are running the Azure VM Deployment Framework?' -DefaultNo:([bool]($state -and $state.SetupCompleted))
    if ($firstRun) {
        Write-Host 'First-run setup selected. Azure CLI and required Az PowerShell modules will be checked and installed if missing.' -ForegroundColor Cyan
    } else {
        Write-Host 'Existing-run mode selected. The script will verify installed tools and recommend available updates.' -ForegroundColor Cyan
    }

    $cliVersion = Test-AndPrepareAzureCli
    $azVersion = Update-AzModulesIfRequested
    Import-RequiredModules
    Save-SetupState -CliVersion $cliVersion -AzVersion (Get-CurrentAzModuleVersion)
}

function Connect-AzureAndSelectSubscription {
    Write-Section 'STEP 5 - AZURE AUTHENTICATION AND SUBSCRIPTION SELECTION'
    try {
        Connect-AzAccount -ErrorAction Stop | Out-Null
    } catch {
        Write-Warning "Interactive sign-in failed: $($_.Exception.Message)"
        Connect-AzAccount -UseDeviceAuthentication -ErrorAction Stop | Out-Null
    }

    $subscriptions = @(Get-AzSubscription | Where-Object State -eq 'Enabled' | Sort-Object Name)
    if ($subscriptions.Count -eq 0) { throw 'No enabled Azure subscriptions are available.' }

    $sub = Select-FromList -Items $subscriptions -Prompt 'Select subscription number' -Display {
        param($s) "$($s.Name) | $($s.Id) | $($s.State)"
    }
    Set-AzContext -SubscriptionId $sub.Id -ErrorAction Stop | Out-Null
    return $sub
}

function Select-AzureLocation {
    Write-Section 'STEP 6 - AZURE REGIONS AND LOCATIONS'
    $locations = @(Get-AzLocation | Where-Object { $_.RegionType -eq 'Physical' } | Sort-Object DisplayName)
    if ($locations.Count -eq 0) { $locations = @(Get-AzLocation | Sort-Object DisplayName) }
    if ($locations.Count -eq 0) { throw 'Azure did not return any deployment regions for the current subscription.' }
    Write-Host "Azure locations returned for this context: $($locations.Count)"

    while ($true) {
        $selected = Select-FromList -Items $locations -Prompt 'Select deployment region number' -Display {
            param($l) "$($l.DisplayName) [$($l.Location)]"
        }

        Write-Host "`n---------------- SELECTED DEPLOYMENT REGION ----------------" -ForegroundColor Cyan
        Write-Host "Region display name : $($selected.DisplayName)" -ForegroundColor White
        Write-Host "Azure location code : $($selected.Location)" -ForegroundColor White
        Write-Host "Region type         : $($selected.RegionType)" -ForegroundColor White
        Write-Host "Region category     : $($selected.RegionCategory)" -ForegroundColor White
        Write-Host "Geography           : $($selected.GeographyGroup)" -ForegroundColor White
        Write-Host "Physical location   : $($selected.PhysicalLocation)" -ForegroundColor White
        $paired = @($selected.PairedRegion | ForEach-Object { if ($_.Name) { $_.Name } else { [string]$_ } }) -join ', '
        if (-not [string]::IsNullOrWhiteSpace($paired)) { Write-Host "Paired region(s)    : $paired" -ForegroundColor White }
        Write-Host '------------------------------------------------------------' -ForegroundColor Cyan

        if (Read-YesNo -Prompt "Proceed with region '$($selected.DisplayName)' [$($selected.Location)]?" -DefaultNo:$true) {
            Write-Host "[CONFIRMED] Deployment region: $($selected.Location)" -ForegroundColor Green
            return $selected.Location
        }
        Write-Host 'Region not confirmed. Please select a deployment region again.' -ForegroundColor Cyan
    }
}

function Get-GovernanceTags {
    Write-Section 'STEP 7 - MANDATORY GOVERNANCE TAGS'
    $tags = @{
        ApplicationName        = Read-RequiredString 'Application Name'
        ApplicationOwnerEmail  = Read-RequiredString 'Application Owner Email'
        ApplicationTeamDL      = Read-RequiredString 'Application Team Distribution List'
        VMOwnerName            = Read-RequiredString 'VM Owner Name'
        VMOwnerEmail           = Read-RequiredString 'VM Owner Email'
        InfraOwnerDL           = Read-RequiredString 'Infrastructure Owner Distribution List'
        SubscriptionOwnerEmail = Read-RequiredString 'Subscription Owner Email'
        Criticality            = Read-RequiredString 'Criticality (Critical/High/Medium/Low)'
        Environment            = Read-RequiredString 'Environment (Prod/NonProd/Dev/Test)'
        CostCenter             = Read-RequiredString 'Cost Center'
    }
    foreach ($entry in $tags.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace([string]$entry.Value)) { throw "Tag '$($entry.Key)' cannot be empty." }
    }
    return $tags
}

function Get-OrCreateResourceGroup {
    param([string]$Location, [hashtable]$Tags)
    Write-Section 'STEP 8 - RESOURCE GROUP'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Use existing Resource Group  2. Create new Resource Group'
    if ($choice -eq 1) {
        $groups = @(Get-AzResourceGroup | Sort-Object ResourceGroupName)
        if ($groups.Count -eq 0) { throw 'No Resource Groups found in the selected subscription.' }
        $rg = Select-FromList -Items $groups -Prompt 'Select Resource Group number' -Display {
            param($g) "$($g.ResourceGroupName) | $($g.Location)"
        }
        if ($rg.Location -ne $Location) { throw "Selected Resource Group region '$($rg.Location)' differs from selected VM region '$Location'." }
        return $rg
    }
    $name = Read-RequiredString 'New Resource Group name'
    if (Get-AzResourceGroup -Name $name -ErrorAction SilentlyContinue) { throw "Resource Group '$name' already exists." }
    return New-AzResourceGroup -Name $name -Location $Location -Tag $Tags -ErrorAction Stop
}

function ConvertTo-IPv4CidrRange {
    param([Parameter(Mandatory)][string]$Cidr)

    if ($Cidr -notmatch '^(?<Address>\d{1,3}(?:\.\d{1,3}){3})/(?<Prefix>\d{1,2})$') {
        throw "Invalid IPv4 CIDR notation '$Cidr'. Expected format: 10.10.1.0/24."
    }

    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($Matches.Address, [ref]$ip) -or
        $ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "Invalid IPv4 address in CIDR '$Cidr'."
    }

    $prefix = [int]$Matches.Prefix
    if ($prefix -lt 0 -or $prefix -gt 32) {
        throw "Invalid IPv4 prefix length in '$Cidr'. Prefix must be between 0 and 32."
    }

    $bytes = $ip.GetAddressBytes()
    $number = ([uint64]$bytes[0] * 16777216) +
              ([uint64]$bytes[1] * 65536) +
              ([uint64]$bytes[2] * 256) +
              [uint64]$bytes[3]

    $blockSize = [uint64][math]::Pow(2, (32 - $prefix))
    $start = [uint64]([math]::Floor($number / [double]$blockSize) * $blockSize)
    $end = [uint64]($start + $blockSize - 1)

    if ($number -ne $start) {
        throw "CIDR '$Cidr' is not aligned to its network boundary. Use the network address for the specified prefix."
    }

    return [pscustomobject]@{ Start = $start; End = $end; Prefix = $prefix; Cidr = $Cidr }
}

function Test-IPv4CidrContained {
    param(
        [Parameter(Mandatory)][string]$VNetPrefix,
        [Parameter(Mandatory)][string]$SubnetPrefix
    )

    $vnetRange = ConvertTo-IPv4CidrRange -Cidr $VNetPrefix
    $subnetRange = ConvertTo-IPv4CidrRange -Cidr $SubnetPrefix

    return ($subnetRange.Start -ge $vnetRange.Start -and
            $subnetRange.End -le $vnetRange.End)
}

function Test-IPv4CidrOverlap {
    param(
        [Parameter(Mandatory)][string]$PrefixA,
        [Parameter(Mandatory)][string]$PrefixB
    )

    $a = ConvertTo-IPv4CidrRange -Cidr $PrefixA
    $b = ConvertTo-IPv4CidrRange -Cidr $PrefixB
    return ($a.Start -le $b.End -and $b.Start -le $a.End)
}

function Get-OrCreateVNet {
    param([string]$Location, [string]$ResourceGroupName, [hashtable]$Tags)
    Write-Section 'STEP 9 - VIRTUAL NETWORK'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Use existing VNet  2. Create new VNet'

    if ($choice -eq 1) {
        $vnets = @(Get-AzVirtualNetwork | Where-Object Location -eq $Location)
        if ($vnets.Count -eq 0) { throw "No Virtual Networks found in region '$Location'." }
        $vnet = Select-FromList -Items $vnets -Prompt 'Select VNet number' -Display {
            param($v) "$($v.Name) | RG: $($v.ResourceGroupName) | Address space: $($v.AddressSpace.AddressPrefixes -join ',')"
        }
        Test-ResourceLocation -Resource $vnet -Location $Location -Type 'VNet'
        return $vnet
    }

    $name = Read-RequiredString 'New VNet name'
    if (Get-AzVirtualNetwork -Name $name -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue) {
        throw "VNet '$name' already exists in Resource Group '$ResourceGroupName'."
    }

    while ($true) {
        $address = Read-RequiredString 'VNet address space (example 10.10.0.0/16)'
        try {
            $null = ConvertTo-IPv4CidrRange -Cidr $address
            break
        } catch {
            Write-Warning $_.Exception.Message
        }
    }

    while ($true) {
        $subnetName = Read-RequiredString 'Initial subnet name'
        $subnetPrefix = Read-RequiredString 'Initial subnet prefix (example 10.10.1.0/24)'
        try {
            if (-not (Test-IPv4CidrContained -VNetPrefix $address -SubnetPrefix $subnetPrefix)) {
                Write-Warning "Subnet '$subnetPrefix' is outside VNet address space '$address'. Enter a subnet contained within the VNet."
                continue
            }
            break
        } catch {
            Write-Warning $_.Exception.Message
        }
    }

    $subnet = New-AzVirtualNetworkSubnetConfig -Name $subnetName -AddressPrefix $subnetPrefix
    Write-Host "VNet CIDR '$address' and subnet CIDR '$subnetPrefix' validated." -ForegroundColor Green
    return New-AzVirtualNetwork -Name $name -ResourceGroupName $ResourceGroupName -Location $Location `
        -AddressPrefix $address -Subnet $subnet -Tag $Tags -ErrorAction Stop
}

function Get-OrCreateSubnet {
    param($VNet)
    Write-Section 'STEP 10 - SUBNET'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Use existing subnet  2. Create new subnet'
    if ($choice -eq 1) {
        $subnets = @($VNet.Subnets)
        if ($subnets.Count -eq 0) { throw "No subnets found in VNet '$($VNet.Name)'." }
        return Select-FromList -Items $subnets -Prompt 'Select subnet number' -Display {
            param($s) "$($s.Name) | $($s.AddressPrefix -join ',')"
        }
    }

    $name = Read-RequiredString 'New subnet name'
    if (@($VNet.Subnets | Where-Object Name -eq $name).Count -gt 0) {
        throw "Subnet '$name' already exists in VNet '$($VNet.Name)'."
    }

    $vnetPrefixes = @($VNet.AddressSpace.AddressPrefixes)
    if ($vnetPrefixes.Count -eq 0) { throw "VNet '$($VNet.Name)' has no address prefixes to validate against." }

    while ($true) {
        $prefix = Read-RequiredString 'New subnet prefix (CIDR)'
        try {
            $contained = $false
            foreach ($vnetPrefix in $vnetPrefixes) {
                if (Test-IPv4CidrContained -VNetPrefix $vnetPrefix -SubnetPrefix $prefix) {
                    $contained = $true
                    break
                }
            }
            if (-not $contained) {
                Write-Warning "Subnet '$prefix' is outside all address spaces configured on VNet '$($VNet.Name)'."
                continue
            }

            $overlapFound = $false
            foreach ($existingSubnet in @($VNet.Subnets)) {
                $existingPrefixes = @($existingSubnet.AddressPrefix)
                if ($existingSubnet.AddressPrefixes) { $existingPrefixes += @($existingSubnet.AddressPrefixes) }
                foreach ($existingPrefix in $existingPrefixes) {
                    if ([string]$existingPrefix -notmatch '^\d{1,3}(?:\.\d{1,3}){3}/\d{1,2}$') { continue }
                    if (Test-IPv4CidrOverlap -PrefixA $prefix -PrefixB $existingPrefix) {
                        Write-Warning "New subnet '$prefix' overlaps existing subnet '$($existingSubnet.Name)' ($existingPrefix)."
                        $overlapFound = $true
                        break
                    }
                }
                if ($overlapFound) { break }
            }
            if ($overlapFound) { continue }
            break
        } catch {
            Write-Warning $_.Exception.Message
        }
    }

    Add-AzVirtualNetworkSubnetConfig -Name $name -AddressPrefix $prefix -VirtualNetwork $VNet | Out-Null
    $updated = Set-AzVirtualNetwork -VirtualNetwork $VNet -ErrorAction Stop
    return ($updated.Subnets | Where-Object Name -eq $name | Select-Object -First 1)
}

function Get-OrCreateNSG {
    param([string]$Location, [string]$ResourceGroupName, [hashtable]$Tags)
    Write-Section 'STEP 11 - NETWORK SECURITY GROUP'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Use existing NSG  2. Create new NSG'
    if ($choice -eq 1) {
        $items = @(Get-AzNetworkSecurityGroup | Where-Object Location -eq $Location)
        if ($items.Count -eq 0) { throw "No Network Security Groups found in region '$Location'." }
        $nsg = Select-FromList -Items $items -Prompt 'Select NSG number' -Display {
            param($n) "$($n.Name) | RG: $($n.ResourceGroupName)"
        }
        Test-ResourceLocation -Resource $nsg -Location $Location -Type 'NSG'
        return $nsg
    }
    $name = Read-RequiredString 'New NSG name'
    return New-AzNetworkSecurityGroup -Name $name -ResourceGroupName $ResourceGroupName -Location $Location -Tag $Tags -ErrorAction Stop
}

function Get-OrCreatePublicIP {
    param([string]$Location, [string]$ResourceGroupName, [hashtable]$Tags)
    Write-Section 'STEP 12 - PUBLIC IP CONFIGURATION'
    Write-Host 'Security recommendation: avoid direct VM public IPs where possible. Prefer Azure Bastion or approved private connectivity.'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 3 -Prompt '1. No Public IP (recommended)  2. Use existing Public IP  3. Create new Standard Public IP'
    if ($choice -eq 1) { return $null }
    if ($choice -eq 2) {
        $items = @(Get-AzPublicIpAddress | Where-Object Location -eq $Location)
        if ($items.Count -eq 0) { throw "No Public IP addresses found in region '$Location'." }
        $pip = Select-FromList -Items $items -Prompt 'Select Public IP number' -Display {
            param($p) "$($p.Name) | $($p.IpAddress) | RG: $($p.ResourceGroupName) | SKU: $($p.Sku.Name)"
        }
        if ($pip.Sku.Name -ne 'Standard') { throw 'Only Standard SKU Public IPs are supported by this script.' }
        return $pip
    }
    $name = Read-RequiredString 'New Public IP name'
    return New-AzPublicIpAddress -Name $name -ResourceGroupName $ResourceGroupName -Location $Location `
        -AllocationMethod Static -Sku Standard -Tag $Tags -ErrorAction Stop
}

function Get-OrCreateNIC {
    param([string]$Location, [string]$ResourceGroupName, $Subnet, $NSG, $PublicIP, [hashtable]$Tags)
    Write-Section 'STEP 13 - NETWORK INTERFACE'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Use existing NIC  2. Create new NIC'
    if ($choice -eq 1) {
        $items = @(Get-AzNetworkInterface | Where-Object Location -eq $Location)
        if ($items.Count -eq 0) { throw "No Network Interfaces found in region '$Location'." }
        $nic = Select-FromList -Items $items -Prompt 'Select NIC number' -Display {
            param($n) "$($n.Name) | RG: $($n.ResourceGroupName) | Subnet: $($n.IpConfigurations[0].Subnet.Id)"
        }
        if ($nic.VirtualMachine -and $nic.VirtualMachine.Id) { throw "NIC '$($nic.Name)' is already attached to a VM." }
        if ($nic.IpConfigurations[0].Subnet.Id -ne $Subnet.Id) { throw 'Selected NIC is attached to a different subnet.' }
        return $nic
    }
    $name = Read-RequiredString 'New NIC name'
    $params = @{
        Name = $name
        ResourceGroupName = $ResourceGroupName
        Location = $Location
        SubnetId = $Subnet.Id
        Tag = $Tags
        ErrorAction = 'Stop'
    }
    if ($NSG) { $params.NetworkSecurityGroupId = $NSG.Id }
    if ($PublicIP) { $params.PublicIpAddressId = $PublicIP.Id }
    return New-AzNetworkInterface @params
}

function Get-MarketplaceImage {
    param([string]$Location, [string]$ReportFolder)
    Write-Section "STEP 15 - MARKETPLACE VM IMAGE CATALOGUE: $Location"
    Write-Host 'Select a vendor category. Publisher selection is automatic; the publisher is displayed with each offer.' -ForegroundColor Cyan
    Write-Host '1. Microsoft Images'
    Write-Host '2. Red Hat Images'
    Write-Host '3. Appliance / Third-party Vendors'

    $categoryChoice = Read-MenuSelection -Minimum 1 -Maximum 3 -Prompt 'Select Marketplace vendor category number'
    switch ($categoryChoice) {
        1 {
            $categoryName = 'Microsoft'
            $publisherFilter = { param($name) $name -match '^Microsoft' }
        }
        2 {
            $categoryName = 'Red Hat'
            $publisherFilter = { param($name) $name -match '^RedHat$' }
        }
        3 {
            $categoryName = 'Appliance / Third-party'
            $publisherFilter = { param($name) ($name -notmatch '^Microsoft') -and ($name -notmatch '^RedHat$') }
        }
    }

    Write-Host "`nDiscovering $categoryName publishers in $Location..." -ForegroundColor Cyan
    $allPublishers = @(Get-AzVMImagePublisher -Location $Location -ErrorAction Stop | Sort-Object PublisherName)
    $publishers = @($allPublishers | Where-Object { & $publisherFilter $_.PublisherName })
    if ($publishers.Count -eq 0) {
        throw "No publishers were found for category '$categoryName' in region '$Location'."
    }

    Write-Host "Found $($publishers.Count) publisher(s). Discovering their offers. This may take several minutes for third-party vendors..." -ForegroundColor Cyan
    $availableOffers = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 0; $i -lt $publishers.Count; $i++) {
        $publisherName = $publishers[$i].PublisherName
        Write-Progress -Activity "Discovering $categoryName Marketplace offers" `
            -Status "$publisherName ($($i + 1) of $($publishers.Count))" `
            -PercentComplete ((($i + 1) / $publishers.Count) * 100)
        try {
            $offers = @(Get-AzVMImageOffer -Location $Location -PublisherName $publisherName -ErrorAction Stop)
            foreach ($offerItem in $offers) {
                $availableOffers.Add([pscustomobject]@{
                    Publisher = $publisherName
                    Offer = $offerItem.Offer
                })
            }
        } catch {
            Write-Verbose "Offer discovery failed for publisher '$publisherName': $($_.Exception.Message)"
        }
    }
    Write-Progress -Activity "Discovering $categoryName Marketplace offers" -Completed

    $offersSorted = @($availableOffers | Sort-Object Publisher, Offer)
    if ($offersSorted.Count -eq 0) {
        throw "No Marketplace offers were returned for category '$categoryName' in '$Location'."
    }

    Write-Host "`nAvailable $categoryName Marketplace offers (publisher shown for identification):" -ForegroundColor Green
    $selectedOffer = Select-FromList -Items $offersSorted -Prompt 'Select image offer number' -Display {
        param($item) "$($item.Publisher) | $($item.Offer)"
    }

    $publisherName = $selectedOffer.Publisher
    $offerName = $selectedOffer.Offer
    Write-Host "`nDiscovering SKUs for $publisherName / $offerName..." -ForegroundColor Cyan
    $skus = @(
        Get-AzVMImageSku -Location $Location -PublisherName $publisherName -Offer $offerName -ErrorAction Stop |
        Sort-Object Skus
    )
    if ($skus.Count -eq 0) {
        throw "No SKUs returned for Publisher '$publisherName', Offer '$offerName' in '$Location'."
    }

    $selectedSku = Select-FromList -Items $skus -Prompt 'Select image SKU number' -Display {
        param($item) $item.Skus
    }

    Write-Host "`nChecking Marketplace image availability and latest-version resolution..." -ForegroundColor Cyan
    $versions = @(
        Get-AzVMImage -Location $Location -PublisherName $publisherName -Offer $offerName `
            -Skus $selectedSku.Skus -ErrorAction Stop
    )
    if ($versions.Count -eq 0) {
        throw "No image versions returned for Publisher '$publisherName', Offer '$offerName', SKU '$($selectedSku.Skus)' in '$Location'. Verify regional availability and Marketplace eligibility."
    }

    # The Azure platform resolves this special value to the latest published image version at deployment time.
    $version = 'latest'
    Write-Host "`nMarketplace image selection successful." -ForegroundColor Green
    Write-Host "Category  : $categoryName"
    Write-Host "Publisher : $publisherName"
    Write-Host "Offer     : $offerName"
    Write-Host "SKU       : $($selectedSku.Skus)"
    Write-Host 'Version   : latest (automatically resolved by Azure)'

    return [pscustomobject]@{
        Category = $categoryName
        Publisher = $publisherName
        Offer = $offerName
        Sku = $selectedSku.Skus
        Version = $version
        DisplayName = "$publisherName / $offerName / $($selectedSku.Skus) / latest"
    }
}

function Get-VMSize {
    param([string]$Location, [string]$ReportFolder)

    Write-Section "STEP 16 - VM SIZE CATALOGUE: $Location"
    Write-Host 'Retrieving VM sizes using Get-AzComputeResourceSku...' -ForegroundColor Cyan

    $resourceSkus = @(
        Get-AzComputeResourceSku -Location $Location -ErrorAction Stop |
            Where-Object {
                $_.ResourceType -eq 'virtualMachines' -and
                ($_.Locations -contains $Location)
            }
    )

    if ($resourceSkus.Count -eq 0) {
        throw "Azure returned no virtual-machine SKUs for region '$Location'. Verify the region, subscription context and Az.Compute permissions/version."
    }

    $availableSkus = @(
        $resourceSkus | Where-Object {
            $sku = $_
            $blocked = $false
            foreach ($restriction in @($sku.Restrictions)) {
                if ($restriction.ReasonCode -eq 'NotAvailableForSubscription') {
                    $blocked = $true
                    break
                }
                if ($restriction.Type -eq 'Location' -and
                    (@($restriction.Values) -contains $Location)) {
                    $blocked = $true
                    break
                }
            }
            -not $blocked
        }
    )

    $sizes = @(
        foreach ($sku in $availableSkus) {
            $vCpuCapability = $sku.Capabilities | Where-Object Name -eq 'vCPUs' | Select-Object -First 1
            $memoryCapability = $sku.Capabilities | Where-Object Name -eq 'MemoryGB' | Select-Object -First 1
            $dataDiskCapability = $sku.Capabilities | Where-Object Name -eq 'MaxDataDiskCount' | Select-Object -First 1
            $tempDiskCapability = $sku.Capabilities | Where-Object Name -eq 'MaxResourceVolumeMB' | Select-Object -First 1

            $vcpu = 0
            $memoryGB = 0.0
            $maxDataDisks = 0
            $tempDiskMB = 0

            if ($vCpuCapability) { [void][int]::TryParse([string]$vCpuCapability.Value, [ref]$vcpu) }
            if ($memoryCapability) { [void][double]::TryParse([string]$memoryCapability.Value, [ref]$memoryGB) }
            if ($dataDiskCapability) { [void][int]::TryParse([string]$dataDiskCapability.Value, [ref]$maxDataDisks) }
            if ($tempDiskCapability) { [void][int]::TryParse([string]$tempDiskCapability.Value, [ref]$tempDiskMB) }

            [pscustomobject]@{
                Name = $sku.Name
                NumberOfCores = $vcpu
                MemoryInMB = [int][math]::Round($memoryGB * 1024)
                MaxDataDiskCount = $maxDataDisks
                ResourceDiskSizeInMB = $tempDiskMB
                Family = $sku.Family
                Capabilities = $sku.Capabilities
                Locations = $sku.Locations
                LocationInfo = $sku.LocationInfo
                Restrictions = $sku.Restrictions
            }
        }
    ) | Sort-Object NumberOfCores, MemoryInMB, Name

    if ($sizes.Count -eq 0) {
        throw "No VM sizes available for subscription in '$Location' after filtering Azure SKU restrictions. Check quota, subscription eligibility and region availability."
    }

    $rows = for ($i = 0; $i -lt $sizes.Count; $i++) {
        [pscustomobject]@{
            Number = $i + 1
            Name = $sizes[$i].Name
            vCPU = $sizes[$i].NumberOfCores
            MemoryGB = [math]::Round($sizes[$i].MemoryInMB / 1024, 2)
            MaxDataDisks = $sizes[$i].MaxDataDiskCount
            TempDiskGB = [math]::Round($sizes[$i].ResourceDiskSizeInMB / 1024, 2)
        }
    }

    Write-Host "Available VM sizes returned: $($sizes.Count)" -ForegroundColor Green
    $rows | Format-Table -AutoSize | Out-Host

    if (Read-YesNo -Prompt 'Export the complete available VM size list for this region to CSV?' -DefaultNo:$false) {
        New-Item -ItemType Directory -Path $ReportFolder -Force | Out-Null
        $path = Join-Path $ReportFolder ("VM-Sizes-{0}-{1}.csv" -f $Location, (Get-Date -Format 'yyyyMMdd-HHmmss'))
        $rows | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "VM size catalogue exported: $path" -ForegroundColor Green
    }

    while ($true) {
        $selectedNumber = Read-MenuSelection -Minimum 1 -Maximum $sizes.Count -Prompt "Select VM size number (1-$($sizes.Count))"
        $selectedSize = $sizes[$selectedNumber - 1]

        Write-Host "`n---------------------- SELECTED VM SIZE --------------------" -ForegroundColor Cyan
        Write-Host "VM size / SKU        : $($selectedSize.Name)" -ForegroundColor White
        Write-Host "Azure region         : $Location" -ForegroundColor White
        Write-Host "VM family            : $($selectedSize.Family)" -ForegroundColor White
        Write-Host "vCPU count           : $($selectedSize.NumberOfCores)" -ForegroundColor White
        Write-Host "Memory               : $([math]::Round($selectedSize.MemoryInMB / 1024, 2)) GB" -ForegroundColor White
        Write-Host "Maximum data disks   : $($selectedSize.MaxDataDiskCount)" -ForegroundColor White
        Write-Host "Temporary disk       : $([math]::Round($selectedSize.ResourceDiskSizeInMB / 1024, 2)) GB" -ForegroundColor White
        $premiumIo = $selectedSize.Capabilities | Where-Object Name -eq 'PremiumIO' | Select-Object -First 1
        if ($premiumIo) { Write-Host "Premium storage I/O  : $($premiumIo.Value)" -ForegroundColor White }
        Write-Host 'Note: SKU visibility does not guarantee available quota or deployment capacity.' -ForegroundColor Cyan
        Write-Host '------------------------------------------------------------' -ForegroundColor Cyan

        if (Read-YesNo -Prompt "Proceed with VM size '$($selectedSize.Name)'?" -DefaultNo:$true) {
            Write-Host "[CONFIRMED] VM size: $($selectedSize.Name)" -ForegroundColor Green
            return $selectedSize
        }
        Write-Host 'VM size not confirmed. Please select a VM size again.' -ForegroundColor Cyan
    }
}

function Get-AvailabilityConfiguration {
    param([string]$Location, [string]$ResourceGroupName, [string]$VMSize, [hashtable]$Tags)
    Write-Section 'STEP 17 - HIGH AVAILABILITY CONFIGURATION'
    Write-Host '1. No HA'
    Write-Host '2. Availability Set'
    Write-Host '3. Availability Zone'
    $choice = Read-MenuSelection -Minimum 1 -Maximum 3 -Prompt 'Select HA option'
    $result = [pscustomobject]@{ Option = $choice; AvailabilitySet = $null; Zone = $null }

    if ($choice -eq 2) {
        $setChoice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Use existing Availability Set  2. Create new Availability Set'
        if ($setChoice -eq 1) {
            $sets = @(Get-AzAvailabilitySet -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue)
            if ($sets.Count -eq 0) { throw "No Availability Sets found in Resource Group '$ResourceGroupName'." }
            $result.AvailabilitySet = Select-FromList -Items $sets -Prompt 'Select Availability Set number' -Display {
                param($a) "$($a.Name) | SKU: $($a.Sku.Name) | Fault domains: $($a.PlatformFaultDomainCount)"
            }
            Test-ResourceLocation -Resource $result.AvailabilitySet -Location $Location -Type 'Availability Set'
        } else {
            $name = Read-RequiredString 'New Availability Set name'
            $result.AvailabilitySet = New-AzAvailabilitySet -Name $name -ResourceGroupName $ResourceGroupName `
                -Location $Location -Sku Aligned -PlatformFaultDomainCount 2 -PlatformUpdateDomainCount 5 `
                -Tag $Tags -ErrorAction Stop
        }
    } elseif ($choice -eq 3) {
        $sku = Get-AzComputeResourceSku -Location $Location -ErrorAction Stop | Where-Object {
            $_.ResourceType -eq 'virtualMachines' -and $_.Name -eq $VMSize -and $_.Locations -contains $Location
        } | Select-Object -First 1
        if (-not $sku) { throw "VM SKU '$VMSize' not found in region '$Location'." }
        $zones = @($sku.LocationInfo | Where-Object Location -eq $Location | ForEach-Object { $_.Zones } | Select-Object -Unique)
        if ($zones.Count -eq 0) { throw "No zone support reported for VM SKU '$VMSize' in '$Location'." }
        Write-Host 'Zones supported by the selected VM SKU:'
        for ($i = 0; $i -lt $zones.Count; $i++) { Write-Host "$($i + 1). Zone $($zones[$i])" }
        $z = Read-MenuSelection -Minimum 1 -Maximum $zones.Count -Prompt 'Select zone number'
        $result.Zone = [string]$zones[$z - 1]
    }
    return $result
}

function Invoke-OptionalDomainJoin {
    param([string]$OS, [string]$ResourceGroupName, [string]$VMName)
    if ($OS -ne 'Windows') { return }
    if (-not (Read-YesNo -Prompt 'Optional: Join this Windows VM to an AD DS domain? (N/Enter skips)' -DefaultNo:$true)) {
        Write-Host 'AD DS domain join skipped. No domain-join extension will be installed.' -ForegroundColor Cyan
        return
    }

    Write-Section 'STEP 22 - OPTIONAL WINDOWS AD DOMAIN JOIN'
    Write-Warning 'Before domain join, confirm VNet DNS points to reachable AD DNS servers, network connectivity exists, and the VM can resolve the domain.'
    $domain = Read-RequiredString 'Domain DNS name'
    $user = Read-RequiredString 'Domain join account (DOMAIN\user or user@domain)'
    $password = Read-Host 'Domain join password' -AsSecureString
    $credential = [pscredential]::new($user, $password)
    $ou = Read-Host 'OU distinguished name (optional; press Enter to skip)'
    $p = @{
        ResourceGroupName = $ResourceGroupName
        VMName = $VMName
        Name = 'ADDomainJoin'
        DomainName = $domain
        Credential = $credential
        Restart = $true
        ErrorAction = 'Stop'
    }
    if (-not [string]::IsNullOrWhiteSpace($ou)) { $p.OUPath = $ou }
    Set-AzVMADDomainExtension @p | Out-Null
    Write-Host 'Domain join extension submitted. Validate extension provisioning state and domain membership inside the guest OS.' -ForegroundColor Cyan
}

function Invoke-OptionalSoftwareInstall {
    param([string]$OS, [string]$ResourceGroupName, [string]$Location, [string]$VMName)
    if (-not (Read-YesNo -Prompt "Optional: Configure the ${OS}-specific Custom Script Extension? (N/Enter skips)" -DefaultNo:$true)) {
        Write-Host 'Custom Script Extension skipped. No guest script extension will be installed.' -ForegroundColor Cyan
        return
    }
    Write-Section 'STEP 23 - OPTIONAL OS-SPECIFIC CUSTOM SCRIPT EXTENSION'
    Write-Warning 'Use a trusted, version-controlled script hosted in a secured location. Prefer managed identity/SAS with short expiry; do not put credentials or secrets in script URLs or command-line parameters.'
    $uri = Read-RequiredString 'HTTPS URI of the script file'
    $fileName = Read-RequiredString 'Script file name (including extension)'
    if ($uri -notmatch '^https://') { throw 'Only HTTPS script URLs are accepted.' }

    if ($OS -eq 'Windows') {
        Set-AzVMCustomScriptExtension -ResourceGroupName $ResourceGroupName -VMName $VMName -Location $Location `
            -Name 'BootstrapSoftware' -FileUri $uri -Run $fileName -ErrorAction Stop | Out-Null
    } else {
        Set-AzVMExtension -ResourceGroupName $ResourceGroupName -VMName $VMName -Location $Location `
            -Name 'BootstrapSoftware' -Publisher 'Microsoft.Azure.Extensions' -ExtensionType 'CustomScript' `
            -TypeHandlerVersion '2.1' -Settings @{ fileUris = @($uri); commandToExecute = "bash $fileName" } `
            -ErrorAction Stop | Out-Null
    }
    Write-Host "$OS Custom Script Extension submitted. Check extension status and application logs before handover." -ForegroundColor Cyan
}

# ------------------------------ MAIN WORKFLOW: STEPS 1-25 ------------------------------

try {
    Write-Host "`n============================================================" -ForegroundColor Cyan
    Write-Host " Azure VM Deployment Framework" -ForegroundColor Green
    Write-Host " Developed by: Ashadeep Parida" -ForegroundColor Green
    Write-Host " Based on the project requirements" -ForegroundColor Green
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "DISCLAIMER: Use this script at your own risk." -ForegroundColor Red
    Write-Host "Test thoroughly in a non-production environment before organizational or production use." -ForegroundColor Red
    Write-Host "Review the script and validate all deployment choices, permissions, policies and potential Azure costs." -ForegroundColor Red
    Write-Host "============================================================`n" -ForegroundColor Cyan

    Write-Section 'AZURE VM DEPLOYMENT FRAMEWORK - NUMBERED WORKFLOW'
    Write-Host 'This script creates billable Azure resources. Review the deployment summary before confirming.' -ForegroundColor Cyan
    Write-Host 'The script performs first-run detection, Azure CLI checks, Az PowerShell checks and dependency validation before any Azure resource creation.' -ForegroundColor Cyan

    Initialize-DeploymentPrerequisites

    $subscription = Connect-AzureAndSelectSubscription
    $location = Select-AzureLocation
    $tags = Get-GovernanceTags

    $rg = Get-OrCreateResourceGroup -Location $location -Tags $tags
    $resourceGroup = $rg.ResourceGroupName

    $vnet = Get-OrCreateVNet -Location $location -ResourceGroupName $resourceGroup -Tags $tags
    $subnet = Get-OrCreateSubnet -VNet $vnet
    $nsg = Get-OrCreateNSG -Location $location -ResourceGroupName $resourceGroup -Tags $tags
    $publicIp = Get-OrCreatePublicIP -Location $location -ResourceGroupName $resourceGroup -Tags $tags
    $nic = Get-OrCreateNIC -Location $location -ResourceGroupName $resourceGroup -Subnet $subnet -NSG $nsg -PublicIP $publicIp -Tags $tags

    Write-Section 'STEP 14 - VIRTUAL MACHINE IDENTITY AND ADMINISTRATOR'
    $vmName = Read-RequiredString 'VM name / guest computer name'
    if ($vmName -notmatch '^[A-Za-z0-9-]{1,64}$') { throw 'VM name must contain only letters, numbers and hyphens and be 1-64 characters.' }
    $bootDiagnosticsStorageName = Get-BootDiagnosticsStorageAccountName -VMName $vmName
    Write-Host "Boot diagnostics storage account name validated: $bootDiagnosticsStorageName" -ForegroundColor Green

    $image = Get-MarketplaceImage -Location $location -ReportFolder $ReportFolder
    $vmSize = Get-VMSize -Location $location -ReportFolder $ReportFolder
    $ha = Get-AvailabilityConfiguration -Location $location -ResourceGroupName $resourceGroup -VMSize $vmSize.Name -Tags $tags

    Write-Section 'STEP 18 - GUEST OPERATING SYSTEM TYPE'
    Write-Host 'Select the OS type corresponding to the marketplace image you selected.'
    $osChoice = Read-MenuSelection -Minimum 1 -Maximum 2 -Prompt '1. Windows  2. Linux'
    $osType = if ($osChoice -eq 1) { 'Windows' } else { 'Linux' }

    $adminUser = Read-RequiredString 'Local administrator username'
    Test-AdminUsername -Username $adminUser -OperatingSystem $osType
    $adminPassword = Get-ValidatedAdminPassword -OperatingSystem $osType
    $credential = [pscredential]::new($adminUser, $adminPassword)

    Write-Section 'STEP 19 - DEPLOYMENT REVIEW AND APPROVAL'
    $haText = switch ($ha.Option) {
        1 { 'None' }
        2 { "Availability Set: $($ha.AvailabilitySet.Name)" }
        3 { "Availability Zone: $($ha.Zone)" }
    }
    $review = [pscustomobject]@{
        Subscription = $subscription.Name
        SubscriptionId = $subscription.Id
        Region = $location
        ResourceGroup = $resourceGroup
        VMName = $vmName
        BootDiagnosticsStorageAccount = $bootDiagnosticsStorageName
        OS = $osType
        Image = $image.DisplayName
        VMSize = $vmSize.Name
        vCPU = $vmSize.NumberOfCores
        MemoryGB = [math]::Round($vmSize.MemoryInMB / 1024, 2)
        VNet = $vnet.Name
        Subnet = $subnet.Name
        NSG = $nsg.Name
        NIC = $nic.Name
        PublicIP = if ($publicIp) { $publicIp.Name } else { 'None' }
        HighAvailability = $haText
    }
    $review | Format-List | Out-Host
    $ConfirmDeployment = Read-YesNo `
        -Prompt 'Proceed with VM creation? This may incur Azure charges.' `
        -DefaultNo:$true

    if (-not $ConfirmDeployment) {
        throw 'Deployment cancelled by user.'
    }

    Write-Host "`nDeployment approved. Proceeding with VM creation..." -ForegroundColor Green

    Write-Section 'STEP 20 - BUILD VM CONFIGURATION'
    $configParams = @{ VMName = $vmName; VMSize = $vmSize.Name }
    if ($ha.AvailabilitySet) { $configParams.AvailabilitySetId = $ha.AvailabilitySet.Id }
    $vmConfig = New-AzVMConfig @configParams

    if ($osType -eq 'Windows') {
        $vmConfig = Set-AzVMOperatingSystem -VM $vmConfig -Windows -ComputerName $vmName `
            -Credential $credential -ProvisionVMAgent -EnableAutoUpdate
    } else {
        $vmConfig = Set-AzVMOperatingSystem -VM $vmConfig -Linux -ComputerName $vmName `
            -Credential $credential -DisablePasswordAuthentication:$false
    }

    $vmConfig = Set-AzVMSourceImage -VM $vmConfig -PublisherName $image.Publisher -Offer $image.Offer `
        -Skus $image.Sku -Version $image.Version
    $vmConfig = Add-AzVMNetworkInterface -VM $vmConfig -Id $nic.Id
    if ($ha.Zone) { $vmConfig.Zones = @($ha.Zone) }

    Write-Section 'STEP 20A - CREATE AZURE VIRTUAL MACHINE'
    $deploymentStart = Get-Date

    # Create/reuse the explicitly named boot diagnostics account and bind it to the VM config.
    $bootDiagStorage = Get-BootDiagnosticsStorageAccount -VMName $vmName `
        -ResourceGroupName $resourceGroup -Location $location -Tags $tags
    $vmConfig = Set-AzVMBootDiagnostic -VM $vmConfig -Enable `
        -ResourceGroupName $bootDiagStorage.ResourceGroupName `
        -StorageAccountName $bootDiagStorage.StorageAccountName -ErrorAction Stop

    New-AzVM -ResourceGroupName $resourceGroup -Location $location -VM $vmConfig -Tag $tags -ErrorAction Stop | Out-Null
    Write-Host "VM '$vmName' deployment request completed." -ForegroundColor Green

    Write-Section 'STEP 21 - APPLY GOVERNANCE TAGS'
    $vm = Get-AzVM -ResourceGroupName $resourceGroup -Name $vmName -ErrorAction Stop
    Add-OrMergeTags -ResourceId $rg.ResourceId -Tags $tags
    Add-OrMergeTags -ResourceId $vnet.Id -Tags $tags
    Add-OrMergeTags -ResourceId $nsg.Id -Tags $tags
    if ($publicIp) { Add-OrMergeTags -ResourceId $publicIp.Id -Tags $tags }
    Add-OrMergeTags -ResourceId $nic.Id -Tags $tags
    if ($ha.AvailabilitySet) { Add-OrMergeTags -ResourceId $ha.AvailabilitySet.Id -Tags $tags }
    Add-OrMergeTags -ResourceId $vm.Id -Tags $tags
    if ($bootDiagStorage) { Add-OrMergeTags -ResourceId $bootDiagStorage.Id -Tags $tags }

    $vm = Get-AzVM -ResourceGroupName $resourceGroup -Name $vmName -ErrorAction Stop
    $diskIds = @()
    if ($vm.StorageProfile.OsDisk.ManagedDisk.Id) { $diskIds += $vm.StorageProfile.OsDisk.ManagedDisk.Id }
    foreach ($d in $vm.StorageProfile.DataDisks) {
        if ($d.ManagedDisk.Id) { $diskIds += $d.ManagedDisk.Id }
    }
    foreach ($id in $diskIds) { Add-OrMergeTags -ResourceId $id -Tags $tags }

    Invoke-OptionalDomainJoin -OS $osType -ResourceGroupName $resourceGroup -VMName $vmName
    Invoke-OptionalSoftwareInstall -OS $osType -ResourceGroupName $resourceGroup -Location $location -VMName $vmName

    Write-Section 'STEP 24 - POST-DEPLOYMENT VALIDATION'
    $vmStatus = Get-AzVM -ResourceGroupName $resourceGroup -Name $vmName -Status -ErrorAction Stop
    $provisioning = $vmStatus.Statuses | Where-Object Code -like 'ProvisioningState/*' | Select-Object -First 1
    $power = $vmStatus.Statuses | Where-Object Code -like 'PowerState/*' | Select-Object -First 1
    $nicCheck = Get-AzNetworkInterface -ResourceGroupName $nic.ResourceGroupName -Name $nic.Name -ErrorAction Stop
    $pipAddress = $null
    if ($publicIp) {
        $pipCheck = Get-AzPublicIpAddress -ResourceGroupName $publicIp.ResourceGroupName -Name $publicIp.Name -ErrorAction SilentlyContinue
        if ($pipCheck) { $pipAddress = $pipCheck.IpAddress }
    }

    $deploymentEnd = Get-Date
    $deploymentState = if ($provisioning) { $provisioning.DisplayStatus } else { 'Unknown' }
    $powerState = if ($power) { $power.DisplayStatus } else { 'Unknown' }

    Write-Host "VM: $($vmStatus.Name)"
    Write-Host "Provisioning: $deploymentState"
    Write-Host "Power: $powerState"
    Write-Host "NIC: $($nicCheck.Name)"
    if ($publicIp) { Write-Host "Public IP: $pipAddress" }

    if ($provisioning -and $provisioning.Code -ne 'ProvisioningState/succeeded') {
        throw "VM provisioning did not succeed. Current state: $deploymentState"
    }

    Write-Section 'STEP 25 - DEPLOYMENT SUMMARY AND REPORT EXPORT'
    $summary = [pscustomobject]@{
        DeploymentTime = $deploymentStart.ToString('o')
        CompletionTime = $deploymentEnd.ToString('o')
        DurationMinutes = [math]::Round(($deploymentEnd - $deploymentStart).TotalMinutes, 2)
        SubscriptionName = $subscription.Name
        SubscriptionId = $subscription.Id
        Region = $location
        ResourceGroup = $resourceGroup
        VMName = $vmName
        BootDiagnosticsStorageAccount = $bootDiagStorage.StorageAccountName
        OS = $osType
        ImageCategory = $image.Category
        ImagePublisher = $image.Publisher
        ImageOffer = $image.Offer
        ImageSku = $image.Sku
        ImageVersion = $image.Version
        VMSize = $vmSize.Name
        vCPU = $vmSize.NumberOfCores
        MemoryGB = [math]::Round($vmSize.MemoryInMB / 1024, 2)
        VNet = $vnet.Name
        Subnet = $subnet.Name
        NSG = $nsg.Name
        NIC = $nic.Name
        PublicIP = $pipAddress
        HighAvailability = $haText
        ProvisioningState = $deploymentState
        PowerState = $powerState
        VMResourceId = $vm.Id
    }
    $summary | Format-List | Out-Host

    New-Item -ItemType Directory -Path $ReportFolder -Force | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $jsonPath = Join-Path $ReportFolder "AzureVM-$vmName-$stamp.json"
    $csvPath = Join-Path $ReportFolder "AzureVM-$vmName-$stamp.csv"
    $summary | ConvertTo-Json -Depth 8 | Set-Content -Path $jsonPath -Encoding UTF8
    $summary | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8

    Write-Host "JSON report: $jsonPath"
    Write-Host "CSV report : $csvPath"
    Write-Host "`nDeployment workflow completed. Confirm guest OS health, monitoring, backup, Defender, patching and application readiness before production handover." -ForegroundColor Green
}
catch {
    Write-Host "`nDEPLOYMENT WORKFLOW FAILED / STOPPED" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host 'Review the error above and the Azure Activity Log / deployment operations. Resources created before the failure may remain and may incur charges.' -ForegroundColor Cyan
    throw
}