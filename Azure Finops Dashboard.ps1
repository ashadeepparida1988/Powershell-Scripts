#Requires -Version 5.1
<#
.SYNOPSIS
  Azure FinOps resource-level HTML dashboard.
.EXAMPLE
  .\Azure-FinOps-Dashboard.ps1
.EXAMPLE
  .\Azure-FinOps-Dashboard.ps1 -ForceLogin -SubscriptionIds @('00000000-0000-0000-0000-000000000000') -OutputFolder 'C:\FinOps' -OpenDashboard
.NOTES
  Requires Az.Accounts and Az.Resources; Cost Management read permissions.
  Reports actual billed costs (not amortized reservation allocations).
  Daily = yesterday; weekly = last 7 completed UTC days; monthly = month to date through yesterday.
#>
[CmdletBinding()]
param(
    [string[]]$SubscriptionIds,
    [string]$OutputFolder = (Join-Path $PWD 'FinOps-Output'),
    [switch]$OpenDashboard,
    [switch]$ForceLogin
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

foreach ($module in @('Az.Accounts','Az.Resources')) {
    if (-not (Get-Module -ListAvailable -Name $module)) {
        throw "Missing $module. Install-Module $module -Scope CurrentUser"
    }
}
Import-Module Az.Accounts
Import-Module Az.Resources
# Sign in interactively when needed. -ForceLogin always prompts for a new login.
if ($ForceLogin -or -not (Get-AzContext)) {
    Write-Host 'Step 1: Sign in to Microsoft Azure...' -ForegroundColor Cyan
    Connect-AzAccount | Out-Null
}
$available = @(Get-AzSubscription | Where-Object { $_.State -eq 'Enabled' } | Sort-Object Name)
if ($available.Count -eq 0) { throw 'No enabled Azure subscriptions found for this account.' }

if (-not $SubscriptionIds -or $SubscriptionIds.Count -eq 0) {
    Write-Host "`nStep 2: Select subscriptions to include in the dashboard" -ForegroundColor Cyan
    Write-Host ('{0,-5} {1,-40} {2}' -f 'No.','Subscription Name','Subscription ID')
    for ($i=0; $i -lt $available.Count; $i++) {
        Write-Host ('{0,-5} {1,-40} {2}' -f ($i+1),$available[$i].Name,$available[$i].Id)
    }
    Write-Host "`nEnter A for all, or numbers separated by commas (example: 1,3,5)."
    do {
        $choice = (Read-Host 'Select subscription(s)').Trim()
        $selected = @()
        if ($choice -match '^(?i:a|all)$') {
            $selected = @($available)
        } else {
            $valid = $true
            foreach ($part in ($choice -split ',')) {
                $index = 0
                if (-not [int]::TryParse($part.Trim(),[ref]$index) -or $index -lt 1 -or $index -gt $available.Count) {
                    $valid = $false
                    break
                }
                $selected += $available[$index-1]
            }
            if (-not $valid) { $selected = @() }
        }
        if ($selected.Count -eq 0) { Write-Warning 'Invalid selection. Try again.' }
    } until ($selected.Count -gt 0)
    $SubscriptionIds = @($selected | Select-Object -ExpandProperty Id -Unique)
} else {
    foreach ($id in $SubscriptionIds) {
        if ($id -notin @($available | Select-Object -ExpandProperty Id)) {
            throw "Subscription '$id' is not enabled or is not accessible to the signed-in account."
        }
    }
}
Write-Host "Selected subscriptions: $($SubscriptionIds.Count)" -ForegroundColor Green
$names = @{}
foreach ($sub in $available) { $names[$sub.Id.ToLowerInvariant()] = $sub.Name }
New-Item -ItemType Directory -Force -Path $OutputFolder | Out-Null
$OutputFolder = (Resolve-Path $OutputFolder).Path

$today = [DateTime]::UtcNow.Date
$yesterday = $today.AddDays(-1)
$weekStart = $today.AddDays(-7)
$monthStart = $today.AddDays(1-$today.Day)
$prevMonthStart = $monthStart.AddMonths(-1)
$from = $prevMonthStart
if ($weekStart -lt $from) { $from = $weekStart }
$to = $today.AddTicks(-1)

$body = @{
    type = 'ActualCost'
    timeframe = 'Custom'
    timePeriod = @{
        from = $from.ToString('yyyy-MM-ddTHH:mm:ssZ')
        to = $to.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    dataset = @{
        granularity = 'Daily'
        aggregation = @{ totalCost = @{ name = 'PreTaxCost'; function = 'Sum' } }
        grouping = @(
            @{ type = 'Dimension'; name = 'ResourceId' },
            @{ type = 'Dimension'; name = 'ResourceGroupName' }
        )
    }
} | ConvertTo-Json -Depth 12 -Compress

$daily = [System.Collections.Generic.List[object]]::new()
$failures = [System.Collections.Generic.List[string]]::new()
foreach ($subscriptionId in $SubscriptionIds) {
    Write-Host "Reading Cost Management: $subscriptionId"
    $startCount = $daily.Count
    try {
        Set-AzContext -SubscriptionId $subscriptionId | Out-Null
        $uri = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.CostManagement/query?api-version=2025-03-01"
        $page = 0
        do {
            $page++
            if ($page -gt 1000) { throw 'Pagination safety limit exceeded.' }
            $response = Invoke-AzRestMethod -Method POST -Uri $uri -Payload $body
            if ([int]$response.StatusCode -ne 200) {
                throw "HTTP $($response.StatusCode): $($response.Content)"
            }
            $result = $response.Content | ConvertFrom-Json
            if (-not $result.properties) {
                throw "Unexpected Cost Management response (missing properties): $($response.Content.Substring(0,[Math]::Min(600,$response.Content.Length)))"
            }
            # The Query API returns a dynamic columns array plus positional rows.
            # Never assume that the cost or date is at a fixed index.
            $cols = @($result.properties.columns | ForEach-Object { [string]$_.name })
            $returnedRows = @($result.properties.rows)
            if ($returnedRows.Count -gt 0) {
                $costColumn = @('totalCost','PreTaxCost','Cost','CostInBillingCurrency') |
                    Where-Object { $cols -contains $_ } | Select-Object -First 1
                $dateColumn = @('UsageDate','Date') |
                    Where-Object { $cols -contains $_ } | Select-Object -First 1
                if (-not $costColumn -or -not $dateColumn) {
                    throw "Unexpected Cost Management columns: [$($cols -join ', ')]. Need daily date and cost. Response excerpt: $($response.Content.Substring(0,[Math]::Min(1000,$response.Content.Length)))"
                }
            }
            foreach ($row in $returnedRows) {
                if ($null -eq $row -or $row.Count -ne $cols.Count) {
                    throw "Cost Management row length mismatch. Columns: [$($cols -join ', ')]; row: $($row | ConvertTo-Json -Compress -Depth 4)"
                }
                $r = @{}
                for ($i=0; $i -lt $cols.Count; $i++) { $r[$cols[$i]] = $row[$i] }
                $rawDate = [string]$r[$dateColumn]
                if ($rawDate -match '^\d{8}$') {
                    $date = [datetime]::ParseExact($rawDate,'yyyyMMdd',[Globalization.CultureInfo]::InvariantCulture)
                } else {
                    $date = [datetime]::Parse($rawDate,[Globalization.CultureInfo]::InvariantCulture)
                }
                $costValue = [decimal]0
                if (-not [decimal]::TryParse(
                    [string]$r[$costColumn],
                    [Globalization.NumberStyles]::Any,
                    [Globalization.CultureInfo]::InvariantCulture,
                    [ref]$costValue)) {
                    throw "Invalid cost value '$($r[$costColumn])' for $rawDate."
                }
                $id = [string]$r['ResourceId']
                $name = if ([string]::IsNullOrWhiteSpace($id)) { '(Unallocated / no resource ID)' } else { ($id.TrimEnd('/') -split '/')[-1] }
                $group = [string]$r['ResourceGroupName']
                if ([string]::IsNullOrWhiteSpace($group)) { $group = '(Unassigned)' }
                $currency = [string]$r['Currency']
                if ([string]::IsNullOrWhiteSpace($currency)) { $currency = '(Unknown)' }
                $subName = if ($names.ContainsKey($subscriptionId.ToLowerInvariant())) { $names[$subscriptionId.ToLowerInvariant()] } else { $subscriptionId }
                $daily.Add([pscustomobject]@{
                    Date = $date.ToString('yyyy-MM-dd'); SubscriptionId = $subscriptionId
                    Subscription = $subName; ResourceGroup = $group; ResourceName = $name
                    ResourceId = $id; Currency = $currency
                    Cost = [math]::Round($costValue, 6)
                })
            }
            $uri = [string]$result.properties.nextLink
            if ($uri -and $uri.StartsWith("/")) { $uri = "https://management.azure.com$uri" }
        } while (-not [string]::IsNullOrWhiteSpace($uri))
    } catch {
        while ($daily.Count -gt $startCount) { $daily.RemoveAt($daily.Count - 1) }
        $message = "Subscription $subscriptionId failed: $($_.Exception.Message)"
        Write-Warning $message
        $failures.Add($message)
    }
}
if ($failures.Count -gt 0) {
    $failures | Set-Content -Path (Join-Path $OutputFolder 'Errors.txt') -Encoding UTF8
}
if ($daily.Count -eq 0) {
    if ($failures.Count -gt 0) { throw "No cost records retrieved. See $OutputFolder\Errors.txt" }
    Write-Warning 'No cost records returned for the reporting window.'
}

$summary = [System.Collections.Generic.List[object]]::new()
$groups = $daily | Group-Object -Property SubscriptionId, ResourceId, ResourceGroup, Currency
foreach ($g in $groups) {
    $rows = @($g.Group)
    $first = $rows[0]
    $d = [decimal]0; $w = [decimal]0; $m = [decimal]0; $p = [decimal]0
    foreach ($r in $rows) {
        $date = [datetime]::ParseExact($r.Date,'yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
        if ($date -eq $yesterday) { $d += $r.Cost }
        if ($date -ge $weekStart -and $date -lt $today) { $w += $r.Cost }
        if ($date -ge $monthStart -and $date -lt $today) { $m += $r.Cost }
        if ($date -ge $prevMonthStart -and $date -lt $monthStart) { $p += $r.Cost }
    }
    $summary.Add([pscustomobject]@{
        Subscription = $first.Subscription; SubscriptionId = $first.SubscriptionId
        ResourceGroup = $first.ResourceGroup; ResourceName = $first.ResourceName
        ResourceId = $first.ResourceId; Currency = $first.Currency
        DailyCost = [math]::Round($d, 6); WeeklyCost = [math]::Round($w, 6)
        MonthlyCost = [math]::Round($m, 6); PreviousMonthCost = [math]::Round($p, 6)
    })
}
$dailyPath = Join-Path $OutputFolder 'DailyCost.csv'
$summaryPath = Join-Path $OutputFolder 'ResourceCostSummary.csv'
if ($daily.Count) { $daily | Export-Csv $dailyPath -NoTypeInformation -Encoding UTF8 }
if ($summary.Count) { $summary | Export-Csv $summaryPath -NoTypeInformation -Encoding UTF8 }

# Serialize data safely into a standalone HTML file.
$summaryJson = ConvertTo-Json -InputObject @($summary.ToArray()) -Depth 8 -Compress
$dailyJson = ConvertTo-Json -InputObject @($daily.ToArray()) -Depth 8 -Compress
$summaryJson = $summaryJson.Replace('<','\u003c').Replace('>','\u003e').Replace('&','\u0026')
$dailyJson = $dailyJson.Replace('<','\u003c').Replace('>','\u003e').Replace('&','\u0026')
$meta = [pscustomobject]@{
    Generated = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm UTC')
    Yesterday = $yesterday.ToString('yyyy-MM-dd')
    WeekStart = $weekStart.ToString('yyyy-MM-dd')
    MonthStart = $monthStart.ToString('yyyy-MM-dd')
    PreviousMonthStart = $prevMonthStart.ToString('yyyy-MM-dd')
    FailedSubscriptions = @($failures.ToArray())
}
$metaJson = (ConvertTo-Json -InputObject $meta -Depth 5 -Compress).Replace('<','\u003c').Replace('>','\u003e').Replace('&','\u0026')
$html = @'
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Azure FinOps | Resource Cost Dashboard</title>
<style>
:root{font-family:Segoe UI,Arial,sans-serif;color:#14243b;background:#f3f6fb}*{box-sizing:border-box}body{margin:0}header{background:linear-gradient(120deg,#09234a,#145c9e);color:white;padding:25px max(20px,calc((100% - 1350px)/2))}h1{margin:0 0 6px;font-size:27px}header p{margin:0;color:#c9e3ff;font-size:13px}main{max-width:1390px;margin:auto;padding:22px}.filters,.cards{display:grid;gap:12px}.filters{grid-template-columns:repeat(4,minmax(0,1fr));margin-bottom:18px}.cards{grid-template-columns:repeat(5,minmax(0,1fr));margin-bottom:20px}.card,.panel{background:white;border:1px solid #e2e8f0;border-radius:13px;box-shadow:0 3px 14px #0d37610b}.card{padding:17px}.card .label{font-size:12px;color:#64748b}.card .value{font-size:23px;font-weight:750;margin:7px 0}.card .sub{font-size:11px;color:#64748b}.panel{padding:19px;margin-bottom:18px}label{font-size:12px;font-weight:600;color:#526278}select,input{display:block;width:100%;margin-top:6px;padding:10px;border:1px solid #cbd5e1;border-radius:8px;background:white;color:#14243b;font:inherit}input:focus,select:focus,button:focus-visible{outline:3px solid #93c5fd}h2{font-size:17px;margin:0 0 16px}.grid2{display:grid;grid-template-columns:1fr 1fr;gap:18px}.tablewrap{overflow:auto;max-height:550px}table{width:100%;border-collapse:collapse;font-size:12px;white-space:nowrap}th,td{text-align:left;padding:10px;border-bottom:1px solid #e7edf5}th{position:sticky;top:0;background:#eef4fb;color:#34506e;cursor:pointer}td.num{text-align:right;font-variant-numeric:tabular-nums}th.num{text-align:right}.barrow{display:grid;grid-template-columns:minmax(100px,1fr) 2fr auto;align-items:center;gap:10px;font-size:12px;margin:13px 0}.track{height:12px;background:#eaf1f8;border-radius:20px;overflow:hidden}.fill{height:100%;background:linear-gradient(90deg,#38bdf8,#2563eb);border-radius:20px}.trend{display:flex;align-items:flex-end;gap:3px;height:175px;border-bottom:1px solid #cbd5e1}.trend>div{flex:1;min-width:3px;background:#0e86cf;border-radius:3px 3px 0 0}.muted{font-size:12px;color:#64748b}.notice{padding:12px;border-radius:8px;background:#fff4d8;color:#714c08;margin-bottom:16px;font-size:13px}.actions{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:18px}button{border:0;background:#1267b1;color:white;padding:10px 14px;border-radius:8px;cursor:pointer}button:hover{background:#0b4b83}.small{font-size:11px;overflow-wrap:anywhere}.pill{display:inline-block;background:#e7f3ff;color:#165d99;border-radius:6px;padding:4px 7px}@media(max-width:900px){.cards{grid-template-columns:repeat(2,1fr)}.filters{grid-template-columns:repeat(2,1fr)}.grid2{grid-template-columns:1fr}}@media(max-width:520px){.filters,.cards{grid-template-columns:1fr}main{padding:12px}header{padding:20px}.card .value{font-size:20px}}
</style></head><body>
<header><h1>Azure FinOps Dashboard</h1><p>Actual resource-level costs | Daily, weekly and monthly | <span id="generated"></span></p></header>
<main><div id="warnings"></div>
<div class="filters"><label>Subscription<select id="subscription"></select></label><label>Resource group<select id="group"></select></label><label>Currency<select id="currency"></select></label><label>Search resource<input id="search" type="search" placeholder="Name or resource ID"></label></div>
<div class="cards" id="cards"></div>
<div class="actions"><button id="exportSummary" type="button">Download filtered summary CSV</button><button id="exportDaily" type="button">Download filtered daily CSV</button><button id="reset" type="button">Reset filters</button></div>
<div class="grid2"><section class="panel"><h2>Top 10 resources by month-to-date cost</h2><div id="top"></div></section><section class="panel"><h2>Daily cost trend</h2><div id="trend"></div><p class="muted">Last 30 completed UTC days; hover over bars for date and cost.</p></section></div>
<section class="panel"><h2>Resource-level cost breakdown <span id="count" class="pill"></span></h2><div class="tablewrap"><table><thead><tr><th data-sort="Subscription">Subscription</th><th data-sort="ResourceGroup">Resource group</th><th data-sort="ResourceName">Resource</th><th data-sort="DailyCost" class="num">Yesterday</th><th data-sort="WeeklyCost" class="num">Last 7 days</th><th data-sort="MonthlyCost" class="num">Month to date</th><th data-sort="PreviousMonthCost" class="num">Previous month</th><th>Currency</th></tr></thead><tbody id="rows"></tbody></table></div></section>
<p class="muted">ActualCost from Azure Cost Management. Historical charges may be revised after ingestion. Unallocated charges have no resource ID. Costs are not exchange-rate converted. Reservations and savings plans may appear differently in ActualCost versus AmortizedCost. The dashboard is a static snapshot; rerun the PowerShell script to refresh.</p></main>
<script>
const summary=__SUMMARY__, daily=__DAILY__, meta=__META__;
const $=id=>document.getElementById(id);
const unique=a=>[...new Set(a)].sort((x,y)=>String(x).localeCompare(String(y)));
const fmt=n=>Number(n||0).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2});
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
let sortKey='MonthlyCost',sortDir=-1;
function options(el,vals,all){const old=el.value;el.replaceChildren();const opt=document.createElement('option');opt.value='';opt.textContent=all;el.appendChild(opt);vals.forEach(v=>{const o=document.createElement('option');o.value=v;o.textContent=v;el.appendChild(o)});el.value=vals.includes(old)?old:''}
function filtered(){const s=$('subscription').value,g=$('group').value,c=$('currency').value,q=$('search').value.trim().toLowerCase();return summary.filter(r=>(!s||r.SubscriptionId===s)&&(!g||r.ResourceGroup===g)&&(!c||r.Currency===c)&&(!q||(r.ResourceName+' '+r.ResourceId).toLowerCase().includes(q)))}
function csv(rows,filename){if(!rows.length){alert('No rows to export.');return}const keys=Object.keys(rows[0]);const quote=v=>'"'+String(v??'').replace(/"/g,'""')+'"';const text=[keys.map(quote).join(','),...rows.map(r=>keys.map(k=>quote(r[k])).join(','))].join('\r\n');const url=URL.createObjectURL(new Blob(['\ufeff',text],{type:'text/csv;charset=utf-8'}));const a=document.createElement('a');a.href=url;a.download=filename;a.click();setTimeout(()=>URL.revokeObjectURL(url),1000)}
function render(){const a=filtered(),currency=$('currency').value||'Multiple currencies';const sums=k=>a.reduce((n,r)=>n+Number(r[k]||0),0);const tiles=[['Yesterday',fmt(sums('DailyCost'))],['Last 7 days',fmt(sums('WeeklyCost'))],['Month to date',fmt(sums('MonthlyCost'))],['Previous month',fmt(sums('PreviousMonthCost'))],['Resources',a.length.toLocaleString('en-US')]];
$('cards').innerHTML=tiles.map(([label,value],i)=>`<div class="card"><div class="label">${label}</div><div class="value">${value}</div><div class="sub">${i===4?'Matching resource entries':esc(currency)}</div></div>`).join('');
$('count').textContent=a.length+' rows';
const sorted=[...a].sort((x,y)=>{const xv=x[sortKey],yv=y[sortKey];return (typeof xv==='number'?(xv-yv):String(xv).localeCompare(String(yv)))*sortDir});
$('rows').innerHTML=sorted.map(r=>`<tr><td>${esc(r.Subscription)}</td><td>${esc(r.ResourceGroup)}</td><td title="${esc(r.ResourceId)}">${esc(r.ResourceName)}</td><td class="num">${fmt(r.DailyCost)}</td><td class="num">${fmt(r.WeeklyCost)}</td><td class="num">${fmt(r.MonthlyCost)}</td><td class="num">${fmt(r.PreviousMonthCost)}</td><td>${esc(r.Currency)}</td></tr>`).join('')||'<tr><td colspan="8">No cost records for these filters.</td></tr>';
const top=[...a].sort((x,y)=>y.MonthlyCost-x.MonthlyCost).slice(0,10),max=Math.max(0,...top.map(x=>x.MonthlyCost));
$('top').innerHTML=top.map(r=>`<div class="barrow"><span title="${esc(r.ResourceId)}">${esc(r.ResourceName)}</span><div class="track"><div class="fill" style="width:${max>0?Math.max(0,r.MonthlyCost/max*100):0}%"></div></div><strong>${fmt(r.MonthlyCost)}</strong></div>`).join('')||'<p class="muted">No records.</p>';
const keys=new Set(a.map(r=>r.SubscriptionId+'|'+r.ResourceId+'|'+r.ResourceGroup+'|'+r.Currency));const dateMin=new Date(meta.Yesterday+'T00:00:00Z');dateMin.setUTCDate(dateMin.getUTCDate()-29);const min=dateMin.toISOString().slice(0,10);const totals=new Map();for(const r of daily){if(r.Date<min||r.Date>meta.Yesterday)continue;if(!keys.has(r.SubscriptionId+'|'+r.ResourceId+'|'+r.ResourceGroup+'|'+r.Currency))continue;totals.set(r.Date,(totals.get(r.Date)||0)+Number(r.Cost))}const vals=[];for(let i=0;i<30;i++){const d=new Date(min+'T00:00:00Z');d.setUTCDate(d.getUTCDate()+i);const key=d.toISOString().slice(0,10);vals.push([key,totals.get(key)||0])}const high=Math.max(0,...vals.map(x=>x[1]));$('trend').innerHTML=`<div class="trend">${vals.map(([date,value])=>`<div title="${date}: ${fmt(value)} ${esc(currency)}" style="height:${high>0?Math.max(0,value/high*100):0}%"></div>`).join('')}</div><p class="small muted">${min} to ${meta.Yesterday}</p>`;
}
function updateGroups(){const sub=$('subscription').value;options($('group'),unique(summary.filter(r=>!sub||r.SubscriptionId===sub).map(r=>r.ResourceGroup)),'All resource groups');render()}
$('generated').textContent=meta.Generated;
options($('subscription'),unique(summary.map(r=>r.SubscriptionId)),'All subscriptions');for(const o of $('subscription').options){const match=summary.find(r=>r.SubscriptionId===o.value);if(match)o.textContent=match.Subscription+' ('+o.value+')'}
options($('currency'),unique(summary.map(r=>r.Currency)),'All currencies (do not sum across currencies)');
if(unique(summary.map(r=>r.Currency)).length>1){$('currency').value=unique(summary.map(r=>r.Currency))[0];$('warnings').innerHTML+='<div class="notice">Multiple currencies detected. Select a currency before interpreting total costs; no conversion is performed.</div>'}
if(meta.FailedSubscriptions.length){$('warnings').innerHTML+='<div class="notice">Some subscriptions could not be queried: '+meta.FailedSubscriptions.map(esc).join('; ')+'</div>'}
$('subscription').addEventListener('change',updateGroups);$('group').addEventListener('change',render);$('currency').addEventListener('change',render);$('search').addEventListener('input',render);
$('reset').addEventListener('click',()=>{$('subscription').value='';$('currency').value=unique(summary.map(r=>r.Currency)).length>1?unique(summary.map(r=>r.Currency))[0]:'';$('search').value='';updateGroups()});
$('exportSummary').addEventListener('click',()=>csv(filtered(),'FinOps_FilteredSummary.csv'));
$('exportDaily').addEventListener('click',()=>{const a=filtered(),keys=new Set(a.map(r=>r.SubscriptionId+'|'+r.ResourceId+'|'+r.ResourceGroup+'|'+r.Currency));csv(daily.filter(r=>keys.has(r.SubscriptionId+'|'+r.ResourceId+'|'+r.ResourceGroup+'|'+r.Currency)),'FinOps_FilteredDaily.csv')});
document.querySelectorAll('th[data-sort]').forEach(th=>th.addEventListener('click',()=>{const k=th.dataset.sort;sortDir=k===sortKey?-sortDir:(['DailyCost','WeeklyCost','MonthlyCost','PreviousMonthCost'].includes(k)?-1:1);sortKey=k;render()}));
updateGroups();
</script></body></html>
'@
$html = $html.Replace('__SUMMARY__',$summaryJson).Replace('__DAILY__',$dailyJson).Replace('__META__',$metaJson)
$htmlPath = Join-Path $OutputFolder 'Azure-FinOps-Dashboard.html'
[System.IO.File]::WriteAllText($htmlPath,$html,[System.Text.UTF8Encoding]::new($false))
Write-Host "Dashboard: $htmlPath" -ForegroundColor Green
Write-Host "Daily CSV: $dailyPath"
Write-Host "Summary CSV: $summaryPath"
if ($OpenDashboard) { Start-Process $htmlPath }
