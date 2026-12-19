# Мониторинг FlowRun

Prometheus опрашивает источники раз в 15 секунд. Grafana подключается к нему по адресу `http://prometheus:9090` в сети dashboards. В браузере доступна [Grafana](https://127.0.0.1:3000). Локальный центр сертификации и сертификат сервера создает этап 8.

## Что показывают метрики

У каждого запуска задачи есть два события. Scheduler публикует сообщение в RabbitMQ и фиксирует состояние в PostgreSQL. После этого растет `flowrun_scheduler_published_total`. Worker обрабатывает задачу, сохраняет результат и увеличивает `flowrun_task_runs_total` с меткой succeeded или failed. Эти счетчики начинаются с нуля при запуске процесса. Поэтому в одном интервале нужно сравнивать их прирост. В контрольном прогоне Scheduler перешел от 0 к 3, а Worker от 3 к 6 успешным запускам. Оба счетчика ошибок остались на нуле.

При остановке Worker в отдельном опыте число готовых сообщений выросло с 0 до 5. После запуска Worker очередь вернулась к 0. Журнал подтвердил успешное завершение запусков 138–142. Пустая очередь сама по себе не доказывает успешное выполнение.

| Источник | Как читать показания |
|---|---|
| Prometheus | `up` показывает результат последнего опроса конкретного адреса. |
| Linux | Node Exporter видит Linux-среду Docker Desktop. Показания CPU и RAM относятся к ней. |
| Redis | `redis_up` проверяет связь экспортера с Redis. |
| PostgreSQL | `pg_up` и `pg_stat_database_numbackends{datname="flowrun"}` проверяются отдельно на каждом узле. Учетная запись flowrun_monitor имеет роль pg_monitor. |
| RabbitMQ | Три брокера отдают встроенные метрики. `rabbitmq_queue_messages_ready` показывает сообщения, доступные для выдачи. |
| HAProxy | Для RabbitMQ проверяется группа amqp, для API группа task_api. Проверка PostgreSQL через Patroni /primary выбирает узел для записи. Значение 0 у резервного узла ожидаемо. |
| Scheduler | `time() - flowrun_scheduler_last_success_timestamp_seconds` показывает возраст последнего успешного цикла, включая пустой опрос. |
| Worker | Гистограмма `flowrun_task_duration_seconds` измеряет исполнение и сериализацию результата без ожидания в очереди и фиксации в БД. |
| Nginx | Экспортер читает stub_status на 8081 у шлюза и 8082 у frontend. Его собственные опросы тоже увеличивают счетчики запросов. |
| FastAPI | Метка route хранит шаблон маршрута. Гистограмма измеряет время до заголовков ответа. Измерения включают служебные проверки /health. |
| Шлюз | ACL-01 обозначает отказ по адресу, 10001 — превышение лимита. local_403 учитывает прочие локальные отказы 403, включая ModSecurity. Точный ID правила проверяется в журнале. Ответ 403 от приложения сюда не входит. |

## Повторный запуск

Для локального стенда нужны Docker Desktop, контекст Kubernetes docker-desktop, созданный администратор FlowRun, файлы и пароли этапов 6–8. Настройте GRAFANA_PASSWORD и PG_MONITOR_PASSWORD в локальном .env. Для новой БД на текущем лидере создайте роль в psql и задайте пароль интерактивно. На уже настроенной БД повторять команды не нужно.

```sql
CREATE ROLE flowrun_monitor LOGIN;
GRANT pg_monitor TO flowrun_monitor;
\password flowrun_monitor
```

В monitoring.yml в конце блока configs.scrape.content внутри scrape_configs должны быть следующие задания, по одному экземпляру каждого.

```yaml
        - job_name: flowrun-api
          static_configs:
            - targets: ["host.docker.internal:19101"]
              labels: {replica: api-a}
            - targets: ["host.docker.internal:19102"]
              labels: {replica: api-b}

        - job_name: flowrun-edge
          static_configs:
            - targets: ["host.docker.internal:19114"]
```

Проверьте оба Compose-файла и остановите старые процессы kubectl port-forward проекта на портах 8443, 18405 и 19113. Из корня проекта в первом PowerShell запустите стенд. Команда пересоздает ресурсы FlowRun в Kubernetes, собирает образы, выполняет проверку ACL и WAF, затем удерживает HTTPS на 8443. Во время запуска веб-интерфейс временно недоступен.

```powershell
docker compose config --quiet
docker compose -f monitoring.yml config --quiet
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage08\run.ps1 Start
```

После подтверждения HTTPS и запуска проброса на 8443 оставьте первое окно открытым. Во втором окне из корня проекта запустите пробросы метрик. Скрипт слушает только 127.0.0.1 и заново запускает завершившиеся процессы kubectl, в том числе при замене подов. Для остановки нажмите Ctrl+C.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage09\forward.ps1
```

В третьем окне на новом стенде выполните `docker compose -f monitoring.yml up -d`. Только для обновления уже работающего Prometheus используйте команды ниже. При изменении сертификата проверьте, что Grafana получила актуальную копию.

```powershell
docker compose -f monitoring.yml up -d --force-recreate prometheus
Start-Sleep -Seconds 35
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage09\check.ps1
```

Сценарий записывает выборку метрик в docs/evidence/stage-09 при успешной проверке. Для повторного запуска проброса HTTPS без пересборки используйте действие Open этапа 8. Оно работает, когда под edge уже запущен.

| Назначение | Порт на компьютере | Порт в поде |
|---|---:|---:|
| HTTPS | 8443 | 8443 |
| HAProxy API | 18405 | 8405 |
| FastAPI api-a | 19101 | 9103 |
| FastAPI api-b | 19102 | 9103 |
| Nginx Exporter | 19113 | 9113 |
| Счетчики шлюза | 19114 | 9114 |

Prometheus в Docker Compose обращается к этим адресам метрик через host.docker.internal. При остановке пробросов сбор из Kubernetes прекращается. Проверка этапа 8 сохраняет счетчики в отчете до возврата исходной политики. После пересоздания пода счетчики локальных отказов начинаются заново. Если в начале опроса они равны нулю, смотрите отчет проверки и журнал ModSecurity.

## Дашборд и проверка

В новой Grafana добавьте источник Prometheus с URL `http://prometheus:9090`, нажмите Save & test. Импортируйте `monitoring/grafana/flowrun.json` через Dashboards → New → Import и при необходимости выберите этот источник. Экспорт содержит конфигурацию панелей. История измерений хранится отдельно в томе metrics.

Для проверки в Explore запустите в интерфейсе FlowRun задачу demo, дождитесь результата и двух опросов. Сравните показания двух процессов. Для проверки кодов ответа выполните запрос без авторизации к /api/tasks. Ожидается 401, если лимит шлюза не исчерпан. Статусы приложения видны по репликам. Запрос к API, отклоненный шлюзом до отправки в backend, в счетчик API не попадает.

```promql
sum by (replica, route, status) (flowrun_api_requests_total{route!="/health"})
```

Средняя длительность до заголовков ответа в миллисекундах за пять минут выводится только для маршрутов с запросами. Для тихого интервала возможен результат NaN.

```promql
1000 * sum by (route) (rate(flowrun_api_request_duration_seconds_sum{route!="/health"}[5m]))
/ sum by (route) (rate(flowrun_api_request_duration_seconds_count{route!="/health"}[5m]))
```

Счетчики отказов доступны отдельно по причинам.

```promql
sum by (reason) (flowrun_edge_denials_total)
```

## Границы проверки

Счетчики живут в памяти одного процесса Uvicorn на под. При нескольких процессах понадобится агрегация. Обе реплики и сервисы Compose находятся на одном компьютере. Опросы из Prometheus не подтверждают отказоустойчивость самого хоста. Экспорт дашборда требует ручного импорта на чистой установке. Сбор метрик дополнительных TLS-туннелей, детальная статистика подов и мониторинг системы журналов здесь не проверяются.
