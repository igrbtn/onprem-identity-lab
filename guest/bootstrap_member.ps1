# Guest bootstrap: member server - static IP, wait for the DC, domain join.
# Roles (AD FS, Keycloak, Exchange) are pushed later by deploy.sh once the
# guest reports DONE-node. Placeholders are filled by build.sh.
# Survives the join reboot via C:\Lab\state.txt.

$VmTag   = '__VMTAG__'
$IP      = '__IP__'
$Prefix  = __PREFIX__
$Gateway = '__GW__'
$DnsSrv  = '__DNS__'
$DnsAll  = '__DNS_ALL__' -split ','
$Domain  = '__DOMAIN__'
$NetBios = '__NETBIOS__'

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
        Set-DnsClientServerAddress -InterfaceIndex $ifc.ifIndex -ServerAddresses $DnsAll
        Log "static IP $IP, DNS $($DnsAll -join ',') set on $($ifc.Name)"
    } catch {
        Log ('net cfg ERROR: ' + $_.Exception.Message)
        Status 'bootstrap|net-error'
        return
    }

    # client Windows (ProductType 1) has no server features: it only joins the domain.
    # Its power plan sleeps / hibernates an idle VM (the lab saw a Windows 11 guest power
    # itself off after an hour) - a lab machine stays on.
    if ((Get-CimInstance Win32_OperatingSystem).ProductType -eq 1) {
        & powercfg.exe /change standby-timeout-ac 0
        & powercfg.exe /change hibernate-timeout-ac 0
        & powercfg.exe /hibernate off
        Log 'client power plan: no sleep, no hibernate'
    }
    Status 'bootstrap|waiting-dc'
    # DNS answering is NOT enough: the DC serves DNS long before AD itself is
    # usable, so a join at that moment fails with "domain could not be
    # contacted". Wait for the SRV records netlogon publishes plus LDAP.
    $dcUp = $false
    for ($i = 0; $i -lt 90; $i++) {
        try {
            $srv = Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$Domain" -Type SRV -Server $DnsSrv -ErrorAction Stop
            $ldap = Test-NetConnection -ComputerName $DnsSrv -Port 389 -WarningAction SilentlyContinue
            if ($srv -and $ldap.TcpTestSucceeded) { $dcUp = $true; break }
        } catch { }
        Start-Sleep 20
    }
    if (-not $dcUp) { Status 'bootstrap|dc-not-ready'; Log 'AD not reachable yet; will retry on next trigger'; return }
    Log 'domain controller is serving LDAP and SRV records'

    # next state BEFORE joining: Add-Computer reboots the machine
    Set-Content $stateFile 'joined'
    Status 'bootstrap|joining'
    # Retry the join itself rather than trying to predict when AD is ready.
    # SRV records and LDAP answer minutes before the domain actually accepts a
    # join, so every readiness probe is a guess; attempting the real operation
    # is the only honest test. The scheduled task retry stays as an outer net.
    $sec  = ConvertTo-SecureString '__LAB_PW__' -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential("$NetBios\Administrator", $sec)
    for ($try = 1; $try -le 15; $try++) {
        try {
            Add-Computer -DomainName $Domain -Credential $cred -Force -Restart -ErrorAction Stop
            Log "Add-Computer issued on attempt $try (reboot expected)"
            return
        } catch {
            Log ("join attempt $try failed: " + $_.Exception.Message)
            Status "bootstrap|joining-retry-$try"
            Start-Sleep 60
        }
    }
    Log 'join did not succeed after 15 attempts'
    Status 'bootstrap|join-error'
    Set-Content $stateFile 'start'
    return
}

if ($step -eq 'joined') {
    Status 'bootstrap|verify'
    $cs = Get-CimInstance Win32_ComputerSystem
    if ($cs.PartOfDomain -and $cs.Domain -eq $Domain) {
        Set-Content $stateFile 'done'
        Status 'DONE-node'
        Log ('joined domain: ' + $cs.Domain)
        Disable-ScheduledTask -TaskName 'Lab-Bootstrap' -ErrorAction SilentlyContinue | Out-Null
    } else {
        Status 'bootstrap|not-joined-yet'
        Log ('not joined: PartOfDomain=' + $cs.PartOfDomain + ' Domain=' + $cs.Domain)
    }
    return
}
Log "no action for step=$step"
