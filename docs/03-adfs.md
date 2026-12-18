# 03. AD FS

`roles/role_adfs.ps1` на VM с ролью `adfs` (статус `DONE-adfs`). Параметры: `STS_HOST` +
`DOMAIN` дают имя службы федерации (`sts.corp.example`), gMSA - `adfsgmsa`.

## Шаги

1. Компоненты `ADFS-Federation`, `RSAT-AD-PowerShell`.
2. **KDS root key** (раз на лес) - без него gMSA не создать. В лабе с одним DC
   `-EffectiveTime (Get-Date).AddHours(-10)` делает ключ доступным сразу; в продуктиве ключ
   создают заранее и ждут репликации.
3. **gMSA** `adfsgmsa` с `-DNSHostName` = имя службы и
   `-PrincipalsAllowedToRetrieveManagedPassword` = учётки всех узлов фермы (`GMSA_HOSTS`).
4. **Сертификат от CA** через `certreq` (INF с `Exportable = TRUE`, шаблон WebServer),
   SAN = `sts.<домен>` и `enterpriseregistration.<домен>`. Экспортируемый ключ нужен ферме:
   все узлы отдают один и тот же сертификат. До 10 попыток с `certutil -pulse` между ними:
   право Enroll и корень CA доезжают не мгновенно.
   Самоподписанный сертификат не используется намеренно: HAProxy с `ssl verify none` его
   терпит, а Web Application Proxy при `Install-WebApplicationProxy` падает с
   "Could not establish trust relationship" (UntrustedRoot).
5. `Install-AdfsFarm -GroupServiceAccountIdentifier 'CORP\adfsgmsa$'`.
6. **Forms как основная аутентификация** для intranet и extranet: всплывающее окно
   modern-auth в Outlook и переход на Keycloak ожидают форму, а не WIA.
7. PFX в `C:\Lab\adfs-ssl.pfx` для следующих узлов (режим `ADFS_MODE=primary`). Узлы
   (`ADFS_MODE=node`) импортируют его и выполняют `Add-AdfsFarmNode`, см. [07-ha.md](07-ha.md).
8. Проверка: `http://localhost/adfs/probe` = 200 на самом узле (имя `sts` в HA-раскладке
   уже смотрит на VIP HAProxy, который в этот момент ещё не поднят).

## Проверка руками

```bash
./bin/exec.sh IDP01 "Get-AdfsProperties | Select HostName, Identifier; Get-Service adfssrv"
./bin/exec.sh IDP01 "Get-Content C:\Lab\Lab-Role-ADFS.log -Tail 20"
```

## Дальше

Claims Provider Trust к Keycloak, RP-trust для OWA/ECP, Application Group для Outlook,
закрытие лишних endpoint и Extranet Smart Lockout - в
[exchange-onprem-2fa](https://github.com/igrbtn/exchange-onprem-2fa) (docs 02, 05, 06, 10).
