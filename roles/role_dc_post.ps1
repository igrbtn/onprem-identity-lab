# Role: first-DC housekeeping for the HA topology, run after the replica DC and
# the CA are up. Starts as SYSTEM, re-registers itself as DOMAIN\Administrator.
#  - DNS client: the partner DC first, itself second;
#  - LDAP bind account for Keycloak (svc-kc-ldap, read only by use);
#  - root CA certificate as PEM in C:\Lab\ca.pem (Keycloak truststore, HAProxy);
#  - signs C:\Lab\csr\req.csr on the enterprise CA (template WebServer) into
#    C:\Lab\csr\cert.pem: Linux hosts (HAProxy) cannot enroll themselves.
# Placeholders: __VMTAG__ __TASK__ __NETBIOS__ __DOMAIN__ __CA_NAME__ __PARTNER_IP__
#   __USERS_DN__ __LAB_PW__

$VmTag     = '__VMTAG__'
$Task      = '__TASK__'
$NetBios   = '__NETBIOS__'
$Domain    = '__DOMAIN__'
$CaName    = '__CA_NAME__'
$PartnerIp = '__PARTNER_IP__'
$UsersDn   = '__USERS_DN__'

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
    Status 'role-dcpost|task-registered'
    return
}

$ErrorActionPreference = 'Continue'
Import-Module ActiveDirectory

if ($PartnerIp -and $PartnerIp -ne 'none') {
    $ifc = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
    Set-DnsClientServerAddress -InterfaceIndex $ifc.ifIndex -ServerAddresses $PartnerIp, '127.0.0.1'
    Log "DNS client: $PartnerIp, 127.0.0.1"
}

Status 'role-dcpost|bind-account'
$bind = 'svc-kc-ldap'
if (-not (Get-ADUser -Filter "SamAccountName -eq '$bind'" -ErrorAction SilentlyContinue)) {
    New-ADUser -Name $bind -SamAccountName $bind -UserPrincipalName "$bind@$Domain" -Path $UsersDn `
        -AccountPassword (ConvertTo-SecureString '__LAB_PW__' -AsPlainText -Force) `
        -PasswordNeverExpires $true -CannotChangePassword $true -Enabled $true `
        -Description 'Keycloak LDAP federation (read only)'
    Log "bind account $bind created"
}

Status 'role-dcpost|ca-pem'
$root = Get-ChildItem Cert:\LocalMachine\Root | Where-Object { $_.Subject -match "CN=$CaName" } | Select-Object -First 1
if (-not $root) { Status 'role-dcpost|ca-error'; return }
$pem = "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($root.RawData, 'InsertLineBreaks') + "`n-----END CERTIFICATE-----`n"
Set-Content -Path "$dir\ca.pem" -Value $pem -Encoding Ascii -NoNewline

$csr = "$dir\csr\req.csr"
if (Test-Path $csr) {
    Status 'role-dcpost|sign-csr'
    Remove-Item "$dir\csr\cert.cer", "$dir\csr\cert.pem" -ErrorAction SilentlyContinue
    $out = & certreq.exe -q -submit -config "$env:COMPUTERNAME.$Domain\$CaName" -attrib 'CertificateTemplate:WebServer' $csr "$dir\csr\cert.cer" 2>&1
    Log ('certreq: ' + ($out -join ' / '))
    if (-not (Test-Path "$dir\csr\cert.cer")) { Status 'role-dcpost|sign-error'; return }
    $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2("$dir\csr\cert.cer")
    $cpem = "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($c.RawData, 'InsertLineBreaks') + "`n-----END CERTIFICATE-----`n"
    Set-Content -Path "$dir\csr\cert.pem" -Value $cpem -Encoding Ascii -NoNewline
    Log "signed $($c.Subject) $($c.Thumbprint)"
}

Status 'role-dcpost|DONE-dcpost'
Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
