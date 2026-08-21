# Vendor — сторонний код, включённый в репозиторий

## mediaremote-adapter

- **Что это**: адаптер к приватному фреймворку Apple MediaRemote. С macOS 15.4
  `mediaremoted` отдаёт метаданные «Сейчас играет» только процессам, чей bundle id
  начинается с `com.apple.`. Поэтому приложение не обращается к MediaRemote напрямую,
  а запускает `/usr/bin/perl` (платформенный бинарь Apple, «entitled» и без library
  validation), который через DynaLoader загружает наш скомпилированный
  `MediaRemoteAdapter.framework` и транслирует данные/команды.
- **Источник**: https://github.com/ungive/mediaremote-adapter
- **Версия (pin)**: тег `v0.7.6`
  (tarball: https://github.com/ungive/mediaremote-adapter/archive/refs/tags/v0.7.6.tar.gz)
- **SHA-256 tarball**: `0891554af8ee8fc1bb1d14ddf023f8e4ce3093387391122c865f7e02c2d1f3de`
- **Дата вендоринга**: 2026-08-14
- **Лицензия**: BSD-3-Clause (см. `mediaremote-adapter/LICENSE`;
  Copyright (c) 2025, Jonas van den Berg and contributors).
  При распространении приложения текст лицензии копируется в бандл как
  `Contents/Resources/mediaremote-adapter-LICENSE.txt` (делает `scripts/build_and_package.sh`).
- **Локальные изменения**: НЕТ. Файлы скопированы из tarball без модификаций,
  авторские заголовки в файлах сохранены. При обновлении — брать новый тег целиком
  (README апстрима предупреждает: API может ломаться между минорными версиями).

### Скопированные файлы

```
mediaremote-adapter/
  LICENSE                      — текст BSD-3-Clause
  bin/mediaremote-adapter.pl   — perl-скрипт (запускается из бандла приложения)
  include/MediaRemoteAdapter.h — публичный заголовок (enum команд и т.п.)
  src/adapter/*.{h,m}          — реализация команд: env, get, globals, keys,
                                 now_playing, repeat, seek, send, shuffle,
                                 speed, stream, test
  src/private/MediaRemote.{h,m} — биндинги приватного MediaRemote.framework
  src/utility/{Debounce,helpers}.{h,m}
  src/test/{main.m,NowPlayingTest.h,NowPlayingTest.m} — опциональный самотест
                                 (MediaRemoteAdapterTestClient)
```

### Как собирается

Один вызов `clang -dynamiclib` в `scripts/build_and_package.sh` (только CLT,
без cmake/xcodebuild) кладёт «плоский» фреймворк в
`Contents/Frameworks/MediaRemoteAdapter.framework/MediaRemoteAdapter`,
скрипт — в `Contents/Resources/mediaremote-adapter.pl`. Подробности и
использование в рантайме — `Sources/NotchClip/App/MediaController.swift`.
