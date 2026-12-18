# Role: Database Availability Group from the installed Exchange servers.
# Runs on the first Exchange server after every member reports DONE-exchange.
# Starts as SYSTEM, re-registers itself as DOMAIN\Administrator (EMS + AD).
# IP-less DAG (no cluster administrative access point, WS2012 R2+), file share
# witness on a non-Exchange server; every mailbox database gets a copy on every
# other member, then the role waits for the copies to become Healthy.
# Placeholders: __VMTAG__ __TASK__ __NETBIOS__ __DAG_NAME__ __DAG_MEMBERS__
#   (comma list) __WITNESS__ (computer name) __WITNESS_IS_DC__ (yes|no) __LAB_PW__

$VmTag     = '__VMTAG__'
$Task      = '__TASK__'
$NetBios   = '__NETBIOS__'
$DagName   = '__DAG_NAME__'
$Members   = '__DAG_MEMBERS__' -split ','
$Witness   = '__WITNESS__'
$WitnessDc = '__WITNESS_IS_DC__'

$dir = 'C:\Lab'; $log = "$dir\$Task.log"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
function Log($m) { Add-Content -Path $log -Value ((Get-Date).ToString('s') + '  ' + $m) }
function Status($s) { Set-Content -Path "$dir\status.txt" -Value "$VmTag|$s" -Encoding Ascii; Log "STATUS=$s" }

if (([Security.Principal.WindowsIdentity]::GetCurrent()).Name -eq 'NT AUTHORITY\SYSTEM') {
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File $dir\$Task.ps1"
    $st  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    $t   = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1))
    Register-ScheduledTask -TaskName $Task -Action $act -Settings $st -Trigger $t `
        -User "$NetBios\Administrator" -Password '__LAB_PW__' -RunLevel Highest -Force | Out-Null
    Start-ScheduledTask -TaskName $Task
    Status 'role-dag|task-registered'
    return
}

$ErrorActionPreference = 'Continue'

# The witness share is created by Exchange itself, which needs local admin on
# the witness: "Exchange Trusted Subsystem" into Administrators. On a DC there
# is no local group - it is the domain's builtin Administrators.
Status 'role-dag|witness'
Import-Module ActiveDirectory
try {
    if ($WitnessDc -eq 'yes') {
        Add-ADGroupMember -Identity 'Administrators' -Members 'Exchange Trusted Subsystem' -ErrorAction Stop
    } else {
        Invoke-Command -ComputerName $Witness -ScriptBlock {
            param($nb) Add-LocalGroupMember -Group 'Administrators' -Member "$nb\Exchange Trusted Subsystem" -ErrorAction SilentlyContinue
        } -ArgumentList $NetBios -ErrorAction Stop
    }
    Log "Exchange Trusted Subsystem is admin on $Witness"
} catch { Log ('witness admin: ' + $_.Exception.Message) }

. 'C:\Program Files\Microsoft\Exchange Server\V15\bin\RemoteExchange.ps1' | Out-Null
Connect-ExchangeServer -auto -ClientApplication:ManagementShell | Out-Null

Status 'role-dag|create'
if (-not (Get-DatabaseAvailabilityGroup $DagName -ErrorAction SilentlyContinue)) {
    New-DatabaseAvailabilityGroup -Name $DagName -WitnessServer $Witness -WitnessDirectory "C:\DAGWitness\$DagName" `
        -DatabaseAvailabilityGroupIpAddresses ([System.Net.IPAddress]::None) -ErrorAction Continue | Out-Null
}
foreach ($m in $Members) {
    $dag = Get-DatabaseAvailabilityGroup $DagName
    if (-not ($dag.Servers | Where-Object { $_.Name -eq $m })) {
        Status "role-dag|add-$m"
        # installs Failover Clustering on the member if missing and creates the cluster on the first add
        Add-DatabaseAvailabilityGroupServer -Identity $DagName -MailboxServer $m -ErrorAction Continue | Out-Null
        Log "added $m"
    }
}
$dag = Get-DatabaseAvailabilityGroup $DagName
if (@($dag.Servers).Count -lt $Members.Count) { Status 'role-dag|members-error'; return }

Status 'role-dag|copies'
foreach ($db in (Get-MailboxDatabase | Where-Object { $Members -contains $_.Server.Name })) {
    $pref = 2
    foreach ($m in $Members) {
        $has = Get-MailboxDatabaseCopyStatus -Identity "$($db.Name)\$m" -ErrorAction SilentlyContinue
        if (-not $has) {
            Add-MailboxDatabaseCopy -Identity $db.Name -MailboxServer $m -ActivationPreference $pref -ErrorAction Continue | Out-Null
            Log "copy of $($db.Name) on $m (seeding)"
            $pref++
        }
    }
}

# seeding of an empty lab database takes minutes, not hours
Status 'role-dag|seeding'
$ok = $false
for ($i = 0; $i -lt 40; $i++) {
    $st = Get-MailboxDatabase | Where-Object { $Members -contains $_.Server.Name } | ForEach-Object { Get-MailboxDatabaseCopyStatus -Identity $_.Name }
    $bad = $st | Where-Object { $_.Status -notin 'Mounted', 'Healthy' }
    if ($st -and -not $bad) { $ok = $true; break }
    Start-Sleep 30
}
$st | ForEach-Object { Log ("$($_.Name) $($_.Status) copyQ=$($_.CopyQueueLength) replayQ=$($_.ReplayQueueLength)") }
if ($ok) { Status 'role-dag|DONE-dag' } else { Status 'role-dag|copies-error' }
Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
