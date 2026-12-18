# 03. AD FS

`roles/role_adfs.ps1` на VM с ролью `adfs` (статус `DONE-adfs`). Параметры: `STS_HOST` +
`DOMAIN` дают имя службы федерации (`sts.corp.example`), gMSA - `adfsgmsa`.

## Шаги

1. Компоненты `ADFS-Federation`, `RSAT-AD-PowerShell`.
2. **KDS root key** (раз на лес) - без него gMSA не создать. В лабе с одним DC
   `-EffectiveTime (Get-Date).AddHours(-10)` делает ключ доступным сразу; в продуктиве ключ
   создают заранее и ждут репликации.
3. **gMSA** `adfsgmsa` с `-DNSHostName` = имя службы и
   `-PrincipalsAllowedToRetrieveManagedPassword` = учётка сервера AD FS. Для фермы из
   нескольких узлов туда добавляют группу серверов.
4. **Сертификат от CA**, шаблон WebServer, SAN = `sts.<домен>` и
   `enterpriseregistration.<домен>`. До 10 попыток с `certutil -pulse` между ними: право
   Enroll и корень CA доезжают не мгновенно.
   Самоподписанный сертификат не используется намеренно: HAProxy с `ssl verify none` его
   терпит, а Web Application Proxy при `Install-WebApplicationProxy` падает с
   "Could not establish trust relationship" (UntrustedRoot).
5. `Install-AdfsFarm -GroupServiceAccountIdentifier 'CORP\adfsgmsa$'`.
6. **Forms как основная аутентификация** для intranet и extranet: всплывающее окно
   modern-auth в Outlook и переход на Keycloak ожидают форму, а не WIA.
7. Проверка: `https://sts.<домен>/FederationMetadata/2007-06/FederationMetadata.xml` = 200.

## Проверка руками

```bash
./bin/exec.sh IDP01 "Get-AdfsProperties | Select HostName, Identifier; Get-Service adfssrv"
./bin/exec.sh IDP01 "Get-Content C:\Lab\Lab-Role-ADFS.log -Tail 20"
```

## Дальше

Claims Provider Trust к Keycloak, RP-trust для OWA/ECP, Application Group для Outlook,
закрытие лишних endpoint и Extranet Smart Lockout - в
[exchange-onprem-2fa](https://github.com/igrbtn/exchange-onprem-2fa) (docs 02, 05, 06, 10).
