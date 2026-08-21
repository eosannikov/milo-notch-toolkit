#!/bin/bash
# ============================================================
# build_and_package.sh — сборка и упаковка «M.I.L.O. Toolkit» (arm64).
# Только Command Line Tools, без xcodebuild.
# Результат в dist/:
#   M.I.L.O. Toolkit.app              — готовый бандл (подпись: см. шаг 4)
#   Install-MILO-Toolkit-1.0.0.pkg    — двойной клик = установка в /Applications
#   README.txt                     — инструкция для получателя (Gatekeeper и т.д.)
# Скрипт идемпотентен: dist/ пересоздаётся с нуля при каждом запуске.
# ============================================================
set -euo pipefail

# Всегда работаем из корня репозитория
cd "$(dirname "$0")/.."

# Бинарь/таргет SPM остаётся NotchClip; наружное имя — M.I.L.O. Toolkit.
BIN=NotchClip
APP_NAME="M.I.L.O. Toolkit"                       # имя .app и CFBundleName
APP_FULL="M.I.L.O. Toolkit by @eosannikov"        # полное имя (футер, копирайт)
PKG_NAME=MILO-Toolkit                             # безопасное имя для файла pkg
# Bundle ID сохраняем прежним: к нему привязано выданное пользователем
# разрешение на доступ к буферу обмена (Privacy -> Pasteboard).
BUNDLE_ID=com.notchclip.app
VERSION=1.0.0
BUILDNUM=2
DIST="$PWD/dist"
APPDIR="$DIST/$APP_NAME.app"

# Временные каталоги — вычищаем при любом выходе
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

# ------------------------------------------------------------
# 1) Сборка (release, только arm64 — нативная архитектура)
# ------------------------------------------------------------
echo "==> swift build -c release"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

# ------------------------------------------------------------
# 2) Сборка .app-бандла
#    Package.swift НЕ объявляет resources:, поэтому никакой возни
#    с Bundle.module / <Pkg>_<Target>.bundle не требуется.
# ------------------------------------------------------------
echo "==> Сборка $APP_NAME.app"
rm -rf "$DIST"
mkdir -p "$APPDIR/Contents/MacOS" "$APPDIR/Contents/Resources"
cp "$BIN_DIR/$BIN" "$APPDIR/Contents/MacOS/$BIN"
printf 'APPL????' > "$APPDIR/Contents/PkgInfo"

cat > "$APPDIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>CFBundleExecutable</key><string>$BIN</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILDNUM</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 $APP_FULL</string>
</dict></plist>
PLIST

