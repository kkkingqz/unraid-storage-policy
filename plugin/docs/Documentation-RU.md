# Storage Policy for Unraid — полная документация

**Версия плагина:** 2026.12.12.4
**Минимальная версия Unraid:** 7.2.1
**Назначение документа:** установка, настройка, эксплуатация, восстановление и описание внутренних механизмов работы Storage Policy.

> **Важно:** эта документация описывает Storage Policy 2026.12.12.4. Плагин выполняет операции с реальными данными: запускает штатный Unraid mover, архивирует торрент-контент с последующим удалением исходного staging payload и выполняет резервное копирование через выбранный backend — `btrfs send/receive` или `restic`. Перед включением автоматики рекомендуется пройти раздел «Безопасный ввод в эксплуатацию» и выполнить первый backup вручную.


> **2026.12.12:**
> - **один источник больше не останавливает остальные:** незавершённая транзакция восстанавливается отдельно для каждого источника до снимков; если восстановление или копирование одного источника падает, остальные всё равно копируются (раньше застрявшая транзакция одного пула останавливала все backup на недели);
> - whole-pool backup пропускает subvolume с **активным swap-файлом** (`/proc/swaps`): Btrfs не умеет снимать снимок такого subvolume (`Could not create subvolume: Text file busy`). Swap-файл прямо в корне пула показывается как понятная ошибка;
> - инкрементальный `btrfs receive` больше не падает с `lsetxattr ... No space left on device`, когда меняется большой xattr (у Wine `user.wine.sd` ~15 KiB): поток идёт через `backup/send-stream-filter.php`, который перед каждым большим `set_xattr` сбрасывает значение; результат не меняется (раздел 11.15);
> - в сообщениях и уведомлениях об ошибке есть ошибка самой утилиты (`ERROR: ...` от btrfs); у каждого источника на флешке хранятся время последнего успеха и причина последней ошибки (`state/sources/`), вывод последнего прогона и последнего неудачного — в `logs/` (раздел 21);
> - `Back up now` при выключенной backup policy отвечает ошибкой, а не «успехом» без копирования;
> - остановка массива прерывает задачи за доли секунды: процессы с lock находятся одним `find` (раньше перебор `/proc/*/fd` занимал 20+ с на сервере с Docker и VM, и задачи часто не прерывались);
> - архив торрентов проверяет копию (сухой `rsync --itemize-changes`) перед удалением источника;
> - диагностика: нет ложного «Mover Tuning detected» для удалённого плагина; проверяется, что controller tick есть в действующем crontab; показываются swap-subvolume, исключённые из backup;
> - **новый интерфейс** (раздел 7): вкладки Overview / Write cache / Torrents / Backup / General / Log, сводка с предупреждениями и состоянием каждого источника backup, подсказки к каждому полю, переключатели вместо выпадающих списков, разбор списка источников по мере ввода, отметка несохранённых изменений, логи последнего backup с флешки, понятные сообщения проверки; Dashboard tile показывает те же данные и реальные имена пулов.

> **2026.10.09.1:**
> - попутный backup запускается, когда раскручен **диск назначения** (`BTRFS_BACKUP_ROOT`, например `disk6`) по кешированному `disks.ini`, а не любой диск ARRAY; пустые слоты (`parity2` при одной чётности, `status="DISK_NP*"`) больше не считаются проснувшимися дисками — из-за них плагин запускал backup и будил массив каждые `MIN_BACKUP_INTERVAL_HOURS` (см. 13.1);
> - шаг cron следует `CONTROLLER_INTERVAL_MINUTES` (`*/10` для 10 минут; см. 15);
> - ошибка архивации торрента повторяется через 1 ч, 2 ч, 4 ч… до 24 ч, а не на каждой проверке (`torrent-failed/<id>`); `Archive ready torrents` пробует сразу; транзакции торрентов, которых уже нет в клиенте, тоже учитывают ожидание;
> - торренты без пути на пуле (вне `TORRENT_CONTAINER_ROOT`, qBittorrent без корневой папки, Deluge без однозначного пути) остаются в списке без пути: не архивируются, но аварийная пауза их останавливает;
> - очистка снимков whole-pool читает состояние родительских снимков один раз, а не php на каждый файл для каждого члена (у пула с 291 подтомом это было около 85 000 запусков php и 25 минут после фиксации backup);
> - `Diagnostics` не будит диски: проверка цели backup пропускается, пока её диск спит, каталог архива торрентов — пока спит ARRAY.

> **2026.10.06.1 — поведение backup:**
> - каждый source обрабатывается независимо: ошибка одного (snapshot или send/receive) не останавливает остальные; у каждого source своё время последнего успеха (`state/sources/<name>.last-success`), общий `last-backup-epoch` сдвигается только когда прошли все;
> - после неудачного или частичного прогона автоматический backup ждёт `MIN_BACKUP_INTERVAL_HOURS` (`state/last-backup-failure`), а не повторяется на каждом tick; `Back up now` работает сразу;
> - retention (prune) выполняется для успешных sources и при частичном сбое;
> - плановый backup идёт отдельным фоновым процессом со своим lock (`/var/run/storage.policy/backup.lock`): cache/torrent проверки продолжают работать на каждом tick; полный вывод backup пишется в `storage-policy.log`, ключевые события (старт, результат каждого source с причиной ошибки, итог, prune, время следующей попытки) — в syslog Unraid (`storage.policy`); при ошибке — уведомление Unraid с итоговой строкой;
> - whole-pool backups по умолчанию исключают Btrfs subvolumes слоёв Docker (`BACKUP_EXCLUDE_DOCKER=yes`, см. 11.2);
> - backend `restic` временно отключён: его нельзя выбрать, а backup с ним отказывается запускаться.

> **2026.10.06.1 — поведение cache policy и controller:**
> - всё работает только при запущенном массиве (`mdState="STARTED"` в `var.ini`): при остановленном массиве плановые проверки молча пропускаются (переход логируется один раз), ручные задачи отвечают `the array is not started`;
> - mover, запущенный по порогу, идёт отдельным фоновым процессом под lock `/var/run/storage.policy/mover-job.lock`; controller tick не ждёт его часами. ARRAY-задачи (archive, backup) ждут окончания mover, а аварийная проверка торрент-пула (порог `TORRENT_EMERGENCY_PERCENT`, пауза незавершённых) выполняется и во время mover;
> - mover не запускается, пока идёт backup (оба пишут на ARRAY с parity): запуск откладывается до окончания backup, в лог — одна запись;
> - запуск mover (пул, заполнение, порог), его вывод, длительность, результат и новое заполнение пишутся в `storage-policy.log` и syslog; ошибка mover — уведомление Unraid;
> - если после mover заполнение осталось выше порога и примерно на прежнем уровне (±5 пунктов), mover не перезапускается каждый час: одно предупреждение (syslog + уведомление), повтор — когда заполнение вырастет на 5 пунктов, через 24 ч или после падения ниже порога; `Run all policies` запускает mover всегда;
> - отключённое расписание mover определяется по действующему crontab (`/etc/cron.d/root`, включая Mover Tuning), а не только по `share.cfg`; отсутствие `shareMoverSchedule` больше не считается `Disabled`;
> - заполнение округляется вниз: порог 50% срабатывает при 50,0%, а не при 49,5%; после mover статус показывает новое заполнение сразу;
> - `Run all policies` не держит общий lock controller: шаги (mover → archive → backup) идут по очереди под своими locks, а плановый tick и аварийная проверка торрент-пула продолжают работать всё это время. Шаг, который уже выполняет плановая задача, maintenance оставляет ей и не считает ошибкой;
> - на ARRAY пишет одна задача за раз: backup не стартует, пока идёт архивация торрентов, а архивация ждёт идущий backup (в лог — одна запись). Backup, достигший `MAX_BACKUP_AGE_HOURS`, идёт раньше новой архивации;
> - остановка массива: событие Unraid `stopping` (`event/stopping`) запрещает запуск новых задач и прерывает идущую архивацию торрентов или backup (SIGTERM процессам, которые держат `torrent-job.lock`/`backup.lock`; ждёт до 90 с). Обе задачи транзакционные и продолжаются после следующего запуска массива; уведомления об ошибке нет, в лог — `interrupted: the array is stopping`. Раньше Unraid не мог отмонтировать диски, пока не закончится копирование;
> - Status и плитка Dashboard показывают идущие фоновые задачи (`Background jobs`); `Archive now`, `Back up now` и `Clean up now` при уже идущей задаче того же вида сразу отвечают `... is already running`.

> **2026.10.06.1 — поведение torrent policy:**
> - архивация идёт отдельным фоновым процессом под lock `/var/run/storage.policy/torrent-job.lock`: controller tick, проверка cache и аварийная проверка торрент-пула продолжают работать, пока копируются данные; `Archive now` отвечает `a torrent archive job is already running`, если задача уже идёт;
> - mover ждёт архивацию только до конца текущего торрента: cache policy ставит запрос (`mover-wanted`), задача архивации докопировывает текущий payload и останавливается, mover запускается на следующем tick, остальные торренты архивируются после него;
> - cross-seed (несколько торрентов с одним и тем же payload path): данные копируются в архив один раз, остальные торренты используют готовую копию; исходник удаляется, когда заархивированы все. Раньше при одинаковой category это зависало навсегда, при разных — давало две копии;
> - ожидание (общий payload ещё нужен другому торренту, торрент с пересекающимся payload ещё качается, не хватает места в архиве) — не ошибка: одна запись в лог, без уведомления `Torrent archive failed`, повторная проверка через час или сразу, когда в том же проходе освободился общий исходник;
> - перед копированием проверяется свободное место в archive share (размер payload + 1 GiB); при нехватке — ожидание и уведомление `Torrent archive is short of space`, недокопированный staging не создаётся;
> - торренты, поставленные на паузу аварийным действием, запоминаются (`state/torrent-emergency-paused`) и автоматически снимаются с паузы, когда заполнение пула опустится на 5 пунктов ниже `TORRENT_EMERGENCY_PERCENT`; торренты, которые пользователь поставил на паузу сам, не трогаются. Если выключить плагин, torrent policy или аварийную паузу (`TORRENT_EMERGENCY_ACTION`), эти торренты снимаются с паузы сразу на следующем tick;
> - после архивации торрент удаляется из клиента (`TORRENT_REMOVE_AFTER_ARCHIVE="yes"`, по умолчанию; данные через клиент никогда не удаляются — payload к этому моменту уже в архиве и удалён с пула). Торренты, заархивированные раньше и оставшиеся в клиенте на паузе, удаляются из клиента при первом проходе;
> - qBittorrent: многофайловый торрент без корневой папки (его `content_path` равен папке сохранения) не архивируется (предупреждение в логе) — раньше плагин мог скопировать и удалить всю папку сохранения вместе с чужими файлами.;
> - если имя в архиве уже занято (другой торрент, прошлый lifecycle), новый payload получает имя с меткой времени, а не ошибку;
> - `done` marker торрента, которого больше нет в клиенте, удаляется — каталог `state/torrent-archived/` на флешке не растёт;
> - проверка не запускает php на каждое поле каждого торрента: список клиента разбирается одним проходом (300 торрентов — меньше секунды вместо ~45 с), пауза/снятие паузы/удаление нескольких торрентов — одним запросом.

> **Bugfix 2026.10.06.1:** Btrfs backup root, лежащий прямо в корне array data disk (`/mnt/diskN/ИМЯ`, например `/mnt/disk6/btrfs-backup`), — это корень Unraid user share: emhttpd при сохранении настроек share выставляет ему `nobody:users 0777`. Раньше после этого backup отказывал с `Btrfs backup target is not initialized or safe`. Теперь владелец и права такого корня принадлежат Unraid: плагин их не проверяет и не меняет, а строго проверяет то, что хранит внутри (marker `0:0:600`, `.storage-policy` `0:0:700`, каталоги истории источников `ROOT/NAME` — владелец root, без записи для group/others). Более глубокие корни (`/mnt/diskN/SHARE/...`) проверяются как раньше. Отдельно: `update_cron` подключает `storage.policy.cron`, только если файл плагина называется ровно `storage.policy.plg`; при другом имени (например `storage.policy-<версия>.plg`) tick не попадал в cron и плановые backups не запускались. `Diagnostics` и запуск массива теперь сообщают об этом. Кроме того, в whole-filesystem режиме предыдущий source parent bundle (`inventory.tsv`, пустой `members/` и каталог даты в `.snapshots/storage.policy/`) удаляется сразу после commit новой generation, а не при следующем запуске.

> **Release 2026.09.17.1:** whole-filesystem Btrfs validation теперь различает настоящий mounted subvolume и прозрачный canonical same-filesystem mount обычного каталога (например, Unraid Docker `/system/docker/btrfs` с `subvolid=5`): такой mount не становится backup member сам по себе, а реальные subvolumes ниже него по-прежнему входят в inventory и проходят строгую UUID/Subvolume-ID validation. WebGUI manual actions сохраняют request-id в `sessionStorage` перед native `/update.php` submit и после штатного reload родительской страницы автоматически возобновляют polling `web-action-status.php`, поэтому итог `Success / Error / Queued` больше не исчезает сразу после `Execution…`.

> **Bugfix 2026.09.15.1:** исправлено чтение реального cached Unraid `disks.ini`, где имена секций могут быть записаны как `["disk6"]` / `["NVM"]`. PHP сохраняет кавычки в ключе секции, поэтому прежний lookup по `$d["disk6"]` ошибочно отвергал валидный `BTRFS_BACKUP_ROOT=/mnt/disk6/...`; тот же дефект затрагивал lookup заполнения cache pool. Теперь оба lookup выполняются по каноническому полю `name=` внутри записи и работают с quoted/unquoted section names.

> **Bugfix 2026.09.14.4:** исправлена видимость backend-dependent полей в Settings. `Backup destination` (`BTRFS_BACKUP_ROOT`) теперь действительно показывается при выборе `Btrfs send/receive`; тем же исправлением восстановлены Deluge-specific и restic-specific поля/действия. Механизм переключён на HTML `hidden` с защищённым CSS-правилом, поэтому выбранное поле больше не остаётся скрытым из-за постоянного `display:none`.

> **Bugfix 2026.09.14.3:** post-review hardening whole-filesystem Btrfs backup. Исправлены orphan parent chains при удалении/переименовании source, атомарная публикация whole transaction, recovery частично созданного staging и `*.tmp.<pid>`, restartable retention deletion с durable deletion-plan, защита незавершённого retention при смене `BTRFS_BACKUP_ROOT`, запрет дублирующего `whole + child` source, привязка `manifest.filesystem_uuid` к root identity и ошибки Bash dynamic scoping. Fake-Btrfs tests теперь моделируют нерекурсивные nested subvolume snapshots.

> **Граница гарантии recovery:** state machine и regression-тесты проверяют восстановление после process crash/kill и после обнаруживаемых промежуточных on-disk состояний. Плагин не выполняет полный fsync-протокол для каждой state-записи/rename, поэтому не заявляет строгую hard-power-loss durability последней записи при внезапном отключении питания. После такого события сначала запустите diagnostics/ручной backup и не удаляйте неизвестное state/staging содержимое вручную.

> **Storage Policy 2026.09.14.2:** Btrfs backend получил whole-filesystem backup. Запись `name|/mnt/pool` теперь означает единый логический backup всего Btrfs filesystem: top-level/root + все nested Btrfs subvolumes, включая динамические Docker layers. Generation публикуется атомарно только после проверки всех members и `manifest.json`; incremental parent хранится отдельно для каждого member. Whole-filesystem sources требуют `btrfs-send` и намеренно отклоняются с `restic`. В WebGUI добавлено явное поле **Backup destination** (`BTRFS_BACKUP_ROOT`).

