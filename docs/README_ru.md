<div align="center">

![meta-magic_mount-zig](./mmzig.svg)

# meta-magic_mount-zig

[![Version][version-badge]][version-url]
[![GitHub Downloads][download-badge]][download-url]

[中文](README.md) | [English](README_en.md)

</div>

[version-badge]: https://img.shields.io/github/v/release/PuerNya/meta-magic_mount-zig?logo=github
[version-url]: https://github.com/PuerNya/meta-magic_mount-zig/releases/latest
[download-badge]: https://img.shields.io/github/downloads/PuerNya/meta-magic_mount-zig/total?logo=github&logoColor=green
[download-url]: https://github.com/PuerNya/meta-magic_mount-zig/releases/

Метамодуль Magic Mount на Zig для KernelSU и APatch. Он объединяет файлы включённых модулей в
дерево монтирования и применяет их без изменения системных разделов только для чтения. Также
поддерживаются WebUI, пользовательские bind-монтирования, whiteout, замена каталогов и
дополнительные разделы.

## Совместимость

- Root-платформа: KernelSU или APatch.
- Архитектуры: arm64-v8a, armeabi-v7a и x86_64.
- Установка через Magisk и universal-пакеты не предоставляются.

## Установка

1. Загрузите из последнего [релиза](https://github.com/PuerNya/meta-magic_mount-zig/releases/latest)
   пакет, соответствующий архитектуре устройства:
   - `arm64` для arm64-v8a
   - `armv7` для armeabi-v7a
   - `x86_64` для x86_64
2. Установите ZIP через менеджер модулей KernelSU или APatch.
3. Завершите установку по указаниям менеджера. При первой установке автоматически создаётся
   конфигурация по умолчанию.
4. Измените настройки в WebUI модуля. WebUI напрямую вызывает встроенный файл `meta-mm`.

Установщик проверяет SHA-256 файлов в пакете и извлекает только двоичный файл для текущей
архитектуры.

## Конфигурация

Основная конфигурация: `/data/adb/magic_mount/config.toml`

```toml
mountsource = "KSU"
umount = false
partitions = []
```

При первой установке через APatch параметр `mountsource` получает значение `"APatch"`.

Рекомендуется изменять конфигурацию через WebUI. При ручном редактировании доступны следующие поля:

| Поле | Тип | Описание |
| --- | --- | --- |
| `mountsource` | строка | Метка источника tmpfs. По умолчанию `"KSU"` в KernelSU и `"APatch"` в APatch. |
| `umount` | логическое | Регистрирует совместимые пути try-umount KernelSU. Для KernelSU v4 функция отключается автоматически. |
| `partitions` | массив строк | Дополнительные разделы для сканирования и переноса, например `"mi_ext"` или `"my_stock"`. |

## Пользовательские правила

Файл правил: `/data/adb/magic_mount/custom`

```text
# Игнорировать исходный файл из модуля
ignore /data/adb/modules/example/system/app/Example.apk

# Примонтировать источник к цели только для чтения
bind "/data/local/tmp/source file" "/system/etc/target file"

# Рекурсивно подключить другие файлы; add и file эквивалентны
file /data/adb/magic_mount/extra.rules
add /data/adb/magic_mount/more.rules
```

Поддерживаются одинарные и двойные кавычки, пробелы в путях и комментарии в конце строки.
Управляющие символы удаляются. Для рекурсивных подключений используется отдельный набор посещённых
файлов, поэтому циклические ссылки не вызывают бесконечную рекурсию.

Цель пользовательского bind-монтирования должна быть абсолютным путём и не может содержать `..`.
Если цель отсутствует, создаётся временная копия дерева от ближайшего существующего предка, не
являющегося корнем. Ошибка remount или регистрации отсоединяет монтирование и откатывает операцию.

## Поведение монтирования

- Сканируется `/data/adb/modules`; модули с `disable`, `remove` или `skip_mount` пропускаются.
- Объединяются `system` и дополнительные разделы. При конфликте путь остаётся за первым
  просканированным модулем.
- Поддерживаются обычные файлы, каталоги, символические ссылки, whiteout через символьное устройство
  `0:0`, `.replace` и `trusted.overlay.opaque=y`.
- tmpfs создаётся только при необходимости; копируются mode, uid, gid и `security.selinux`.
- Файлы модулей после bind перемонтируются только для чтения. При ошибке Magic Mount временные
  монтирования очищаются, а этап пользовательских bind-монтирований не запускается.
- При необходимости переносятся `vendor`, `system_ext`, `product`, `odm` и пользовательские разделы.
- После завершения описание модуля обновляется числом смонтированных файлов и символических ссылок.

## Интерфейс командной строки

Установленный файл: `/data/adb/modules/magic_mount_zig/meta-mm`

| Команда | Назначение |
| --- | --- |
| `meta-mm` | Выполнить полный цикл Magic Mount и пользовательских bind-монтирований. |
| `meta-mm show-config` | Вывести конфигурацию, правила ignore и bind-монтирования в JSON. |
| `meta-mm save-config --payload <hex>` | Декодировать JSON из шестнадцатеричной строки и сохранить переданные поля. |
| `meta-mm gen-config` | Создать конфигурацию по умолчанию и пустой файл правил. |
| `meta-mm modules` | Вывести отсортированные модули и состояние монтирования в JSON. |
| `meta-mm version` | Вывести версию в JSON. |

## Сборка из исходного кода

Требования:

- Zig `0.17.0-dev.947+36069a2a7`
- Node.js 24 или новее
- Nub 0.6 (точная версия указана в `webui/package.json`)

Сначала установите зависимости WebUI:

```sh
cd webui
nub ci
cd ..
```

Архитектуру необходимо указать явно:

```sh
zig build package -Dpackage-target=arm64
zig build package -Dpackage-target=armv7
zig build package -Dpackage-target=x86_64
```

Режим `-Dbuild-mode=release` используется по умолчанию, включает `ReleaseSmall` и удаляет отладочную
информацию. Режим `-Dbuild-mode=debug` сохраняет DWARF, трассировку ошибок, unwind tables и указатели
кадров.

ZIP записываются в `.output/magic_mount_zig-<version>-<git-count>-<arch>[-debug].zip`.
Обычная команда `zig build` устанавливает файл в `.output/zig-out`; кросс-сборки Linux и Android
используют `.output/zig-out-linux` и `.output/zig-out-android` соответственно.

## Состояние проверки

```sh
zig build fmt
zig build test
zig build test -Doptimize=ReleaseSafe
zig build check-android -Dbuild-mode=release
zig build check-android -Dbuild-mode=debug
zig build benchmark
```

Текущая проверка без физического устройства включает 40 тестов Zig, Windows native, Linux musl,
три Android ABI, lint/typecheck/build WebUI, root E2E монтирования в WSL и шесть пакетов для всех
сочетаний архитектуры и режима. В 50 запусках ReleaseFast медиана для 20 000 правил составляет
`1.324 ms / 1,137,812 B`, а для 5 001 узла — `0.595 ms / 889,733 B`. Тестирование на физическом
устройстве Android с KernelSU/APatch не входит в текущий объём приёмки.

## Участие в разработке

Настройка среды, команды проверки и правила коммитов описаны в
[CONTRIBUTING.md](../CONTRIBUTING.md).

## Благодарности

- [5ec1cff/KernelSU](https://github.com/5ec1cff/KernelSU/blob/52f1f575ce2bd0ca46ebf644fd00a838af9f344e/userspace/ksud/src/magic_mount.rs): исходная реализация Magic Mount
- [Tools-cx-app/meta-magic_mount-rs](https://github.com/Tools-cx-app/meta-magic_mount-rs): источник исходной реализации, WebUI и значка модуля

## Лицензия

Проект распространяется на условиях [GNU General Public License v3.0](../LICENSE).
