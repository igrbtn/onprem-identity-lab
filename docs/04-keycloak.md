# 04. Keycloak

`roles/role_keycloak.ps1` на VM с ролью `keycloak` (статус `DONE-keycloak`). Keycloak
работает на Windows рядом с AD FS: стенду не нужна отдельная Linux-VM, а AD FS занимает 443,
поэтому Keycloak слушает HTTPS на `KC_PORT` (8443). В продуктиве Keycloak обычно публикуется
через reverse proxy на 443 - см. HAProxy в exchange-onprem-2fa.

## Шаги

1. **JDK 21** - Eclipse Temurin MSI (подпись Authenticode проверяется), с `JAVA_HOME`.
2. **Keycloak `KC_VERSION`** - zip с GitHub releases, SHA1 сверяется с опубликованным
   `.sha1`, распаковка в `C:\Keycloak\keycloak-<версия>`.
3. **TLS-ключ из enterprise CA.** `certreq -new -machine` с `Exportable = TRUE` (WebServer -
   шаблон v1, экспортируемость решает запрос), `-submit` в CA, `-accept`, экспорт в
   `conf\server.p12`. Keycloak - Java-приложение и хранилище Windows не читает.
4. **Корень CA в truststore Keycloak** (`truststore-paths`). Без этого `ldaps://` к DC падает
   на "PKIX path building failed".
5. `conf\keycloak.conf`: `hostname=https://kc.<домен>:8443`, только HTTPS, keystore, truststore,
   `health-enabled`.
6. **Bootstrap admin** - `kc.bat bootstrap-admin user --username:env ... --password:env ...`:
   пароль идёт через переменную окружения процесса, не через командную строку.
7. **Служба** - задача `KC-Server` (AtStartup, SYSTEM, без лимита времени, перезапуск при
   падении) запускает `C:\Keycloak\kc-run.cmd`: там явно задан `JAVA_HOME`, потому что
   планировщик не видит переменные, появившиеся после старта службы. Лог - `C:\Keycloak\kc.log`.
   Правило брандмауэра на порт.
8. **Учётка привязки** `svc-kc-ldap` в AD (пароль лабы, без смены).
9. **Realm через admin REST API** (`Invoke-RestMethod`, без kcadm и экранирования JSON):
   - realm `KC_REALM`;
   - LDAP-провайдер `ad-ldap`: vendor `ad`, `ldaps://<DC>:636`, READ_ONLY, поиск по всему
     домену, фильтр `(userPrincipalName=*)`;
   - **`usernameLDAPAttribute = userPrincipalName`** - логин и SAML NameID становятся UPN,
     это то, что ждут правила AD FS и Exchange дальше по цепочке;
   - required action `CONFIGURE_TOTP` включён и стоит по умолчанию: каждый пользователь
     заводит аутентификатор при первом входе;
   - полная синхронизация и проверка, что в realm есть хотя бы один пользователь.

## Главная грабля REST: parentId = UUID realm

Компонент (LDAP-провайдер, мапперы) создаётся с `parentId`. Это **внутренний UUID realm**
(`GET /admin/realms/<имя>` -> `.id`), а не его имя. С именем компонент создаётся, находится
по id, `testConnection` проходит, sync отвечает `0 imported, 0 failed` - но в цепочке
федерации его нет, и пользователи не находятся вообще. Роль всегда берёт `.id` перед созданием.

## Проверка руками

```bash
./bin/exec.sh IDP01 "Get-Content C:\Keycloak\kc.log -Tail 30"
./bin/exec.sh IDP01 "(Invoke-WebRequest https://kc.corp.example:8443/realms/corp -UseBasicParsing).StatusCode"
```

Админка: `https://kc.<домен>:8443/admin/`, пользователь `admin`, пароль лабы. Bootstrap admin
в Keycloak 26 помечен как временный - для долгой жизни стенда заведите постоянного админа.

## Дальше

SAML-клиент для AD FS (`CERT_SUBJECT` в KeyInfo, иначе ID4037), Claims Provider Trust,
anchor claim (иначе MSIS9642 у OAuth-клиентов), тема логина для WebView Outlook - в
[exchange-onprem-2fa](https://github.com/igrbtn/exchange-onprem-2fa) (docs 02, 08, 09).
