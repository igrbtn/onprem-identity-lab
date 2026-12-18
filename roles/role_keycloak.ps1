# Role: Keycloak on a domain-joined Windows member server (next to AD FS).
# Pushed by deploy.sh with run_role after DONE-adcs and the kc DNS record.
# Starts as SYSTEM, re-registers itself as a task under DOMAIN\Administrator
# (creates the LDAP bind account in AD).
# Steps: JDK 21 -> Keycloak zip (SHA1 checked) -> TLS keystore from the
# enterprise CA -> CA in the Keycloak truststore (LDAPS) -> bootstrap admin ->
# KC-Server task (AtStartup) -> realm: LDAP federation to AD by UPN, TOTP as a
# default required action -> full sync.
# HTTPS on __KC_PORT__ (443 belongs to AD FS when both share the server).
# Placeholders: __VMTAG__ __TASK__ __NETBIOS__ __DOMAIN__ __KC_FQDN__ __KC_PORT__
#   __KC_VERSION__ __KC_REALM__ __CA_NAME__ __DC_FQDN__ __USERS_DN__ __LAB_PW__

$VmTag    = '__VMTAG__'
$Task     = '__TASK__'
$NetBios  = '__NETBIOS__'
$Domain   = '__DOMAIN__'
$KcFqdn   = '__KC_FQDN__'
$KcPort   = '__KC_PORT__'
$KcVer    = '__KC_VERSION__'
$Realm    = '__KC_REALM__'
$CaName   = '__CA_NAME__'
$DcFqdn   = '__DC_FQDN__'
$UsersDn  = '__USERS_DN__'
$BindUser = 'svc-kc-ldap'

$dir = 'C:\Lab'; $log = "$dir\$Task.log"
$kcRoot = 'C:\Keycloak'; $kcHome = "$kcRoot\keycloak-$KcVer"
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
    Status 'role-kc|task-registered'
    return
}

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $kcRoot | Out-Null
Install-WindowsFeature RSAT-AD-PowerShell | Out-Null
Import-Module ActiveDirectory

# --- JDK 21 ------------------------------------------------------------------
Status 'role-kc|jdk'
$java = Get-ChildItem 'C:\Program Files\Eclipse Adoptium' -Filter java.exe -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match 'jdk-21' } | Select-Object -First 1
if (-not $java) {
    $msi = "$kcRoot\temurin21.msi"
    try {
        Invoke-WebRequest -Uri 'https://api.adoptium.net/v3/installer/latest/21/ga/windows/x64/jdk/hotspot/normal/eclipse?project=jdk' -OutFile $msi -UseBasicParsing -TimeoutSec 900
        $sig = Get-AuthenticodeSignature $msi
        if ($sig.Status -ne 'Valid') { throw "bad signature: $($sig.Status)" }
        Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", 'ADDLOCAL=FeatureMain,FeatureEnvironment,FeatureJavaHome', '/qn', '/norestart' -Wait
    } catch { Log ('jdk: ' + $_.Exception.Message); Status 'role-kc|jdk-error'; return }
    $java = Get-ChildItem 'C:\Program Files\Eclipse Adoptium' -Filter java.exe -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match 'jdk-21' } | Select-Object -First 1
    if (-not $java) { Status 'role-kc|jdk-error'; return }
}
$javaHome = Split-Path (Split-Path $java.FullName)
Log "JAVA_HOME=$javaHome"

# --- Keycloak distribution ---------------------------------------------------
Status 'role-kc|download'
if (-not (Test-Path "$kcHome\bin\kc.bat")) {
    $zip = "$kcRoot\keycloak-$KcVer.zip"
    $base = "https://github.com/keycloak/keycloak/releases/download/$KcVer/keycloak-$KcVer.zip"
    try {
        Invoke-WebRequest -Uri $base -OutFile $zip -UseBasicParsing -TimeoutSec 1800
        $want = ((Invoke-WebRequest -Uri "$base.sha1" -UseBasicParsing -TimeoutSec 60).Content -split '\s+')[0].Trim().ToLower()
        $have = (Get-FileHash $zip -Algorithm SHA1).Hash.ToLower()
        if ($want -ne $have) { throw "sha1 mismatch: $have vs $want" }
        Expand-Archive -Path $zip -DestinationPath $kcRoot -Force
    } catch { Log ('download: ' + $_.Exception.Message); Status 'role-kc|download-error'; return }
}

