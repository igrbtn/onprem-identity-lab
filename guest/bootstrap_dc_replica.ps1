# Guest bootstrap: additional domain controller (replica) in the existing forest.
# Static IP with the first DC as DNS, wait until AD really answers, then
# Install-ADDSDomainController (it joins and promotes in one go) with retries.
# Placeholders are filled by build.sh. Survives the promo reboot via C:\Lab\state.txt.

$VmTag   = '__VMTAG__'
$IP      = '__IP__'
$Prefix  = __PREFIX__
$Gateway = '__GW__'
$DnsSrv  = '__DNS__'
$Domain  = '__DOMAIN__'
$NetBios = '__NETBIOS__'
$DcFqdn  = '__DC_FQDN__'
$Forward = '__DNS_FORWARD__'

$ErrorActionPreference = 'Continue'
$dir = 'C:\Lab'; $stateFile = "$dir\state.txt"; $log = "$dir\bootstrap.log"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
function Log($m) { Add-Content -Path $log -Value ((Get-Date).ToString('s') + '  ' + $m) }
function Status($s) { Set-Content -Path "$dir\status.txt" -Value "$VmTag|$s" -Encoding Ascii; Log "STATUS=$s" }

function Install-VirtioDrivers {
    # MUST run before the guest agent: the agent talks to the host over
    # virtio-serial, and WinPE only injects boot-critical drivers, so vioserial
    # is missing on a fresh install. Without it QEMU-GA installs but never runs.
    foreach ($d in (Get-PSDrive -PSProvider FileSystem).Name) {
        $path = "${d}:\virtio"
        if (Test-Path $path) {
            Get-ChildItem -Path $path -Filter *.inf -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
                & pnputil.exe /add-driver $_.FullName /install | Out-Null
            }
            Log "virtio drivers installed from $path"
            return
        }
    }
    Log 'virtio driver folder not found on any drive'
}

function Install-GuestAgent {
    if ((Get-Service QEMU-GA -ErrorAction SilentlyContinue).Status -eq 'Running') { return }
    foreach ($d in (Get-PSDrive -PSProvider FileSystem).Name) {
        $msi = "${d}:\guest-agent\qemu-ga-x86_64.msi"
        if (Test-Path $msi) {
            Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", '/qn', '/norestart' -Wait
            Start-Service QEMU-GA -ErrorAction SilentlyContinue
            Log ("guest agent installed from $msi, service: " + (Get-Service QEMU-GA -ErrorAction SilentlyContinue).Status)
            return
        }
    }
    Log 'guest agent MSI not found on any drive'
}

$step = if (Test-Path $stateFile) { (Get-Content $stateFile -Raw).Trim() } else { 'start' }
Log "=== fired, step=$step ==="

if ($step -eq 'start') {
    Status 'bootstrap|waiting-setup'
    for ($i = 0; $i -lt 90; $i++) {
        $sip  = (Get-ItemProperty 'HKLM:\SYSTEM\Setup' -Name SystemSetupInProgress -ErrorAction SilentlyContinue).SystemSetupInProgress
        $oobe = (Get-ItemProperty 'HKLM:\SYSTEM\Setup' -Name OOBEInProgress -ErrorAction SilentlyContinue).OOBEInProgress
        if (($sip -ne 1) -and ($oobe -ne 1)) { break }
        Start-Sleep 10
    }
    Install-VirtioDrivers
    Install-GuestAgent
    Status 'bootstrap|network'
    # hard gate: joining a domain without a NIC cannot work
    $ifc = $null
    for ($i = 0; $i -lt 30; $i++) {
        $ifc = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
        if ($ifc) { break }
        Start-Sleep 10
    }
    if (-not $ifc) {
        Log 'no NIC in Up state - check the network driver'
        Status 'bootstrap|no-nic'
        return
    }
    try {
        Get-NetIPAddress -InterfaceIndex $ifc.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
        Remove-NetRoute -InterfaceIndex $ifc.ifIndex -Confirm:$false -ErrorAction SilentlyContinue
        New-NetIPAddress -InterfaceIndex $ifc.ifIndex -IPAddress $IP -PrefixLength $Prefix -DefaultGateway $Gateway -ErrorAction Stop | Out-Null
        Set-DnsClientServerAddress -InterfaceIndex $ifc.ifIndex -ServerAddresses $DnsSrv
        Log "static IP $IP, DNS $DnsSrv set on $($ifc.Name)"
    } catch {
        Log ('net cfg ERROR: ' + $_.Exception.Message)
        Status 'bootstrap|net-error'
        return
    }

    Status 'bootstrap|waiting-dc'
    $dcUp = $false
    for ($i = 0; $i -lt 90; $i++) {
        try {
            $srv = Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$Domain" -Type SRV -Server $DnsSrv -ErrorAction Stop
            $ldap = Test-NetConnection -ComputerName $DnsSrv -Port 389 -WarningAction SilentlyContinue
            if ($srv -and $ldap.TcpTestSucceeded) { $dcUp = $true; break }
        } catch { }
        Start-Sleep 20
    }
    if (-not $dcUp) { Status 'bootstrap|dc-not-ready'; return }

    Status 'bootstrap|features'
    $r = Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools
    Log ('features success=' + $r.Success)

    Status 'bootstrap|promoting'
    Import-Module ADDSDeployment
    $sec  = ConvertTo-SecureString '__LAB_PW__' -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential("$NetBios\Administrator", $sec)
    # same lesson as the member join: SRV + LDAP answer before AD accepts a new
    # DC, so the real operation is retried instead of guessing readiness
    for ($try = 1; $try -le 10; $try++) {
        # next state BEFORE promoting: the promotion reboots the machine
        Set-Content $stateFile 'promote'
        try {
            Install-ADDSDomainController -DomainName $Domain -Credential $cred -InstallDns:$true `
                -ReplicationSourceDC $DcFqdn -SafeModeAdministratorPassword $sec `
                -NoRebootOnCompletion:$false -Force:$true -ErrorAction Stop | Out-Null
            Log "Install-ADDSDomainController returned on attempt $try (reboot pending)"
            return
        } catch {
            Set-Content $stateFile 'start'
            Log ("promo attempt $try failed: " + $_.Exception.Message)
            Status "bootstrap|promote-retry-$try"
            Start-Sleep 60
        }
    }
    Status 'bootstrap|promote-error'
    return
}

if ($step -eq 'promote') {
    Status 'bootstrap|verify'
    $ok = $false
    for ($i = 0; $i -lt 30; $i++) {
        try {
            Import-Module ActiveDirectory -ErrorAction Stop
            $me = Get-ADDomainController -Identity $env:COMPUTERNAME -ErrorAction Stop
            if ($me.Domain -eq $Domain) { $ok = $true; break }
        } catch { Start-Sleep 20 }
    }
    if (-not $ok) { Status 'bootstrap|adws-not-ready'; return }
    # a DC asks a partner first and itself second; asking only itself after a
    # restart can stall netlogon until its own DNS has loaded the zones
    $ifc = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
    Set-DnsClientServerAddress -InterfaceIndex $ifc.ifIndex -ServerAddresses $DnsSrv, '127.0.0.1'
    try { Set-DnsServerForwarder -IPAddress $Forward -ErrorAction Stop | Out-Null } catch { Log ('forwarder: ' + $_.Exception.Message) }
    & repadmin.exe /syncall /AdeP | Out-Null
    Set-Content $stateFile 'done'
    Status 'DONE-replica'
    Disable-ScheduledTask -TaskName 'Lab-Bootstrap' -ErrorAction SilentlyContinue | Out-Null
    return
}
Log "no action for step=$step"
