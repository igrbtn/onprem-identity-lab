# 02. Контроллер домена и AD CS

## Лес

`guest/bootstrap_dc_forest.ps1`, параметры из `lab.conf` (`DOMAIN`, `NETBIOS`, `DNS_FORWARD`):

- `Install-WindowsFeature AD-Domain-Services, DNS`;
- `Install-ADDSForest` с уровнем леса/домена `WinThreshold`, DSRM = пароль лабы;
- после ребута: ждать, пока `Get-ADDomain` вернёт домен (ADWS поднимается позже DNS),
  форвардер DNS на `DNS_FORWARD`, NTP на PDC.

Правило: DNS-зона лабы не должна совпадать с зоной, которую обслуживает `DNS_FORWARD`,
иначе гости уходят резолвить домен не к DC.

DC ставится в варианте Core: 3 ГБ RAM хватает, управление всё равно скриптами.

## Enterprise Root CA

`roles/role_adcs.ps1` (статус `DONE-adcs`):

1. `ADCS-Cert-Authority`, `Install-AdcsCertificationAuthority -CAType EnterpriseRootCa`
   (RSA 2048, SHA256, 5 лет).
2. **Enroll на шаблон WebServer для Domain Computers.** По умолчанию Enroll есть только у
   Domain/Enterprise Admins, а запросы в хранилище компьютера (`Get-Certificate` в
   `LocalMachine\My`, `certreq -machine`) идут от учётки компьютера и получают отказ. Право
   выдаётся ACE с extended right `0e10c968-78fb-11d2-90d4-00c04f79dc55`.
3. **LDAPS.** DC сам получает сертификат по autoenrollment, но в течение часов; роль
   торопит его `certutil -pulse` и ждёт, пока на 636 появится TLS. Это не косметика:
   **DC на WS2025 отклоняет простой bind на 389 без подписи** (`LdapErr 00002028`), и
   LDAP-федерация Keycloak работает только по LDAPS.

Корень CA доходит до членов домена с обновлением политики; роли на членах делают
`gpupdate /target:computer /force` и `certutil -pulse` перед запросом сертификата.

## DNS-записи

`deploy.sh` создаёт на DC A-записи из `lab.conf`: `STS_HOST` и `KC_HOST` -> VM с ролями
`adfs`/`keycloak`, `MAIL_HOSTS` -> VM с ролью `exchange`. Ставится до ролей: AD FS и Keycloak
проверяют себя по этим именам.

## Проверка

```bash
./bin/exec.sh DC01 "Get-ADDomain | Select DNSRoot, DomainMode"
./bin/exec.sh DC01 "certutil -ping; Test-NetConnection localhost -Port 636 | Select TcpTestSucceeded"
```
