# Role: Enterprise Root CA on the first DC (AD CS).
# Pushed by deploy.sh with run_role. Starts as SYSTEM, re-registers itself as a
# task under DOMAIN\Administrator (Enterprise CA setup needs Enterprise Admins).
# Then: Enroll on the WebServer template for Domain Computers (AD FS, Keycloak and
# Exchange request their TLS certs in machine context) and a DC certificate so
# the DC serves LDAPS 636 (WS2025 DCs reject simple binds on 389 without signing).
# Placeholders: __VMTAG__ __TASK__ __CA_NAME__ __NETBIOS__ __LAB_PW__

$VmTag   = '__VMTAG__'
$Task    = '__TASK__'
$CaName  = '__CA_NAME__'
$NetBios = '__NETBIOS__'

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
    Status 'role-adcs|task-registered'
    return
}

$ErrorActionPreference = 'Continue'
if (-not (Get-Service CertSvc -ErrorAction SilentlyContinue)) {
    Status 'role-adcs|features'
    Install-WindowsFeature ADCS-Cert-Authority -IncludeManagementTools | Out-Null
}
if (-not (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -ErrorAction SilentlyContinue)) {
    Status 'role-adcs|install'
    try {
        Install-AdcsCertificationAuthority -CAType EnterpriseRootCa -CACommonName $CaName `
            -KeyLength 2048 -HashAlgorithmName SHA256 -ValidityPeriod Years -ValidityPeriodUnits 5 `
            -Force -ErrorAction Stop | Out-Null
    } catch {
        Log ('adcs ERROR: ' + $_.Exception.Message)
        Status 'role-adcs|install-error'
        return
    }
}
Log ('CertSvc: ' + (Get-Service CertSvc).Status)

# The default WebServer template grants Enroll only to Domain/Enterprise Admins.
# Machine-context requests (Get-Certificate into LocalMachine\My, certreq -machine)
# authenticate as the computer account and fail with "access denied" without this.
Status 'role-adcs|template-acl'
try {
    Import-Module ActiveDirectory -ErrorAction Stop
    $cfg = (Get-ADRootDSE).configurationNamingContext
    $tpl = "AD:CN=WebServer,CN=Certificate Templates,CN=Public Key Services,CN=Services,$cfg"
    $sid = (Get-ADGroup 'Domain Computers').SID
    $enroll = [Guid]'0e10c968-78fb-11d2-90d4-00c04f79dc55'
    $acl = Get-Acl $tpl
    $has = $acl.Access | Where-Object { $_.ObjectType -eq $enroll -and $_.IdentityReference.Value -match 'Domain Computers' }
    if (-not $has) {
        $ace = New-Object System.DirectoryServices.ActiveDirectoryAccessRule($sid, 'ExtendedRight', 'Allow', $enroll)
        $acl.AddAccessRule($ace)
        Set-Acl -Path $tpl -AclObject $acl
        Log 'Enroll on WebServer granted to Domain Computers'
    }
} catch { Log ('template acl: ' + $_.Exception.Message) }

# DC certificate -> LDAPS. Autoenrollment would get there within hours; pulse it.
Status 'role-adcs|ldaps'
$ok = $false
for ($i = 0; $i -lt 20; $i++) {
    & certutil.exe -pulse | Out-Null
    $c = Test-NetConnection -ComputerName localhost -Port 636 -WarningAction SilentlyContinue
    $dcCert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.EnhancedKeyUsageList.ObjectId -contains '1.3.6.1.5.5.7.3.1' }
    if ($c.TcpTestSucceeded -and $dcCert) { $ok = $true; break }
    Start-Sleep 30
}
Log ('LDAPS ready=' + $ok)
if ($ok) { Status 'role-adcs|DONE-adcs' } else { Status 'role-adcs|ldaps-error' }
Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
