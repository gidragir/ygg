# SDD ledger — plan: docs/superpowers/plans/2026-12-29-ygg-1.0-wave2-core.md

## Preflight
Spec: docs/specs/2026-12-29-ygg-1.0-wave2-core-design.md (authority).

| Пара | Интерфейс / файл | Находка |
|---|---|---|
| 2→3 | state/io.nu, types.nu; тесты | последовательно; чисто |
| 2→8 | atomic-save binary, backup --private | совпадает с Consumes |
| 3→4 | plan.templates, modules.vars* | поля совпадают |
| 3→5 | manifest.setup.watch, make-module | совпадает |
| 4→8 | analyze-templates items → PrivateTarget | поля items покрывают PrivateTarget |
| 4→9 | analyze/render-public, src/mod.nu | последовательно; чисто |
| 8→9 | plan-private-ops, src/mod.nu | совпадает |
| 5→7 | src/sdk/mod.nu, tests/test_sdk.nu | 5 после 7; чисто |
| 6‖7 | tests/test_sdk.nu | только дописывание в конец |
| 6→10 | environment-status, ygg-lock-current, services.nu | 10 после 6; чисто |
| 9→10 | build-change-plan, preflight-change-plan | совпадает |
| 9→11,12 | build-change-plan, state.templates | совпадает |
| 1→12 | tests/test_doctor.nu | 12 позже; чисто |
| 2‖6 | src/state/mod.nu vs paths.nu | разные файлы |

| Задача | Согласованность текста |
|---|---|
| 1..13 | тесты и интерфейсы согласованы с дизайном; в тестах-комментариях подготовку пишет исполнитель |

## Journal
Task 1: complete (commits 494c7d1..1698d75, review clean); minor: test не проверяет default nu-version 0.116.1
Baseline: PASS (517) на 494c7d1
Task 7: Ruling: архивный ассет в непустой dest — сначала бэкап в .state/backups (восстановить при сбое) — дизайн §9 замену каталога не предусматривает, AGENTS §2.3 требует бэкап — если неверно: лишние бэкапы при обновлениях
Task 7: minor (deferred): GITHUB_TOKEN не передаётся при скачивании ассета (приватные репо не работают); неатомарная запись ensure-file-lines; ведущие пробелы в сравнении строк; старые не-архивные ассеты остаются; нет теста на утечку токена; src/init.nu не перечисляет новые SDK-команды
Task 2: complete (commits 494c7d1..e703c22, rebased, review clean)
Task 2: minor (deferred): apply.nu не передаёт --idle-steps (закрывает Task 10); load-state разбирает state.json дважды; restrict-file-access не снимает чужие явные ACE (учесть в Task 8)
Task 6: complete (commits 494c7d1..9fe60e6, rebased, review clean; конфликт в tests/test_state.nu разрешён с сохранением обеих сторон)
Task 6: minor (deferred): literal-секреты с ~/ хэшируются до раскрытия; ветка registry query без теста; --refresh-secrets в apply пробрасывает Task 10
Task 7: fix round 1/5 (3 addressed, 0 open; commits f1a8d88..0f967ad)
Task 7: complete (rebased, review clean; конфликт в tests/test_sdk.nu разрешён с сохранением обеих сторон)
Task 7: minor (deferred): ошибка восстановления в extract-with-backup затрёт исходную; бэкап до скачивания архива; симлинк на месте ассета качается каждый раз
Cleanup: пустые каталоги .worktrees/w2-task-* остались (проверка безопасности не дала rmdir) — сообщить пользователю
Task 3: Ruling: проверку типов новых ключей манифеста (private bool и т.д.) поднял из Minor в обязательную — строка private="true" может сделать приватный шаблон публичным, required_vars строкой удаляет ссылку — если неверно: лишняя строгость манифеста
Task 3: minor (deferred): один ключ on_change для одинакового источника в links и templates/secret_files (учесть в Task 10)
Task 3: отклонение: with-temp-ygg задаёт SOPS_AGE_KEY_FILE=""
Task 3: fix round 1/5 (1 addressed, 0 open; commits 055329b..96b523b)
Task 3: complete (rebased, review clean)
Task 5 note for Task 10: apply.nu в dry-run/diff считает setup.nu изменением даже при актуальном watch — использовать setup-watch-status и учитывать --force
Task 5: Ruling: учёт watch в diff/--dry-run (src/apply.nu) отдан Task 10 (владелец apply.nu) — §5.4 — если неверно: пункт спеки останется невыполненным
Task 5: Ruling: правка src/sdk/fs.nu (экранирование glob) разрешена вне Files — без неё watch молча не работает в путях со скобками
Task 5: minor (deferred): скрипт с кодом 0 получает метку даже после сбоя пакетов/ссылок; hash-watch-set пропускает симлинки
Task 4 note for Task 9/10: analyze-templates не возвращает items для строк с проблемами — нельзя трактовать это как удаление из манифеста (PRUNE); ошибки анализа должны блокировать apply до мутаций
Task 4: complete (commits 7a3753b..f911d00, review clean)
Task 4: minor (deferred): обратный слэш перед {{ даёт неожиданный результат (по спеке, вопрос к дизайну); сверхлинейный разбор при тысячах плейсхолдеров; ошибки проигравших по рангу шаблонов попадают в problems (учесть в Task 9)
Task 5: fix round 1/5 (1 addressed, 0 open; commits 5b359d4..c2c7bb1)
Task 5: complete (rebased, review clean)
Full run after Task 3: 556 pass, 1 fail (test_host_lock_is_exclusive_under_race). Повтор: w2-main 2 из 5 падений под нагрузкой агентов; при чередовании 10+10 запусков — 0 падений и на e8b189d, и на wave2. src/state/lock.nu волной не менялся. Ruling: тайминг теста (процесс, стартовавший позже 2 с удержания, законно забирает stale-lock) — гипотеза, не доказана на 100% — если неверна: реальная дыра в блокировке
Handoff: прогресс в docs/superpowers/prompts/2026-12-29-ygg-1.0-wave2-continue.md; Task 8 90cf313 не отревьюена; ветки запушены
