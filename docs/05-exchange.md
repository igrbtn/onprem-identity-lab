# 05. Exchange Server SE

`roles/role_exchange.ps1` на VM с ролью `exchange` (статус `DONE-exchange`), 60-90 минут.
`deploy.sh` перед запуском меняет Windows-ISO в `ide2` на `EXCHANGE_ISO`. Та же роль ставит
Exchange 2019 и 2016 CU23 (на WS2016).

## State-машина

```
features -> ребут -> [dotnet -> ребут] -> prereqs -> ребут -> install -> DONE-exchange
```

| Шаг | Что делает |
|-----|-----------|
| `features` | компоненты Windows из списка Microsoft; имена, которых нет в каталоге этой ОС (Core/Desktop, версия), пропускаются - иначе `Install-WindowsFeature` отвергает весь список |
| `dotnet` | .NET 4.8, если Release < 528040 (нужно только на WS2016/2019) |
| `prereqs` | UCMA 4.0 Runtime, VC++ 2012/2013, IIS URL Rewrite |
| `install` | чистка watermark ролей, `/PrepareSchema`, `/PrepareAD`, `/PrepareAllDomains`, `/Mode:Install /Roles:Mailbox` |

Задача роли работает от `DOMAIN\Administrator` с триггерами AtStartup + каждые 5 минут;
перед `Setup` пишется состояние `installing`, чтобы повторный триггер не запустил второй Setup.

## Почему именно так

- **Ребут между prereqs и Prepare*.** Инсталляторы VC++/URL Rewrite/UCMA оставляют pending
  reboot, и все prep-шаги падают с `Rule:RebootPending`, организация не создаётся, дальше
  каскад "organization name required".
- **UCMA ставится через bootstrapper с опросом реестра.** `UCMARedist\Setup.exe` возвращается
  сразу и `-Wait` его не ловит; прямой `msiexec` на `UcmaRuntime.msi` блокирует
  LaunchCondition. Рабочий путь: `SpeechPlatformRuntime.msi`, затем bootstrapper
  `/passive /norestart` и ожидание записи "Unified Communications Managed API 4.0 ... Runtime"
  в Uninstall.
- **Быстрый диск.** На медленном (QLC) диске Setup ловил таймауты при создании виртуальных
  каталогов IIS.

## Если установка упала

Не чинить AD по кускам между попытками. Чистый путь - свежая VM + один непрерывный install.
Если повтор в том же лесу, перед ним:

- удалить watermark (`HKLM:\SOFTWARE\Microsoft\ExchangeServer\v15\*Role`, значения
  `Watermark`, `Action`) - роль делает это сама;
- при ошибке **"Database is mandatory on UserMailbox"** удалить накопившиеся дубликаты
  системных ящиков в `CN=Users` (каждый прошлый PrepareAD создаёт новый набор):
  ```powershell
  Get-ADObject -LDAPFilter '(|(cn=SystemMailbox*)(cn=FederatedEmail*)(cn=Migration.*)(cn=DiscoverySearchMailbox*))' |
      Remove-ADObject -Recursive
  ```
  и затем один свежий `PrepareAD`.

Логи: `C:\Lab\role_exchange.log`, `C:\ExchangeSetupLogs\ExchangeSetup.log`.

## После установки

- Поставить актуальный SU для Exchange SE.
- Сертификат с SAN `mail`/`autodiscover` от CA (шаблон WebServer), URL виртуальных каталогов
  на `mail.<домен>`, SCP Autodiscover - описано в exchange-onprem-2fa, doc 03.
- Пароль `DOMAIN\Administrator` в лабе истекает через 42 дня: задачи, зарегистрированные от
  него, после этого молча перестают запускаться.