> **Bugfix 2026.09.14.1:** исправлен Apply для Cache/Torrent policy: предыдущий fresh-install default одновременно включал Btrfs backup и оставлял `BTRFS_BACKUP_ROOT` пустым, из-за чего validator отклонял весь Apply и выбранные `Disabled` визуально возвращались в `Enabled` после reload. Fresh install теперь получает `BACKUP_ENABLED="no"`; upgrade точечно переводит в `no` только невозможное legacy-состояние `backup=yes + btrfs-send + empty BTRFS_BACKUP_ROOT`, не затрагивая реально настроенные backups.

> **Bugfix 2026.09.11.2:** исправлена пустая Settings page на Unraid 7.3.2: `.page` больше не использует `__DIR__` внутри eval-контекста DefaultPageLayout, а разрешает plugin paths через штатный `$docroot`. Карточка Plugins теперь использует короткий `README.md`: обычное жирное имя **Storage Policy** и три предложения описания; полная документация остаётся в `docs/Documentation-RU.md`.

> **Изменение относительно ранних версий:** свежая установка по умолчанию использует `BACKUP_BACKEND="btrfs-send"`. Существующая конфигурация, созданная до появления backend selection, при обновлении автоматически фиксируется на `restic`, поэтому upgrade не меняет формат уже настроенных резервных копий молча.

> **Bugfix review 2026.09.04.5:** qBittorrent completion теперь определяется по точному `amount_left == 0` при наличии поля; incomplete overlapping/cross-seed payload блокирует копирование ещё до `rsync`; directory payload с nested/bind mount отклоняется рекурсивно; orphan torrent transaction восстанавливается даже после удаления torrent из клиента; re-add с тем же final path получает collision-safe имя без перезаписи старого архива. Failed torrent archive больше не создаёт ложный ARRAY event, delayed WebGUI ACK не выглядит как ложный failure, а смена `BTRFS_BACKUP_ROOT` или live source path безопасно сбрасывает старую incremental chain на full send без накопления source snapshots.

> **Dashboard 2026.09.10.1:** добавлен нативный responsive Dashboard tile для Unraid 7.2.1+: live status раз в 5 секунд и безопасные ручные `Maintenance`, `Backup now`, `Archive now` через существующий WebGUI action/job-runner path.

> **WebGUI 2026.09.10.2:** страница Settings получила минималистичный нативный интерфейс варианта A: единый header с собственной Storage Policy icon, спокойные tabs, responsive status/settings cards и более ясную группировку ручных действий. Backend, набор из 40 persistent settings и механизм сохранения/валидации не изменены.

> **Bugfix 2026.09.11.1:** исправлены четыре UI/status-регрессии: Settings page теперь явно отключает Markdown renderer Unraid (`Markdown="false"`) и использует native `Tag`; Plugins list больше не получает H1 из README и использует packaged PNG icon; Dashboard не показывает scheduler sentinel как реальный `Last backup age`; `ARRAY state (cached)` отображается только для реально инициализированной cache policy, иначе `not configured`.

---
## 1. Что делает Storage Policy

Storage Policy координирует три независимые задачи хранения данных так, чтобы максимально использовать SSD/NVMe для быстрых операций и по возможности не раскручивать HDD ARRAY без необходимости:

1. **Write cache → ARRAY**
   Контролирует заполнение выбранного SSD-пула. Когда использование достигает заданного порога, запускает **штатный Unraid mover**. Сам плагин файлы cache-share не переносит.

2. **Torrent staging → ARRAY archive**
   Оставляет скачанные данные на отдельном торрент-HDD, пока торрент сидируется. Когда достигнут целевой ratio **ИЛИ** истёк максимальный срок сидирования, плагин ставит торрент на паузу, транзакционно копирует payload в ARRAY-архив и только после подтверждённой финализации удаляет исходный staging payload. Затем запись торрента удаляется из qBittorrent/Deluge (настройка `TORRENT_REMOVE_AFTER_ARCHIVE`, по умолчанию yes) — только запись, без данных.

3. **Btrfs resident pools → резервные копии на ARRAY**
   Для whole-filesystem source создаёт согласованный read-only snapshot bundle (`root` + все nested Btrfs subvolumes), а для explicit source — один read-only snapshot. После post-hook immutable snapshots передаются выбранному backend:
   - `btrfs-send` — прямой `btrfs send/receive` на один Btrfs array data disk, с atomic whole generations и per-member incremental chains;
   - `restic` — backup explicit subvolume snapshots в зашифрованный repository на ARRAY-only user share.

### 1.1. Что плагин намеренно не делает

- не заменяет Unraid mover и не реализует собственный перенос cache-share;
- не решает, какие shares обрабатывает mover — это определяется Primary/Secondary Storage и mover direction самих shares;
- не удаляет данные через qBittorrent/Deluge: запись торрента удаляется только с `deleteFiles=false` / `remove_data=false`, remove-data API не вызывается;
- не делает backup write-cache SSD по умолчанию;
- не выполняет автоматический restore;
- не использует `/mnt/user0`;
- не шифрует Btrfs send/receive generations на уровне Storage Policy: они обычные читаемые Btrfs subvolumes; шифрование при необходимости должно обеспечиваться нижележащим storage layer;
- не делает SMART/hdparm/`df`/`statfs` опросы для принятия решений по spin-up — состояние пулов и ARRAY берётся из кешированного состояния Unraid. Единственный `df` на ARRAY — проверка свободного места в archive share непосредственно перед копированием торрента, когда запись на ARRAY всё равно начинается.

---

## 2. Рекомендуемая архитектура хранения

Типовая схема, для которой плагин был разработан:

| Уровень | Роль | Типичная ФС | Что делает Storage Policy |
|---|---|---|---|
| `SSD` | быстрый write cache | Btrfs | при заполнении запускает native mover |
| `TORRENTSHDD` | download + seeding staging | любая поддерживаемая Unraid ФС | архивирует готовые торренты |
| `NVM` | Docker/VM resident data | Btrfs | создаёт RO snapshots и резервирует выбранным backend |
| `INTELSSD` | системные/служебные данные | Btrfs | создаёт RO snapshots и резервирует выбранным backend |
| `ARRAY` | постоянные данные | HDD array | принимает mover, torrent archive и backup target |

### 2.1. Вариант по умолчанию: Btrfs send/receive

```text
Fast-write shares
        |
        v
      [SSD] --(usage >= threshold)--> native Unraid mover --> [ARRAY]

Torrent client
        |
        v
 [TORRENTSHDD]
        |
        | ratio >= target OR seeding age >= limit
        v
 pause -> transactional rsync -> [ARRAY-only TORRENTS share]

[NVM whole Btrfs filesystem] -----                              +-> RO snapshot bundle -> btrfs send/receive -> /mnt/diskN/BACKUPS/storage-policy
[INTELSSD whole Btrfs filesystem]-/
```

Btrfs receive target **не является user share path**. Он должен быть прямым каталогом на конкретном Btrfs array data disk, например `/mnt/disk5/BACKUPS/storage-policy`.

Допустим и корень вида `/mnt/diskN/ИМЯ` (например `/mnt/disk6/btrfs-backup`). Такой каталог Unraid считает корнем user share `ИМЯ` и сам управляет его владельцем и правами (`nobody:users 0777` после сохранения настроек share). Плагин их не меняет и принимает любые; строгие требования действуют для содержимого: marker `0:0:600`, `.storage-policy` и его подкаталоги `0:0:700`, каталоги истории `ИМЯ/<source>` — владелец root, без записи для group/others. Подмена любого из них пользователем share приводит к отказу backup, а не к записи в чужой каталог. Для корня глубже (`/mnt/diskN/SHARE/...`) плагин при инициализации выставляет `root:root 0700` и требует, чтобы он оставался root-owned и не был доступен на запись group/others.

### 2.2. Альтернативный вариант: restic

> **В 2026.10.06.1 backend restic отключён.** Его нельзя выбрать в Settings, `Install/update restic` скрыт, а backup/diagnostics с `BACKUP_BACKEND="restic"` завершаются ошибкой `the restic backend is disabled in this version`. Описание ниже сохранено для будущих версий.

```text
[NVM Btrfs subvolumes] -----                              +-> temporary RO snapshots -> restic -> /mnt/user/BACKUPS/restic
[INTELSSD Btrfs subvolumes]-/
```

Restic repository, наоборот, рекомендуется размещать на **ARRAY-only user share**, потому что restic не требует Btrfs ioctls на destination и работает через обычные файлы.

---

## 3. Требования

### 3.1. Общие обязательные требования

- **Unraid 7.2.1 или новее.** В PLG указан `min="7.2.1"`.
- Для cache policy: штатный **Mover Scheduler должен быть Disabled**.
- Для torrent policy:
  - qBittorrent или Deluge с доступным Web API/WebUI;
  - download root на Unraid должен быть прямым путём под выбранным pool, например `/mnt/TORRENTSHDD/downloads`;
  - archive root должен быть на **ARRAY-only user share**;
  - конкретный torrent payload не должен находиться на отдельном nested/bind mount относительно `TORRENT_HOST_ROOT`; final/staging archive path также не должен переходить на nested mount внутри archive share.
- Для backup policy поддерживаются два source-mode: `name|/mnt/pool` — whole-filesystem Btrfs source, и `name|/mnt/pool/subvolume` — explicit single-subvolume source. Whole-filesystem mode автоматически включает top-level/root и все nested Btrfs subvolumes. Канонически смонтированные subvolume того же Btrfs filesystem разрешены: mount должен иметь тот же filesystem UUID, `FSTYPE=btrfs`, корректный `FSROOT`, а `TARGET` должен совпадать с `<source-root> + FSROOT`. Чужие nested filesystem, Btrfs mount другого filesystem UUID и неканонические alias/bind mounts отклоняются fail-closed. Explicit single-subvolume source по-прежнему не должен содержать nested Btrfs subvolumes или nested/bind mounts, иначе snapshot был бы неполным.
- Плагину необходимы стандартные утилиты Unraid: Bash, PHP, curl, rsync, flock, sync и `btrfs`; для установки restic дополнительно используются `sha256sum` и `bzip2`.

### 3.2. Дополнительные требования для `btrfs-send`

- выбранный ARRAY data disk должен быть отформатирован как Btrfs;
- `/mnt/diskN` должен быть его реальной mount point и быть смонтирован от top-level Btrfs subvolume (`FSROOT=/`);
- `BTRFS_BACKUP_ROOT` должен быть строгим дочерним каталогом `/mnt/diskN/...`;
- путь не должен пересекать nested mountpoint и не должен содержать symlink-компоненты;
- target должен быть предварительно инициализирован Storage Policy;
- source snapshot namespace должен иметь безопасные root-owned права.

### 3.3. Дополнительные требования для `restic`

- `RESTIC_REPOSITORY` должен находиться на явно ARRAY-only user share;
- должен существовать executable `RESTIC_BIN`;
- должен быть настроен **ровно один** способ credentials: inline `RESTIC_PASSWORD` либо читаемый `RESTIC_PASSWORD_FILE`.

### 3.4. Важное условие для Mover Tuning

Если установлен сторонний **Mover Tuning**, его независимые scheduled/threshold запуски следует отключить. Storage Policy рассчитан на то, что решение о пороговом запуске native mover принимает только он.

### 3.5. Почему требуется Mover schedule = Disabled

Начиная с Unraid 7.2.1 в WebGUI есть штатный вариант `Disabled` для mover schedule. Storage Policy проверяет это состояние и **откажется самостоятельно запускать mover**, если штатное расписание включено. Это предотвращает два независимых механизма, которые могли бы раскручивать ARRAY в разное время.

Состояние определяется по действующему crontab `/etc/cron.d/root`: расписание считается включённым, если там есть незакомментированная строка запуска `mover` (или `age_mover` от Mover Tuning). Если crontab недоступен, используется `shareMoverSchedule` из `/boot/config/share.cfg`; пустое значение — `Disabled`, отсутствие ключа — расписание Unraid по умолчанию (включено).

---

## 4. Подготовка shares и pools до установки

### 4.1. Обычные быстрые shares

Для shares, которые должны сначала писать на SSD, а затем уезжать на ARRAY:

```text
Primary Storage:   SSD
Secondary Storage: Array
Mover action:      SSD -> Array
```

Рекомендуется также задать `Minimum Free Space` на SSD как аварийный запас. Например, при SSD 1 ТБ можно оставить 100 ГБ. Storage Policy использует процентный порог как нормальный механизм, а Minimum Free Space остаётся страховкой самого Unraid.

### 4.2. Torrent archive share

Создайте share, например `TORRENTS`, как **ARRAY-only**, без SSD/cache secondary storage.

Рекомендуемый путь:

```text
/mnt/user/TORRENTS
```

Именно его указывайте как `ARRAY archive root`.

### 4.3. Backup target для Btrfs send/receive

Для fresh install backend по умолчанию — `btrfs-send`. Выберите один **Btrfs-formatted array data disk**, например `disk5`, и выделите отдельный каталог:

```text
/mnt/disk5/BACKUPS/storage-policy
```

Не указывайте для этого backend:

```text
/mnt/user/BACKUPS
/mnt/user0/...
/mnt/NVM/...
/mnt/disk5
/dev/sdX
```

Каталог может отсутствовать — `Prepare folder` создаст его. Если каталог уже существует, он должен быть пустым либо уже иметь валидный marker Storage Policy. Непустой чужой каталог плагин не «усыновляет».

> Путь `/mnt/diskN/...` выбран намеренно: он сохраняет обычный путь записи через конкретный Unraid array data disk/parity, но даёт `btrfs receive` доступ к Btrfs ioctl, который невозможно надёжно использовать через `/mnt/user`.

### 4.4. Backup share для restic

Если выбран `BACKUP_BACKEND=restic`, создайте `BACKUPS` как **ARRAY-only user share**.

Рекомендуемый repository:

```text
/mnt/user/BACKUPS/restic
```

### 4.5. Resident Btrfs shares

Например:

```text
appdata  -> NVM only
domains  -> NVM only
system   -> NVM only
configs  -> INTELSSD only
```

Эти данные не должны участвовать в mover tiering, если их роль — постоянно жить на SSD/NVMe и только резервироваться на ARRAY.

---

## 5. Установка плагина

В release-пакете используются:

```text
storage.policy.plg
storage.policy-2026.12.12.4-x86_64-1.txz
```

PLG содержит package payload, проверяет его SHA256 и устанавливает через `upgradepkg`.

### 5.1. Локальная установка через Terminal

Скопируйте:

```text
storage.policy.plg
```

на boot flash, например:

```text
/boot/config/plugins/storage.policy.plg
```

Затем выполните:

```bash
/usr/local/sbin/plugin install /boot/config/plugins/storage.policy.plg
```

Имя файла должно быть ровно `storage.policy.plg`. Unraid `update_cron` ищет cron-файлы плагина в `/boot/config/plugins/<имя .plg без расширения>/`; при имени вроде `storage.policy-2026.09.17.1.plg` он не находит `storage.policy/storage.policy.cron`, controller tick не попадает в `/etc/cron.d/root`, и плановые backup/cache/torrent проверки не выполняются. `Diagnostics` показывает это как `FAIL plugin file is not .../storage.policy.plg`, а при старте массива в syslog пишется предупреждение. Исправление: переименовать файл в `/boot/config/plugins/storage.policy.plg` и установить его заново.

После установки откройте:

```text
Settings -> User Utilities -> Storage Policy
```

### 5.2. Что происходит при установке

Installer:

- создаёт `/boot/config/plugins/storage.policy/`;
- создаёт persistent state directory;
- создаёт runtime/lock directories;
- при первой установке копирует `default.cfg` в persistent config;
- выставляет права `0600` на persistent config;
- создаёт cron-файл с tick раз в минуту;
- вызывает `update_cron`;
- при обновлении сохраняет существующие настройки и state;
- ждёт освобождения controller/manual-job locks и отказывается обновляться во время активной maintenance operation.

### 5.3. Состояние сразу после первой установки

По умолчанию:

```text
ENABLED=no
```

Поэтому cron уже установлен, но автоматический controller ничего не делает.

Начальные policy defaults:

```text
CACHE_ENABLED=yes
TORRENT_ENABLED=yes
BACKUP_ENABLED=no
```

Cache и Torrent остаются готовыми к настройке, но глобальный выключатель блокирует scheduled tick. Backup теперь отдельно выключен до явной настройки receive/repository target, поэтому fresh config самосогласован и любой Apply не блокируется пустым Btrfs target.

> **Важно:** глобальное `General → Automation = Off` блокирует автоматический cron, но **не запрещает ручные кнопки**. Например `Back up now` или `Archive ready torrents` остаются явными административными действиями.

### 5.4. Что происходит с backup backend при обновлении

- новая установка получает default `BACKUP_BACKEND="btrfs-send"`;
- если persistent config уже существовал до появления `BACKUP_BACKEND`, installer добавляет `BACKUP_BACKEND="restic"`;
- существующий restic repository поэтому не превращается автоматически в Btrfs send target;
- переход между backend выполняйте только осознанно после настройки и проверки нового target.

---

## 6. Безопасный ввод в эксплуатацию

Рекомендуемый порядок:

1. Установить плагин и оставить `General → Automation = Off`.
2. Подготовить shares/pools и выбрать source-mode: whole `/mnt/pool` либо explicit `/mnt/pool/subvolume`.
3. Отключить штатное расписание mover: `Settings -> Scheduler -> Mover Settings -> Mover schedule -> Disabled`.
4. Настроить Cache.
5. Настроить Torrent, но сначала использовать только `Test torrent client`.
6. В Backup выбрать backend и заполнить `BACKUP_SOURCES`.
7. Если выбран **Btrfs send/receive**:
   - указать прямой `/mnt/diskN/...` в **Backup destination** (`BTRFS_BACKUP_ROOT`);
   - нажать `Prepare folder`;
   - нажать `Check backup sources`;
   - нажать `Check folder`.
8. Если выбран **restic**:
   - нажать `Install/update restic`;
   - настроить repository и password/password file;
   - нажать `Prepare folder` (для restic это выполняет `restic init`);
   - нажать `Check backup sources`;
   - нажать `Check folder`.
9. Нажать `Run diagnostics`.
10. Выполнить один ручной `Back up now`.
11. Проверить результат выбранного backend:
    - Btrfs: появились generations под `/mnt/diskN/.../<source>/<timestamp>/`;
    - restic: появился snapshot `--tag storage-policy`.
12. Для Btrfs backend рекомендуется выполнить **второй** `Back up now` после небольшого изменения source и убедиться, что incremental parent chain работает.
13. Для torrent archive провести отдельный тест на небольшом тестовом торренте.
14. Только после этого включить `General → Automation = On`.

> **Первый автоматический backup считается сразу due.** Если persistent timestamp последнего backup отсутствует, возраст считается достаточно большим для forced backup. Поэтому не включайте global automation до инициализации и проверки выбранного backup target.

---

## 7. WebGUI

Страница **Settings → Storage Policy** построена на цветах активной темы Unraid (black, white, azure, gray) и работает на узких экранах. Все действия, меняющие состояние, отправляются **нативной отправкой формы в `/update.php`** с CSRF-полем и UUIDv4 request-id в `#arg[2]`; результат читается отдельным `GET` polling через read-only `web-action-status.php`. После перезагрузки страницы, которую делает штатный `update.htm`, результат последнего действия восстанавливается из `sessionStorage`.

Вкладки:

- **Overview** — сводка и ручные действия;
- **Write cache** — cache policy;
- **Torrents** — torrent policy;
- **Backup** — backup policy;
- **Restore** — список хранящихся бэкапов, восстановление и удаление (раздел 7.5);
- **General** — глобальный выключатель автоматики, интервал проверок, cooldown уведомлений;
- **Log** — логи.

Панель **Apply** видна только на вкладках с настройками. Она показывает «Unsaved changes», пока есть несохранённые изменения, а кнопка **Discard changes** возвращает сохранённые значения. При уходе со страницы с несохранёнными изменениями браузер предупреждает. Ошибка проверки на сервере открывает нужную вкладку, подсвечивает поле, а текст ошибки называет поле так, как оно подписано на странице (например «Torrents → Web UI address»).

### 7.1. Overview

- **Предупреждения** вверху: автоматика выключена, источник backup падает (с причиной и временем последнего успеха), backup просрочен дольше `MAX_BACKUP_AGE_HOURS`, выбранный пул не найден, штатное расписание mover включено при включённой cache policy, торрент-пул почти заполнен, ручная задача прервалась. Кнопка **Open** ведёт на нужную вкладку.
- **Write cache**: заполнение пула (полоса с отметкой порога запуска mover), состояние mover и штатного расписания.
- **Torrents**: заполнение торрент-пула (с отметкой аварийного порога), клиент, число торрентов, готовых к архиву.
- **Backup**: сколько прошло с последнего прогона, где все источники прошли успешно; по каждому источнику — время последнего успеха и причина последней ошибки; диск назначения (раскручен ли) и когда backup пойдёт без ожидания диска.
- Строка состояния: кешированное состояние массива, что выполняется сейчас, последняя ручная задача, интервал проверок.
- **Actions**: `Back up now`, `Archive ready torrents`, `Run all policies`, `Run diagnostics`, `Check backup sources`, `Test torrent client`.

Заполнение пулов и состояние дисков берутся из кешированного `disks.ini` Unraid, поэтому открытие страницы не раскручивает диски.

### 7.2. Ручные действия

| Кнопка | Где | Назначение |
|---|---|---|
| `Back up now` | Overview | backup независимо от возраста; при выключенной backup policy отвечает ошибкой |
| `Archive ready torrents` | Overview | архивирует готовые торренты, торренты в паузе после ошибки пробует сразу |
| `Run all policies` | Overview | последовательно cache policy, архив торрентов и backup; шаг, который уже выполняет плановая задача, пропускается |
| `Run diagnostics` | Overview | проверки конфигурации без раскрутки спящих дисков (раздел 20) |
| `Check backup sources` | Overview | проверяет список источников, пути и реальные Btrfs subvolumes |
| `Test torrent client` / `Test connection` | Overview, Torrents | вход в qBittorrent/Deluge с сохранёнными настройками |
| `Prepare folder` | Backup | создаёт/нормализует marker и служебные каталоги в папке назначения (бывш. `Initialize backup target`) |
| `Check folder` | Backup | проверяет папку назначения (бывш. `Test backup target`) |
| `Clean up now` | Backup | немедленно применяет retention (бывш. `Prune now`) |

Кнопки на вкладках настроек используют **сохранённые** настройки: сначала Apply, потом проверка. Долгие задачи сериализуются общим lock: повторный запуск во время активной задачи того же вида сразу отвечает `... is already running`.

### 7.3. Log

Переключатель над логом:

- **Live** — последние 300 строк `/var/tmp/storage.policy/storage-policy.log` (в памяти, очищается при перезагрузке);
- **Last backup** — вывод последнего прогона backup, хранится на флешке в `/boot/config/plugins/storage.policy/logs/last-backup.log`;
- **Last failed backup** — вывод последнего неудачного прогона, `logs/last-failed-backup.log`; причина ошибки переживает перезагрузку.

### 7.4. Выбор источников и пулов

Источники backup выбираются галочками: для каждого Btrfs-пула сервера показана карточка с занятым местом. Отмеченный пул копируется целиком со всеми subvolume. Отдельный subvolume (`/mnt/nvm/appdata`) можно добавить через «Back up a single subvolume instead». Источники, которых уже нет на сервере, остаются в списке с пометкой `pool not found`, чтобы их можно было снять. `Cache pool` и `Torrent pool` выбираются из списка пулов сервера. Имена пулов сравниваются без учёта регистра: Unraid называет пулы строчными, и записанное раньше `SSD` означает пул `ssd`.

### 7.5. Restore: восстановление и удаление бэкапов

Вкладка показывает хранящиеся бэкапы по каждому источнику: дата и время, состав (весь пул и сколько в нём subvolume), отметки `latest` и `base for next backup`. Список берётся из `state/backups.json`, который обновляется после каждого backup, очистки и удаления, поэтому открытие вкладки диск не будит; кнопка **Refresh list** перечитывает диск (и раскручивает его, о чём предупреждает).

**Restore…** открывает панель восстановления:

- **Restore to** — любой смонтированный пул или диск массива (с типом ФС и свободным местом): исходный пул, другой пул или новый диск;
- **New folder** — новая папка внутри него (по умолчанию `restore/<source>-<дата>`); она не должна существовать, существующие данные никогда не перезаписываются;
- **What to restore** — всё или одна папка/файл из бэкапа.

Восстановление идёт в фоне (`controller restore`, под `backup.lock`, поэтому параллельно с backup не выполняется). На Btrfs-цели раскладка пула восстанавливается с writable subvolume: на том же диске — снимками, на другом Btrfs — `btrfs send/receive` и снимок. На любой другой ФС файлы копируются `rsync -aHAX --numeric-ids` (владельцы, права, ACL, xattr; subvolume становятся обычными папками). Одна папка или файл всегда копируется и оказывается в новой папке под своим именем. Работа идёт в `<папка>.storage-policy-partial`, которая переименовывается только после полного восстановления; при ошибке частичная копия остаётся там для проверки. Итог — в логе, в `logs/last-restore.log` и уведомлением Unraid.

**Delete** удаляет один бэкап (нажать дважды). Бэкап, на котором строится следующий инкрементальный (`base for next backup`), удалить нельзя: он освобождается после следующего успешного backup. Whole-pool бэкап удаляется по проверенному плану, как при очистке (раздел 14.1).

CLI:

```bash
/usr/local/emhttp/plugins/storage.policy/scripts/controller list-backups
/usr/local/emhttp/plugins/storage.policy/scripts/controller delete-generation nvm 20261108-133001
/usr/local/emhttp/plugins/storage.policy/scripts/controller restore nvm 20261212-065748 /mnt/disk2/restore/nvm [appdata/plex]
```

### 7.6. Dashboard tile

Tile **Storage Policy** на Dashboard (по умолчанию в `column2`, перемещается штатно) показывает:

- **Write cache** и **Torrents**: занятое место пула (объём и процент) с полосой и отметкой порога, состояние политики и **последнее выполненное действие с датой и временем** (запуск mover с заполнением до и после; архивация торрентов с их числом, аварийная пауза и возобновление загрузок). Действия записываются в `state/last-action-cache` и `state/last-action-torrent`;
- **Backup**: каждый выбранный источник с цветом состояния и **датой и временем последнего успешного бэкапа**, причину ошибки у падающего источника, **занятое место на диске назначения** (используется/всего/свободно);
- главное предупреждение и кнопки `Back up now`, `Archive torrents`, `Run all`, `Restore…` (открывает вкладку Restore).

Занятое место показывается для всего диска назначения: точный объём одной папки с бэкапами Btrfs без квот посчитать быстро нельзя (`btrfs filesystem du` по миллионам файлов идёт десятки минут), а диск для бэкапов обычно отдан только под них. Статус обновляется раз в 5 секунд, пока вкладка видима, через read-only `dashboard-status.php`; endpoint читает только кешированное состояние Unraid и файлы плагина. Кнопки `Back up now`, `Archive torrents`, `Run all` идут через тот же `web-action.php` и `job-runner`, что и кнопки страницы. Шестерёнка открывает настройки.

---

## 8. Cache policy / native mover

### 8.1. Принцип

Storage Policy **не переносит файлы сам**. Он:

1. работает только при запущенном массиве;
2. читает cached usage выбранного trigger pool (округление вниз);
3. сравнивает с threshold;
4. проверяет, не идёт ли mover;
5. проверяет `Mover schedule = Disabled`;
6. проверяет, не идёт ли backup (если идёт — откладывает запуск);
7. проверяет, не «застрял» ли пул после предыдущего mover (см. 8.6);
8. запускает штатный mover отдельным фоновым процессом;
9. далее реальные направления движения определяет сам Unraid по настройкам shares.

Запуск, вывод mover, длительность, результат и новое заполнение пишутся в `storage-policy.log`; ключевые события — в syslog Unraid (`storage.policy`). Если mover завершился с ошибкой — уведомление `Mover failed`, повтор не раньше `CACHE_CHECK_INTERVAL_MINUTES`.

### 8.2. Настройки Cache

| Параметр | Default | Допустимо | Описание |
|---|---:|---|---|
| `CACHE_ENABLED` | `yes` | yes/no | включает cache policy |
| `CACHE_POOL` | `SSD` | имя pool | только pool-триггер |
| `CACHE_THRESHOLD_PERCENT` | `50` | 1..99 | запуск mover при достижении |
| `CACHE_CHECK_INTERVAL_MINUTES` | `60` | 1..1440 | минимальный интервал проверки |

### 8.3. Важная особенность: mover глобальный

Если trigger pool = `SSD`, это **не означает**, что mover обработает только SSD.

Storage Policy вызывает native mover, а native mover может обработать все shares, которые в этот момент имеют mover-eligible Primary/Secondary configuration.

Поэтому перед включением cache policy проверьте настройки **всех** shares.

### 8.4. Поведение при активном mover

Mover считается активным с момента, когда cache policy его запустила (lock `/var/run/storage.policy/mover-job.lock`), и пока жив процесс из `/var/run/mover.pid`. Пока mover активен:

- controller откладывает ARRAY-facing Storage Policy jobs (archive, backup) и пишет об этом в лог один раз;
- аварийная проверка торрент-пула (`TORRENT_EMERGENCY_PERCENT`, пауза незавершённых) продолжает выполняться — она не обращается к ARRAY;
- ставит runtime marker `mover-seen`;
- после завершения mover следующий tick рассматривает это как ARRAY event;
- backup может быть присоединён к этому событию, если прошёл `MIN_BACKUP_INTERVAL_HOURS`.

И наоборот: пока идёт backup, cache policy mover не запускает (одна запись `mover deferred while a backup is running`), проверка повторяется на каждом tick.

### 8.5. Что происходит ниже threshold

Ничего. Плагин только обновляет cached percentage/runtime state.

### 8.6. Mover не может разгрузить пул

Если после mover заполнение пула осталось выше порога и в пределах ±5 пунктов от значения перед его запуском, оставшиеся файлы mover перенести не может: данные shares, которые mover не трогает (Primary storage = pool без Secondary), открытые файлы, нехватка места на ARRAY. Тогда плагин:

- пишет предупреждение в syslog и отправляет уведомление `Cache pool stays above threshold`;
- не перезапускает mover каждые `CACHE_CHECK_INTERVAL_MINUTES` (каждый запуск может раскручивать ARRAY);
- повторяет попытку, когда заполнение вырастет на 5 пунктов, через 24 часа или после падения ниже порога (тогда состояние сбрасывается).

`Run all policies` запускает mover всегда. Состояние хранится в `/var/tmp/storage.policy/cache-stuck` и `cache-mover-last`.

### 8.7. Остановленный массив

При остановленном массиве пулы и диски ARRAY отмонтированы. Controller tick ничего не делает (переход в это состояние и обратно пишется в лог один раз), ручные `Run all policies`, `Archive now`, `Backup now`, `Clean up now`, `Init/Check target` отвечают `the array is not started`. `Diagnostics` показывает `WARN array is not started`.

