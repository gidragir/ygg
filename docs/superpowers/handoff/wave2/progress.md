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
Resume on Linux (Nu 0.118.0): task 8 worktree .worktrees/w2-task-8; full baseline started on a35aece
Task 8: review f911d00..90cf313: needs fixes (Important: OK/CONFLICT не переносят module/key записи)
Task 8: minor (deferred): окно между бэкапом и atomic-save (private.nu:353); produce-content вне try (private.nu:445) — сбой decrypt обрывает фазу без сохранения состояния; чужие ACE на перенесённых бэкапах
Baseline Linux: PASS (575) на a35aece, test_host_lock_is_exclusive_under_race прошёл
Task 8: fix round 1/5 (1 addressed, 0 open; commits 90cf313..d570d32)
Task 8: complete (rebased, review clean)
Task 9: review 9b61979..1e26982: needs fixes (Important: output_hash берётся с диска, правка через ссылку затирается без бэкапа)
Task 9: Ruling: Minor 3 (замена [secret_files] на [save] с тем же dest пишет расшифрованный текст в модуль) поднят в обязательный — анти-цель «утечка секрета» — если неверно: лишняя правка в plan.nu
Task 9: minor (deferred): secrets.toml читается при одних PRUNE в unlink-module (private.nu:282); wildcard в target template/secret_file без preflight (resolve.nu:7); нет теста unlink-module с [secret_files]
Task 9: fix round 1/5 (2 addressed, 0 open; commits 1e26982..c7ee273)
Task 9: complete (commits 9b61979..c7ee273, review clean)
Task 9: minor (deferred): нет отдельного сообщения, когда бывший приватный файл уходит в бэкап под [save]; private-target сравнивается по тексту пути, не физически; private-key дублирует fold-path
Task 10, 11, 12: dispatched in parallel, BASE c7ee273
Task 12: Ruling: src/cli/modules.nu разрешён вне Files — ygg add показывает развёрнутые шаблоны как PRUNE — если неверно: лишняя правка в одном вызове
Full run Linux after Task 9 (c7ee273): PASS (610)
Task 11: review c7ee273..b6b8f05: needs fixes (lint-watch расходится с hash-watch-set)
Task 11: minor (deferred): неизвестный provider молча отключает плановые проверки; STATIC_REASONS фильтрует без учёта причины; нет моков «провайдеры не вызываются»; templates.nu дублирует read-source
Task 11: fix round 1/5 (1 addressed, 0 open; commits b6b8f05..d398dd6)
Task 11: complete (commits c7ee273..d398dd6, review clean)
Task 11: minor (deferred): lint читает и хэширует содержимое watch-файлов, для абсолютных/~ шаблонов — файлы хоста, текст предупреждения неточен
Task 12: complete (commits c7ee273..4ce33c8, review clean, rebased)
Task 12: minor (deferred): фильтр missing_required_var в ygg add действует на все модули (cli/modules.nu:65); status не показывает problems шаблонов (git/sync.nu ~212); нет теста успешного add с required_vars и проверки doctor --json на plaintext
Task 10: review 82c6ecf..5ed3176: needs fixes (Critical: on_change/restart приватных целей не повторяются после сбоя; Important: кэш пакетов не пишется на быстром пути)
Task 10: Ruling: правка src/pkg/exec.nu разрешена вне Files — иначе кэш пакетов не записать — если неверно: изменение контракта install-packages
Task 10: minor (deferred): путь packages в compute-step-work без тестов; on_change для приватной цели в CONFLICT; дубль sanitize-remote-url в step_work.nu:82; имя early_private_failed; finalize сверяет origin с ygg.lock (отклонение принято ревьюером)
Task 10: fix round 1/5 (2 addressed, 0 open; commits 5ed3176..2108e7c)
Task 10: complete (commits 82c6ecf..2108e7c, review clean)
Task 10: minor (deferred): ygg diff не учитывает unrecorded; нет теста invalid_spec на быстром пути
Full run Linux after Task 10 (2108e7c): see next line
PASS (644 tests passed)
Task 13: bench Linux: конвейер 1-го apply ~275 мс, 2-го ~30 мс; процесс 1.6/1.37 с
Загрузка ygg version (Linux, лучший из 3): d82788a 92 мс; origin/main (Wave 1) 869; f911d00 974; c7ee273 1095; 2108e7c 1348 — Ruling: вне scope Волны 2 (design line 30), в итог пользователю и отдельной задачей — если неверно: релиз с CLI в 15 раз медленнее старого main
Task 13: review needs fixes (README: пример без os)
Task 13: Ruling: в тот же круг взяты три неточности README (якорь, fast apply, nu>=0.116) — документация не должна врать — если неверно: лишняя правка README
Task 13: minor (deferred): e2e не проверяет вызов hook-link/hook-private и непустоту state до remove; README «since ygg 1.0.0» при версии 0.4.0
Task 13: fix round 1/5 (4 addressed, 0 open; commits 9439b76..9008835)
Task 13: Ruling: повторное ревью docs-only фикса объединено с финальным ревью ветки — если неверно: неточность README дойдёт до финала
Task 13: complete (commits 2108e7c..9008835)
Checks before final review (9008835): completions ok, core purity ok, bench 2nd apply pipeline 29 ms / process 1.39 s
Stopped by user: финальное ревью ветки (opus, e8b189d..9008835) прервано без результата — запустить заново
Final review e8b189d..9008835 (opus, high): With fixes — Critical 0, Important 2 (I1 watch-метка после сбоя, I2 ygg add регистрирует при чужой missing_required_var), Minor 7
Final: Ruling: в волну исправлений взяты I1, I2, M1, M2, M3 (только строка README), M4, M6 (кроме AGENTS.md) — малые правки против потери данных и пропуска работы — если неверно: лишний дифф перед merge
Final: Ruling: AGENTS.md:4 (`nu >= 0.116`) не правится — это правила агентов, правку решает пользователь — если неверно: устаревшая версия Nu в правилах
Final: minor (deferred): M5 ложный конфликт «modified on the host» после обрыва между templates и links (change_plan.nu:49); M7 неверный тип vars в host.toml даёт внутреннюю ошибку Nu (manifest.nu:1059); синтаксис \{{ не даёт записать «обратный слэш + плейсхолдер»
Final: fix wave (I1, I2, M1-M4, M6 addressed by implementer; commits f4af584..a8c780e), re-review pending
Final: re-review f4af584..a8c780e (opus): 7/7 ADDRESSED, новых поломок нет
Final: minor (deferred): services.nu:89 отбрасывает источник-симлинк до hash-watch-set (reload/restart не сработает); backup.nu:48 при сбое индекса или финального mv файл остаётся только в бэкапе; один лишний on_change/reload у модулей с симлинками после обновления; Windows не проверен
Final: full run Linux a8c780e: PASS (652); completions ok; bench 2nd apply pipeline 28 ms / process 1.35 s