# ------------------------------------------------------------
# 2b) МЕДИА-АДАПТЕР для вкладки «Плеер» (Now Playing).
#     Источник: Vendor/mediaremote-adapter — вендорённый исходник
#     ungive/mediaremote-adapter v0.7.6, BSD-3-Clause (см. Vendor/README.md).
#     Зачем: с macOS 15.4 mediaremoted отдаёт метаданные Now Playing только
#     процессам com.apple.*; /usr/bin/perl — платформенный бинарь Apple,
#     он загружает наш фреймворк (DynaLoader) и стримит данные приложению.
#     Сборка — один вызов clang, только CLT (без cmake/xcodebuild), ~1 c.
# ------------------------------------------------------------
echo "==> MediaRemoteAdapter (вкладка «Плеер»)"
MRA=Vendor/mediaremote-adapter
FW_DIR="$APPDIR/Contents/Frameworks/MediaRemoteAdapter.framework"
mkdir -p "$FW_DIR"
# «Плоской» структуры фреймворка достаточно: perl-скрипт делает dlopen ровно
# по пути <fw>.framework/MediaRemoteAdapter (Info.plist/Versions не нужны).
# -fvisibility=default ОБЯЗАТЕЛЕН — иначе perl не найдёт символы adapter_*.
clang -dynamiclib -fobjc-arc -fvisibility=default \
      -arch arm64 -arch x86_64 \
      -I"$MRA/include" -I"$MRA/src" \
      -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
      "$MRA"/src/adapter/*.m "$MRA"/src/private/*.m "$MRA"/src/utility/*.m \
      -o "$FW_DIR/MediaRemoteAdapter"
# Опциональный самотест адаптера (диагностика: `perl mediaremote-adapter.pl
# <fw> <этот бинарь> test`; exit 0 = привилегированный путь работает).
# Приложение его само НЕ запускает — тест публикует фейковое «Сейчас играет».
clang -fobjc-arc -arch arm64 -arch x86_64 \
      -I"$MRA/src/test" \
      -framework Foundation -framework MediaPlayer \
      "$MRA/src/test/main.m" "$MRA/src/test/NowPlayingTest.m" \
      -o "$APPDIR/Contents/Resources/MediaRemoteAdapterTestClient"
# Ресурсы: perl-скрипт + текст лицензии BSD-3 (обязателен при распространении).
cp "$MRA/bin/mediaremote-adapter.pl" "$APPDIR/Contents/Resources/"
cp "$MRA/LICENSE" "$APPDIR/Contents/Resources/mediaremote-adapter-LICENSE.txt"

# ------------------------------------------------------------
# 3) Иконка: 1024x1024 PNG -> AppIcon.icns
#    Иконка нужна даже LSUIElement-приложению: Finder, окно Installer,
#    Login Items и диалоги Privacy & Security её показывают.
# ------------------------------------------------------------
echo "==> Иконка"
if [ ! -f Assets/icon1024.png ]; then
  mkdir -p Assets
  swift scripts/generate_icon.swift Assets/icon1024.png
fi
ICONSET="$TMP_ROOT/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" Assets/icon1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z "$d" "$d" Assets/icon1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APPDIR/Contents/Resources/AppIcon.icns"

# ------------------------------------------------------------
# 4) Подпись (обязательна: неподписанные arm64-бинарники убиваются
#    ядром на Apple Silicon). Сначала xattr -cr, иначе codesign падает
#    с "resource fork ... detritus not allowed".
#
#    ЧЕМ подписываем. Ad-hoc (`--sign -`) даёт новый CDHash при каждой
#    пересборке: macOS считает бандл ДРУГИМ приложением, и выданное
#    разрешение «Универсальный доступ» (Accessibility) слетает — иногда
#    молча, потому что в базе TCC остаётся запись от старой подписи.
#    Если в связке ключей есть постоянный self-signed сертификат
#    «MILO Toolkit Dev» (ставится один раз через scripts/make_signing_cert.sh),
#    подписываем им: CDHash стабилен, разрешение переживает пересборку.
#    Сертификата нет — честно откатываемся на ad-hoc и предупреждаем.
# ------------------------------------------------------------
SIGN_CN="MILO Toolkit Dev"
# Пайплайн намеренно не используем: под `set -o pipefail` ненулевой код
# security сломал бы условие даже при успешном совпадении.
SIGN_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
case "$SIGN_IDENTITIES" in
  *"$SIGN_CN"*)
    SIGN_ID="$SIGN_CN"
    echo "==> Подпись сертификатом «$SIGN_CN» (CDHash стабилен между сборками)"
    ;;
  *)
    SIGN_ID="-"
    echo ""
    echo "**************************************************************"
    echo "*  ВНИМАНИЕ: сборка подписывается AD-HOC                      *"
    echo "**************************************************************"
    if security find-certificate -c "$SIGN_CN" >/dev/null 2>&1; then
      echo "Сертификат «$SIGN_CN» в связке ключей есть, но не доверен"
      echo "для подписи кода. «Связка ключей» -> сертификат -> «Доверие» ->"
      echo "«Подписание кода» -> «Всегда доверять», закрыть окно и ввести"
      echo "пароль. Подробности: bash scripts/make_signing_cert.sh"
    else
      echo "Постоянного сертификата «$SIGN_CN» в связке ключей нет."
      echo "Поставить один раз:  bash scripts/make_signing_cert.sh"
    fi
    echo ""
    echo "Пока подпись ad-hoc, CDHash меняется на каждой пересборке:"
    echo "macOS считает бандл новым приложением и сбрасывает выданное"
    echo "разрешение «Универсальный доступ» (Accessibility) — иногда"
    echo "молча, без системного диалога. Вкладка «Окна» на такой сборке"
    echo "будет требовать переразрешения после каждой сборки."
    echo "**************************************************************"
    echo ""
    ;;
esac
xattr -cr "$APPDIR"
# Сначала вложенные бинарники медиа-адаптера (порядок важен: nested -> app).
# У perl нет library validation, апстрим подписывает адаптер так же.
codesign --force --sign "$SIGN_ID" "$FW_DIR/MediaRemoteAdapter"
codesign --force --sign "$SIGN_ID" "$APPDIR/Contents/Resources/MediaRemoteAdapterTestClient"
codesign --force --deep --sign "$SIGN_ID" "$APPDIR"
codesign --verify --deep --strict "$APPDIR"

# ------------------------------------------------------------
# 5) Установщик .pkg (component pkg).
#    ВАЖНО: BundleIsRelocatable=false, иначе Installer может «обновить»
#    случайную копию приложения в другом месте вместо /Applications.
# ------------------------------------------------------------
echo "==> Сборка pkg"
PKGROOT="$TMP_ROOT/pkgroot"
mkdir -p "$PKGROOT/Applications"
cp -R "$APPDIR" "$PKGROOT/Applications/"
COMP="$TMP_ROOT/component.plist"
pkgbuild --analyze --root "$PKGROOT" "$COMP"
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$COMP"
pkgbuild --root "$PKGROOT" \
         --component-plist "$COMP" \
         --identifier "$BUNDLE_ID.pkg" \
         --version "$VERSION" \
         --install-location / \
         "$DIST/Install-$PKG_NAME-$VERSION.pkg"

# ------------------------------------------------------------
# 6) README для получателя (по-русски)
# ------------------------------------------------------------
echo "==> README"
cat > "$DIST/README.txt" <<EOF
$APP_FULL — $VERSION
=====================================

ЧТО ЭТО
$APP_NAME — менеджер буфера обмена для MacBook с вырезом камеры (notch).
Приложение живёт в фоне: наведите курсор на вырез, и из него выезжает
панель с историей скопированного (текст, картинки, файлы).

УСТАНОВКА
Дважды кликните Install-$PKG_NAME-$VERSION.pkg и пройдите шаги установщика.
Приложение попадёт в /Applications.

ЕСЛИ macOS НЕ ДАЁТ ОТКРЫТЬ ПАКЕТ (macOS 15 и новее, включая macOS 26)
Пакет не подписан сертификатом Apple, поэтому Gatekeeper покажет диалог
«Не удалось проверить...». Это ожидаемо и безопасно обходится так:
1. В диалоге нажмите «Готово» (НЕ «В корзину»!).
2. Откройте Системные настройки -> Конфиденциальность и безопасность.
3. Прокрутите вниз до раздела «Безопасность»: там появится строка про
   этот пакет и кнопка «Открыть всё равно». Нажмите её.
   Важно: кнопка живёт примерно час после попытки открытия. Если она
   пропала — снова дважды кликните pkg и вернитесь в настройки.
4. Введите пароль пользователя и завершите установку.
Замечание: начиная с macOS 15 правый клик -> «Открыть» больше НЕ обходит
Gatekeeper — работает только путь через Системные настройки.

АЛЬТЕРНАТИВА БЕЗ ДИАЛОГОВ (Терминал)
Установить напрямую (CLI-установщик Gatekeeper не проверяет):
   sudo installer -pkg ~/Downloads/Install-$PKG_NAME-$VERSION.pkg -target /
Или заранее снять карантинный флаг с пакета:
   xattr -d com.apple.quarantine ~/Downloads/Install-$PKG_NAME-$VERSION.pkg

СОВЕТ ПРО ФЛЕШКУ
Карантин ставит передающая программа (браузер, AirDrop, мессенджер).
Если перенести pkg на USB-флешке с файловой системой exFAT или FAT32,
расширенные атрибуты (включая карантин) стираются — пакет откроется
вообще без диалогов Gatekeeper.

ПЕРВЫЙ ЗАПУСК
Запустите «$APP_NAME» из папки «Программы» (/Applications). Окна и иконки в
Dock не будет — приложение живёт в фоне. Наведите курсор на вырез
камеры и подержите примерно полсекунды — панель выедет из выреза.
macOS может спросить разрешение на доступ к буферу обмена — выберите
«Разрешать всегда».

РАЗРЕШЕНИЕ «УНИВЕРСАЛЬНЫЙ ДОСТУП» (нужно вкладке «Окна»)
Вкладка «Окна» раскладывает окна других программ: двигает их и меняет
размер. macOS разрешает управлять чужими окнами только программам с
«Универсальным доступом» (Accessibility), поэтому при первом открытии
вкладки приложение попросит его выдать.
Где включается: Системные настройки -> Конфиденциальность и безопасность
-> Универсальный доступ -> включить тумблер напротив «$APP_NAME».

Это серьёзное разрешение, и вы вправе знать, что именно за ним стоит.

ЧТО ПРИЛОЖЕНИЕ С ЭТИМ ДОСТУПОМ ДЕЛАЕТ
- Читает у окон только положение, размер, тип окна и состояние кнопки
  полноэкранного режима. Этого достаточно, чтобы посчитать раскладку.
- Задаёт окнам новое положение и размер.
- Нажимает зелёную кнопку полноэкранного режима, если окно развёрнуто и
  его надо сначала свернуть. Это единственное нажатие, которое приложение
  делает за вас.
- Следит за клавишей-триггером радиального меню (по умолчанию Control;
  клавиша меняется в настройках).
  Чтобы понимать, зажата она или отпущена, macOS требует установить
  системный перехват клавиатуры — иначе показать и убрать кольцо
  невозможно. Перехват настроен так, что все обычные нажатия проходят
  насквозь без изменений: приложение их не задерживает и не подменяет.
  Проглатываются ровно два случая — сама клавиша-триггер и Escape, когда
  кольцо открыто.

ЧТО ОНО НЕ ДЕЛАЕТ
- Не читает содержимое чужих окон: ни текст, ни заголовки, ни поля ввода.
  Таких запросов в коде нет вовсе.
- Не записывает нажатия клавиш. Нажатое не попадает ни в журнал, ни в
  файл, ни в историю буфера, ни в статистику и не покидает оперативную
  память: приложение помнит только то, что зажато прямо сейчас, и
  забывает это в момент отпускания.
- Не набирает и не кликает за вас нигде, кроме одной кнопки
  полноэкранного режима выше.
- Не меняет системные настройки. Тумблеры встроенного тайлинга macOS и
  Stage Manager приложение только читает, чтобы предупредить о конфликте;
  переключаете их вы сами.

Если вкладка «Окна» вам не нужна, её можно выключить целиком:
панель -> Настройки -> Окна -> «Раскладка окон». Тогда ни перехвата
клавиатуры, ни горячих клавиш не будет вовсе, и «Универсальный доступ»
приложению не понадобится.

ЕСЛИ ПОСЛЕ ОБНОВЛЕНИЯ ПРИЛОЖЕНИЕ СНОВА ПРОСИТ «УНИВЕРСАЛЬНЫЙ ДОСТУП»
Бывает, что тумблер в списке включён, а приложение всё равно говорит,
что доступа нет. Так и должно быть: macOS запоминает разрешение вместе
с подписью приложения, а у обновлённой версии подпись другая — в списке
остаётся старая запись, которая уже не действует.
Лечится строго в таком порядке:
1. Системные настройки -> Конфиденциальность и безопасность ->
   Универсальный доступ.
2. Выключите тумблер напротив «$APP_NAME».
3. Выделите строку и удалите её кнопкой «-» (минус) под списком.
4. Перезагрузите Mac.
5. Запустите «$APP_NAME» и выдайте доступ заново.
Порядок важен: просто выключить и включить тумблер обычно не помогает,
и без перезагрузки старая запись часто остаётся в системе.

ПРИВАТНОСТЬ
Содержимое буфера обмена хранится только на вашем компьютере и никогда
никуда не отправляется. Пароли приложение не сохраняет вовсе: менеджеры
паролей помечают такие копирования специальным флагом, и они пропускаются.
Приложение работает полностью офлайн: аккаунта нет, сеть не используется.

УДАЛЕНИЕ
Перетащите «/Applications/$APP_NAME.app» в корзину.
EOF

echo "==> Готово: $DIST"
ls -la "$DIST"
