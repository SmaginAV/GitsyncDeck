# Сборка из исходников

## Открыть клиент на Windows

На Windows x64 установите .NET SDK версии, указанной в `global.json`, или более свежий патч той же линейки SDK. Для первого восстановления пакетов нужен доступ к NuGet. В PowerShell перейдите в каталог с `GitsyncDeck.slnx` и выполните:

```powershell
dotnet restore GitsyncDeck.slnx --locked-mode -m:1
dotnet build GitsyncDeck.slnx -c Release --no-restore -m:1
dotnet test GitsyncDeck.slnx -c Release --no-build -m:1
dotnet run --project src/ProjZ.Client -c Release --no-build
```

Для знакомства с интерфейсом достаточно Windows. Для реальной выгрузки нужны Ubuntu x64 с systemd, установленный Конфигуратор 1С с доступной лицензией, сетевой доступ к хранилищу 1С и право записи в выбранную ветку GitLab. Вкладка «Сервер» принимает подключение по SSH. Первичная подготовка Ubuntu требует административных прав.

## Собрать установщик

1. Создайте в корне проекта папку `.build/server-tools`. Скачайте из официальных релизов `OneScript-2.2.0-linux-x64.zip` и `gitsync-3.8.0.ospx` и положите оба файла в эту папку в исходном виде. Сборка проверит их по SHA-256. [OneScript 2.2.0](https://github.com/EvilBeaver/OneScript/releases/tag/v2.2.0) · [gitsync 3.8.0](https://github.com/oscript-library/gitsync/releases/tag/v3.8.0)
2. Откройте **PowerShell 7** в каталоге проекта. Выполните `.\scripts\Publish-Client.ps1`. Для сборки оболочки установщика скрипт использует компилятор .NET Framework из Windows x64.
3. В `.build/client` появятся архив переносимой версии и `ProjZ-0.6.2-win-x64-Setup.exe`. Коллеге достаточно передать этот EXE. Он выбирает каталог и нажимает **«Установить»**. Там появятся папка программы, шаблон авторов и ярлык.

При подготовке Ubuntu с доступом к разрешённому репозиторию установщик докачивает недостающие системные зависимости через APT. Для автономного сервера заранее установите зависимости либо предоставьте проверенные пакеты Ubuntu 24.04 amd64. Если собираете собственную поставку с офлайн-комплектом, поместите в `.build/server-offline/ubuntu-24.04-amd64/` файлы `server/offline-ubuntu-24.04-amd64.tsv` и `server/offline-xvfb-ubuntu-24.04-amd64.tsv` под именами `manifest.tsv` и `xvfb.tsv`, а рядом — перечисленные в них пакеты `.deb`. Сценарий сборки проверяет хеш каждого пакета. Дистрибутив и лицензия платформы 1С предоставляются отдельно.

## Проверки

В Windows проект MSTest проверяет контракт сообщений, восстановление прогресса, обработку диагностических данных, таблицу авторов, сохранение настроек и разметку клиентского окна. Один интеграционный тест читает отчёт Ubuntu из переменной `PROJZ_CONTRACT_REPORT` и пропускается, когда отчёта ещё нет. Для его получения в тестовой Ubuntu с подготовленными зависимостями выполните из корня проекта `python3 tests/server/check_control.py server contracts/examples/protocol-v2.json > contract-responses.json`.

Для проверки пакетной выгрузки на тестовой Ubuntu с Bash, Git, jq и Python 3 выполните:

```bash
chmod +x server/hooks/pre-push
bash tests/server/check_retention_scale.sh server
```

Тест создаёт временные Git-репозитории, выгружает 800 синтетических версий и проверяет порядок коммитов, число отправок и содержимое локального кэша. При штатном развёртывании на Ubuntu установщик сам назначает права выполнения серверным скриптам и Git-хуку.