# --- TLS keystore from the enterprise CA -------------------------------------
# certreq with Exportable=TRUE: WebServer is a v1 template, the request decides
# exportability, and Keycloak needs the key in a PKCS12 file.
Status 'role-kc|cert'
& gpupdate.exe /target:computer /force | Out-Null
& certutil.exe -pulse | Out-Null
$p12 = "$kcHome\conf\server.p12"
if (-not (Test-Path $p12)) {
    $inf = "$kcRoot\kc.inf"; $req = "$kcRoot\kc.req"; $cer = "$kcRoot\kc.cer"
    Set-Content -Path $inf -Encoding Ascii -Value @(
        '[NewRequest]', "Subject = `"CN=$KcFqdn`"", 'KeyLength = 2048', 'Exportable = TRUE',
        'MachineKeySet = TRUE', 'KeySpec = 1', 'KeyUsage = 0xa0', 'RequestType = PKCS10',
        '[RequestAttributes]', 'CertificateTemplate = WebServer',
        '[Extensions]', '2.5.29.17 = "{text}"', "_continue_ = `"dns=$KcFqdn&`"")
    Remove-Item $req, $cer -ErrorAction SilentlyContinue
    & certreq.exe -new -q -machine $inf $req | Out-Null
    $caCfg = (& certutil.exe -dump | Select-String 'Config:' | Select-Object -First 1).ToString().Split('"')[1]
    & certreq.exe -submit -q -config $caCfg $req $cer | Out-Null
    & certreq.exe -accept -q -machine $cer | Out-Null
    $c = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$KcFqdn" -and $_.HasPrivateKey } | Select-Object -First 1
    if (-not $c) { Log "certreq via $caCfg gave no cert"; Status 'role-kc|cert-error'; return }
    $pw = ConvertTo-SecureString '__LAB_PW__' -AsPlainText -Force
    Export-PfxCertificate -Cert $c -FilePath $p12 -Password $pw | Out-Null
    Log "keystore from $($c.Thumbprint)"
}

# Keycloak runs on Java and ignores the Windows store: the CA goes into its
# truststore, otherwise ldaps:// to the DC fails with PKIX path building.
$root = Get-ChildItem Cert:\LocalMachine\Root | Where-Object { $_.Subject -match "CN=$CaName" } | Select-Object -First 1
if (-not $root) { Status 'role-kc|ca-not-trusted'; return }
New-Item -ItemType Directory -Force -Path "$kcHome\conf\truststore" | Out-Null
$pem = "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($root.RawData, 'InsertLineBreaks') + "`n-----END CERTIFICATE-----`n"
Set-Content -Path "$kcHome\conf\truststore\lab-ca.pem" -Value $pem -Encoding Ascii

$kcHomeFwd = $kcHome -replace '\\', '/'
Set-Content -Path "$kcHome\conf\keycloak.conf" -Encoding Ascii -Value @(
    "hostname=https://${KcFqdn}:$KcPort",
    'http-enabled=false',
    "https-port=$KcPort",
    "https-key-store-file=$kcHomeFwd/conf/server.p12",
    'https-key-store-password=__LAB_PW__',
    "truststore-paths=$kcHomeFwd/conf/truststore/lab-ca.pem",
    'health-enabled=true')

# --- bootstrap admin + service task ------------------------------------------
$env:JAVA_HOME = $javaHome
if (-not (Test-Path "$kcRoot\admin-created.txt")) {
    Status 'role-kc|bootstrap-admin'
    $env:KC_ADM_USER = 'admin'; $env:KC_ADM_PW = '__LAB_PW__'
    $out = & cmd.exe /c "`"$kcHome\bin\kc.bat`" bootstrap-admin user --username:env KC_ADM_USER --password:env KC_ADM_PW 2>&1"
    Remove-Item Env:\KC_ADM_PW
    Log ('bootstrap-admin: ' + (($out | Select-Object -Last 3) -join ' / '))
    Set-Content "$kcRoot\admin-created.txt" (Get-Date).ToString('s')
}

Status 'role-kc|service'
Set-Content -Path "$kcRoot\kc-run.cmd" -Encoding Ascii -Value @(
    '@echo off', "set JAVA_HOME=$javaHome",
    "call `"$kcHome\bin\kc.bat`" start >> `"$kcRoot\kc.log`" 2>&1")
$act = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c `"$kcRoot\kc-run.cmd`""
$pr  = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$st  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'KC-Server' -Action $act -Principal $pr -Settings $st -Trigger (New-ScheduledTaskTrigger -AtStartup) -Force | Out-Null
if (-not (Get-NetFirewallRule -DisplayName 'Keycloak HTTPS' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName 'Keycloak HTTPS' -Direction Inbound -Protocol TCP -LocalPort $KcPort -Action Allow | Out-Null
}
if (-not (Get-Process java -ErrorAction SilentlyContinue)) { Start-ScheduledTask -TaskName 'KC-Server' }

$base = "https://${KcFqdn}:$KcPort"
$up = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep 20
    try { if ((Invoke-WebRequest "$base/realms/master" -UseBasicParsing -TimeoutSec 15).StatusCode -eq 200) { $up = $true; break } } catch {}
}
if (-not $up) { Status 'role-kc|start-error'; Log "see $kcRoot\kc.log"; return }

# --- LDAP bind account -------------------------------------------------------
Status 'role-kc|bind-account'
$bindUpn = "$BindUser@$Domain"
if (-not (Get-ADUser -Filter "SamAccountName -eq '$BindUser'" -ErrorAction SilentlyContinue)) {
    New-ADUser -Name $BindUser -SamAccountName $BindUser -UserPrincipalName $bindUpn -Path $UsersDn `
        -AccountPassword (ConvertTo-SecureString '__LAB_PW__' -AsPlainText -Force) `
        -PasswordNeverExpires $true -CannotChangePassword $true -Enabled $true `
        -Description 'Keycloak LDAP federation (read only)'
    Log "bind account $bindUpn created"
}

# --- realm via the admin REST API ---------------------------------------------
Status 'role-kc|realm'
try {
    $tok = (Invoke-RestMethod -Method Post -Uri "$base/realms/master/protocol/openid-connect/token" `
        -Body @{ grant_type = 'password'; client_id = 'admin-cli'; username = 'admin'; password = '__LAB_PW__' }).access_token
    $h = @{ Authorization = "Bearer $tok" }
    $api = "$base/admin/realms"
    $exists = $true
    try { Invoke-RestMethod -Uri "$api/$Realm" -Headers $h | Out-Null } catch { $exists = $false }
    if (-not $exists) {
        Invoke-RestMethod -Method Post -Uri $api -Headers $h -ContentType 'application/json' `
            -Body (@{ realm = $Realm; enabled = $true } | ConvertTo-Json) | Out-Null
        Log "realm $Realm created"
    }
    # parentId MUST be the realm UUID, not its name: a component created with
    # the name is orphaned - sync says "0 imported, 0 failed" and logins find nobody.
    $realmId = (Invoke-RestMethod -Uri "$api/$Realm" -Headers $h).id

    $ldap = Invoke-RestMethod -Uri "$api/$Realm/components?type=org.keycloak.storage.UserStorageProvider" -Headers $h |
        Where-Object { $_.name -eq 'ad-ldap' } | Select-Object -First 1
    if (-not $ldap) {
        $domainDn = (Get-ADDomain).DistinguishedName
        $body = @{
            name = 'ad-ldap'; providerId = 'ldap'; providerType = 'org.keycloak.storage.UserStorageProvider'
            parentId = $realmId
            config = @{
                enabled = @('true'); vendor = @('ad'); editMode = @('READ_ONLY')
                connectionUrl = @("ldaps://${DcFqdn}:636"); useTruststoreSpi = @('always')
                authType = @('simple'); bindDn = @($bindUpn); bindCredential = @('__LAB_PW__')
                usersDn = @($domainDn); searchScope = @('2')
                # UPN as the username: the SAML NameID becomes the UPN, which is
                # what the AD FS claim rules and Exchange expect downstream
                usernameLDAPAttribute = @('userPrincipalName'); rdnLDAPAttribute = @('cn')
                uuidLDAPAttribute = @('objectGUID')
                userObjectClasses = @('person, organizationalPerson, user')
                customUserSearchFilter = @('(userPrincipalName=*)')
                importEnabled = @('true'); syncRegistrations = @('false'); pagination = @('true')
                trustEmail = @('true')
            }
        }
        Invoke-RestMethod -Method Post -Uri "$api/$Realm/components" -Headers $h -ContentType 'application/json' `
            -Body ($body | ConvertTo-Json -Depth 5) | Out-Null
        $ldap = Invoke-RestMethod -Uri "$api/$Realm/components?type=org.keycloak.storage.UserStorageProvider" -Headers $h |
            Where-Object { $_.name -eq 'ad-ldap' } | Select-Object -First 1
        Log "ldap provider $($ldap.id) parent=$($ldap.parentId)"
    }

    # TOTP: every user enrolls an authenticator on first sign-in
    $ra = Invoke-RestMethod -Uri "$api/$Realm/authentication/required-actions/CONFIGURE_TOTP" -Headers $h
    $ra.enabled = $true; $ra.defaultAction = $true
    Invoke-RestMethod -Method Put -Uri "$api/$Realm/authentication/required-actions/CONFIGURE_TOTP" -Headers $h `
        -ContentType 'application/json' -Body ($ra | ConvertTo-Json -Depth 5) | Out-Null

    $sync = Invoke-RestMethod -Method Post -Uri "$api/$Realm/user-storage/$($ldap.id)/sync?action=triggerFullSync" -Headers $h
    Log ("sync: added=$($sync.added) updated=$($sync.updated) failed=$($sync.failed)")
    $n = (Invoke-RestMethod -Uri "$api/$Realm/users/count" -Headers $h)
    Log "users in realm: $n"
    if ([int]$n -lt 1) { Status 'role-kc|sync-empty-error'; return }
} catch {
    Log ('realm: ' + $_.Exception.Message)
    Status 'role-kc|realm-error'
    return
}

Status 'role-kc|DONE-keycloak'
Disable-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue | Out-Null
