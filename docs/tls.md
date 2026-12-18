# HTTPS и сертификаты

Команды выполняются из корня проекта в Windows PowerShell. При первом запуске [сценарий](../deploy/stage08/run.ps1) создает для стенда локальный центр сертификации со сроком действия 365 дней. В автономном контейнере OpenSSL выпускает серверный сертификат на 30 дней с именами localhost и edge, адресами 127.0.0.1 и ::1. Поддерживаются TLS 1.2 и 1.3. Закрытый ключ центра остается в локальном каталоге .secrets/flowrun-edge/ca. В Kubernetes передаются серверная пара и отдельный секрет для прокси. Файлы .secrets не добавляют в Git.

## Проверка доверия

Проверка внутри стенда использует только файл public/ca.crt и сверяет имя сервера. Сертификаты Windows при запуске не меняются. Для проверки с ноутбука без изменения хранилища откройте второе окно PowerShell из корня проекта, пока работает перенаправление порта.

```powershell
curl.exe --cacert .\.secrets\flowrun-edge\public\ca.crt https://127.0.0.1:8443/api/health
```

Если браузеру требуется доверие, убедитесь, что сертификат создал ваш локальный скрипт. Сверьте отпечаток с выведенным при запуске CA SHA256. Следующая команда по отдельному решению пользователя добавляет корневой сертификат в доверенные для текущей учетной записи Windows. Такое доверие действует и за пределами FlowRun. Выполняйте импорт только на личном учебном стенде, если контролируете ключ CA.

```powershell
$caFile = (Resolve-Path .\.secrets\flowrun-edge\public\ca.crt).Path
$ca = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $caFile
[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($ca.RawData)).Replace('-','')
```

После сверки выполните в этом же окне и перезапустите браузер.

```powershell
Import-Certificate -FilePath $caFile -CertStoreLocation Cert:\CurrentUser\Root
```

После демонстрации можно удалить добавленное доверие по отпечатку именно этого CA. Если окно закрыто, сначала заново определите $caFile и $ca.

```powershell
Remove-Item -LiteralPath ("Cert:\CurrentUser\Root\" + $ca.Thumbprint) -Confirm
```

## Ротация и отзыв

При первом Start скрипт сравнивает SHA-256 сертификата с реально открытого TLS-соединения и файла. Затем генерирует новую пару ключей, меняет Secret edge-tls и ждет появления нового сертификата в поде. После проверки конфигурации Nginx получает команду reload. Скрипт открывает новое соединение, сравнивает отпечатки и проверяет /api/health. Только после этого он отзывает прежний сертификат с причиной superseded. Результат OpenSSL 23 для старого сертификата ожидаем. Для нового сертификата требуется OK. Повторить ротацию на работающем стенде можно отдельно.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\deploy\stage08\run.ps1 Rotate
```

Если обновление Secret задержалось, дождитесь синхронизации и повторите Rotate. Файл pending.crt сохраняет предыдущий публичный сертификат до успешной проверки. Заранее обновляйте действующий сертификат до истечения 30 дней.

Подписанный список отзыва доступен локально в .secrets/flowrun-edge/public/current.crl. Для повторной проверки из PowerShell используйте OpenSSL из собранного образа.

```powershell
$pki = (Resolve-Path .\.secrets\flowrun-edge).Path
docker run --rm --network none --user 0:0 -v "$($pki):/pki:ro" --entrypoint openssl flowrun-edge:dec18 verify -CAfile /pki/public/ca.crt -CRLfile /pki/public/current.crl -crl_check /pki/live/tls.crt
docker run --rm --network none --user 0:0 -v "$($pki):/pki:ro" --entrypoint openssl flowrun-edge:dec18 verify -CAfile /pki/public/ca.crt -CRLfile /pki/public/current.crl -crl_check /pki/previous.crt
```

При компрометации ключа сервера закройте перенаправление, изолируйте затронутый под и отзовите сертификат с причиной keyCompromise в базе локального CA. В каталоге CA, где лежит ca.cnf, для этого используют команду openssl ca -config ca.cnf -revoke live/tls.crt -crl_reason keyCompromise, затем openssl ca -config ca.cnf -gencrl -out public/current.crl. Выпустите новую пару на чистом стенде, обновите Secret, проверьте отпечаток и цепочку, передайте новый CRL проверяющим клиентам до возобновления работы. Стандартная команда Rotate предназначена для плановой замены действующего ключа. При утечке ключа CA удалите доверие ко всему центру и выпустите новую цепочку.

Автоматической публикации CRL в сети и OCSP на стенде нет. Отзыв проверяется явно по файлу CRL. Поведение браузера при автоматической проверке отзыва здесь не оценивается.

[Документация OpenSSL CA](https://docs.openssl.org/3.5/man1/openssl-ca/) и [импорт в хранилище Windows](https://learn.microsoft.com/en-us/powershell/module/pki/import-certificate).
