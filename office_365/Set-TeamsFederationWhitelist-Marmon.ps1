<#
.SYNOPSIS
    Sets the Teams external access (federation) allowed domain whitelist for Marmon Plastics.

.DESCRIPTION
    Connects to the Marmon Plastics M365 tenant, builds the allowed domains list from
    the CSV-sourced domain list plus additional QCS-managed domains, and applies it
    via Set-CsTenantFederationConfiguration. Overwrites the existing allowed domains list.

.NOTES
    Tenant:     Marmon Plastics
    Tenant ID:  7008afbb-a38c-4e4c-a243-1891da9d2f2e
    Requires:   MicrosoftTeams PowerShell module
    Run as:     Teams Administrator or Global Administrator
#>

[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------
# Additional domains not in the CSV (always included)
# ------------------------------------------------------------
$AdditionalDomains = @(
    'qcsph.com'
    'marmonplastics.com'
)

# ------------------------------------------------------------
# Tenant connection details
# ------------------------------------------------------------
$TenantId = '7008afbb-a38c-4e4c-a243-1891da9d2f2e'

# ------------------------------------------------------------
# Full domain list from Marmon group CSV (139 domains)
# ------------------------------------------------------------
$CsvDomains = @(
    '2kps.net'
    'acumed.uk.com'
    'addolcitori-northstar.it'
    'advantagecrane.com'
    'aero-hose.com'
    'altaquip.com'
    'amarillogear.com'
    'amarillogearjiangsu.com'
    'andersonfittings.com'
    'apemissions.com'
    'apexhaust.com'
    'apexitool.net'
    'aquaworks.in'
    'bigtimberfasteners.ca'
    'bigtimberfasteners.com'
    'blok-lok.com'
    'brightstarlighting.com'
    'cablecomponents.com'
    'carefreeofcolorado.com'
    'cerrofabricated.com'
    'cherrybomb.com'
    'commercialzone.com'
    'converterparts.com'
    'cornelius.com'
    'cz-rss.com'
    'dcicommercialzone.com'
    'dieseltechexhaust.com'
    'douglasquikut.com'
    'easterncatalytic.com'
    'ecodyne.org'
    'ecopurehome.com'
    'ecowater-systems.it'
    'ecowater.de'
    'ecowater.pl'
    'eden-eu.com'
    'eden-uk.com'
    'elliswatts.com'
    'enersul.com'
    'fifthwheel.com'
    'fifthwheeleurope.com'
    'filtrex.co.in'
    'flashlight.com'
    'fontaineeurope.com'
    'fontainefifthwheel.com'
    'fontaineintl.com'
    'fontainemod.com'
    'fontainerenew.com'
    'fontainespray.com'
    'fontainetrailer.net'
    'futuremetals.co.uk'
    'gendon.com'
    'ginsu.com'
    'goerlichs.com'
    'gravertech.com'
    'h-b.com'
    'halexco.com'
    'heatpipe.com'
    'joycecrane.com'
    'kbs-inc.net'
    'kbsinc.us'
    'kbspowersolutions.com'
    'kenmorewatersolutions.com'
    'kitcofo.com'
    'koehlerlighting.com'
    'ktpacer.com'
    'ktsv.com'
    'kxtech.com'
    'kytrailer.com'
    'ladarling.com'
    'marmon-ad.com'
    'marmon-herrington.com'
    'marmon.com'
    'marmoncfg.com'
    'marmonfasteners.com'
    'marmoninnovation.com'
    'marmonintranet.com'
    'marmonkeystone.com'
    'marmonkeystone.com.mx'
    'marmonpowersystems.com'
    'marmonwater.com'
    'mcfc.support'
    'mcfcsupport.com'
    'mcfcsupport.net'
    'metalfabricationgroup.com'
    'mht.bz'
    'microaire.com'
    'mmmfg.com'
    'myiqua.com'
    'northstarwater.com'
    'nylok.com'
    'nylok.us'
    'onemft.com'
    'orkal.com'
    'panamericanscrew.com'
    'powerexinc.com'
    'powerwinch.com'
    'prismplastics.com'
    'proterraenergy.com'
    'retailspacesolutions.com'
    'ringgears.com'
    'rlsfast.com'
    'robertsonscrew.com'
    'saberking.com'
    'scottfetzer.com'
    'sfconsumerbrands.com'
    'silverking.com'
    'sisuaxles.com'
    'smit.eu'
    'snappyco.com'
    'stahltruckbodies.com'
    'tbs-alliance.co.uk'
    'tbs-alliance.com'
    'tbseng.co.uk'
    'tbsengineering.co.uk'
    'tbsengineering.com'
    'tbsengineering.in'
    'tbsengineering.info'
    'tbsengineering.mx'
    'tbsengineering.net'
    'tbsqingdao.com'
    'tbsusainc.com'
    'tekmax.com'
    'tewire.com'
    'tmiclimatesolutions.com'
    'trackmobile.com'
    'transcorailway.com'
    'tsebrakes.com'
    'ucfs.net'
    'unithermcc.com'
    'waynewatersystems.com'
    'webbwheel.com'
    'wellslamont.com'
    'westernenterprises.com'
    'wgccranes.com.au'
    'wilbert.com'
    'wilbertinc.com'
    'worldbook.com'
    'wwspumps.com'
    'zephir.eu'
)

# ------------------------------------------------------------
# Merge and deduplicate
# ------------------------------------------------------------
$AllDomains = ($CsvDomains + $AdditionalDomains) | Sort-Object -Unique

Write-Host "Total domains to apply: $($AllDomains.Count)" -ForegroundColor Cyan

# ------------------------------------------------------------
# Connect
# ------------------------------------------------------------
try {
    Write-Host "Connecting to MicrosoftTeams (Marmon Plastics - $TenantId)..." -ForegroundColor Cyan
    Connect-MicrosoftTeams -TenantId $TenantId -ErrorAction Stop
    Write-Host "Connected." -ForegroundColor Green
}
catch {
    Write-Error "Failed to connect to MicrosoftTeams: $_"
    exit 1
}

# ------------------------------------------------------------
# Build the allowed domains object list
# ------------------------------------------------------------
try {
    Write-Host "Building allowed domain objects..." -ForegroundColor Cyan
    $DomainObjectArray = New-Object object[] $AllDomains.Count
    for ($i = 0; $i -lt $AllDomains.Count; $i++) {
        $DomainObjectArray[$i] = New-CsEdgeDomainPattern -Domain $AllDomains[$i] -ErrorAction Stop
    }
    $AllowList = New-CsEdgeAllowList -AllowedDomain @($DomainObjectArray)
    Write-Verbose "Built $($AllDomains.Count) domain pattern objects."
}
catch {
    Write-Error "Failed to build domain pattern objects: $_"
    Disconnect-MicrosoftTeams
    exit 1
}

# ------------------------------------------------------------
# Apply federation configuration
# ------------------------------------------------------------
try {
    Write-Host "Applying federation whitelist..." -ForegroundColor Cyan

    if ($PSCmdlet.ShouldProcess("Marmon Plastics tenant", "Set-CsTenantFederationConfiguration AllowedDomains ($($AllDomains.Count) domains)")) {
        Set-CsTenantFederationConfiguration `
            -AllowFederatedUsers $true `
            -AllowedDomains $AllowList `
            -ErrorAction Stop

        Write-Host "Federation whitelist applied successfully. ($($AllDomains.Count) domains)" -ForegroundColor Green
    }
}
catch {
    Write-Error "Failed to apply federation configuration: $_"
    Disconnect-MicrosoftTeams
    exit 1
}

# ------------------------------------------------------------
# Disconnect
# ------------------------------------------------------------
Write-Host "Disconnecting..." -ForegroundColor Cyan
Disconnect-MicrosoftTeams
Write-Host "Done." -ForegroundColor Green

<#
## Assumptions Made
- AllowFederatedUsers is being set to $true (required for whitelist mode to work).
- This fully replaces the existing AllowedDomains list. No merging with prior entries.
- qcsph.com and marmonplastics.com are always appended regardless of CSV contents.

## Known Risks / Edge Cases Not Handled
- If New-CsEdgeDomainPattern fails on a specific domain (e.g., malformed TLD like mcfc.support),
  the entire script aborts before applying anything. Check the domain list if errors occur.
- MFA/conditional access on the admin account may interrupt the Connect-MicrosoftTeams call
  depending on tenant policy.

## Suggested Follow-up
- After running, verify with: Get-CsTenantFederationConfiguration | Select-Object -ExpandProperty AllowedDomains
- Confirm AllowFederatedUsers is True and AllowedDomainsAsAList shows expected count.
#>
