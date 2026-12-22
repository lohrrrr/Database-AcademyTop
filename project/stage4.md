
# Этап 4. Физическое проектирование (PostgreSQL)

**Тема 11:** Складской учёт интернет-магазина

-   **Вход:** логическая схема Этапа 3 — **12 таблиц в 3NF** (`categories`, `products`, `warehouses`, `cells`, `stock`, `orders`, `order_items`, `shipments`, `shipment_items`, `transfers`, `transfer_items`, `write_offs`).
-   **Цель этапа:** конкретизировать абстрактные типы данных до типов **PostgreSQL**, спроектировать индексы строго под частые запросы из Этапа 1 (проверка остатков по SKU ≤ 25 мс, резервирование ≤ 150 мс, поиск ячейки по штрихкоду для ТСД ≤ 50 мс, отчёты по дефициту и списаниям), а также определить стратегии хранения, `fillfactor` и партиционирования. Структура схемы из Этапа 3 не изменяется.

## 1. Физическая схема БД (таблицы, типы PostgreSQL, ограничения и индексы)

### Таблица `categories` (Категория) — справочник

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `INTEGER GENERATED ALWAYS AS IDENTITY` | `PK` |
| `name` | `VARCHAR(100)` | `NOT NULL`, `UNIQUE` |
| `parent_id` | `INTEGER` | `NULL` допустим; `FK -> categories(id) ON UPDATE CASCADE ON DELETE RESTRICT` |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто): ссылочная целостность и поиск категории по ключу.
-   `UNIQUE (name)` — B-tree UNIQUE (авто): контроль уникальности названий разделов.
-   Дополнительные индексы не нужны: в справочнике ~150–300 строк, планировщик эффективнее выполнит `Seq Scan`.

### Таблица `products` (Товар)

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `INTEGER GENERATED ALWAYS AS IDENTITY` | `PK` |
| `sku` | `VARCHAR(50)` | `NOT NULL`, `UNIQUE` (Б1) |
| `barcode` | `VARCHAR(13)` | `NOT NULL`, `UNIQUE` (Б1) |
| `name` | `VARCHAR(255)` | `NOT NULL` |
| `category_id` | `INTEGER` | `NOT NULL`; `FK -> categories(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `min_stock` | `INTEGER` | `NOT NULL`, `DEFAULT 0`, `CHECK (min_stock >= 0)` |
| `price` | `NUMERIC(12,2)` | `NOT NULL`, `CHECK (price > 0)` (Б4) |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто): ссылочная целостность.
-   `UNIQUE (sku)` — B-tree UNIQUE (авто): мгновенный поиск товара по артикулу (Б1).
-   `UNIQUE (barcode)` — B-tree UNIQUE (авто): поиск адреса хранения по штрихкоду для ТСД ≤ 50 мс (Б1).
-   `idx_products_category_name (category_id, name)` — составной B-tree: каталог «товары категории X с сортировкой по названию» (покрывает и фильтр, и `ORDER BY`).
-   `idx_products_lower_name (lower(name))` — B-tree по выражению: регистронезависимый поиск товара по префиксу названия на витрине.

### Таблица `warehouses` (Склад) — справочник

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `SMALLINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `name` | `VARCHAR(100)` | `NOT NULL`, `UNIQUE` |
| `address` | `VARCHAR(255)` | `NOT NULL` |
| `is_active` | `BOOLEAN` | `NOT NULL`, `DEFAULT true` |

**Индексы:**

-   `PK (id)` и `UNIQUE (name)` — B-tree UNIQUE (авто). Дополнительных индексов не требуется: складов 3–8 шт., любые выборки проходят сканом быстрее индекса.

