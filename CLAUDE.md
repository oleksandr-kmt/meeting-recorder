# MeetingRecorder — пам'ятка для AI-асистентів

Нативний macOS Menu Bar рекордер (системний звук + мікрофон) з офлайн-транскрибацією через WhisperKit.
Swift Package, збирається без Xcode.

**Перед будь-якою роботою прочитайте [DOCUMENTATION.md](DOCUMENTATION.md)**: розділи 1–3 (загальна картина),
розділ 12 (як не зламати), розділи 13–14 (журнал і беклог — звідси брати наступну задачу).

## Команди

```bash
swift build -c release                          # збірка
.build/release/MeetingRecorder --self-test 5    # самоперевірка запису — має пройти після кожної зміни
./build.sh install                              # встановлення в /Applications (ВБИВАЄ запущену копію!)
```

## Найважливіші правила

- Перед `./build.sh install` переконайтеся, що програма не записує і не розшифровує (DOCUMENTATION.md, 12.1).
- Не повертати пакетний режим WhisperKit (`chunkingStrategy = .vad` для довгого аудіо) — він мовчки губить текст.
- Модель Whisper не тримати в пам'яті під час запису; `unloadModels()` після кожної розшифровки.
- Потоки захоплення не блокувати; обмін даними — лише через `AudioRing`.
- Тексти інтерфейсу й коментарі — українською.
- Після кожної зміни оновлювати журнал (розділ 13) і беклог (розділ 14) у DOCUMENTATION.md.
- `build.sh` підписує сертифікатом «MeetingRecorder Local Signing», тож дозволи macOS переживають перезбірку.
  Без нього (ad-hoc) вони злітають — розділ 8.3.

## Як працювати з гілками

- `main` — стабільна версія; на GitHub: `oleksandr-kmt/MeetingRecorder` (приватний, робочий); публічна копія без історії —
  `oleksandr-kmt/meeting-recorder` (оновлюється вручну знімком `main`). Редизайн (етапи 1–7) злито
  в `main` 29.12.2026 (PR #1), гілки `redesign` більше немає.
- **Кожна нова задача — окрема гілка від свіжого `main`** (`git switch main && git pull --ff-only`,
  потім `git switch -c <тема>`), коміти в ній, далі Pull Request у `main`. Зливає користувач на GitHub.
- Перед PR: `tools/check.sh` (збірка + самоперевірка), запис у журнал DOCUMENTATION.md §13 і беклог §14.
- `gh` лежить у `/opt/homebrew/bin` — додавайте його в `PATH`. Для пушу в цьому репозиторії вже стоїть
  `http.postBuffer` (без нього великі пуші падали з `HTTP 401`).

## Інтерфейс

**Перед роботою над UI прочитайте [REDESIGN.md](REDESIGN.md)**: узгоджені рішення (§7а, §9.4а), вікно записів —
§9, макет вікна — Design-артефакт «MeetingRecorder — вікно запису», макет popover — `design/`.
Знімки для перевірки: `build/MeetingRecorder.app/Contents/MacOS/MeetingRecorder --render-popover <тека> [фільтр]`
(фільтри: стан popover, `settings`, `window`, `menubar`, `rows`, `progress`).
