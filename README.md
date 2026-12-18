# onprem-identity-lab

Headless-раскатка on-prem стенда **AD DS + AD CS + AD FS + Keycloak + Exchange SE + HAProxy**
на **Proxmox VE** одной командой с рабочей станции (macOS/Linux). Без консоли VM, без WinRM,
без ручных кликов: Windows ставится unattended, дальше каждый гость доводит себя сам, а хост
только читает его статус через `qemu-guest-agent`.

Это наш подход, обкатанный на домашней лаборатории (кластер Proxmox из трёх нод) и на
стенде modern-auth для Exchange на Hyper-V. Стенд - основа для сценария "2FA для on-prem
Exchange через AD FS + Keycloak", который расписан в отдельном репо
[exchange-onprem-2fa](https://github.com/igrbtn/exchange-onprem-2fa).

![HA-раскладка](diagrams/05-ha-topology.png)

## Что получается

Две раскладки, роли привязываются к VM колонкой `roles`:

**HA, по умолчанию** ([lab.conf](lab.conf), подробно в [docs/07-ha.md](docs/07-ha.md)):

| VM | Роль | Отказоустойчивость |
|----|------|--------------------|
| DC01, DC02 (WS2025 Core) | лес, DNS, на DC01 Enterprise Root CA; LDAPS на обоих | реплика AD + DNS |
| ADFS01, ADFS02 (WS2025 Core) | ферма AD FS `sts`, gMSA, общий серт от CA | ферма WID |
| EX01, EX02 (WS2025) | Exchange Server SE, Mailbox | DAG без IP, свидетель на DC02 |
| KC01, KC02 (Debian 13) | Keycloak + PostgreSQL, realm с LDAP к обоим DC и TOTP | кластер Infinispan, streaming replication |
| HAP01, HAP02 (Debian 13) | HAProxy (SSL bridging, маршрут по Host) | keepalived VRRP, один VIP |

**Минимальная** ([examples/lab-minimal.conf](examples/lab-minimal.conf)): DC01 (лес, CA),
IDP01 (AD FS + Keycloak на Windows), EX01, без балансировщика.

![Топология минимальной раскладки](diagrams/01-topology.png)

## Быстрый старт

```bash
cp .env.example .env && $EDITOR .env      # PVE_SSH, LAB_PW
$EDITOR lab.conf                          # ноды, подсеть, домен, VMID, VIP
./lib/prepare-media.sh                    # Windows eval ISO + virtio-win на ноды
# на ноды VM Exchange: /var/lib/vz/template/iso/ExchangeServerSE-x64.iso
# на ноды Linux VM:    /var/lib/vz/template/iso/debian-13-genericcloud-amd64.qcow2

./deploy.sh                               # HA ~4-5 ч (два Exchange подряд), минимальная ~2.5-3 ч
./bin/verify.sh                           # PASS/FAIL по каждой роли
```

Наблюдать: `./bin/status.sh -w`. Команда в госте: `./bin/exec.sh DC01 "Get-ADDomain"`.
Консоль молчащей VM: `./bin/screenshot.sh EX01`.

![Порядок раскатки HA](diagrams/06-ha-deploy-flow.png)

## Ключевые приёмы

- **Один unattend-ISO на VM**: `autounattend.xml` + bootstrap-скрипты + virtio-драйверы +
  `qemu-guest-agent`, вырезанные из `virtio-win.iso`.
- **Self-driving гость**: из pass `specialize` регистрируется задача `Lab-Bootstrap`
  (AtStartup + каждые 5 минут), state-машина в `C:\Lab\state.txt` переживает ребуты промо и
  join. Гость, не дождавшийся DC, получает второй шанс без ребута.
- **Канал управления - guest agent, не WinRM**: работает без сети в госте и без доменных
  кред. Гость пишет статус в `C:\Lab\status.txt`, хост читает его `qm guest exec`.
- **Роли поверх домена** - тоже state-машины: уезжают в гостя через агента, стартуют от
  SYSTEM и сами перерегистрируются задачей от `DOMAIN\Administrator` (Schema/Enterprise
  Admins нужны CA, AD FS и `PrepareSchema`).
- **Секрет один - `LAB_PW` в `.env`**: в шаблонах токен `__LAB_PW__`, подставляется при
  рендере. Литералов в репо нет.

![Self-driving гость](diagrams/03-guest-state.png)

## Документация

| Документ | О чём |
|----------|-------|
| [docs/01-approach.md](docs/01-approach.md) | подход: цепочка управления, unattend-ISO, state-машины, роли |
| [docs/02-dc-adcs.md](docs/02-dc-adcs.md) | лес, DNS, Enterprise CA, шаблон WebServer, LDAPS |
| [docs/03-adfs.md](docs/03-adfs.md) | AD FS: KDS, gMSA, сертификат, ферма, проверка |
| [docs/04-keycloak.md](docs/04-keycloak.md) | Keycloak на Windows: JDK, TLS, truststore, realm, LDAP по UPN, TOTP |
| [docs/05-exchange.md](docs/05-exchange.md) | Exchange SE: prereqs, ребуты, UCMA, PrepareAD, повтор после сбоя |
| [docs/06-gotchas.md](docs/06-gotchas.md) | грабли, каждая из которых стоила времени |
| [docs/07-ha.md](docs/07-ha.md) | HA-раскладка: реплика DC, ферма AD FS, DAG, кластер Keycloak + PostgreSQL, HAProxy + VRRP, тест отказа, ручной promote БД |

Схемы - в `diagrams/`: YAML-спеки (источник), PNG/SVG и редактируемые `.drawio`.

## Что дальше: 2FA для Exchange

![Вход через AD FS и Keycloak](diagrams/04-signin.png)

Стенд даёт всё, что нужно для этого сценария: AD FS с CA-сертификатом, Keycloak с realm,
LDAP-федерацией по UPN и обязательным TOTP, Exchange с DNS-именами `mail`/`autodiscover`.
Дальше по [exchange-onprem-2fa](https://github.com/igrbtn/exchange-onprem-2fa): SAML-клиент
в Keycloak, Claims Provider Trust в AD FS, RP-trust OWA/ECP, OAuth для Outlook. HAProxy в
HA-раскладке уже стоит перед всеми сервисами.

## Статус проверки

| Часть | Где проверено |
|-------|---------------|
| unattend-ISO, bootstrap DC/member, guest agent, AD CS | Proxmox VE 9, WS2025 и WS2016, многократно |
| роль Exchange | Proxmox: Exchange SE RTM на WS2025, Exchange 2016 CU23 на WS2016 |
| AD FS, Keycloak (установка и realm) | вручную и скриптами на Hyper-V (WS2022, Keycloak 26.7, Exchange 2019 CU14 / SE CU1); роли `role_adfs.ps1` и `role_keycloak.ps1` - перенос этого опыта в формат кита, **полным прогоном на Proxmox ещё не проверены** |
| HA: реплика DC, второй узел AD FS, второй Exchange + DAG, Keycloak на Linux + PostgreSQL, HAProxy + keepalived | приёмы взяты из стендов на Hyper-V и Proxmox (DAG, HAProxy-конфиг - из боевого exchange-onprem-2fa); **HA-раскладка целиком на Proxmox ещё не прогонялась**, места риска перечислены в [docs/07-ha.md](docs/07-ha.md) |
| офлайн | `tests/static-check.sh`: синтаксис bash, PowerShell и Python, ASCII, рендер всех шаблонов, `haproxy -c` отрендеренного конфига, отсутствие паролей |

## Безопасность

Это **лабораторный** кит. Пароль лабы в открытом виде попадает в `autounattend.xml` внутри
unattend-ISO (удаляется в конце `deploy.sh`), в задачи гостей, в `keycloak.conf` и в пароли
ролей PostgreSQL. KDS root key создаётся с `-EffectiveTime -10h`, минимальный Keycloak
работает на встроенной базе `dev-file`, свидетель DAG стоит на DC, PostgreSQL повышается
руками. Не переносить на продуктивные системы как есть: для продуктива - отдельные учётки,
секрет-хранилище, Patroni или managed PostgreSQL, свидетель DAG на отдельном сервере.

## Требования

- Proxmox VE 8/9, root по SSH с ключом на ноды из `NODES`, свободные VMID.
- На нодах: `genisoimage`, ISO Windows Server 2025 (eval подойдёт), `virtio-win.iso`, ISO Exchange SE.
- Для Linux VM: Debian 13 genericcloud qcow2 на нодах, ключ `~/.ssh/id_ed25519.pub` (или `LAB_SSH_PUBKEY`).
- Гостям нужен выход в интернет (VC++/URL Rewrite для Exchange, JDK и Keycloak, apt).
- Ресурсы HA: около 45 ГБ RAM на узлы Proxmox, минимальной - около 26 ГБ.
- Рабочая станция: bash 3.2+, ssh, python3; для `tests/` желательно `pwsh`.

## Лицензия

MIT, см. [LICENSE](LICENSE). Версия: 0.2.0.
