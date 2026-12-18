# Role: AD FS farm (first node) on a domain-joined member server.
# Pushed by deploy.sh with run_role after the CA reports DONE-adcs and the
# sts DNS record exists. Starts as SYSTEM, re-registers itself as a task under
# DOMAIN\Administrator (KDS root key, gMSA and the farm need Domain Admins).
# Steps: KDS root key -> gMSA -> CA-issued TLS cert -> ADFS-Federation ->
# Install-AdfsFarm -> Forms as primary auth -> metadata check.
# Placeholders: __VMTAG__ __TASK__ __NETBIOS__ __DOMAIN__ __STS_FQDN__ __GMSA__ __LAB_PW__

$VmTag   = '__VMTAG__'
$Task    = '__TASK__'
$NetBios = '__NETBIOS__'
$Domain  = '__DOMAIN__'
$FsName  = '__STS_FQDN__'
$Gmsa    = '__GMSA__'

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
    Status 'role-adfs|task-registered'
    return
}

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ((Get-Service adfssrv -ErrorAction SilentlyContinue).Status -eq 'Running') {
    Status 'role-adfs|DONE-adfs'
    Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
    return
}

Status 'role-adfs|features'
$r = Install-WindowsFeature ADFS-Federation, RSAT-AD-PowerShell -IncludeManagementTools
Log ('features success=' + $r.Success)
Import-Module ActiveDirectory

# The enterprise root reaches members with the next policy refresh; pull it now
# so the CA-issued cert chains and Get-Certificate finds the enrollment service.
& gpupdate.exe /target:computer /force | Out-Null
& certutil.exe -pulse | Out-Null

Status 'role-adfs|kds-gmsa'
try {
    if (-not (Get-KdsRootKey -ErrorAction SilentlyContinue)) {
        # -10 h makes the key usable at once; fine in a single-DC lab, in
        # production let it replicate (default effective time + 10 h).
        Add-KdsRootKey -EffectiveTime ((Get-Date).AddHours(-10)) -ErrorAction Stop | Out-Null
        Log 'KDS root key created'
    }
    if (-not (Get-ADServiceAccount -Filter "Name -eq '$Gmsa'" -ErrorAction SilentlyContinue)) {
        New-ADServiceAccount -Name $Gmsa -DNSHostName $FsName `
            -PrincipalsAllowedToRetrieveManagedPassword "$env:COMPUTERNAME`$" -ErrorAction Stop
        Log "gMSA $Gmsa created"
    }
} catch { Log ('kds/gmsa: ' + $_.Exception.Message); Status 'role-adfs|gmsa-error'; return }

# CA-issued, not self-signed: a self-signed AD FS cert works behind HAProxy
# (verify none) but Web Application Proxy refuses the trust (UntrustedRoot).
Status 'role-adfs|cert'
$thumb = (Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$FsName" } | Select-Object -First 1).Thumbprint
for ($i = 0; ($i -lt 10) -and (-not $thumb); $i++) {
    try {
        $c = Get-Certificate -Template 'WebServer' -SubjectName "CN=$FsName" `
            -DnsName $FsName, "enterpriseregistration.$Domain" -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop
        $thumb = $c.Certificate.Thumbprint
        Log "cert issued $thumb"
    } catch {
        Log ("cert attempt $i : " + $_.Exception.Message)
        & certutil.exe -pulse | Out-Null
        Start-Sleep 30
    }
}
if (-not $thumb) { Status 'role-adfs|cert-error'; return }

Status 'role-adfs|farm'
try {
    Import-Module ADFS -ErrorAction Stop
    Install-AdfsFarm -CertificateThumbprint $thumb -FederationServiceName $FsName `
        -FederationServiceDisplayName "$NetBios SSO" `
        -GroupServiceAccountIdentifier "$NetBios\$Gmsa`$" -OverwriteConfiguration -ErrorAction Stop | Out-Null
    Log 'Install-AdfsFarm done'
} catch { Log ('farm: ' + $_.Exception.Message); Status 'role-adfs|farm-error'; return }

# Forms, not WIA: the modern-auth popup in Outlook and the Keycloak hop expect
# a form-based primary authentication.
try {
    Set-AdfsGlobalAuthenticationPolicy -PrimaryIntranetAuthenticationProvider FormsAuthentication `
        -PrimaryExtranetAuthenticationProvider FormsAuthentication -ErrorAction Stop
} catch { Log ('auth policy: ' + $_.Exception.Message) }

Status 'role-adfs|verify'
$ok = $false
for ($i = 0; $i -lt 20; $i++) {
    try {
        $resp = Invoke-WebRequest -Uri "https://$FsName/FederationMetadata/2007-06/FederationMetadata.xml" -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
        if ($resp.StatusCode -eq 200) { $ok = $true; break }
    } catch { Log ('metadata: ' + $_.Exception.Message) }
    Start-Sleep 30
}
if ($ok) { Status 'role-adfs|DONE-adfs' } else { Status 'role-adfs|verify-error' }
Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
