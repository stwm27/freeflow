# FlowRun · Этап 6. Два пода Task API и HTTP HAProxy

Версия с RBAC требует обновленного Compose API и таблиц пользователей. При первом переходе выполните [установку RBAC](../../docs/access-control.md). Команды Start, Check, Load и Failover получают временный сеанс viewer через Compose. Проверка Start дополнительно обращается к каждому поду напрямую и проверяет ответы 401, 403 и 200.

Это отдельный стенд для проверки балансировки. Исходная страница на 8080 и Compose API на 8000 продолжают работать через старый маршрут. Проверки ниже направлены на Kubernetes. Интеграцию общего Gateway выполняем после проверки этого маршрута.

## Обновление после тайм-аута PostgreSQL

Распакуйте обновленный каталог deploy/stage06 с заменой файлов. Сохраните .secrets и оставьте запущенными исходные сервисы Compose. Повторите Start. До применения конфигурации подов скрипт проверяет TCP, взаимную аутентификацию TLS, ответ на запрос согласования протокола PostgreSQL и Redis PING. Временный под проверки не получает пароль БД.

Если прямое подключение к 172.28.20.10 на портах 15432 и 16379 проходит, скрипт выбирает ROUTE=direct и удаляет резервный ретранслятор. Иначе он пробует host.docker.internal и выбирает ROUTE=host только при успехе обеих проверок. Во втором случае контейнер flowrun-s6-relay пересылает зашифрованные потоки из 127.0.0.1:15432 и 127.0.0.1:16379 Windows к мосту в flowrun-app. Для этих портов требуется клиентский сертификат. Оба порта должны быть свободны при запуске. Прослушивание на всех интерфейсах хоста не требуется.

FAIL для прямого адреса допустим при успешном ROUTE=host. Если ни один путь не прошел, сохраните строки FAIL и логи непосредственно перед ошибкой. При успехе последующая проверка check-data отдельно проверяет реальный SQL-запрос и Redis. Для отката Stop удаляет также резервный ретранслятор и временный под.

## Запуск в Windows PowerShell 5.1

Распакуйте папку deploy в корень проекта. Нужны Docker Desktop, локальный Kubernetes в контексте docker-desktop, git, kubectl и существующий Compose-стенд с настроенными томами, .env и cookie RabbitMQ. Docker Desktop должен видеть локальные образы. Проверка рассчитана на текущую версию проекта с 15 сервисами и сетью 172.28.20.0/24.

```powershell
Set-Location C:\Projects\flowrun
docker compose up -d --wait --wait-timeout 300
kubectl --context docker-desktop get nodes
```

Дождитесь успешного запуска и статуса Ready. Для каждой команды ниже сначала убедитесь, что предыдущая прошла.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 Start
```

Проверка Start использует активные образы task-api и rabbitmq-proxy из Compose, присваивает им локальные теги s6 и проверяет конфигурацию HAProxy. Сценарий создает изолированный namespace flowrun-s6, контейнер flowrun-s6-bridge и клиентские сертификаты в .secrets/flowrun-s6. Ключи и учетные данные в Git не добавлять. Данные для соединения с БД копируются из окружения запущенного API в Kubernetes Secret api-db. Это существующая роль FlowRun с широкими правами. Доступ к секретам namespace должен оставаться локальным. Удаление тестовой конфигурации описано ниже.

Два отдельных Deployment api-a и api-b по одному поду дают HAProxy стабильные имена двух Service. Для каждого Service существует ровно одна реплика. Ответ с заголовком X-FlowRun-Backend показывает выбранный backend. В каждом поде есть дополнительный контейнер HAProxy для доступа к данным через взаимную проверку сертификатов. Запрос к 127.0.0.1 внутри пода поступает в локальный туннель. Он подключается к 172.28.20.10 на 15432 или 16379. Прокси в сетевом пространстве Compose task-api пересылает трафик только к PostgreSQL через существующий HAProxy или Redis. Поэтому Firewall видит разрешенный адрес 172.28.30.10. Вход на оба новых порта требует сертификата. На Windows порты БД и кеша не публикуются. Правила Firewall остаются прежними. Сертификаты действуют 60 дней. После пересоздания контейнера task-api повторите Start. Общий прокси и единственный узел Kubernetes остаются точками отказа.

## Результаты и команды

При успехе увидите два раза PostgreSQL SELECT OK и Redis PING OK, затем HTTP 200 /tasks с обоими именами и STAGE 6 SMOKE OK. Это проверяет чтение общей таблицы, доступность Redis и распределение запросов. Проверка не изменяет задачи и не доказывает работу кеша под нагрузкой.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 Check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 Failover
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 Load
```

Failover временно уменьшает api-a до нуля, проверяет пять ответов от api-b, восстанавливает api-a в finally и повторяет проверку обеих реплик. В случае принудительного прерывания выполните Start. Load создает временный под, делает четыре запроса для прогрева и по 80 запросов GET /tasks?limit=1 при 1, 4 и 8 клиентах. В каждой строке JSON есть длительность, число успешных ответов в секунду, ошибки, распределение и перцентили времени успешных ответов в миллисекундах. Сохраните фактический вывод. Это короткий тест чтения внутри кластера, без WAF и без измерения времени выполнения фоновых задач.

Для ручной проверки выполните в отдельном терминале и оставьте его открытым до Ctrl+C.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 Open
```

В другом окне PowerShell выполните

```powershell
1..6 | ForEach-Object {
    (Invoke-WebRequest -UseBasicParsing http://127.0.0.1:18080/health).Headers['X-FlowRun-Backend']
}
```

## Диагностика и откат

Если Start выдал ошибку, сохраните ее первый текст. Не отправляйте .env, содержимое Secret или ключей. Для проверки сбоев подключения можно посмотреть

```powershell
kubectl --context docker-desktop -n flowrun-s6 get pods -o wide
kubectl --context docker-desktop -n flowrun-s6 logs deployment/api-a -c check-data --tail=10
kubectl --context docker-desktop -n flowrun-s6 logs deployment/api-a -c tunnel --tail=10
docker logs flowrun-s6-bridge --tail 10
```

Остановите Open через Ctrl+C. Перед остановкой основного Compose-стенда уберите временные ресурсы этапа 6. Команда Stop удаляет указанные Deployment, Service, Secret, ConfigMap и отдельный контейнер моста. Пустое пространство имен, локальные теги и сертификаты остаются для повторного запуска. Данные и тома Compose сохраняются.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage06\run.ps1 Stop
```