### Таблица `cells` (Ячейка хранения) — слабая сущность

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `INTEGER GENERATED ALWAYS AS IDENTITY` | `PK` |
| `warehouse_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `zone` | `VARCHAR(20)` | `NOT NULL` |
| `rack` | `VARCHAR(20)` | `NOT NULL` |
| `shelf` | `VARCHAR(20)` | `NOT NULL` |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто): ссылочная целостность.
-   `UNIQUE (warehouse_id, zone, rack, shelf)` — составной B-tree UNIQUE (авто): идентификация ячейки внутри склада и поиск по адресу при приёмке/инвентаризации.

### Таблица `stock` (Остаток товара)

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `product_id` | `INTEGER` | `NOT NULL`; `FK -> products(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `warehouse_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `cell_id` | `INTEGER` | `NULL` допустим; `FK -> cells(id) ON UPDATE CASCADE ON DELETE SET NULL` |
| `quantity` | `INTEGER` | `NOT NULL`, `DEFAULT 0`, `CHECK (quantity >= 0)` (Б2) |
| `reserved` | `INTEGER` | `NOT NULL`, `DEFAULT 0`, `CHECK (reserved >= 0 AND reserved <= quantity)` (Б3) |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `UNIQUE (product_id, warehouse_id, cell_id)` — составной B-tree UNIQUE (авто): защита от дублирования строк остатка для одного товара в одной ячейке; **Примечание:** для корректного контроля уникальности при `cell_id IS NULL` в PostgreSQL 15+ используется модификатор `NULLS NOT DISTINCT`.
-   `idx_stock_wh_product (warehouse_id, product_id) INCLUDE (quantity, reserved)` — покрывающий B-tree: самый частый запрос витрины (~150 000 в день) «проверка доступного остатка по SKU на складе» и сводная ведомость по складу выполняются через _Index-Only Scan_ за < 25 мс.
-   `idx_stock_cell (cell_id) WHERE cell_id IS NOT NULL` — частичный B-tree: быстрая инвентаризация конкретной ячейки и проверка ссылок при `ON DELETE SET NULL`.

### Таблица `orders` (Заказ)

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `order_number` | `VARCHAR(30)` | `NOT NULL`, `UNIQUE` |
| `warehouse_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT now()` |
| `status` | `VARCHAR(20)` | `NOT NULL`, `DEFAULT 'created'`, `CHECK (status IN ('created', 'in_progress', 'packed', 'shipped', 'cancelled'))` |
| `customer_name` | `VARCHAR(200)` | `NOT NULL` |

**Индексы:**

-   `PK (id)` и `UNIQUE (order_number)` — B-tree UNIQUE (авто): поиск заказа по номеру с витрины.
-   `idx_orders_wh_active (warehouse_id, created_at) WHERE status IN ('created', 'in_progress', 'packed')` — частичный B-tree: мгновенная выборка очереди сборки и отгрузки для кладовщиков (индекс содержит только незавершённые заказы).
-   `idx_orders_created_at (created_at)` — B-tree: отчёты за период и сортировка по дате.

### Таблица `order_items` (Позиция заказа) — промежуточная таблица M:N

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `order_id` | `BIGINT` | `NOT NULL`; `FK -> orders(id) ON UPDATE CASCADE ON DELETE CASCADE` |
| `product_id` | `INTEGER` | `NOT NULL`; `FK -> products(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `quantity` | `INTEGER` | `NOT NULL`, `CHECK (quantity > 0)` (Б7) |
| `price` | `NUMERIC(12,2)` | `NOT NULL`, `CHECK (price > 0)` (Б4) |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `UNIQUE (order_id, product_id)` — составной B-tree UNIQUE (авто): закрывает и уникальность позиции в заказе, и быстрый поиск всех строк конкретного заказа (а также необходим для `ON DELETE CASCADE`).
-   `idx_order_items_product (product_id)` — B-tree: для аналитического отчёта по оборачиваемости номенклатуры и проверки FK при удалении товара.

### Таблица `shipments` (Поставка)

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `supplier_name` | `VARCHAR(200)` | `NOT NULL` |
| `warehouse_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `arrived_at` | `TIMESTAMPTZ` | `NULL` допустим |
| `status` | `VARCHAR(20)` | `NOT NULL`, `DEFAULT 'expected'`, `CHECK (status IN ('expected', 'arrived', 'cancelled'))` |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `idx_shipments_expected (warehouse_id, status) WHERE status = 'expected'` — частичный B-tree: список ожидаемых машин поставщиков на складе приёмки.

### Таблица `shipment_items` (Строка поставки) — промежуточная таблица M:N

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `shipment_id` | `BIGINT` | `NOT NULL`; `FK -> shipments(id) ON UPDATE CASCADE ON DELETE CASCADE` |
| `product_id` | `INTEGER` | `NOT NULL`; `FK -> products(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `quantity` | `INTEGER` | `NOT NULL`, `CHECK (quantity > 0)` (Б7) |
| `cost` | `NUMERIC(12,2)` | `NOT NULL`, `CHECK (cost > 0)` (Б4) |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `UNIQUE (shipment_id, product_id)` — составной B-tree UNIQUE (авто): поиск строк накладной при приёмке и поддержка `ON DELETE CASCADE`.

### Таблица `transfers` (Перемещение)

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `source_wh_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `target_wh_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `status` | `VARCHAR(20)` | `NOT NULL`, `DEFAULT 'created'`, `CHECK (status IN ('created', 'in_transit', 'received', 'cancelled'))` |
| `moved_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT now()` |

_Ограничение уровня таблицы:_ `CHECK (source_wh_id <> target_wh_id)` (Б5).

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `idx_transfers_in_transit (target_wh_id) WHERE status = 'in_transit'` — частичный B-tree: быстрая выборка ожидаемых рейсов перемещения на складе-получателе.

### Таблица `transfer_items` (Строка перемещения) — промежуточная таблица M:N

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `transfer_id` | `BIGINT` | `NOT NULL`; `FK -> transfers(id) ON UPDATE CASCADE ON DELETE CASCADE` |
| `product_id` | `INTEGER` | `NOT NULL`; `FK -> products(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `quantity` | `INTEGER` | `NOT NULL`, `CHECK (quantity > 0)` (Б7) |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `UNIQUE (transfer_id, product_id)` — составной B-tree UNIQUE (авто): выборка спецификации перемещения и поддержка `ON DELETE CASCADE`.

### Таблица `write_offs` (Списание)

| Колонка | Тип PostgreSQL | Ограничения |
| --- | --- | --- |
| `id` | `BIGINT GENERATED ALWAYS AS IDENTITY` | `PK` |
| `warehouse_id` | `SMALLINT` | `NOT NULL`; `FK -> warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `product_id` | `INTEGER` | `NOT NULL`; `FK -> products(id) ON UPDATE CASCADE ON DELETE RESTRICT` |
| `quantity` | `INTEGER` | `NOT NULL`, `CHECK (quantity > 0)` (Б7) |
| `reason` | `VARCHAR(255)` | `NOT NULL` |
| `created_at` | `TIMESTAMPTZ` | `NOT NULL`, `DEFAULT now()` |

**Индексы:**

-   `PK (id)` — B-tree UNIQUE (авто).
-   `idx_write_offs_wh_date (warehouse_id, created_at)` — составной B-tree: аналитический отчёт по списаниям за квартал в разрезе склада (время ≤ 10 с).

## 2. Обоснование выбора типов данных и индексов

### Выбор типов PostgreSQL

| Колонка / группа | Выбранный тип | Обоснование |
| --- | --- | --- |
| **Цены и стоимость (`price`, `cost`)** | `NUMERIC(12,2)` (не `FLOAT`/`REAL`) | Точная десятичная арифметика без накопления двоичной погрешности при суммировании чеков и накладных. Точность 12 знаков с 2 знаками после запятой покрывает суммы до ~10 млрд. |
| **Артикул и штрихкод (`sku`, `barcode`)** | `VARCHAR(50)` и `VARCHAR(13)` (не `BIGINT`) | Артикулы содержат буквенные префиксы и дефисы, а штрихкоды EAN-13 могут начинаться с нуля — числовой тип исказит идентификаторы и потеряет ведущие нули. |
| **Ключи складов (`warehouses.id`, `warehouse_id`)** | `SMALLINT` (2 байта) | Складов от 3 до 8 (с запасом до 32 767). Экономит место в таблицах на миллионы строк (`stock`, `orders`, `shipments`, `transfers`, `write_offs`). |
| **Ключи транзакционных таблиц (`orders`, `order_items`, `stock`, `shipments`, `transfers`, `write_offs`)** | `BIGINT GENERATED ALWAYS AS IDENTITY` | Стандарт SQL (надёжнее `SERIAL`), исключает риск исчерпания диапазона `INTEGER` при многолетнем росте объёмов (более 3,3 млн строк заказов за 5 лет). |
| **Даты и время операций (`created_at`, `arrived_at`, `moved_at`)** | `TIMESTAMPTZ` (8 байт) | В отличие от `DATE`, фиксирует точное время операций с точностью до секунды (важно для хронологии сборки и отгрузки заказов) и корректно работает с часовыми поясами (UTC). |
| **Статусы документов (`status`)** | `VARCHAR(20)` + `CHECK IN (...)` (не `ENUM`) | Наборы статусов могут расширяться. Изменить `CHECK` проще и безопаснее, чем выполнять `ALTER TYPE` с блокировками. |
| **Флаг активности (`is_active`)** | `BOOLEAN` (1 байт) | Логический тип напрямую поддерживается условиями `WHERE` и индексами. |
| **Текстовые описания (`name`, `address`, `reason`)** | `VARCHAR(n)` | В PostgreSQL по производительности идентичен `TEXT`, но явный предел `n` документирует бизнес-ограничения длины. |

### Матрица индексирования: «запрос — индекс — эффект — цена»

| Запрос из ТЗ (Этап 1) | Индекс | Эффект | Цена |
| --- | --- | --- | --- |
| Проверка доступного остатка по SKU на складе (~150 000 в день, ≤ 25 мс) | `stock(warehouse_id, product_id) INCLUDE (quantity, reserved)` | _Index-Only Scan_ за < 5 мс без чтения таблицы | Замедление `UPDATE` остатков при резервировании и доп. место (~25% от `stock`) |
| Поиск адреса ячейки по штрихкоду для ТСД (~4 000 в день, ≤ 50 мс) | `products(barcode)` (UNIQUE авто) + `stock(product_id, warehouse_id, cell_id)` | Мгновенный поиск за O(log n) по B-tree | Нулевая доп. цена — индексы созданы автоматически для `UNIQUE` |
| Каталог «товары категории X» с сортировкой по названию | `products(category_id, name)` | Закрывает и фильтрацию, и `ORDER BY` за один проход | Незначительная цена: каталог обновляется редко |
| Поиск товара по названию на витрине | `products(lower(name))` | Регистронезависимый поиск по префиксу без `Seq Scan` | ~10–15% размера `products` |
| Очередь сборки и отгрузки заказов на складе | `orders(warehouse_id, created_at) WHERE status IN (...)` | Крошечный частичный индекс по активным заказам | Минимальная: завершённые заказы автоматически выпадают из индекса |
| Квартальный отчёт по списаниям (≤ 10 с) | `write_offs(warehouse_id, created_at)` | Диапазонный скан по дате для конкретного склада | Стандартная цена B-tree при редкой вставке актов |
| Ожидаемые поставки и рейсы перемещений | `shipments(warehouse_id, status) WHERE status = 'expected'`, `transfers(target_wh_id) WHERE status = 'in_transit'` | Быстрый поиск открытых документов приёмки | Почти нулевая — в индексе только активные рейсы |

## 3. Стратегии хранения и масштабирования

-   **Партиционирование:** метод `RANGE` по месяцам или годам колонки `created_at` для таблиц `orders` и `order_items` (при этом ключ партиционирования должен входить в `PK`/`UNIQUE`).
    -   _Порог применимости:_ при прогнозируемом объёме **180 тыс. заказов (540 тыс. строк) за 1 год** и **1,1 млн заказов (3,3 млн строк) за 5 лет** все запросы закрываются индексами за миллисекунды. Партиционирование на текущих объёмах является избыточным и зафиксировано как **стратегия на рост** при превышении порога ~50–100 млн строк (для удобного отчуждения старых архивов).
-   **Fillfactor (заполнение страниц для HOT-обновлений):** в таблицах **`stock`** (частое обновление `reserved` и `quantity`) и **`orders`** (частые смены статусов `created -> in_progress -> packed -> shipped`) задаётся `fillfactor = 85`:

```sql
ALTER TABLE stock SET (fillfactor = 85);
ALTER TABLE orders SET (fillfactor = 85);
```

Это оставляет 15% свободного места на страницах 8 КБ для _HOT-обновлений_ (обновление строки без перестройки индексов). Для остальных справочных и insert-only таблиц (`order_items`, `shipment_items`, `transfer_items`, `write_offs`) оставляется значение по умолчанию `100`.

-   **Табличные пространства (Tablespaces):** на текущих объёмах достаточно одного SSD-тома. При дальнейшем росте исторические данные (`orders`, `order_items`, `write_offs` старше 2 лет) можно выносить на более медленное хранилище (`coldspace` / HDD), оставляя горячие таблицы (`stock`, `products`, активные `orders`) на быстром NVMe (`fastspace`).
-   **Сжатие и надёжность:** длинные значения (> 2 КБ) автоматически сжимаются и выносятся в **TOAST** (для текущих коротких строк не критично). Атомарность транзакций резервирования остатков (исключение _race condition_) обеспечивается журналом **WAL** и строковой блокировкой `SELECT ... FOR UPDATE`.

## 4. Использование особенностей PostgreSQL

| Возможность СУБД | Решение | Обоснование |
| --- | --- | --- |
| `GENERATED ALWAYS AS IDENTITY` | **Применено** | Стандарт SQL для суррогатных ключей, надёжнее устаревающего `SERIAL`. |
| **Частичные индексы (`WHERE ...`)** | **Применено** | Для активных заказов (`orders`), ожидаемых поставок (`shipments`), рейсов в пути (`transfers`) и размещённых остатков (`stock`). Минимизирует размер индекса и ускоряет рабочие экраны ТСД. |
| **Покрывающие индексы (`INCLUDE`)** | **Применено** | Для `stock(warehouse_id, product_id) INCLUDE (quantity, reserved)` — обеспечивает _Index-Only Scan_ при массовых запросах остатка с витрины. |
| **Индекс по выражению `lower()`** | **Применено** | Для регистронезависимого поиска товара по названию (`products`). |
| **`UNIQUE NULLS NOT DISTINCT`** | **Применено** | Для `stock(product_id, warehouse_id, cell_id)`, чтобы исключить дублирование неразмещённых остатков (`cell_id IS NULL`). |
| **`ENUM`-типы** | **Отклонено** | `VARCHAR` + `CHECK IN (...)` даёт те же гарантии целостности, но позволяет добавлять новые статусы без громоздкого `ALTER TYPE`. |
| **Массивы (`TEXT[]`)** | **Отклонено** | Хранение списка товаров или позиций в массиве нарушает 1NF; для этого используются таблицы `order_items`, `shipment_items`, `transfer_items`. |
| **`JSONB`** | **Отклонено** | Вся структура номенклатуры и документов жёстко фиксирована в реляционном ядре; `JSONB` лишил бы данные ссылочной целостности (`FK`) и ограничений `CHECK`. |
| **`GIN` / `pg_trgm`** | **Отложено (развитие)** | Для поиска по подстроке (`LIKE '%запрос%'`) в будущем можно подключить расширение `pg_trgm`, но на текущем этапе достаточно B-tree по `lower(name)`. |

### Итог по этапу 4

-   Все **12 таблиц** приведены к конкретным типам данных PostgreSQL (`SMALLINT`, `INTEGER`, `BIGINT IDENTITY`, `NUMERIC(12,2)`, `VARCHAR(n)`, `TIMESTAMPTZ`, `BOOLEAN`).
-   Спроектированы целевые индексы под каждый частый запрос Этапа 1 (включая покрывающий `INCLUDE`, частичные индексы `WHERE` и индекс по выражению `lower()`), без избыточных индексов «на всякий случай».
-   Заданы параметры хранения: `fillfactor = 85` для горячих по `UPDATE` таблиц (`stock`, `orders`) и стратегия `RANGE`-партиционирования как задел на рост свыше 50–100 млн строк.
-   Все применённые и отклонённые особенности PostgreSQL обоснованы.
