# CLAUDE.md - onprem-identity-lab

## Overview
Headless-раскатка AD DS + AD CS + AD FS + Keycloak + Exchange SE + HAProxy на Proxmox VE
через qemu-guest-agent (Windows) и ssh/cloud-init (Linux), HA-раскладка по умолчанию. Публичный репо: никаких реальных адресов, имён стендов и заказчиков.
Класс: B

## Quick Start
`cp .env.example .env`, правка `lab.conf`, `./deploy.sh`, `./bin/verify.sh`.

## Architecture
`lib/` (ssh, qm, unattend-ISO, push/run ролей), `guest/` (bootstrap DC/member),
`roles/` (state-машины ролей Windows), `linux/` (Keycloak+PostgreSQL, HAProxy+keepalived по ssh), `bin/` (status, exec, verify, screenshot), `diagrams/`
(YAML-спеки arch-diagram -> PNG/SVG/drawio), `docs/`.

## Rules
- Скрипты и конфиги ASCII-only, bash 3.2. Кириллица только в `.md`.
- Секрет только `LAB_PW` в `.env`, в шаблонах токен `__LAB_PW__`.
- Новая роль: токены `__VMTAG__`/`__TASK__`, перерегистрация от домен-админа, статус в
  `C:\Lab\status.txt`, финальный `DONE-<роль>`, слово `error` в статусе ошибки.

## Testing
`./tests/static-check.sh` перед каждым коммитом. Живой прогон - `./deploy.sh` на стенде.

## Versioning
Semver в README. Текущая 0.2.0.
