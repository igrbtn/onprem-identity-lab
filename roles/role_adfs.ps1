# Role: AD FS farm node on a domain-joined member server (WID farm).
#   ADFS_MODE=primary: KDS root key -> gMSA (every farm host may read it) ->
#     CA-issued TLS cert with an exportable key -> Install-AdfsFarm -> Forms as
#     primary auth -> PFX left in C:\Lab\adfs-ssl.pfx for the other nodes.
#   ADFS_MODE=node: import that PFX (deploy.sh copies it over) -> Add-AdfsFarmNode
#     against the primary. Every node serves the same certificate.
# Starts as SYSTEM, re-registers itself as a task under DOMAIN\Administrator.
# Placeholders: __VMTAG__ __TASK__ __NETBIOS__ __DOMAIN__ __STS_FQDN__ __GMSA__
#   __GMSA_HOSTS__ (comma list of farm computer names) __ADFS_MODE__ __PRIMARY_FQDN__ __LAB_PW__

$VmTag   = '__VMTAG__'
$Task    = '__TASK__'
$NetBios = '__NETBIOS__'
$Domain  = '__DOMAIN__'
$FsName  = '__STS_FQDN__'
$Gmsa    = '__GMSA__'
$Hosts   = '__GMSA_HOSTS__' -split ','
$Mode    = '__ADFS_MODE__'
$Primary = '__PRIMARY_FQDN__'
$Pfx     = 'C:\Lab\adfs-ssl.pfx'
$PfxPw   = ConvertTo-SecureString '__LAB_PW__' -AsPlainText -Force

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
# so the CA-issued cert chains and certreq finds the enrollment service.
& gpupdate.exe /target:computer /force | Out-Null
& certutil.exe -pulse | Out-Null

if ($Mode -eq 'primary') {
    Status 'role-adfs|kds-gmsa'
    try {
        if (-not (Get-KdsRootKey -ErrorAction SilentlyContinue)) {
            # -10 h makes the key usable at once; fine in a lab, in production
            # let it replicate (default effective time + 10 h).
            Add-KdsRootKey -EffectiveTime ((Get-Date).AddHours(-10)) -ErrorAction Stop | Out-Null
            Log 'KDS root key created'
        }
        $principals = $Hosts | ForEach-Object { "$($_.Trim())`$" }
        if (-not (Get-ADServiceAccount -Filter "Name -eq '$Gmsa'" -ErrorAction SilentlyContinue)) {
            New-ADServiceAccount -Name $Gmsa -DNSHostName $FsName `
                -PrincipalsAllowedToRetrieveManagedPassword $principals -ErrorAction Stop
            Log "gMSA $Gmsa created for $($principals -join ',')"
        } else {
            Set-ADServiceAccount -Identity $Gmsa -PrincipalsAllowedToRetrieveManagedPassword $principals
        }
    } catch { Log ('kds/gmsa: ' + $_.Exception.Message); Status 'role-adfs|gmsa-error'; return }
}

# CA-issued, not self-signed: a self-signed AD FS cert works behind HAProxy
# (verify none) but Web Application Proxy refuses the trust (UntrustedRoot).
# certreq with Exportable=TRUE: all farm nodes must present the same cert, and
# WebServer is a v1 template, so the request decides exportability.
Status 'role-adfs|cert'
$thumb = (Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$FsName" -and $_.HasPrivateKey } | Select-Object -First 1).Thumbprint
if ((-not $thumb) -and ($Mode -eq 'node')) {
    if (-not (Test-Path $Pfx)) { Status 'role-adfs|no-pfx-error'; return }
    $thumb = (Import-PfxCertificate -FilePath $Pfx -CertStoreLocation Cert:\LocalMachine\My -Password $PfxPw -Exportable).Thumbprint
    Log "cert imported $thumb"
}
for ($i = 0; ($i -lt 10) -and (-not $thumb); $i++) {
    $inf = "$dir\adfs.inf"; $req = "$dir\adfs.req"; $cer = "$dir\adfs.cer"
    Set-Content -Path $inf -Encoding Ascii -Value @(
        '[NewRequest]', "Subject = `"CN=$FsName`"", 'KeyLength = 2048', 'Exportable = TRUE',
        'MachineKeySet = TRUE', 'KeySpec = 1', 'KeyUsage = 0xa0', 'RequestType = PKCS10',
        '[RequestAttributes]', 'CertificateTemplate = WebServer',
        '[Extensions]', '2.5.29.17 = "{text}"', "_continue_ = `"dns=$FsName&`"",
        "_continue_ = `"dns=enterpriseregistration.$Domain&`"")
    Remove-Item $req, $cer -ErrorAction SilentlyContinue
    & certreq.exe -new -q -machine $inf $req | Out-Null
    $caCfg = (& certutil.exe -dump | Select-String 'Config:' | Select-Object -First 1)
    if ($caCfg) {
        & certreq.exe -submit -q -config $caCfg.ToString().Split('"')[1] $req $cer | Out-Null
        & certreq.exe -accept -q -machine $cer | Out-Null
    }
    $thumb = (Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$FsName" -and $_.HasPrivateKey } | Select-Object -First 1).Thumbprint
    if (-not $thumb) { Log "cert attempt $i failed"; & certutil.exe -pulse | Out-Null; Start-Sleep 30 }
}
if (-not $thumb) { Status 'role-adfs|cert-error'; return }
Log "cert $thumb"

Status 'role-adfs|farm'
try {
    Import-Module ADFS -ErrorAction Stop
    if ($Mode -eq 'primary') {
        Install-AdfsFarm -CertificateThumbprint $thumb -FederationServiceName $FsName `
            -FederationServiceDisplayName "$NetBios SSO" `
            -GroupServiceAccountIdentifier "$NetBios\$Gmsa`$" -OverwriteConfiguration -ErrorAction Stop | Out-Null
        # Forms, not WIA: the modern-auth popup in Outlook and the Keycloak hop
        # expect a form-based primary authentication
        Set-AdfsGlobalAuthenticationPolicy -PrimaryIntranetAuthenticationProvider FormsAuthentication `
            -PrimaryExtranetAuthenticationProvider FormsAuthentication -ErrorAction Stop
        Get-ChildItem "Cert:\LocalMachine\My\$thumb" | Export-PfxCertificate -FilePath $Pfx -Password $PfxPw | Out-Null
        Log 'Install-AdfsFarm done, PFX exported for the other nodes'
    } else {
        Add-AdfsFarmNode -CertificateThumbprint $thumb -PrimaryComputerName $Primary `
            -GroupServiceAccountIdentifier "$NetBios\$Gmsa`$" -OverwriteConfiguration -ErrorAction Stop | Out-Null
        Remove-Item $Pfx -Force -ErrorAction SilentlyContinue
        Log "joined the farm of $Primary"
    }
} catch { Log ('farm: ' + $_.Exception.Message); Status 'role-adfs|farm-error'; return }

Status 'role-adfs|verify'
# /adfs/probe on :80 is what a load balancer checks; the sts name may already
# point at a proxy VIP that is not up yet, so the node checks itself
$ok = $false
for ($i = 0; $i -lt 20; $i++) {
    try {
        if ((Invoke-WebRequest -Uri 'http://localhost/adfs/probe' -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).StatusCode -eq 200) { $ok = $true; break }
    } catch { Log ('probe: ' + $_.Exception.Message) }
    Start-Sleep 30
}
if ($ok) { Status 'role-adfs|DONE-adfs' } else { Status 'role-adfs|verify-error' }
Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