Остановка массива начинается с события Unraid `stopping`; emhttpd ждёт завершения обработчиков. Обработчик плагина (`event/stopping` → `controller array-stopping`):

1. создаёт `/var/tmp/storage.policy/array-stopping` — с этого момента tick ничего не запускает, ручные задачи отвечают `the array is stopping`;
2. посылает SIGTERM всем процессам, которые держат `torrent-job.lock` или `backup.lock` (rsync, btrfs send/receive и сами policy-скрипты; controller задачи переживает сигнал, чтобы записать итог);
3. ждёт освобождения locks до 90 с; если задача не успела завершиться, пишет это в лог, а остановка массива ждёт её, как раньше.

Прерванная архивация продолжается по своему marker после следующего запуска массива; прерванный backup выполняет свою обычную очистку (post-hook, удаление snapshots текущего прогона) и запускается снова, когда наступит срок. Уведомления об ошибке нет. Флаг снимается событием `started`, при остановленном массиве или через час, если остановка так и не завершилась. Native mover плагин не трогает.

---

## 9. Torrent policy

### 9.1. Модель

Torrent staging живёт на отдельном pool/HDD:

```text
/mnt/TORRENTSHDD/downloads
```

Torrent client внутри контейнера может видеть тот же каталог как:

```text
/downloads
```

Storage Policy выполняет mapping:

```text
/downloads/...  ->  /mnt/TORRENTSHDD/downloads/...
```

Archive живёт отдельно:

```text
/mnt/user/TORRENTS
```

### 9.2. Когда торрент готов к архиву

Торрент должен быть завершён, после чего применяется условие:

```text
ratio >= TORRENT_REQUIRED_RATIO
OR
now - completed_at >= TORRENT_MAX_SEEDING_DAYS
```

То есть ratio и age связаны **ИЛИ**, не И.

Default:

```text
ratio >= 1.0
ИЛИ
сидирование >= 7 дней
```

Если клиент не может предоставить достоверный completion time, age-condition не используется; ratio-condition продолжает работать.

### 9.3. Настройки Torrent

| Параметр | Default | Допустимо | Описание |
|---|---|---|---|
| `TORRENT_ENABLED` | `yes` | yes/no | включает torrent policy |
| `TORRENT_CLIENT` | `qbittorrent` | qbittorrent/deluge | адаптер |
| `TORRENT_URL` | `http://127.0.0.1:8080` | HTTP(S) base URL | Web API/WebUI URL |
| `TORRENT_USERNAME` | `admin` | строка | qBittorrent username |
| `TORRENT_PASSWORD` | пусто | secret | qBittorrent password или Deluge Web password |
| `DELUGE_HOST_ID` | пусто | host ID | пусто = auto-select first online daemon |
| `TORRENT_POOL` | `TORRENTSHDD` | имя pool | pool для usage и path safety |
| `TORRENT_CONTAINER_ROOT` | `/downloads` | absolute path | root, который видит client/container |
| `TORRENT_HOST_ROOT` | `/mnt/TORRENTSHDD/downloads` | strict child `/mnt/<pool>/...` | соответствующий host root |
| `TORRENT_ARCHIVE_ROOT` | `/mnt/user/TORRENTS` | `/mnt/user/...` ARRAY-only | destination root |
| `TORRENT_REQUIRED_RATIO` | `1.0` | 0..1000 | ratio threshold |
| `TORRENT_MAX_SEEDING_DAYS` | `7` | 1..3650 | maximum seeding age |
| `TORRENT_CHECK_INTERVAL_MINUTES` | `5` | 1..1440 | cadence |
| `TORRENT_EMERGENCY_PERCENT` | `85` | 1..99 | emergency pool usage |
| `TORRENT_EMERGENCY_ACTION` | `pause-incomplete` | pause-incomplete/notify | аварийная реакция |
| `TORRENT_ARCHIVE_PRESERVE_CATEGORY` | `yes` | yes/no | сохранять category/label как каталог |
| `TORRENT_REMOVE_AFTER_ARCHIVE` | `yes` | yes/no | удалять торрент из клиента после архивации (без удаления данных) |

### 9.4. Требования к URL

Разрешены:

```text
http://host:port
https://host/path
```

В том числе reverse-proxy path.

Запрещаются:

- embedded `user:password@host`;
- query string;
- fragment;
- control characters;
- backslash;
- `.` и `..` segments.

### 9.5. qBittorrent

Плагин:

1. логинится через Web API;
2. получает `/api/v2/torrents/info`;
3. использует `content_path`;
4. перед cleanup вызывает pause/stop;
5. повторно опрашивает torrent state и ждёт подтверждённый `paused/stopped`.

