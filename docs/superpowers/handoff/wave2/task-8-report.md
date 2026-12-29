# Task 8: расшифровка и приватная запись. Отчёт

Status: DONE_WITH_CONCERNS
Коммит: `90cf313 feat(env): deploy private templates and age/sops files` (ветка `feat/v1.0-wave2-task-8`, без push)

## Что сделано
* `src/env/encrypted_files.nu`: `decrypt-file`, `secret-file-input-hash`.
* `src/private.nu`: `plan-private-ops`, `apply-private-files`.
* `src/env/mod.nu`, `src/mod.nu`: по одному `export use`.
* `tests/test_private.nu`: тесты из brief и дополнительные (двоичный plaintext, env для `sops`, правка цели между планом и записью, PRUNE через ссылку в модуль, неизменность `state.json`, `--incomplete`).

## Тесты (Windows, PowerShell)
* RED: `--filter test_private_`, `--filter test_decrypt_` — `Command decrypt-file / secret-file-input-hash not found`.
* GREEN: `test_private_` — PASS (13); `test_decrypt_` — PASS (3); `test_analyze` — PASS (3); `test_state` — PASS (4); `nu bin/ygg.nu --help` — код 0.
* Падающих нет. Полный набор не запускался. Linux/macOS проверит CI; sh-моки `age`/`sops` дополнительно прогнаны под `sh` из Git Bash, sh-мок `op` и env-мок `sops` на Unix не прогонялись.

## Что осталось (для Task 9/10)
* **Неполный список целей.** `analyze-templates` не отдаёт строки с проблемами. Вызывающий обязан передавать `plan-private-ops ... --incomplete=($problems | is-not-empty)`: тогда записи без цели не получают `PRUNE removed` (`forget` остаётся).
* `secret_file` в `private_targets`: `input_hash` брать из `secret-file-input-hash $provider $src`, `external: true`.
* `plan-private-ops` требует раскрытый `dest`.
* В `apply-private-files` передавать полный список целей и `ops` из того же плана.

## Отклонения и решения
* Сверх интерфейса brief: функция `secret-file-input-hash` и флаг `--incomplete`.
* `PRUNE removed`: в бэкап уходит только обычный файл вне модулей. Ссылка, каталог и путь, ведущий внутрь модуля, остаются на месте с предупреждением, запись забывается (иначе бэкап унёс бы файл модуля).
* Если цель изменилась после планирования (кроме `BACKUP_REPLACE`), она получает `failed`, файл не перезаписывается.
* `pruned` содержит все обработанные `PRUNE`, включая `forget`.
* Неудачный `REFRESH` возвращается в `ops` как `COPY`; отсеивать его по `failed`.
* Ошибка `eval:`-секрета не цитирует команду: она может содержать чувствительный текст.

## Сомнения
1. Для `OK` метаданные записи (`module`, `key`) не обновляются: при переносе цели в другой модуль с тем же `input_hash` запись останется за старым, и `ygg remove` старого модуля унесёт файл в бэкап.
2. `--incomplete` защищает только от `removed`; при проблемах анализа `apply` всё равно должен останавливаться в preflight до мутаций.
3. При сбое `atomic-save` после бэкапа цель временно отсутствует (файл в `.state/backups`, следующий `apply` запишет заново).
4. Права бэкапа: `restrict-file-access` не снимает чужие явные ACE, перенесённые вместе с исходным файлом (новая приватная запись этим не затронута).
