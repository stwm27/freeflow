# FlowRun · Централизованные журналы и оповещения

## Как устроен сбор

Docker Desktop запускает контейнеры Compose и кластер Kubernetes. В Windows два процесса PowerShell пишут события в `logging/inbox/*.ndjson`. Logstash читает каталог в режиме только для чтения, сохраняет позицию в томе данных и отправляет документы по HTTPS в индексы `flowrun-logs-YYYY.MM.dd`. Kibana доступна по [HTTPS](https://127.0.0.1:5601). Версия трех компонентов ELK на стенде — 9.4.9.

| Источник | Что видно в журнале |
|---|---|
| Worker и Scheduler | Публикация, завершение, результат, идентификатор запуска |
| Task API, api-a, api-b | Ответы API, отказы RBAC и ошибки входа |
| edge, WAF и HTTP HAProxy | Код ответа, выбранный backend, ACL, ограничение частоты и правила ModSecurity |
| frontend и nginx-exporter | Вывод контейнеров. В исходной проверке frontend не выдал строк. Включение журнала описано ниже |
| RabbitMQ 1–3, HAProxy, Redis, PostgreSQL, Patroni, etcd, firewall | Вывод контейнеров и распознанные события инфраструктуры |
| Bridge, relay, Prometheus, Grafana, экспортеры и ELK | Журналы запущенных контейнеров |
| Сборщик и проверка очереди | Число событий и ошибок, длина очереди и число потребителей |

Первый проход обнаружил 30 источников и прочитал 3479 строк без ошибок чтения. Следующий прочитал 87 строк. Это счетчики сборщика. Поиск в Elasticsearch отдельно подтвердил доставку событий нескольких сервисов. Для неизвестных форматов сохраняются метаданные и отметка о пропуске текста. Исходные тела запросов и строки подключения в индекс не копируются.

## Повторный запуск настроенного стенда

Понадобятся запущенный FlowRun, контекст docker-desktop, namespace flowrun-s6, файлы сертификатов и сохраненные тома ELK. Пароль LOGSTASH_KEYSTORE_PASS находится в локальном .env. В Logstash Keystore хранится FLOWRUN_API_KEY в формате encoded. В Kibana Keystore находятся пароль kibana_system и постоянные ключи шифрования. Секреты и содержимое logging/inbox не добавляются в Git.

Из корня проекта в PowerShell проверьте параметры Linux после перезапуска Docker Desktop и запустите стек.

```powershell
docker compose exec -T redis cat /proc/sys/vm/max_map_count
# Если значение меньше 1048576
wsl -d docker-desktop -u root -- sysctl -w vm.max_map_count=1048576
docker compose -f logging.yml config --quiet
docker compose -f logging.yml up -d
docker compose -f logging.yml ps -a
```

Дождитесь готовности Elasticsearch, Kibana и сообщения Pipeline started у Logstash. Откройте два окна PowerShell в корне проекта. Запустите по одной команде в каждом.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\logging\collector\collect.ps1 -Watch
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\logging\alerts\queue-watch.ps1
```

Сборщик читает до 200 последних строк при первом подключении каждого экземпляра. Следующие проходы используют метку времени и число совпадений в logging/inbox/.cursor. При остановке процессов PowerShell сбор прерывается. Восстановление при ротации журналов и аварийном завершении не гарантировано.

Для проверки frontend выполните из корня проекта `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\logging\frontend-log.ps1`. Скрипт сверяет static.conf с ConfigMap, проверяет синтаксис, включает вывод метода и статуса на порту 8181, перечитывает конфигурацию Nginx и запрашивает главную страницу. В stdout ожидается frontend method=GET status=200. В текущем сборщике эта строка попадает в component_log с именем сервиса frontend без полного текста.

В Kibana Dev Tools проверьте наличие свежих документов.

```json
GET flowrun-logs-*/_search
{
  "size": 0,
  "query": {"range": {"@timestamp": {"gte": "now-15m"}}},
  "aggs": {"services": {"terms": {"field": "service.keyword", "size": 60}}}
}
```

## Проверки 19 декабря 2026 года

Оба правила типа Index threshold работают раз в минуту с окном две минуты. Оповещения отображаются в Kibana Rules на вкладке Alerts. Внешние действия не настроены. В новом пространстве выполните по одному разу два запроса из `logging/alerts/flowrun-rules.txt`. На существующем стенде повторный POST создает дубликат.

| Проверка | Условие | Наблюдение по времени Москвы |
|---|---|---|
| ALERT | В flowrun.tasks есть ожидающие задачи и ноль потребителей не менее 60 секунд по последовательным замерам | Через 73 секунды зафиксирован worker_unavailable. В Kibana статус Active с 23:32:17, затем Recovered в 23:41:21 |
| WARNING | Минимум пять login_failed от WAF для одного client_ip за две минуты | В первой серии зарегистрированы три отказа и ограничение частоты. Во второй серии Kibana показала Active в 23:47:38 |

Для ALERT на учебном стенде остановите Worker командой `docker compose stop worker`, запустите одну демонстрационную задачу и дождитесь worker_unavailable. Верните Worker командой `docker compose start worker`. Проверьте очередь, результат задачи и переход оповещения в Recovered. Этот статус означает выход событий за пределы окна. При потере связи со сборщиком также возможен переход в Recovered, поэтому состояние Worker проверяют отдельно.

Для WARNING используйте тестовую учетную запись на локальном стенде. Ответ 429 относится к ограничению частоты. Для правила учитываются только ответы 401 при входе через шлюз. События api_login_denied от API не суммируются с login_failed. Группировка по IP соответствует адресу, видимому шлюзу, который при port-forward может быть общим.

## Границы проверки

Нужно отдельно проверить свежую запись frontend, отсутствие дубликата WARNING и восстановление WARNING. Журналы хостовой ОС и полный охват всех sidecar-контейнеров не подтверждены. Разбиение по дням не удаляет старые данные. Автоматическое удаление, лимит диска и тест краткого отказа Logstash требуют отдельной проверки.
