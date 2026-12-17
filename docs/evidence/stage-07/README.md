# Проверка ролевого доступа в FlowRun

17 декабря 2026 года на локальном стенде Docker Desktop проверили доступ к Task API через Docker Compose, шлюз Nginx и два пода Kubernetes. Ниже приведены фрагменты вывода установщика.

## Вход в интерфейс

После входа под учетной записью `admin` интерфейс показал ранее созданные задачи. Администратору доступны форма создания задачи и кнопки запуска, изменения и удаления.

![Страница администратора со списком задач](01-admin.webp)

## Проверка прав через API

Запрос без входа вернул 401. После входа пользователь с ролью `viewer` смог получить список задач, но API запретил просмотр пользователей и запуск задачи. После смены роли старый токен получил 401. Пользователь повторно вошел с ролью `operator`, получил отказ при попытке удаления и вышел. Повторный запрос после выхода снова вернул 401.

В проверках запуска и удаления использовался ID 0. Сервер отклонил запросы на этапе проверки прав. Существующие задачи не изменились.

```text
RBAC schema OK. Administrator ready.
GET /tasks 401
POST /users 201
POST /auth/login 200
GET /tasks?limit=1 200
GET /users 403
POST /tasks/0/runs 403
PATCH /users/2/role 200
GET /tasks 401
POST /auth/login 200
GET /auth/me 200
DELETE /tasks/0 403
POST /auth/logout 204
GET /tasks 401
COMPOSE RBAC OK
GATEWAY RBAC OK
```

## Подключение подов к данным

Прямой маршрут не ответил вовремя. Скрипт выбрал маршрут через `host.docker.internal` после успешной проверки mTLS для обоих подключений.

```text
172.28.20.10:15432 FAIL at TCP: TimeoutError timed out
172.28.20.10:16379 FAIL at TCP: TimeoutError timed out
host.docker.internal:15432 TCP + mTLS + PostgreSQL OK
host.docker.internal:16379 TCP + mTLS + Redis OK
ROUTE=host
```

## Проверка двух экземпляров API

Через балансировщик каждый под обработал по пять запросов. При прямой проверке каждого пода один и тот же сеанс `viewer` позволил прочитать задачи и получил отказ в доступе к списку пользователей. Анонимные запросы к задачам оба пода отклонили.

```text
Testing api-a
PostgreSQL SELECT OK
Redis PING OK
Testing api-b
PostgreSQL SELECT OK
Redis PING OK
HTTP 200 /tasks: {'api-b': 5, 'api-a': 5}
api-a RBAC OK: anonymous 401, viewer /users 403, viewer /tasks 200
api-b RBAC OK: anonymous 401, viewer /users 403, viewer /tasks 200
STAGE 6 SMOKE OK
STAGE 7 RBAC OK
```

[Матрица прав и команды для повторной проверки](../../access-control.md)