Многофайловый торрент без корневой папки (layout «Don't create subfolder») qBittorrent отдаёт с `content_path`, равным его папке сохранения (`save_path`/`download_path`). Такая папка общая для многих загрузок, поэтому торрент не архивируется (предупреждение `has no root folder`). Он остаётся в списке без пути на пуле, поэтому аварийная пауза его останавливает. Для архивации включите создание корневой папки. Так же обрабатываются торренты, чей путь лежит вне `TORRENT_CONTAINER_ROOT`, и торренты Deluge без однозначного пути.

Для qBittorrent факт полной загрузки определяется по `amount_left == 0`, если API вернул это поле. Значение `progress`, округлённое почти до `1.0`, само по себе не считается доказательством полной загрузки; fallback на `progress == 1.0` используется только для старого/неполного ответа API без `amount_left`.

Рекомендуемый Docker mapping:

```text
Container path: /downloads
Host path:      /mnt/TORRENTSHDD/downloads
```

Тогда:

```text
TORRENT_CONTAINER_ROOT=/downloads
TORRENT_HOST_ROOT=/mnt/TORRENTSHDD/downloads
```

### 9.6. Deluge

Для Deluge `TORRENT_PASSWORD` — пароль **Deluge Web**.

Если `DELUGE_HOST_ID` пуст:

1. выполняется `web.get_hosts`;
2. для каждого daemon host выполняется `web.get_host_status`;
3. выбирается первый Online/Connected;
4. WebUI подключается через `web.connect`.

Путь содержимого определяется по **реальному списку файлов**, а не по display name торрента.

Для multi-file torrent plugin принимает только однозначную структуру, где все файлы имеют один общий top-level directory. Если содержимое имеет несколько независимых top-level paths, торрент пропускается вместо попытки угадать, что удалить.

### 9.7. Category/label

Если `Preserve category = yes`:

```text
archive_root/<category>/<payload>
```

Пустая category превращается в:

```text
_uncategorized
```

Slash/backslash и `..` в category санитизируются.

Практическое правило: **не создавайте symlink-каталоги внутри torrent archive tree**. Archive share должен использоваться как обычное дерево каталогов.

### 9.8. Emergency mode

При:

```text
torrent pool usage >= TORRENT_EMERGENCY_PERCENT
```

плагин создаёт Unraid notification.

Если action:

```text
pause-incomplete
```

дополнительно ставит на pause все незавершённые торренты, которые не стоят на паузе. Их ID записываются в `state/torrent-emergency-paused`. Когда заполнение пула опустится ниже `TORRENT_EMERGENCY_PERCENT − 5`, плагин снимает с паузы именно эти торренты (если они всё ещё в клиенте и на паузе) и пишет в лог `resumed N torrent(s) paused by the emergency action`. Торренты, поставленные на паузу пользователем до аварии, не трогаются.

Completed ready torrents при этом по-прежнему могут архивироваться.

Если выбран:

```text
notify
```

ничего автоматически не паузится.

---

## 10. Безопасная транзакция torrent archive

Это наиболее критичная destructive часть плагина.

Для каждого torrent ID существует persistent marker:

```text
/boot/config/plugins/storage.policy/state/torrent-archived/<torrent-id>
```

И используется hidden staging path рядом с final destination:

```text
.storage-policy-partial-<torrent-id>
```

### 10.1. State machine

```text
(no marker)
    |
    | torrent eligible
    v
pause torrent
    |
    v
COPYING marker written + fsync-like flush
    |
    v
rsync source -> hidden staging
    |
    v
PENDING marker
    |
    v
atomic rename staging -> final
    |
    v
FINALIZED marker
    |
    v
re-confirm torrent paused
    |
    v
refresh torrent inventory + verify no unsafe shared/overlapping payload consumer
    |
    v
delete source payload
    |
    v
DONE marker
```

### 10.2. Почему marker создаётся до rsync

Если сервер перезагрузится или rsync упадёт, `copying` marker уже содержит:

- source path;
- staging path;
- final path.

Следующий запуск возобновляет copy в существующий staging, а не начинает новую неизвестную транзакцию.

### 10.3. Что происходит при аварии на разных этапах

**COPYING**
Source должен существовать, final — отсутствовать. Плагин заново подтверждает pause и продолжает rsync.

**PENDING**
Если staging существует, а final нет — staging атомарно переименовывается в final.

**FINALIZED**
Final существует. Плагин повторно подтверждает pause, заново получает inventory torrent client и только затем пробует удалить source. Если другой torrent всё ещё ссылается на тот же или вложенный/родительский payload path, cleanup разрешается только когда для этого peer доказан **текущий** `finalized` archive: marker source совпадает с его текущим source, final реально существует, staging отсутствует, paths безопасны и peer подтверждён paused. Иначе source остаётся на месте, а marker текущей операции остаётся `finalized` для безопасного retry.

**DONE**
Торрент считается уже архивированным и повторно не копируется.

### 10.4. Fail-safe поведение

Плагин отказывается продолжать автоматически, если видит двусмысленное состояние, например:

- final и staging существуют одновременно;
- pending marker + final существует + source всё ещё существует;
- marker указывает на unsafe path;
- source/final/staging не соответствует ожидаемой layout;
- staging collision (staging path существует без marker);
- source payload root — symlink;
- source или archive destination пересекает nested/bind mountpoint;
- другой torrent использует тот же/пересекающийся payload, но его текущий lifecycle ещё не имеет проверенного `finalized` archive;
- peer имеет stale/поддельный `finalized` marker, у которого отсутствует final или marker source не совпадает с текущим source peer.

В таких случаях source не должен автоматически удаляться.

### 10.5. Торрент в клиенте после архивации

При `TORRENT_REMOVE_AFTER_ARCHIVE="yes"` (по умолчанию) после `DONE` торрент удаляется из клиента: qBittorrent `torrents/delete` с `deleteFiles=false`, Deluge `core.remove_torrent(id, false)`. Данные через клиент никогда не удаляются; facade `torrent/client` принимает только ID торрентов, без опций. После удаления из клиента `done` marker удаляется. Ошибка удаления — retry на следующем проходе, marker остаётся.

При `"no"` torrent entry остаётся paused в клиенте, а persistent `done` marker предотвращает повторную попытку архивировать тот же hash после reboot, пока старый source действительно отсутствует. Когда торрент удалён из клиента вручную, его `done` marker удаляется при следующем проходе.

Начиная с 2026.09.04.5 повторное добавление того же torrent/hash обрабатывается как новый lifecycle автоматически: если клиент снова сообщает source path и payload реально существует, stale `done` marker предыдущего lifecycle снимается перед новой archive operation. Если старый archive уже занимает тот же category/basename, он не перезаписывается: новый lifecycle получает collision-safe имя вида `name.YYYYmmdd-HHMMSS.<ext>` (с суффиксом `-N` при редкой повторной коллизии). Вручную удалять `done` marker для обычного re-add больше не требуется.

### 10.6. Shared payload / cross-seed

Два torrent ID могут ссылаться на один и тот же файл или на пересекающиеся directory paths. Например:

```text
Torrent A -> /downloads/complete/Movie/
Torrent B -> /downloads/complete/Movie/movie.mkv
```

Storage Policy рассматривает такие paths как shared/overlapping. **До запуска `rsync`** plugin обновляет inventory и отказывается копировать A, если любой overlapping peer ещё не полностью скачан и способен менять общий payload. После создания archive исходный payload **не удаляется**, пока другой peer не имеет собственного проверенного `finalized` archive и подтверждённого paused state. Проверка перед destructive cleanup также выполняется по свежему inventory client, а не по старому списку, полученному в начале maintenance run.

Это означает, что при cross-seed возможно нормальное промежуточное состояние: archive final уже создан, marker=`finalized`, source всё ещё остаётся на torrent disk. Это ожидание, а не ошибка: в лог одна запись, уведомления нет.

Когда другой торрент с **тем же** payload path становится eligible, он не копирует данные заново: если есть проверенный `finalized` marker peer с тем же source, торрент получает собственный `finalized` marker с тем же final, подтверждается paused и проходит обычный cleanup. После этого в том же проходе повторяется ожидающий peer, и оба доходят до `done`. В архиве остаётся одна копия (в category первого заархивированного торрента).

### 10.7. Фоновая задача архивации, mover и ожидания

Controller tick только считает готовые торренты (`ready-count`) и, если они есть, запускает задачу `controller archive-scheduled` отдельным процессом под `/var/run/storage.policy/torrent-job.lock`. Пока она работает, tick продолжает проверки cache и торрент-пула, новую задачу не запускает, а `torrent-array-event` (опубликованный archive) оставляет до её окончания, чтобы backup по событию пошёл после архивации.

Если cache policy нужно запустить mover во время архивации, она создаёт `/var/tmp/storage.policy/mover-wanted` (в лог — одна запись `mover waits for the torrent archive job`). Задача докопировывает текущий торрент, перед следующим видит запрос и останавливается (`stops to let the mover run`). На следующем tick cache check выполняется вне своего интервала и запускает mover; архивация продолжается после него.

Ожидающие торренты (общий payload, пересекающийся незавершённый торрент, нехватка места) записываются в `/var/tmp/storage.policy/torrent-deferred/<id>`, не считаются готовыми и повторно проверяются через час.

Ошибка шага архивации (небезопасный путь, сбой копирования, удаление из клиента, транзакция, требующая ручной проверки) записывается в `/var/tmp/storage.policy/torrent-failed/<id>` («время число»). Пока идёт пауза — 1 ч после первой ошибки, затем 2 ч, 4 ч и так далее до 24 ч (`TORRENT_FAIL_RETRY_MAX_SECONDS`), — торрент не считается готовым и задача архивации ради него не запускается; уведомление `Torrent archive failed` приходит при каждой новой попытке, а не каждые 30 минут. `Archive ready torrents` (ручной запуск) пробует сразу. Успешная архивация снимает отметку. Нехватка места определяется по `df` каталога назначения: payload + 1 GiB; у share на нескольких дисках `df` показывает суммарное свободное место, так что это нижняя граница проверки — при `ENOSPC` во время копирования действует обычный retry `copying` marker.

---

## 11. Backup policy: общий snapshot layer + два backend

### 11.1. Общий механизм

Для `btrfs-send` Storage Policy поддерживает два режима source:

```text
whole-filesystem: name|/mnt/pool
single-subvolume: name|/mnt/pool/subvolume
```

Whole-filesystem mode нужен для обычной структуры Unraid, где shares являются обычными каталогами top-level Btrfs filesystem, а nested Btrfs subvolumes могут появляться динамически (например Docker layers).

Короткое окно consistency выглядит так:

```text
PRE hook
   ↓
Inventory A
   ↓
RO snapshots: root + все nested members
   ↓
Inventory B == Inventory A
   ↓
POST hook
   ↓
долгий send/receive уже без quiesce
```

`restic` в версии 2026.09.14.4 поддерживает только explicit single-subvolume sources. Whole `/mnt/pool` source с restic отклоняется fail-closed.

### 11.2. Backup sources

Формат каждой строки:

```text
name|path
```

Полный Btrfs pool/filesystem:

```text
name|/mnt/pool
```

Explicit Btrfs subvolume:

```text
name|/mnt/pool/subvolume
```

Рекомендуемая конфигурация для текущего сервера:

```text
nvm|/mnt/nvm
nvmtwo|/mnt/nvmtwo
ssdintel|/mnt/ssdintel
ssd|/mnt/ssd
```

Для `/mnt/pool` plugin автоматически строит inventory из:

- `root` — top-level Btrfs filesystem, identity = filesystem UUID;
- `sv-<uuid>` — каждый nested Btrfs subvolume, identity = его subvolume UUID.

Docker в режиме каталога (Settings → Docker → «Docker directory», btrfs storage driver) хранит каждый слой образа и контейнера как Btrfs subvolume:

```text
system/docker/btrfs/subvolumes/<docker-id>
```

С `BACKUP_EXCLUDE_DOCKER=yes` (по умолчанию) whole-pool backup **исключает** все nested subvolumes ниже каталога Docker из `/boot/config/docker.cfg` (`DOCKER_IMAGE_FILE`, тип `folder`; `/mnt/user/system/docker/` → `system/docker` на каждом pool). Они не снимаются и не передаются, а в snapshot root выглядят пустыми каталогами. Файлы этого каталога вне subvolumes (named volumes, метаданные Docker) остаются в backup. Слои воссоздаются из образов (повторный pull, контейнеры — из шаблонов Unraid); данные, записанные в writable layer контейнера, а не в volume/appdata, при таком восстановлении теряются. Исключение также убирает зависимость от запуска/остановки контейнеров во время backup: Docker создаёт и удаляет subvolumes, и раньше это давало ошибку «inventory changed during snapshot capture». При переключении на исключение прежние retained parents слоёв удаляются в первом же backup, их старые generations уходят по retention.

С `BACKUP_EXCLUDE_DOCKER=no` слои входят в inventory как обычные members, и их **не нужно** перечислять вручную. Если nested subvolumes нет, whole source всё равно корректен и состоит из одного member `root`.

Отдельно смонтированный Docker member также остаётся частью этого же logical source. Например, допустима реальная схема:

```text
/mnt/ssdintel                         SOURCE=/dev/mapper/sdk4          FSROOT=/
/mnt/ssdintel/system/docker/btrfs     SOURCE=/dev/mapper/sdk4[...]     FSROOT=/system/docker/btrfs
```

если оба mount относятся к одному Btrfs filesystem UUID и второй `TARGET` является каноническим `<source-root> + FSROOT`. Его дочерние subvolumes автоматически входят в тот же inventory. Такой member не нужно и не следует добавлять второй строкой в `BACKUP_SOURCES`.

Для whole source обязательны Btrfs, root mount с `FSROOT=/` и отсутствие overlap с receive target. Nested mount классифицируется: канонический same-filesystem mount разрешён, если filesystem UUID совпадает с root, `FSTYPE=btrfs` и `TARGET == <source-root> + FSROOT`. Сам mountpoint может быть как настоящим Btrfs subvolume, так и прозрачным mount обычного каталога top-level Btrfs namespace (`subvolid=5`), как в реальном Docker layout `/system/docker/btrfs`. Прозрачный mount **не становится inventory member**; настоящие subvolumes ниже него находятся через `btrfs subvolume list`, и каждый member отдельно подтверждается через `btrfs subvolume show`, UUID и Subvolume ID. Чужие nested filesystem, другой Btrfs filesystem UUID и неканонические alias/bind mounts отклоняются. Reserved `.snapshots/storage.policy` namespace исключается из пользовательского inventory. Inventory parser работает fail-closed: malformed output, duplicate UUID/path, control characters или runtime UUID mismatch отменяют backup.

Explicit single-subvolume source сохраняет старую семантику: path должен быть реальным Btrfs subvolume, а nested subvolumes/nested mounts внутри него запрещены.

### 11.3. Настройки Backup

| Параметр | Default | Допустимо | Описание |
|---|---:|---|---|
| `BACKUP_ENABLED` | `no` | yes/no | включает backup policy |
| `BACKUP_BACKEND` | `btrfs-send` | `btrfs-send` / `restic` | backend хранения |
| `BTRFS_BACKUP_ROOT` | пусто | strict `/mnt/diskN/...` | **Backup destination** для Btrfs backend |
| `BACKUP_EXCLUDE_DOCKER` | `yes` | yes/no | исключать subvolumes слоёв Docker из whole-pool backup (11.2) |
| `MIN_BACKUP_INTERVAL_HOURS` | `24` | 1..8760 | минимум между opportunistic backup |
| `MAX_BACKUP_AGE_HOURS` | `168` | 1..8760 | возраст, после которого ARRAY разрешено разбудить |
| `PRUNE_INTERVAL_HOURS` | `168` | 1..8760 | минимальный интервал автоматического prune |
| `BACKUP_SOURCES` | см. defaults | `name|/mnt/pool` или `name|/mnt/pool/subvolume` | logical sources |
| `RESTIC_BIN` | `/mnt/INTELSSD/tools/restic` | absolute path | restic executable |
| `RESTIC_REPOSITORY` | `/mnt/user/BACKUPS/restic` | `/mnt/user/...` ARRAY-only | repository restic |
| `RESTIC_PASSWORD` | пусто | secret | inline restic password |
| `RESTIC_PASSWORD_FILE` | пусто | absolute path | альтернатива inline password |
| `PRE_BACKUP_HOOK` | пусто | executable absolute path | quiesce перед snapshot phase |
| `POST_BACKUP_HOOK` | пусто | executable absolute path | resume после snapshot phase |
| `KEEP_DAILY` | `7` | 0..10000 | daily retention |
| `KEEP_WEEKLY` | `8` | 0..10000 | weekly retention |
| `KEEP_MONTHLY` | `12` | 0..10000 | monthly retention |
| `KEEP_YEARLY` | `3` | 0..10000 | yearly retention |

Обязательно: `MIN_BACKUP_INTERVAL_HOURS <= MAX_BACKUP_AGE_HOURS`.

### 11.4. Btrfs send/receive: требования к Backup destination

Пример:

```ini
BACKUP_BACKEND="btrfs-send"
BTRFS_BACKUP_ROOT="/mnt/disk6/BACKUPS/storage-policy"
```

Target принимается только если:

1. это strict child конкретного `/mnt/diskN`;
2. `diskN` есть в cached Unraid state как `type=Data`;
3. `/mnt/diskN` — реальная mount point Btrfs;
4. `FSROOT=/`;
5. receive path не пересекает nested mount;
6. path components не symlink;
7. source и destination не overlap.

`/mnt/user`, `/mnt/user0`, pool paths, disk root и `/dev/*` намеренно не поддерживаются.

### 11.5. Initialize backup target

WebGUI: **Initialize backup target**. CLI:

```bash
/usr/local/emhttp/plugins/storage.policy/scripts/controller init-target
```

Инициализация принимает пустой target или уже валидный Storage Policy target. Непустой uninitialized directory отклоняется. Private metadata/staging namespace остаётся root-owned и закрытым для записи посторонними пользователями.

### 11.6. Whole-filesystem snapshot bundle

Whole source создаёт plugin-owned bundle:

```text
/mnt/<pool>/.snapshots/storage.policy/<stamp>/<source>/
├── inventory.tsv
├── root
└── members/
    ├── sv-<uuid>
    └── ...
```

Inventory снимается до и после snapshot creation. Add/remove/recreate/rename с изменением identity между этими двумя inventory отменяет generation. PRE/POST hooks охватывают только этот короткий snapshot phase; send/receive идёт после POST hook.

### 11.7. Atomic whole generation и `manifest.json`

Receive сначала идёт в:

```text
<BTRFS_BACKUP_ROOT>/.storage-policy/incoming/<source>-<stamp>/
```

Каждый member проверяется по UUID/`Received UUID`. Только после получения **всех** members plugin создаёт и валидирует `manifest.json`, затем одним rename публикует generation:

```text
<BTRFS_BACKUP_ROOT>/<source>/<stamp>/
├── manifest.json
├── root
└── members/
    ├── sv-<uuid>
    └── ...
```

Partial receive никогда не считается успешной whole generation.

### 11.8. Per-member incremental chains

Incremental parent хранится **на каждый physical member**, а не один на весь logical source.

Правила:

- тот же UUID -> incremental `btrfs send -p OLD CURRENT`;
- тот же UUID, новый relative path -> incremental продолжается, manifest получает новый path;
- новый UUID -> full send;
- тот же path, но новый UUID -> старый member retire + новый full send;
- исчезнувший UUID -> исключается из новой generation; старый source parent удаляется только после commit новой generation.

В стабильном idle остаётся максимум один source-side parent snapshot на member. Поэтому filesystem `root + 105 Docker subvolumes` может иметь 106 retained parent snapshots — по одному на member, а не 106 snapshots на каждую backup generation.

### 11.9. Crash recovery

Whole transaction хранится в:

```text
/boot/config/plugins/storage.policy/state/btrfs-send/whole/<source>/
├── parents/
└── transaction/
```

Recovery выполняется **до создания новых snapshots** и умеет сходиться после:

- частичного receive;
- всех receive до `manifest.json`;
- manifest до atomic rename;
- rename до завершения parent reconciliation;
- частичного retirement chain при mode/path/root transition.

Уже проверенные received members могут быть использованы повторно без resend. Неизвестное/ambiguous staging content не удаляется рекурсивно — операция останавливается fail-closed.

### 11.10. Retention и переходы source mode

Whole generations используют те же `KEEP_DAILY/WEEKLY/MONTHLY/YEARLY` calendar-union правила. Generation, на которую ссылается хотя бы один active destination parent, защищена от prune.

Перед удалением whole generation plugin повторно валидирует manifest и точное дерево, удаляет nested received subvolumes раньше root и не использует `rm -rf` для Btrfs generation tree. Unknown content блокирует destructive prune.

Поддерживаются переходы `single → whole`, `whole → single` и смена whole source path/`BTRFS_BACKUP_ROOT`. При отсутствии active transaction старая source parent chain безопасно retire’ится, новая начинается full-send. При active transaction изменение конфигурации блокируется до recovery.

### 11.11. Ограничение restic

Whole-filesystem source `/mnt/pool` в этой версии требует `BACKUP_BACKEND=btrfs-send`. WebGUI и runtime независимо отклоняют whole source с restic, чтобы не создавать backup, который выглядит полным, но не сохраняет nested Btrfs topology.

Explicit `/mnt/pool/subvolume` sources с restic остаются поддержанными.

### 11.12. Установка restic

Helper по умолчанию устанавливает `restic 0.19.1` в:

```text
/mnt/INTELSSD/tools/restic
```

WebGUI:

```text
Install/update restic
```

CLI:

```bash
/usr/local/emhttp/plugins/storage.policy/scripts/install-restic
```

Helper скачивает official Linux amd64 `.bz2` и `SHA256SUMS`, проверяет checksum, распаковывает binary, проверяет `restic version` и устанавливает executable mode `0755`.

Для этой операции серверу нужен Internet access.

### 11.13. Restic credentials

Используйте **только один** вариант:

```text
RESTIC_PASSWORD
```

или:

```text
RESTIC_PASSWORD_FILE
```

Password field в WebGUI:

- пустое поле → сохранить уже существующий secret;
- новое значение → заменить;
- `Clear stored inline password` → удалить.

Persistent config имеет mode `0600`, но Base64 storage — **не шифрование**. Храните независимую внешнюю копию restic password.

### 11.14. Initialize/Test target для restic

Та же WebGUI-кнопка:

```text
Initialize backup target
```

при выбранном `restic` создаёт repository directory при необходимости и выполняет `restic init`.

`Check folder` выполняет открытие repository и `snapshots --tag storage-policy`. Это useful preflight, но не полный `restic check --read-data`.

CLI aliases `init-repository` / `check-repository` сохранены для совместимости, но в новых инструкциях предпочтительны backend-neutral `init-target` / `check-target`.

---

### 11.15. Изоляция источников, swap и большие xattr

**Каждый источник независим.** Перед снимками плагин отдельно для каждого источника приводит в порядок его состояние: переходы конфигурации, незавершённую транзакцию прошлого прогона (досылает её). Если это не удалось, источник помечается ошибкой (`recovery of the previous backup: ...`) и пропускается, остальные копируются как обычно. То же при ошибке снимка или копирования. Общий `last-backup-epoch` продвигается только когда успешны все источники; у каждого источника свой `state/sources/<name>.last-success` и `<name>.last-failure` (время и причина).

**Swap-файлы.** Btrfs не снимает снимок subvolume, в котором есть активный swap-файл. Whole-pool backup поэтому пропускает такие subvolume (список берётся из `/proc/swaps`), Diagnostics показывает их строкой `subvolume '...' holds an active swap file and is left out of the backup`. Если subvolume раньше входил в backup, его старый parent удаляется как у исчезнувшего member. Swap-файл прямо в top-level subvolume пула исключить нельзя: backup этого пула завершается понятной ошибкой с советом перенести swap в отдельный subvolume.

**Большие xattr.** Ядро не может заменить xattr «на месте», если старое и новое значения вместе не помещаются в один лист дерева (16 KiB): так ведут себя, например, дескрипторы Wine `user.wine.sd` около 15 KiB. На источнике программа обычно удаляет и заново пишет xattr, а инкрементальный поток содержит просто `set_xattr`, и `btrfs receive` падал с `No space left on device`. Поэтому поток идёт через `backup/send-stream-filter.php`: перед каждым `set_xattr` для `user.*`/`trusted.*` размером от 1 KiB он вставляет `set_xattr` того же имени с пустым значением. Принятый снимок не отличается от исходного; остальные команды потока копируются байт в байт. Фильтр почти не нагружает CPU: скорость определяется записью на массив.

## 12. Pre/Post backup hooks

Hooks нужны, если данные нельзя считать application-consistent без короткого quiesce.

Типовые задачи:

- остановить/заморозить БД;
- остановить VM;
- остановить критичный container;
- выполнить flush/sync приложения.

Последовательность:

```text
arm recovery compensation
PRE_BACKUP_HOOK
create all RO source snapshots
POST_BACKUP_HOOK
selected backend stores snapshots
cleanup non-persistent source snapshots
```

То есть сервисы не обязаны быть остановлены всё время `btrfs send` или `restic backup`.

### 12.1. Требования

Configured hook:

- должен быть absolute path;
- должен существовать;
- должен быть executable;
- его отсутствие — hard failure при Apply/diagnostics/runtime, если backup policy enabled.

### 12.2. Ошибка PRE hook

Recovery compensation уже armed. При выходе plugin попробует выполнить POST hook, потому что PRE мог успеть частично остановить сервисы.

### 12.3. Ошибка POST hook

Backup считается failed. На EXIT POST hook выполняется ещё один раз как compensation, потому что первая попытка могла восстановить сервисы лишь частично.

### 12.4. Рекомендации к hook-скриптам

Hooks должны быть:

- idempotent;
- безопасны при повторном POST;
- иметь понятный exit code;
- писать диагностические сообщения;
- не выполнять долгую backup-копию сами.

Не рекомендуется бездумно делать `start` для всего набора сервисов, если часть из них могла быть остановлена до начала backup. Лучше сохранять pre-state и восстанавливать именно его.

---

## 13. Когда автоматически запускается backup

Controller использует два age-порога независимо от выбранного backend.

### 13.1. Opportunistic backup

Если диск, на который пишет backup, уже раскручен и:

```text
backup age >= MIN_BACKUP_INTERVAL_HOURS
```

плагин выполняет backup в тот же период активности этого диска.

Для `btrfs-send` смотрится только диск назначения — array data disk из `BTRFS_BACKUP_ROOT` (например `disk6` для `/mnt/disk6/btrfs-backup`): в кешированном Unraid `disks.ini` у него `spundown` не равен `1`. Активность других дисков ARRAY (mover, архивация торрентов, чтение пользователем) сама по себе backup не запускает: она могла не затронуть диск назначения. Если mover или архивация разбудили именно его, это видно в `disks.ini`, и backup идёт на ближайшем tick. Диски не опрашиваются командами. Неизвестное состояние (нет записи в `disks.ini`) считается «спит»; верхнюю границу возраста задаёт 13.2.

Для backend, который пишет в user share (`restic`), учитывается любой назначенный диск ARRAY (Data/Parity с устройством). Пустые слоты (`status="DISK_NP*"`, например `parity2` при одной чётности) Unraid всегда записывает с `spundown="0"`; они не учитываются.

> До 2026.10.09.1 решение принималось по «ARRAY event»: любой проснувшийся диск ARRAY, окончание mover или публикация архива. Пустой слот `parity2` при этом считался проснувшимся диском, поэтому на сервере с одной чётностью backup запускался (и будил массив) каждые `MIN_BACKUP_INTERVAL_HOURS`.

### 13.2. Forced backup по максимальному возрасту

Если:

```text
backup age >= MAX_BACKUP_AGE_HOURS
```

backup запускается независимо от того, спит ли ARRAY.

Это гарантирует верхнюю границу возраста backup, но может раскрутить HDD.

Плановый backup запускается отдельным фоновым процессом (`controller backup-scheduled`) со своим lock; tick не ждёт его завершения. Пока backup идёт, новые плановые запуски не стартуют.

После неудачного или частичного прогона оба автоматических триггера (13.1 и 13.2) ждут `MIN_BACKUP_INTERVAL_HOURS` с момента ошибки; время следующей попытки пишется в syslog. Успешный полный прогон снимает паузу.

### 13.3. `Back up now`

Ручная кнопка/CLI обходит age/cadence logic, но **не** обходит (при выключенной `BACKUP_ENABLED` отвечает ошибкой `the backup policy is disabled`):

- `BACKUP_ENABLED`;
- backup lock (параллельно с другим backup не запускается) и manual-job serialization;
- active mover guard;
- source validation;
- backend target preflight;
- Btrfs transaction recovery;
- PRE/POST hooks.

CLI:

```bash
/usr/local/emhttp/plugins/storage.policy/scripts/controller backup-now
```

### 13.4. Default логика

```text
MIN = 24 h
MAX = 168 h
```

Значит:

- после 24 часов backup можно «подцепить» к уже активному ARRAY;
- не позднее 7 дней backup будет выполнен принудительно.

Это основная логика минимизации spin-up.

---

## 14. Retention и prune

Общие настройки:

```text
KEEP_DAILY=7
KEEP_WEEKLY=8
KEEP_MONTHLY=12
KEEP_YEARLY=3
PRUNE_INTERVAL_HOURS=168
```

Prune запускается:

- автоматически после успешного backup, когда истёк `PRUNE_INTERVAL_HOURS`;
- вручную кнопкой `Clean up now`.

### 14.1. Retention для Btrfs send/receive

Для каждого logical source plugin рассматривает timestamp generations и сохраняет объединение:

- newest generation в каждом из последних N calendar days;
- newest generation в каждой из последних N ISO weeks;
- newest generation в каждом из последних N months;
- newest generation в каждом из последних N years;
- generation, на которую ссылается active destination incremental parent;
- самую новую generation всегда.

Legacy single-subvolume generation является одним received Btrfs subvolume. Whole-filesystem generation является атомарным directory-tree с `manifest.json`, `root` и `members/`; её нельзя удалять обычным `rm -rf`.

Перед destructive prune plugin сначала полностью классифицирует history. Для whole generation он повторно валидирует manifest и точное дерево, строит полный deletion plan, затем удаляет nested received subvolumes глубже/раньше root. Unknown file/subvolume, malformed manifest, unsafe path или traversal error блокируют prune **до начала удаления этой generation**.

Каждая generation, используемая хотя бы одной current parent pair, защищена независимо от календарных `KEEP_*` значений.

### 14.2. Retention для restic

Концептуально выполняется:

```text
restic forget --tag storage-policy --group-by host   --keep-daily ... --keep-weekly ... --keep-monthly ... --keep-yearly ... --prune
```

`--prune` физически удаляет repository data, которая больше не нужна retained snapshots. Это нормальная, но destructive операция по отношению к старой backup history.

### 14.3. Нулевые retention значения

`KEEP_* = 0` отключает соответствующую календарную группу. Для Btrfs backend newest generation и current incremental parent всё равно защищены независимо от этих значений.

### 14.4. Ошибка автоматического prune

Если store/backup успешно завершился, но последующий scheduled retention/prune упал, Storage Policy **не маскирует maintenance run как полностью успешный**. `last-backup-epoch` остаётся обновлённым, потому что новая резервная копия реально создана, но `last-prune-epoch` не продвигается и общий run возвращает ошибку/уведомление. Следующий подходящий run снова попробует prune. Это предотвращает тихое бесконечное накопление destination history/repository data.

---

## 15. Controller и scheduler

Installer создаёт:

```text
/boot/config/plugins/storage.policy/storage.policy.cron
```

с шагом, который следует из `CONTROLLER_INTERVAL_MINUTES` (скрипт `scripts/update-cron`; вызывается при установке и при каждом `Apply` настроек, затем Unraid `update_cron`). Например, для 10 минут:

```cron
*/10 * * * * /usr/local/emhttp/plugins/storage.policy/scripts/controller tick >/dev/null 2>&1
```

Шаг cron — НОД(интервал, 60): для интервалов, которые делят час (1, 5, 10, 15, 20, 30, 60), cron срабатывает ровно раз в интервал (60 → `0 * * * *`). Для остальных (например 7 или 45) шаг меньше (1 или 15 минут), чтобы период не сбивался на границе часа; лишние запуски controller сразу пропускает.

Фактическая работа дополнительно ограничивается внутренними cadence settings. Проверки «пора ли» (controller, torrent, cache) допускают 30 s раннего старта: tick, запущенный cron на несколько секунд раньше предыдущего, не откладывает работу на целый интервал.

### 15.1. Global cadence

Default:

```text
CONTROLLER_INTERVAL_MINUTES=5
```

Controller хранит timestamp в tmpfs и не выполняет полноценный tick чаще этого значения.

### 15.2. Module cadence

Cache:

```text
CACHE_CHECK_INTERVAL_MINUTES=60
```

Torrent:

```text
TORRENT_CHECK_INTERVAL_MINUTES=5
```

Backup использует не polling interval, а age/event logic.

### 15.3. Применение настроек

После `Apply` plugin удаляет runtime cadence markers:

```text
last-controller-tick
last-cache-check
last-torrent-check
```

Поэтому новые настройки будут оценены на следующем cron tick без ожидания старого interval.

---

## 16. Controller tick — полный механизм

Упрощённая последовательность:

```text
cron every minute
   |
   v
global ENABLED?
   | no -> resume emergency-paused torrents (if any) -> exit
   v
controller cadence due?
   | no -> exit
   v
controller lock
   |
   v
array started and not stopping?
   | no -> exit (logged once)
   v
torrent policy or pause action off? -> resume emergency-paused torrents
   |
   v
torrent check due -> cached pool % -> emergency pause / resume below threshold-5
   |
   v
mover already active (mover.pid or mover-job.lock)?
   | yes -> mark mover-seen -> exit
   v
did previous mover finish? archive published (no archive job running)?
   | yes -> log it
   v
cache policy due/check (mover starts detached; waits for a running backup;
                        asks a running archive job to stop -> checked every tick)
   |
   v
mover started?
   | yes -> defer remaining ARRAY jobs
   v
torrent check due
   |
   +-> ready-count
   +-> ready > 0, no archive job, no mover waiting, no backup running or
   |   past MAX age -> start archive job (detached)
   |
   v
archive job running? -> no backup now (one ARRAY writer)
   |
   v
backup age >= MAX?
   | yes -> backup
   |
   no
   |
backup destination disk spinning (cached disks.ini) && age >= MIN?
   | yes -> backup
   v
exit
```

---

## 17. Locks и защита от параллельного запуска

Используются:

```text
/var/run/storage.policy/controller.lock
/var/run/storage.policy/manual-job.lock
/var/run/storage.policy/backup.lock
/var/run/storage.policy/mover-job.lock
/var/run/storage.policy/torrent-job.lock
```

Manual background jobs сериализуются. WebGUI ждёт startup acknowledgement; если ACK задержался дольше UI-окна, но spawned PID всё ещё жив, действие показывается как **started / acknowledgement pending**, а не как ложный failure. Реально умерший процесс без ACK остаётся ошибкой.

Install/upgrade/uninstall также ждут `manual-job.lock`, `controller.lock`, `backup.lock` и `torrent-job.lock` (до 30 s каждый), чтобы package не менялся во время maintenance, backup или копирования торрента; если job не закончился, установка отказывает. Native mover не ждут: это процесс Unraid, обновление плагина его не прерывает.

Native mover дополнительно отслеживается через штатный:

```text
/var/run/mover.pid
```

Если внешний процесс успел запустить mover между проверкой и командой, Storage Policy воспринимает обнаруженный running mover как benign contention, а не запускает второй.

---

## 18. Persistent и runtime state

### 18.1. Persistent

```text
/boot/config/plugins/storage.policy/
```

Содержит, в частности:

```text
storage.policy.cfg
storage.policy.cron
state/
state/last-backup-epoch
state/last-prune-epoch
state/torrent-archived/<torrent-id>
state/torrent-emergency-paused
state/btrfs-send/parents/<source>.json
state/btrfs-send/transactions/<source>.json
```

`btrfs-send/parents` хранит verified incremental pair metadata. `btrfs-send/transactions` — durable crash-recovery state `sending/received/finalized`.

Эти данные переживают reboot и uninstall.

### 18.2. Runtime / tmpfs-like state

```text
/var/tmp/storage.policy/
```

Примеры:

```text
storage-policy.log
last-controller-tick
last-cache-check
last-cache-percent
cache-mover-last
cache-stuck
cache-deferred-backup
cache-deferred-torrent
mover-wanted
torrent-deferred/
torrent-failed/
array-stopped
array-stopping
archive-deferred-backup
mover-seen
last-torrent-check
last-torrent-percent
last-torrent-ready
torrent-emergency
manual-job.json
notify/
```

Runtime state можно потерять при reboot — это допустимо.

### 18.3. Locks

Основной namespace:

```text
/var/run/storage.policy/
```

Controller, manual jobs и package lifecycle используют общий lock discipline. `controller.lock` держит только плановый tick (и установщик restic): `Run all policies` его не берёт. `backup.lock` держит backup, `mover-job.lock` — mover, запущенный cache policy, `torrent-job.lock` — задача архивации торрентов. Событие `stopping` прерывает задачи, держащие `torrent-job.lock` и `backup.lock`. Native mover дополнительно отслеживается через `/var/run/mover.pid`.

### 18.4. Почему archive/Btrfs transaction markers persistent

Torrent `done` marker предотвращает повторный archive paused torrent после reboot.

Btrfs transaction marker позволяет после crash отличить partial receive от уже received/finalized generation и продолжить только тогда, когда состояние можно доказать безопасным.

---

## 19. Advanced settings

| Параметр | Default | Допустимо | Описание |
|---|---:|---|---|
| `ENABLED` | `no` | yes/no | глобальная scheduled automation |
| `CONTROLLER_INTERVAL_MINUTES` | `5` | 1..60 | cadence controller |
| `NOTIFY_COOLDOWN_SECONDS` | `1800` | 0..86400 | cooldown на одинаковый notification key |

Notification timestamp записывается только после успешного вызова Unraid notification script.

При rollback системного времени состояние cadence не блокируется навсегда: timestamp из будущего считается due.

---

## 20. Диагностика

Диагностика не раскручивает спящие диски ARRAY: если по `disks.ini` диск с `BTRFS_BACKUP_ROOT` спит, проверка цели backup пропускается (`WARN … target check skipped`; кнопка `Check folder` проверяет её по запросу), а при спящем ARRAY не проверяется существование каталога `TORRENT_ARCHIVE_ROOT`.

Запуск:

```bash
/usr/local/emhttp/plugins/storage.policy/scripts/check-layout
```

или:

```text
Run diagnostics
```

Проверяется:

### Cache

- pool mount существует;
- cached usage доступен;
- native Mover Scheduler действительно Disabled.

### Torrent

- torrent pool mount существует;
- cached usage доступен;
- host root — strict child выбранного pool;
- archive root — существующий ARRAY-only share.

### Backup — общее

- source list безопасен;
- каждый source классифицируется как `whole-filesystem` или `single-subvolume`;
- для whole source diagnostics выводит фактическое количество Btrfs members;
- configured hooks существуют и executable.

### Backup — Btrfs send/receive

- direct `/mnt/diskN/...` target проходит Btrfs/mount/top-level/nested-mount checks;
- Storage Policy marker/internal namespace валидны и имеют безопасные права;
- target уже initialized.

### Backup — restic

- restic executable существует;
- repository расположен на explicitly ARRAY-only share.

`Run diagnostics` не является чтением всех backup data и не заменяет периодический restore-test.

### Расписание и прочее

- controller tick действительно есть в действующем crontab `/etc/cron.d/root`;
- включена ли автоматика (`General → Automation`);
- для whole-pool источников — subvolume с активным swap-файлом, которые исключаются из backup (раздел 11.15).

### Additional warning

Если Mover Tuning установлен (зарегистрирован в `/var/log/plugins` или распакован; оставшийся после удаления каталог настроек не считается), diagnostics напоминает отключить его независимые policy/schedule.

---

## 21. Логи

### 21.1. В WebGUI

Вкладка `Log` показывает последние 100 строк:

```text
/var/tmp/storage.policy/storage-policy.log
```

### 21.2. Syslog

Controller также пишет через:

```text
logger -t storage.policy
```

Ищите:

```bash
grep 'storage.policy' /var/log/syslog
```

или используйте Unraid System Log.

### 21.3. Manual job state

```text
/var/tmp/storage.policy/manual-job.json
```

Пример концептуального состояния:

```json
{"action":"backup-now","state":"running","pid":12345,"updated_at":...}
```

После завершения:

```json
{"action":"backup-now","state":"finished","pid":12345,"updated_at":...,"rc":0}
```

Если JSON говорит `running`, но lock свободен, Status помечает job как `stale`.

---

### 21.4. Логи backup на флешке

`storage-policy.log` живёт в памяти. Чтобы причина ошибки не пропадала при перезагрузке, вывод backup дополнительно сохраняется на флешке:

```text
/boot/config/plugins/storage.policy/logs/last-backup.log         последний прогон (плановый, ручной или из Run all policies)
/boot/config/plugins/storage.policy/logs/last-failed-backup.log  последний неудачный прогон
```

Оба файла видны на вкладке **Log** (переключатель Last backup / Last failed backup). Каждый файл перезаписывается, на флешку пишется один небольшой файл за прогон.

## 22. CLI reference

Основные команды:

### Controller

```bash
PLUGIN=/usr/local/emhttp/plugins/storage.policy

$PLUGIN/scripts/controller status
$PLUGIN/scripts/controller tick
$PLUGIN/scripts/controller maintenance
$PLUGIN/scripts/controller archive-now
$PLUGIN/scripts/controller backup-now
$PLUGIN/scripts/controller prune-now
$PLUGIN/scripts/controller init-target
$PLUGIN/scripts/controller check-target
$PLUGIN/scripts/controller install-restic
$PLUGIN/scripts/controller array-stopping   # вызывается событием Unraid stopping (event/stopping)
```

Совместимые aliases:

```bash
$PLUGIN/scripts/controller init-repository
$PLUGIN/scripts/controller check-repository
```

Они вызывают тот же backend-neutral target API.

### Cache

```bash
$PLUGIN/core/cache-policy.sh check
$PLUGIN/core/cache-policy.sh run
```

`run` игнорирует cache cadence, но всё равно запускает mover только если usage >= threshold.

### Torrent

```bash
$PLUGIN/torrent/client health
$PLUGIN/torrent/client list

$PLUGIN/core/torrent-policy.sh ready-count
$PLUGIN/core/torrent-policy.sh pool-percent
$PLUGIN/core/torrent-policy.sh pause-incomplete
$PLUGIN/core/torrent-policy.sh archive-ready
```

### Backup

```bash
$PLUGIN/core/backup-policy.sh validate
$PLUGIN/core/backup-policy.sh init-target
$PLUGIN/core/backup-policy.sh check-target
$PLUGIN/core/backup-policy.sh run
$PLUGIN/core/backup-policy.sh run-force
$PLUGIN/core/backup-policy.sh prune-now
$PLUGIN/core/backup-policy.sh event-due
$PLUGIN/core/backup-policy.sh force-due
$PLUGIN/core/backup-policy.sh age
```

Также поддерживаются aliases `init-repository` и `check-repository`.

> Для обычной эксплуатации предпочтительнее WebGUI. CLI полезен для диагностики и контролируемого восстановления.

---

## 23. Как проверить, что backup действительно создаётся

После `Back up now` проверяйте результат в зависимости от backend.

### 23.1. Btrfs send/receive

Допустим:

```text
BTRFS_BACKUP_ROOT=/mnt/disk6/BACKUPS/storage-policy
```

Для whole source сначала проверьте diagnostics/member count, например:

```text
nvm: whole-filesystem, 1 member
ssdintel: whole-filesystem, 106 members
```

После `Back up now` history источника должна содержать timestamp generation. Для whole generation ожидается:

```text
/mnt/disk6/BACKUPS/storage-policy/ssdintel/<timestamp>/
├── manifest.json
├── root
└── members/
```

Проверьте наличие и читаемость manifest:

```bash
find /mnt/disk6/BACKUPS/storage-policy/ssdintel -mindepth 1 -maxdepth 1 -type d -print
php -r '$m=json_decode(file_get_contents($argv[1]),true,512,JSON_THROW_ON_ERROR); echo count($m["members"])," members\n";'   /mnt/disk6/BACKUPS/storage-policy/ssdintel/<timestamp>/manifest.json
```

После первого backup все members идут full-send. После небольшого изменения source второй `Back up now` должен использовать `btrfs send -p` для members с прежним UUID; новый member идёт full-send.

На source side инвариант такой: explicit source — один retained parent в idle; whole source — максимум один parent на каждый physical member. Во время incremental операции old+current одного member могут временно сосуществовать, но unresolved recovery блокирует создание следующей snapshot для этого member до convergence.

Для `ssdintel` с `root + 105` Docker subvolumes это означает до 106 retained parent snapshots в stable state — по одному на member, а не 106 snapshots на каждую generation.

Обязательно выполните restore-test: откройте `manifest.json`, восстановите хотя бы один файл из `root` и один из nested member (если они есть), затем периодически тестируйте полный manifest-based restore на отдельном Btrfs target.

### 23.2. Restic

```bash
RESTIC=/mnt/INTELSSD/tools/restic
REPO=/mnt/user/BACKUPS/restic

$RESTIC -r "$REPO" snapshots --tag storage-policy
```

Передайте password тем же способом, которым он настроен в plugin, либо интерактивно.

Проверьте:

- появился новый snapshot;
- timestamp соответствует запуску;
- Storage Policy log не содержит ошибки;
- временные source snapshots после успешного restic run удалены.

### 23.3. Проверка важнее наличия файла

Для любого backend периодически делайте реальный restore-test отдельного файла/каталога. Наличие generation/snapshot доказывает только создание backup object, а не полную пригодность disaster-recovery процесса.

---

## 24. Восстановление данных

Проще всего восстанавливать с вкладки **Restore** (раздел 7.5): она восстанавливает выбранный бэкап целиком или одну папку в новую папку на любом пуле или диске и ничего не перезаписывает. Ниже — то же вручную. В любом случае сначала восстанавливайте в отдельное место, проверяйте данные, и только затем заменяйте live data.

### 24.1. Btrfs: восстановить отдельный файл

Legacy single-subvolume generation читается напрямую. Для whole generation top-level/root content находится в `root/`, а nested content — в `members/sv-<uuid>/`; соответствие member исходному path хранится в `manifest.json`.

Пример файла из root member:

```bash
cp -a   /mnt/disk6/BACKUPS/storage-policy/nvm/20260914-030000/root/path/to/file   /mnt/user/RESTORE/
```

### 24.2. Btrfs: восстановить explicit single subvolume

Legacy generation остаётся read-only received Btrfs subvolume. Её можно отправить на новый Btrfs pool:

```bash
mkdir -p /mnt/nvm/restore-staging
btrfs send /mnt/disk6/BACKUPS/storage-policy/appdata/20260914-030000   | btrfs receive /mnt/nvm/restore-staging
```

После проверки при необходимости создайте writable snapshot и только затем переключайте production path.

### 24.3. Btrfs: восстановить whole-filesystem generation

Whole generation восстанавливает **содержимое и subvolume topology**, но не является образом физического диска.

Детерминированный порядок:

1. остановить/quiesce сервисы, владеющие целевыми данными;
2. проверить `manifest.json` выбранной generation;
3. подготовить новый Btrfs filesystem и восстановить/copy `root` member;
4. отсортировать nested members по возрастанию глубины `relative_path` из manifest;
5. создать обычные parent directories для каждого nested path;
6. для каждого member восстановить соответствующий `members/sv-<uuid>` в записанный `relative_path` через Btrfs snapshot/send/receive или эквивалентную проверяемую процедуру;
7. убедиться, что **каждый** manifest member существует по ожидаемому path, затем проверить ownership/permissions и application-level данные;
8. только после проверки переключить сервисы на восстановленные данные.

Whole-filesystem backup **не восстанавливает автоматически**:

- partition table;
- исходный filesystem UUID;
- physical device topology;
- исходный Btrfs allocation/profile layout;
- qgroups;
- mount configuration Unraid.

То есть replacement storage сначала нужно создать/отформатировать/смонтировать, после чего вернуть в него filesystem content и subvolume topology из backup.

### 24.4. Restic: snapshots и безопасный restore

```bash
RESTIC=/mnt/INTELSSD/tools/restic
REPO=/mnt/user/BACKUPS/restic

$RESTIC -r "$REPO" snapshots --tag storage-policy
mkdir -p /mnt/user/RESTORE
$RESTIC -r "$REPO" restore <SNAPSHOT_ID> --target /mnt/user/RESTORE
```

### 24.5. Не восстанавливайте сразу поверх live appdata

Для Docker/VM/БД:

1. остановите соответствующий сервис;
2. восстановите в отдельное место;
3. сравните/проверьте;
4. сохраните текущую live-копию как rollback;
5. перенесите нужные данные;
6. проверьте ownership/permissions;
7. только после этого запускайте сервис.

### 24.6. Encryption и disaster recovery

**Btrfs send/receive:** Storage Policy не добавляет password/encryption. Доступность backup определяется доступностью/шифрованием самого array disk.

**Restic:** password является обязательной частью disaster recovery. Потеря password означает потерю возможности расшифровать repository.

---

## 25. Troubleshooting

### `native Unraid mover scheduler must be Disabled`

Причина: штатное расписание mover включено.

Исправление:

```text
Settings -> Scheduler -> Mover Settings
Mover schedule = Disabled
```

### `cache pool cached usage unavailable`

Проверьте точное имя `CACHE_POOL`, mount pool и наличие pool в Unraid `disks.ini`.

### `torrent host root must be a strict child`

Неверно:

```text
TORRENT_POOL=TORRENTSHDD
TORRENT_HOST_ROOT=/mnt/user/downloads
```

Верно:

```text
TORRENT_HOST_ROOT=/mnt/TORRENTSHDD/downloads
```

### `archive root is not ARRAY-only`

Проверьте share settings. `TORRENTS` не должен использовать cache/pool storage. Не используйте `/mnt/user0`.

### qBittorrent authentication failed

Проверьте WebUI URL, username/password, доступ с самого Unraid host и reverse-proxy path.

### Deluge has no online daemon host

Проверьте Deluge Web login, daemon connection, `DELUGE_HOST_ID` при ручном выборе и Online/Connected status.

### `Deluge torrent ... has no unambiguous content path`

Multi-file torrent имеет несколько top-level payload roots. Plugin намеренно пропускает его вместо угадывания source path.

### `Archive destination or staging exists`

Плагин не overwrites существующий destination. В 2026.09.04.5 обычный re-add того же hash больше не должен зацикливаться на старом final: если stale `done` marker распознан как новый lifecycle и старый archive всё ещё занимает исходное имя, новый archive получает timestamped collision-safe filename. Если collision всё равно возникает, проверьте manual files/symlinks, hidden `.storage-policy-partial-*` и persistent marker для hash.

### `Archive marker ... ambiguous`

Это fail-safe после crash/collision. Проверьте source, stage payload, final и JSON marker. Не удаляйте одновременно source/staging/marker без понимания transaction state.

### `its source is kept until the torrents sharing it are archived too`

Это нормальная защита shared/cross-seed (ожидание, не ошибка). До `rsync` incomplete overlapping peer также блокирует копирование, чтобы общий payload не менялся во время archive. После финализации archive final текущего torrent уже может существовать, но исходный payload всё ещё нужен другому torrent ID. Дождитесь, пока peer тоже станет eligible и будет архивирован, либо разберите его lifecycle вручную. Не удаляйте source только ради перевода marker в `done`. Stale `finalized` peer marker без реального final не считается доказательством безопасного cleanup.

### Torrent source/archive rejected because of nested mount

Проверьте `findmnt --target <path>` и `findmnt -R --target <path>`. Payload должен находиться на той же mountpoint, что и `TORRENT_HOST_ROOT`, а final/staging — на той же mountpoint, что и `TORRENT_ARCHIVE_ROOT`. Сам source и любой nested/bind mount внутри directory payload намеренно запрещены до `rsync`/destructive cleanup.

### Orphan torrent transaction после удаления torrent из клиента

Незавершённые `copying`, `pending` или `finalized` marker’ы сканируются независимо от текущего `client list`. Если marker безопасно верифицируется, `ready-count` считает его pending work и следующий scheduler/manual `archive-ready` продолжает recovery даже если torrent уже удалён из qBittorrent/Deluge. Не удаляйте marker/staging вручную, пока не проверили его state и пути.

### `Btrfs backup root must be a strict child of a cached Unraid Data disk`

Используйте путь вида:

```text
/mnt/disk5/BACKUPS/storage-policy
```

а не `/mnt/user/...`, pool path или сам `/mnt/disk5`.

Убедитесь, что `disk5` действительно является array **Data** disk в cached Unraid state.

### `Btrfs backup disk is not mounted as btrfs`

Выбранный `diskN` не Btrfs. Для `btrfs-send` destination filesystem должна быть Btrfs; иначе выберите другой data disk или используйте restic backend.

### `Btrfs backup disk must be mounted at the top-level subvolume`

Проверьте:

```bash
findmnt -n -o TARGET,FSTYPE,FSROOT --target /mnt/disk5
```

Для поддерживаемого target `TARGET` должен быть `/mnt/disk5`, `FSTYPE=btrfs`, `FSROOT=/`.

### `Btrfs backup root crosses a nested mount point`

Внутри выбранного `/mnt/diskN/...` находится отдельный mount. Storage Policy намеренно запрещает такой target, потому что физический destination перестаёт однозначно совпадать с выбранным array data disk.

### `Btrfs backup target is not initialized or safe`

Выполните `Prepare folder`, затем `Check folder`. Если target уже содержит данные, **не очищайте его автоматически**: проверьте marker, ownership/modes и структуру вручную.

Для корня `/mnt/diskN/ИМЯ` (корень user share) владелец и права самого корня не проверяются; для более глубокого корня он должен быть root-owned без записи для group/others (`chown root:root`, `chmod 0700`).

### `Btrfs backup source history directory is not root-owned or is writable by others`

Каталог `BTRFS_BACKUP_ROOT/<source>` принадлежит не root или доступен на запись group/others. Плагин не принимает generations в такой каталог. Проверьте, кто его менял; если содержимое — ваши generations, верните `chown root:root` и `chmod 0755`.

Ожидается marker:

```text
.storage-policy-btrfs-backup
```

с форматом Storage Policy и private `.storage-policy` namespace.

### `refusing to adopt non-empty uninitialized Btrfs backup root`

Каталог непустой, но не имеет валидного marker Storage Policy. Это защита от случайного использования чужого каталога. Выберите пустой dedicated path либо вручную разберите содержимое.

### Btrfs transaction/recovery error

Проверьте:

```text
/boot/config/plugins/storage.policy/state/btrfs-send/transactions/
/boot/config/plugins/storage.policy/state/btrfs-send/parents/
<BTRFS_BACKUP_ROOT>/.storage-policy/incoming/
<BTRFS_BACKUP_ROOT>/<source>/
```

Не удаляйте transaction JSON до понимания, какой source snapshot/staging/final реально существует. Неоднозначное состояние намеренно fail-closed.

### `stale snapshot cleanup failed in reserved namespace`

Посмотрите:

```text
/mnt/<POOL>/.snapshots/storage.policy/
```

Unknown object, symlink, обычный directory или traversal error останавливают cleanup. Также проверьте owner/mode `.snapshots` и `.snapshots/storage.policy`.

### `failed to retire both previous and new Btrfs source snapshots`

Btrfs отказался удалить старый incremental parent и затем также отказался удалить новый current snapshot. Storage Policy оставляет transaction unresolved и **не создаёт третий snapshot** на следующем запуске: recovery повторяется до устранения причины. Проверьте `btrfs subvolume show/delete`, mount state и kernel/Btrfs errors. После восстановления delete recovery должен вернуться к одному retained parent.

### `orphan Btrfs transaction for unconfigured source ... requires manual review`

Source был удалён/переименован в настройках во время незавершённой transaction. Обычный завершённый parent для удалённого source retire’ится автоматически, но активную transaction plugin намеренно не удаляет. Сверьте transaction JSON, source snapshot, staging/final generation и только после этого решайте судьбу state вручную.

### `restic executable not found`

Нажмите `Install/update restic` или проверьте `RESTIC_BIN`.

### `restic password is not configured`

Настройте inline password или password file.

### Restic target инициализирован, но `Check folder` fails

Проверьте password, repository path, ARRAY-only share и что repository действительно был `restic init`.

### `one or more backup sources are not valid/safe Btrfs sources`

Для каждого source:

```bash
btrfs subvolume show /mnt/NVM/appdata
btrfs subvolume list -o /mnt/NVM/appdata
findmnt -R --target /mnt/NVM/appdata
```

Путь должен быть реальным subvolume, а не обычным directory. Source должен находиться на той же mountpoint, что и корень его `/mnt/<POOL>`; отдельный bind/submount самого source отклоняется. `subvolume list -o` не должен показывать вложенные subvolumes, а `findmnt -R` не должен показывать отдельные mountpoints внутри source. Если вложенный subvolume нужно резервировать, добавьте его отдельным source entry.

### Manual job = stale

Manual-job status остался `running`, но lock больше не занят. Проверьте Log/syslog. Следующая manual operation может выполняться, но причину abnormal exit стоит выяснить.

### ARRAY раскручивается чаще ожидаемого

Проверьте штатный mover schedule, Mover Tuning, другие plugins/containers, torrent archives, `MAX_BACKUP_AGE_HOURS` и регулярную активность самого ARRAY.

Storage Policy сознательно будит ARRAY при forced backup либо когда другая текущая операция уже требует ARRAY.

---

### `lsetxattr ... No space left on device` при backup

До 2026.12.12 так падал инкрементальный приём, когда менялся большой xattr (Wine `user.wine.sd`). Начиная с 2026.12.12 поток проходит через фильтр (раздел 11.15). Если ошибка повторяется, проверьте свободное место на диске назначения.

### `Could not create subvolume: Text file busy`

В subvolume источника есть активный swap-файл. Начиная с 2026.12.12 такие subvolume пропускаются автоматически. Если swap-файл лежит прямо в корне пула, перенесите его в отдельный subvolume (`btrfs subvolume create /mnt/<pool>/swap`).

### Backup одного источника падает, остальные продолжают

Это ожидаемое поведение с 2026.12.12. Причина видна в Overview (под источником), в уведомлении `Backup failed`, в `logs/last-failed-backup.log`. После исправления причины следующий прогон сначала досылает незавершённую генерацию, затем делает новую.

## 26. Password и config security

Persistent config:

```text
/boot/config/plugins/storage.policy/storage.policy.cfg
```

Mode:

```text
0600
```

Directory:

```text
0700
```

WebGUI values при сохранении записываются как:

```text
b64:<base64>
```

Это делается, чтобы shell metacharacters и special characters оставались данными, а не исполняемым конфигом.

Config parser **не source/eval'ит** файл.

Но Base64:

- не скрывает secret криптографически;
- любой root с доступом к flash сможет его декодировать.

Для restic это особенно важно: храните внешнюю копию password.

---

## 27. Notifications

Storage Policy использует стандартный Unraid notification script.

Типовые уведомления:

- cache policy failed;
- torrent pool nearly full;
- torrent emergency action failed;
- torrent pool state unavailable;
- torrent client state unavailable;
- torrent archive failed;
- backup failed.

Одинаковые alerts подавляются по key на:

```text
NOTIFY_COOLDOWN_SECONDS
```

Default:

```text
1800 s = 30 min
```

`0` фактически отключает cooldown.

---

## 28. Обновление

Новая версия PLG сохраняет:

```text
storage.policy.cfg
state/
```

Рекомендуемый порядок:

1. убедиться, что manual job не выполняется;
2. дождаться завершения mover;
3. желательно временно `General → Automation = Off`;
4. установить новый `storage.policy.plg`;
5. открыть WebGUI и проверить выбранный `Backup backend`;
6. выполнить `Run diagnostics`;
7. выполнить `Check folder`;
8. проверить Status и Log;
9. снова включить automation.

Installer использует locks и не должен обновлять package во время активной maintenance operation.

### 28.1. Upgrade с версии до backend selection

Если старый persistent config не содержит `BACKUP_BACKEND`, install script добавляет:

```ini
BACKUP_BACKEND="restic"
```

Это специально сохраняет прежнее поведение. **Обновление версии не переводит существующий restic backup на Btrfs send автоматически.**

Чтобы перейти на Btrfs send/receive:

1. оставить старый restic repository как независимую историю;
2. выбрать `btrfs-send`;
3. настроить и `Prepare folder` на Btrfs data disk;
4. `Check backup sources` + `Check folder`;
5. выполнить первый и второй ручные backups;
6. только затем считать новый backend рабочим.

---

## 29. Удаление

Предпочтительно удалить плагин через Unraid `Plugins` WebGUI.

При uninstall удаляются:

- live plugin files;
- runtime files;
- cron entry;
- installed package.

Намеренно сохраняются:

```text
/boot/config/plugins/storage.policy/storage.policy.cfg
/boot/config/plugins/storage.policy/state/
```

То есть reinstall восстанавливает прежние настройки и transaction/backup state.

Не удаляются автоматически:

- archived torrent data;
- restic repository;
- Btrfs received generations на `BTRFS_BACKUP_ROOT`;
- retained Btrfs source parent snapshot, если он остался частью корректной incremental state.

### 29.1. Полный reset

Только если вы действительно хотите забыть все настройки и operational state:

1. uninstall plugin;
2. убедитесь, что никаких recovery operations не требуется;
3. отдельно решите судьбу Btrfs incremental parents/transactions и torrent markers;
4. удалите config/state:

```bash
rm -rf /boot/config/plugins/storage.policy
```

> Удаление `state/torrent-archived` снимает crash/repeat protection уже известных torrent lifecycles. Обычный re-add того же hash при повторно появившемся source с 2026.09.04.5 распознаётся автоматически и не требует ручного удаления `done` marker. Удаление `state/btrfs-send` разрывает знание plugin о текущих incremental parent pairs. Делайте полный reset только осознанно.

Backup data на ARRAY при полном config reset автоматически не удаляется.

---

## 30. Все default-настройки

```ini
ENABLED="no"
CONTROLLER_INTERVAL_MINUTES="5"

CACHE_ENABLED="yes"
CACHE_POOL="SSD"
CACHE_THRESHOLD_PERCENT="50"
CACHE_CHECK_INTERVAL_MINUTES="60"

TORRENT_ENABLED="yes"
TORRENT_CLIENT="qbittorrent"
TORRENT_URL="http://127.0.0.1:8080"
TORRENT_USERNAME="admin"
TORRENT_PASSWORD=""
DELUGE_HOST_ID=""
TORRENT_POOL="TORRENTSHDD"
TORRENT_CONTAINER_ROOT="/downloads"
TORRENT_HOST_ROOT="/mnt/TORRENTSHDD/downloads"
TORRENT_ARCHIVE_ROOT="/mnt/user/TORRENTS"
TORRENT_REQUIRED_RATIO="1.0"
TORRENT_MAX_SEEDING_DAYS="7"
TORRENT_CHECK_INTERVAL_MINUTES="5"
TORRENT_EMERGENCY_PERCENT="85"
TORRENT_EMERGENCY_ACTION="pause-incomplete"
TORRENT_ARCHIVE_PRESERVE_CATEGORY="yes"

BACKUP_ENABLED="no"
BACKUP_BACKEND="btrfs-send"
BTRFS_BACKUP_ROOT=""
MIN_BACKUP_INTERVAL_HOURS="24"
MAX_BACKUP_AGE_HOURS="168"
PRUNE_INTERVAL_HOURS="168"
BACKUP_SOURCES="nvm-appdata|/mnt/NVM/appdata;nvm-domains|/mnt/NVM/domains;nvm-system|/mnt/NVM/system;intel-configs|/mnt/INTELSSD/configs"
RESTIC_BIN="/mnt/INTELSSD/tools/restic"
RESTIC_REPOSITORY="/mnt/user/BACKUPS/restic"
RESTIC_PASSWORD=""
RESTIC_PASSWORD_FILE=""
PRE_BACKUP_HOOK=""
POST_BACKUP_HOOK=""
KEEP_DAILY="7"
KEEP_WEEKLY="8"
KEEP_MONTHLY="12"
KEEP_YEARLY="3"

NOTIFY_COOLDOWN_SECONDS="1800"
```

> Fresh-install default backend — `btrfs-send`, но сама backup policy по умолчанию выключена (`BACKUP_ENABLED=no`) и `BTRFS_BACKUP_ROOT` намеренно пуст. Сначала выберите/инициализируйте target, затем включите Backup policy. Это также гарантирует, что незаполненный backup target не блокирует Apply других настроек.

---

## 31. Файлы и каталоги плагина

| Path | Назначение |
|---|---|
| `/usr/local/emhttp/plugins/storage.policy/` | live plugin code |
| `/usr/local/emhttp/plugins/storage.policy/docs/BTRFS-BACKUP.md` | краткая встроенная документация Btrfs backend |
| `/usr/local/emhttp/plugins/storage.policy/docs/Documentation-RU.md` | полная русская документация текущей версии |
| `/boot/config/plugins/storage.policy/storage.policy.cfg` | persistent settings, mode `0600` |
| `/boot/config/plugins/storage.policy/storage.policy.cron` | persistent cron fragment |
| `/boot/config/plugins/storage.policy/state/` | persistent operational state |
| `/boot/config/plugins/storage.policy/state/torrent-archived/` | torrent archive transaction/done markers |
| `/boot/config/plugins/storage.policy/state/btrfs-send/parents/` | legacy single-subvolume parent metadata |
| `/boot/config/plugins/storage.policy/state/btrfs-send/transactions/` | legacy single-subvolume transactions |
| `/boot/config/plugins/storage.policy/state/btrfs-send/whole/<source>/parents/` | whole-source per-member parent metadata |
| `/boot/config/plugins/storage.policy/state/btrfs-send/whole/<source>/transaction/` | whole-source crash-recovery transaction |
| `/var/tmp/storage.policy/` | runtime/log/cadence state |
| `/var/run/storage.policy/` | controller/manual job locks |
| `/var/tmp/storage.policy/storage-policy.log` | plugin action log |
| `/var/run/mover.pid` | native Unraid mover PID guard |
| `/mnt/<POOL>/.snapshots/storage.policy/` | plugin-owned source snapshot namespace |
| `<BTRFS_BACKUP_ROOT>/.storage-policy/` | Btrfs receive internal staging/metadata namespace |
| `<BTRFS_BACKUP_ROOT>/<source>/<timestamp>/` | legacy received subvolume или atomic whole generation (`manifest.json`, `root`, `members/`) |

---

## 32. Рекомендуемая ежедневная эксплуатация

При нормальной работе от администратора ничего не требуется.

Периодически проверяйте:

- Status не показывает постоянные errors/unknown;
- mover scheduler остаётся Disabled;
- backup age не превышает ожидаемый максимум;
- notification agents Unraid работают;
- archive target и backup target имеют достаточно места;
- torrent pool не живёт постоянно около emergency threshold.

Для Btrfs backend периодически проверяйте новые generations. Для explicit source в idle остаётся один current parent; для whole source — максимум один parent на каждый physical member. Old+current одного member допустимы только временно во время incremental transaction/recovery; новая snapshot chain не должна бесконтрольно накапливаться.

Для restic проверяйте свежие `restic snapshots`.

Раз в некоторое время полезно выполнять:

```text
Run diagnostics
Test backup target
```

И обязательно делайте **restore-test**, а не только preflight. Для restic более тяжёлый `restic check` можно выполнять отдельно по собственной maintenance policy, учитывая длительную активность ARRAY.

---

## 33. Чек-лист рабочей конфигурации

### Unraid

- [ ] Unraid >= 7.2.1
- [ ] Mover schedule = Disabled
- [ ] Mover Tuning не запускает mover самостоятельно

### Cache

- [ ] `CACHE_POOL` существует
- [ ] threshold выбран
- [ ] shares имеют правильные Primary/Secondary и mover direction
- [ ] Minimum Free Space настроен

### Torrent

- [ ] torrent pool mounted
- [ ] client Web API доступен
- [ ] `Test torrent client` успешен
- [ ] container root соответствует host root
- [ ] host root расположен непосредственно под `/mnt/<TORRENT_POOL>/`
- [ ] torrent payload paths не находятся на nested/bind mounts относительно host root
- [ ] archive share ARRAY-only и final/staging не пересекают nested mount
- [ ] cross-seed/shared payload тест (если используется) не запускает rsync при incomplete overlapping peer и не удаляет source до готовности всех peers
- [ ] тестовый archive успешно проверен

### Backup — общая часть

- [ ] source mode выбран осознанно: `/mnt/pool` для whole-filesystem либо `/mnt/pool/subvolume` для explicit subvolume
- [ ] whole source смонтирован как Btrfs top-level (`FSROOT=/`); nested mounts либо являются каноническими members того же Btrfs filesystem, либо отсутствуют
- [ ] explicit subvolume source не содержит nested Btrfs subvolumes или nested/bind mounts
- [ ] whole source с restic не используется; `/mnt/pool` требует `btrfs-send`
- [ ] `Check backup sources` успешен
- [ ] hooks существуют/executable либо оставлены пустыми
- [ ] `MIN_BACKUP_INTERVAL_HOURS <= MAX_BACKUP_AGE_HOURS`

### Если backend = Btrfs send/receive

- [ ] выбран конкретный Btrfs ARRAY Data disk
- [ ] `/mnt/diskN` смонтирован как Btrfs с `FSROOT=/`
- [ ] **Backup destination** (`BTRFS_BACKUP_ROOT`) — dedicated strict child `/mnt/diskN/...`
- [ ] `Prepare folder` успешен
- [ ] `Check folder` успешен
- [ ] первый `Back up now` создал full generation
- [ ] второй `Back up now` после изменения source успешно завершился
- [ ] в idle на source side остался максимум один retained parent **на каждый physical member** whole source либо один на explicit source
- [ ] при удалении/переименовании или изменении path тестового source старый retained parent retire’ится, если нет активной transaction
- [ ] при смене `BTRFS_BACKUP_ROOT` следующая generation начинается full-send без старого `-p` parent
- [ ] тестовый файл прочитан/восстановлен из received generation

### Если backend = restic

- [ ] restic установлен
- [ ] password сохранён также вне сервера
- [ ] repository ARRAY-only
- [ ] `Prepare folder` успешен
- [ ] `Check folder` успешен
- [ ] первый `Back up now` успешен
- [ ] snapshot виден в `restic snapshots`
- [ ] выполнен тестовый `restic restore`

### Финал

- [ ] `Run diagnostics` = pass
- [ ] Log без unresolved errors
- [ ] только после этого `General → Automation = On`

---

## 34. Краткая модель безопасности данных

### Cache path

Storage Policy только запускает **штатный mover**. Безопасность и направление файлов определяет Unraid share configuration.

### Torrent path

Это destructive workflow относительно staging source, но source удаляется только после transaction stages, подтверждённого copy/finalization и повторной проверки pause. При двусмысленном recovery state plugin предпочитает остановку automatic cleanup.

### Backup source path

Live source не удаляется. Storage Policy работает с read-only snapshots в reserved namespace.

Stale source cleanup выполняется только после полной проверки namespace. Для `btrfs-send` текущий incremental parent и snapshots, принадлежащие активной transaction, являются persistent и не считаются stale.

### Btrfs destination path

Автоматически удаляются только:

- exact transaction-owned staging subvolumes, когда ownership/state доказаны;
- expired final generations, выбранные retention после полной validation history.

Final generation не overwrites существующую. Unknown objects/symlinks/traversal errors останавливают destructive phase.

### Restic destination path

Старые repository objects удаляются только через `restic forget ... --prune` по retention policy. Repository зашифрован restic password.

### Главный принцип

Плагин оптимизирует **когда** обращаться к ARRAY, но не должен превращать экономию spin-up в риск silent overwrite или silent data deletion. Поэтому collision/unknown-state ситуации часто завершаются ошибкой и требуют ручной проверки.

---

## 35. Внешние справочные материалы

- Unraid Plugins: `https://docs.unraid.net/unraid-os/using-unraid-to/customize-your-experience/plugins/`
- Unraid 7.2.1 release notes: `https://docs.unraid.net/unraid-os/release-notes/7.2.1/`
- Unraid Shares / Mover: `https://docs.unraid.net/unraid-os/using-unraid-to/manage-storage/shares/`
- Btrfs subvolume documentation: `https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html`
- Btrfs send documentation: `https://btrfs.readthedocs.io/en/latest/btrfs-send.html`
- Btrfs receive documentation: `https://btrfs.readthedocs.io/en/latest/btrfs-receive.html`
- restic documentation: `https://restic.readthedocs.io/`

---

**Конец документа.**
