# Дизайн: скаффолдинг AI-скиллов в `ygg init --ai-skills`

* **Дата:** 2026-12-26
* **Статус:** на утверждение
* **Размер:** небольшое изменение (small change)

## Цель и мотивация

`ygg` — новый инструмент, и ИИ-ассистенты не знают его правил и команд «из коробки». При инициализации нового модуля по явному запросу (`--ai-skills`) нужно создавать внутри модуля канонический скилл с правилами работы с `ygg` и раскладывать ссылки на него под популярные ИИ-агенты.

## Цели / не-цели

* **Цели:**
  * `ygg init [name] [--os <list>]` без флага работает как раньше (только `ygg.toml` и `.gitignore`).
  * `ygg init [name] [--os <list>] --ai-skills` создаёт `.agents/skills/ygg-module/SKILL.md` и ссылки на `.agents/skills` для всех распространённых ИИ-агентов.
  * Для ссылок используется существующий кроссплатформенный механизм `ygg` (`ln -sfn` на Unix, `create-windows-dir-link` на Windows).
  * Повторный запуск `--ai-skills` идемпотентен: существующие `SKILL.md` и ссылки/папки не перезаписываются.
* **Не-цели:**
  * Не менять `ygg lint`, `ygg apply` или `ygg doctor`.
  * Не генерировать `AGENTS.md` / `CLAUDE.md` в корне модуля (только папки скиллов).

## Подходы

1. **Вариант A — создавать скиллы по умолчанию в `ygg init`.**
   * Плюс: работает без дополнительных флагов.
   * Минус: засоряет модули, где ИИ-скиллы не нужны.
2. **Вариант B — opt-in флаг `--ai-skills` (выбран).**
   * Плюс: сохраняет текущее поведение `ygg init` для модулей без ИИ; даёт полный набор папок одной командой при необходимости.
   * Минус: требует явно указать `--ai-skills`.

## Решение

### 1. CLI

В `main init` (`bin/ygg.nu`) добавляется флаг:

```nu
--ai-skills # Create .agents/skills/ygg-module/SKILL.md and links for AI agents
```

Также обновляется строка `ygg init` в `Usage:` (`bin/ygg.nu`).

### 2. Канонический скилл

Файл: `.agents/skills/ygg-module/SKILL.md`.

Содержит YAML frontmatter (`name: ygg-module`, `description`) и краткую справку для ИИ-агентов:
* структура модуля (`ygg.toml`, `links.toml`, `packages.toml`, `env.toml`, `setup.nu`, `compose.yml`, `[scope.<name>]`);
* основные команды (`ygg lint`, `ygg diff`, `ygg apply --dry-run`, `ygg apply`, `ygg status`, `ygg doctor`, `ygg save`, `ygg update`);
* SDK-подкоманды для `setup.nu` (`ygg onchange`, `ygg merge-json`, `ygg export-secrets`, `ygg safe-link`);
* инварианты: кроссплатформенность (Linux / Windows Non-Admin / macOS), секреты и `*local*` не коммитятся, проверка изменений через `ygg lint` и `--dry-run`.

### 3. Целевые папки-ссылки

Список `AI_SKILL_DIRS` (мои предложения по дефолтному набору):

| Каталог | Агент |
|---|---|
| `.claude/skills` | Claude Code |
| `.codex/skills` | OpenAI Codex CLI |
| `.gemini/skills` | Gemini CLI / Antigravity |
| `.cursor/skills` | Cursor |
| `.hermes/skills` | Hermes Agent |
| `.opencode/skills` | OpenCode |
| `.windsurf/skills` | Windsurf |
| `.github/skills` | GitHub Copilot |

### 4. Механизм создания ссылок (кроссплатформенность)

Выносится в вспомогательную функцию `scaffold-ai-skills [mod_dir: string]`:
* Создаёт `.agents/skills/ygg-module/` и `SKILL.md` (только если файл ещё не существует).
* Для каждой целевой папки `<mod_dir>/<dir>`:
  * если путь уже существует (файл, каталог или ссылка/junction) — пропуск без перезаписи;
  * создаёт родительскую директорию (`mkdir ($dest | path dirname)`);
  * **на Unix:** создаёт относительный симлинк `../.agents/skills` через `ln -sfn` (переносимо в git между машинами и путями);
  * **на Windows:** вызывает существующий `create-windows-dir-link $src $dest` из `src/link.nu` (`mklink /J` → `mklink /D` → `cp -r` `dir_copy`).
* **`.gitignore` на Windows:** поскольку NTFS junction хранит абсолютный путь, а `dir_copy` создаёт несинхронизируемую копию, созданные на Windows ссылки/копии добавляются в `.gitignore` модуля (если их там ещё нет). На Unix относительные симлинки переносимы и в `.gitignore` не добавляются.

### 5. Тесты

* `ygg init` без `--ai-skills` — не создаёт `.agents/` и другие папки ИИ.
* `ygg init --ai-skills` — создаёт `.agents/skills/ygg-module/SKILL.md` и все 8 целевых путей из `AI_SKILL_DIRS`, каждый читает `SKILL.md`.
* Повторный запуск `ygg init --ai-skills` с изменённым `SKILL.md` — не перезаписывает файл и не падает на существующих ссылках/каталогах.
