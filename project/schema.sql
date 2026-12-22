CREATE TABLE IF NOT EXISTS categories (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name varchar(100) NOT NULL UNIQUE,
    parent_id integer REFERENCES categories(id) ON UPDATE CASCADE ON DELETE RESTRICT
);

CREATE TABLE IF NOT EXISTS products (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku varchar(50) NOT NULL UNIQUE,
    barcode varchar(13) NOT NULL UNIQUE,
    name varchar(255) NOT NULL,
    category_id integer NOT NULL REFERENCES categories(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    min_stock integer NOT NULL DEFAULT 0 CHECK (min_stock >= 0),
    price numeric(12, 2) NOT NULL CHECK (price > 0)
);

CREATE TABLE IF NOT EXISTS warehouses (
    id smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name varchar(100) NOT NULL UNIQUE,
    address varchar(255) NOT NULL,
    is_active boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS cells (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    warehouse_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    zone varchar(20) NOT NULL,
    rack varchar(20) NOT NULL,
    shelf varchar(20) NOT NULL,
    UNIQUE (warehouse_id, zone, rack, shelf),
    UNIQUE (warehouse_id, id)
);

CREATE TABLE IF NOT EXISTS stock (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id integer NOT NULL REFERENCES products(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    warehouse_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    cell_id integer,
    quantity integer NOT NULL DEFAULT 0 CHECK (quantity >= 0),
    reserved integer NOT NULL DEFAULT 0 CHECK (reserved >= 0 AND reserved <= quantity),
    UNIQUE NULLS NOT DISTINCT (product_id, warehouse_id, cell_id),
    FOREIGN KEY (warehouse_id, cell_id) REFERENCES cells(warehouse_id, id)
        ON UPDATE CASCADE ON DELETE SET NULL (cell_id)
);

CREATE TABLE IF NOT EXISTS orders (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_number varchar(30) NOT NULL UNIQUE,
    warehouse_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    created_at timestamptz NOT NULL DEFAULT now(),
    status varchar(20) NOT NULL DEFAULT 'created'
        CHECK (status IN ('created', 'in_progress', 'packed', 'shipped', 'cancelled')),
    customer_name varchar(200) NOT NULL
);

CREATE TABLE IF NOT EXISTS order_items (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id bigint NOT NULL REFERENCES orders(id) ON UPDATE CASCADE ON DELETE CASCADE,
    product_id integer NOT NULL REFERENCES products(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    quantity integer NOT NULL CHECK (quantity > 0),
    price numeric(12, 2) NOT NULL CHECK (price > 0),
    UNIQUE (order_id, product_id)
);

CREATE TABLE IF NOT EXISTS shipments (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    supplier_name varchar(200) NOT NULL,
    warehouse_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    arrived_at timestamptz,
    status varchar(20) NOT NULL DEFAULT 'expected'
        CHECK (status IN ('expected', 'arrived', 'cancelled'))
);

CREATE TABLE IF NOT EXISTS shipment_items (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    shipment_id bigint NOT NULL REFERENCES shipments(id) ON UPDATE CASCADE ON DELETE CASCADE,
    product_id integer NOT NULL REFERENCES products(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    quantity integer NOT NULL CHECK (quantity > 0),
    cost numeric(12, 2) NOT NULL CHECK (cost > 0),
    UNIQUE (shipment_id, product_id)
);

CREATE TABLE IF NOT EXISTS transfers (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_wh_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    target_wh_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    status varchar(20) NOT NULL DEFAULT 'created'
        CHECK (status IN ('created', 'in_transit', 'received', 'cancelled')),
    moved_at timestamptz NOT NULL DEFAULT now(),
    CHECK (source_wh_id <> target_wh_id)
);

CREATE TABLE IF NOT EXISTS transfer_items (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transfer_id bigint NOT NULL REFERENCES transfers(id) ON UPDATE CASCADE ON DELETE CASCADE,
    product_id integer NOT NULL REFERENCES products(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    quantity integer NOT NULL CHECK (quantity > 0),
    UNIQUE (transfer_id, product_id)
);

CREATE TABLE IF NOT EXISTS write_offs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    warehouse_id smallint NOT NULL REFERENCES warehouses(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    product_id integer NOT NULL REFERENCES products(id) ON UPDATE CASCADE ON DELETE RESTRICT,
    quantity integer NOT NULL CHECK (quantity > 0),
    reason varchar(255) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_products_category_name ON products(category_id, name);
CREATE INDEX IF NOT EXISTS idx_products_lower_name ON products(lower(name));
CREATE INDEX IF NOT EXISTS idx_stock_wh_product ON stock(warehouse_id, product_id) INCLUDE (quantity, reserved);
CREATE INDEX IF NOT EXISTS idx_stock_cell ON stock(cell_id) WHERE cell_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_orders_wh_active ON orders(warehouse_id, created_at)
    WHERE status IN ('created', 'in_progress', 'packed');
CREATE INDEX IF NOT EXISTS idx_orders_created_at ON orders(created_at);
CREATE INDEX IF NOT EXISTS idx_order_items_product ON order_items(product_id);
CREATE INDEX IF NOT EXISTS idx_shipments_expected ON shipments(warehouse_id, status) WHERE status = 'expected';
CREATE INDEX IF NOT EXISTS idx_transfers_in_transit ON transfers(target_wh_id) WHERE status = 'in_transit';
CREATE INDEX IF NOT EXISTS idx_write_offs_wh_date ON write_offs(warehouse_id, created_at);

ALTER TABLE stock SET (fillfactor = 85);
ALTER TABLE orders SET (fillfactor = 85);

CREATE OR REPLACE VIEW v_stock_available AS
SELECT p.id AS product_id, p.sku, p.name AS product_name,
       w.id AS warehouse_id, w.name AS warehouse_name,
       COALESCE(sum(s.quantity), 0)::bigint AS quantity,
       COALESCE(sum(s.reserved), 0)::bigint AS reserved,
       COALESCE(sum(s.quantity - s.reserved), 0)::bigint AS available
FROM products p
CROSS JOIN warehouses w
LEFT JOIN stock s ON s.product_id = p.id AND s.warehouse_id = w.id
WHERE w.is_active
GROUP BY p.id, p.sku, p.name, w.id, w.name;

CREATE OR REPLACE VIEW v_low_stock AS
SELECT p.id AS product_id, p.sku, p.name AS product_name,
       w.id AS warehouse_id, w.name AS warehouse_name,
       COALESCE(sum(s.quantity - s.reserved), 0)::bigint AS available,
       p.min_stock
FROM products p
CROSS JOIN warehouses w
LEFT JOIN stock s ON s.product_id = p.id AND s.warehouse_id = w.id
WHERE w.is_active
GROUP BY p.id, p.sku, p.name, w.id, w.name, p.min_stock
HAVING COALESCE(sum(s.quantity - s.reserved), 0) < p.min_stock;

CREATE OR REPLACE FUNCTION guard_order_status() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;

    IF OLD.status = 'created' AND NEW.status = 'in_progress'
       AND current_setting('warehouse.reserve_order', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'Use reserve_order() to reserve stock';
    END IF;

    IF NOT (
        (OLD.status = 'created' AND NEW.status IN ('in_progress', 'cancelled')) OR
        (OLD.status = 'in_progress' AND NEW.status IN ('packed', 'cancelled')) OR
        (OLD.status = 'packed' AND NEW.status IN ('shipped', 'cancelled'))
    ) THEN
        RAISE EXCEPTION 'Invalid order status transition: % -> %', OLD.status, NEW.status;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_order_status ON orders;
CREATE TRIGGER trg_guard_order_status
BEFORE UPDATE OF status ON orders
FOR EACH ROW EXECUTE FUNCTION guard_order_status();

CREATE OR REPLACE FUNCTION guard_order_items() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    parent_order_id bigint;
    parent_status varchar(20);
BEGIN
    parent_order_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.order_id ELSE NEW.order_id END;
    SELECT status INTO parent_status FROM orders WHERE id = parent_order_id FOR UPDATE;
    IF parent_status IS NULL THEN
        RAISE EXCEPTION 'Order % does not exist', parent_order_id;
    END IF;
    IF parent_status <> 'created' THEN
        RAISE EXCEPTION 'Order lines can only be changed while order is created';
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_order_items ON order_items;
CREATE TRIGGER trg_guard_order_items
BEFORE INSERT OR UPDATE OR DELETE ON order_items
FOR EACH ROW EXECUTE FUNCTION guard_order_items();

CREATE OR REPLACE FUNCTION guard_shipment_status() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;
    IF OLD.status <> 'expected' OR NEW.status NOT IN ('arrived', 'cancelled') THEN
        RAISE EXCEPTION 'Invalid shipment status transition: % -> %', OLD.status, NEW.status;
    END IF;
    IF NEW.status = 'arrived'
       AND current_setting('warehouse.receive_shipment', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'Use receive_shipment() to receive stock';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_shipment_status ON shipments;
CREATE TRIGGER trg_guard_shipment_status
BEFORE UPDATE OF status ON shipments
FOR EACH ROW EXECUTE FUNCTION guard_shipment_status();

CREATE OR REPLACE FUNCTION guard_shipment_items() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    parent_id bigint;
    parent_status varchar(20);
BEGIN
    parent_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.shipment_id ELSE NEW.shipment_id END;
    SELECT status INTO parent_status FROM shipments WHERE id = parent_id FOR UPDATE;
    IF parent_status IS DISTINCT FROM 'expected' THEN
        RAISE EXCEPTION 'Shipment lines can only be changed while shipment is expected';
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_shipment_items ON shipment_items;
CREATE TRIGGER trg_guard_shipment_items
BEFORE INSERT OR UPDATE OR DELETE ON shipment_items
FOR EACH ROW EXECUTE FUNCTION guard_shipment_items();

CREATE OR REPLACE FUNCTION guard_transfer_status() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;
    IF OLD.status = 'created' AND NEW.status = 'in_transit' THEN
        IF current_setting('warehouse.dispatch_transfer', true) IS DISTINCT FROM 'on' THEN
            RAISE EXCEPTION 'Use dispatch_transfer() to send stock';
        END IF;
    ELSIF OLD.status = 'in_transit' AND NEW.status = 'received' THEN
        IF current_setting('warehouse.receive_transfer', true) IS DISTINCT FROM 'on' THEN
            RAISE EXCEPTION 'Use receive_transfer() to receive stock';
        END IF;
    ELSIF NOT (OLD.status = 'created' AND NEW.status = 'cancelled') THEN
        RAISE EXCEPTION 'Invalid transfer status transition: % -> %', OLD.status, NEW.status;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_transfer_status ON transfers;
CREATE TRIGGER trg_guard_transfer_status
BEFORE UPDATE OF status ON transfers
FOR EACH ROW EXECUTE FUNCTION guard_transfer_status();

CREATE OR REPLACE FUNCTION guard_transfer_items() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    parent_id bigint;
    parent_status varchar(20);
BEGIN
    parent_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.transfer_id ELSE NEW.transfer_id END;
    SELECT status INTO parent_status FROM transfers WHERE id = parent_id FOR UPDATE;
    IF parent_status IS DISTINCT FROM 'created' THEN
        RAISE EXCEPTION 'Transfer lines can only be changed while transfer is created';
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_transfer_items ON transfer_items;
CREATE TRIGGER trg_guard_transfer_items
BEFORE INSERT OR UPDATE OR DELETE ON transfer_items
FOR EACH ROW EXECUTE FUNCTION guard_transfer_items();

CREATE OR REPLACE FUNCTION reserve_order(p_order_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    order_row orders%ROWTYPE;
    item_row record;
    stock_row record;
    available_total bigint;
    remaining integer;
    allocation integer;
BEGIN
    SELECT * INTO order_row FROM orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND OR order_row.status <> 'created' THEN
        RAISE EXCEPTION 'Order % must exist and be in created status', p_order_id;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM order_items WHERE order_id = p_order_id) THEN
        RAISE EXCEPTION 'Cannot reserve an empty order';
    END IF;

    FOR item_row IN
        SELECT product_id, quantity FROM order_items
        WHERE order_id = p_order_id ORDER BY product_id
    LOOP
        available_total := 0;
        FOR stock_row IN
            SELECT id, quantity, reserved FROM stock
            WHERE product_id = item_row.product_id
              AND warehouse_id = order_row.warehouse_id
            ORDER BY id FOR UPDATE
        LOOP
            available_total := available_total + stock_row.quantity - stock_row.reserved;
        END LOOP;
        IF available_total < item_row.quantity THEN
            RAISE EXCEPTION 'Insufficient available stock for product %', item_row.product_id;
        END IF;

        remaining := item_row.quantity;
        FOR stock_row IN
            SELECT id, quantity, reserved FROM stock
            WHERE product_id = item_row.product_id
              AND warehouse_id = order_row.warehouse_id
            ORDER BY id FOR UPDATE
        LOOP
            allocation := LEAST(remaining, stock_row.quantity - stock_row.reserved);
            IF allocation > 0 THEN
                UPDATE stock SET reserved = reserved + allocation WHERE id = stock_row.id;
                remaining := remaining - allocation;
            END IF;
            EXIT WHEN remaining = 0;
        END LOOP;
    END LOOP;

    PERFORM set_config('warehouse.reserve_order', 'on', true);
    UPDATE orders SET status = 'in_progress' WHERE id = p_order_id;
    PERFORM set_config('warehouse.reserve_order', 'off', true);
END;
$$;

CREATE OR REPLACE FUNCTION apply_order_stock_movement() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    item_row record;
    stock_row record;
    remaining integer;
    allocation integer;
BEGIN
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;

    IF NEW.status = 'cancelled' AND OLD.status IN ('in_progress', 'packed') THEN
        FOR item_row IN
            SELECT product_id, quantity FROM order_items
            WHERE order_id = NEW.id ORDER BY product_id
        LOOP
            remaining := item_row.quantity;
            FOR stock_row IN
                SELECT s.id, s.reserved FROM stock s
                WHERE s.product_id = item_row.product_id
                  AND s.warehouse_id = NEW.warehouse_id
                ORDER BY s.id FOR UPDATE
            LOOP
                allocation := LEAST(remaining, stock_row.reserved);
                IF allocation > 0 THEN
                    UPDATE stock SET reserved = reserved - allocation WHERE id = stock_row.id;
                    remaining := remaining - allocation;
                END IF;
                EXIT WHEN remaining = 0;
            END LOOP;
            IF remaining > 0 THEN
                RAISE EXCEPTION 'Reserved stock is missing for product %', item_row.product_id;
            END IF;
        END LOOP;
    ELSIF NEW.status = 'shipped' THEN
        FOR item_row IN
            SELECT product_id, quantity FROM order_items
            WHERE order_id = NEW.id ORDER BY product_id
        LOOP
            remaining := item_row.quantity;
            FOR stock_row IN
                SELECT s.id, s.quantity, s.reserved FROM stock s
                WHERE s.product_id = item_row.product_id
                  AND s.warehouse_id = NEW.warehouse_id
                ORDER BY s.id FOR UPDATE
            LOOP
                allocation := LEAST(remaining, stock_row.reserved);
                IF allocation > 0 THEN
                    UPDATE stock
                    SET quantity = quantity - allocation, reserved = reserved - allocation
                    WHERE id = stock_row.id;
                    remaining := remaining - allocation;
                END IF;
                EXIT WHEN remaining = 0;
            END LOOP;
            IF remaining > 0 THEN
                RAISE EXCEPTION 'Reserved stock is missing for product %', item_row.product_id;
            END IF;
        END LOOP;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_apply_order_stock_movement ON orders;
CREATE TRIGGER trg_apply_order_stock_movement
AFTER UPDATE OF status ON orders
FOR EACH ROW EXECUTE FUNCTION apply_order_stock_movement();

CREATE OR REPLACE FUNCTION receive_shipment(p_shipment_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    shipment_row shipments%ROWTYPE;
    item_row record;
    stock_id bigint;
BEGIN
    SELECT * INTO shipment_row FROM shipments WHERE id = p_shipment_id FOR UPDATE;
    IF NOT FOUND OR shipment_row.status <> 'expected' THEN
        RAISE EXCEPTION 'Shipment % must exist and be expected', p_shipment_id;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shipment_items WHERE shipment_id = p_shipment_id) THEN
        RAISE EXCEPTION 'Cannot receive an empty shipment';
    END IF;

    FOR item_row IN
        SELECT product_id, quantity FROM shipment_items
        WHERE shipment_id = p_shipment_id ORDER BY product_id
    LOOP
        INSERT INTO stock(product_id, warehouse_id, cell_id, quantity, reserved)
        VALUES (item_row.product_id, shipment_row.warehouse_id, NULL, item_row.quantity, 0)
        ON CONFLICT (product_id, warehouse_id, cell_id)
        DO UPDATE SET quantity = stock.quantity + EXCLUDED.quantity
        RETURNING id INTO stock_id;
    END LOOP;

    PERFORM set_config('warehouse.receive_shipment', 'on', true);
    UPDATE shipments SET status = 'arrived', arrived_at = now() WHERE id = p_shipment_id;
    PERFORM set_config('warehouse.receive_shipment', 'off', true);
END;
$$;

CREATE OR REPLACE FUNCTION dispatch_transfer(p_transfer_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    transfer_row transfers%ROWTYPE;
    item_row record;
    stock_row record;
    available_total bigint;
    remaining integer;
    allocation integer;
BEGIN
    SELECT * INTO transfer_row FROM transfers WHERE id = p_transfer_id FOR UPDATE;
    IF NOT FOUND OR transfer_row.status <> 'created' THEN
        RAISE EXCEPTION 'Transfer % must exist and be created', p_transfer_id;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM transfer_items WHERE transfer_id = p_transfer_id) THEN
        RAISE EXCEPTION 'Cannot dispatch an empty transfer';
    END IF;

    FOR item_row IN
        SELECT product_id, quantity FROM transfer_items
        WHERE transfer_id = p_transfer_id ORDER BY product_id
    LOOP
        available_total := 0;
        FOR stock_row IN
            SELECT id, quantity, reserved FROM stock
            WHERE product_id = item_row.product_id
              AND warehouse_id = transfer_row.source_wh_id
            ORDER BY id FOR UPDATE
        LOOP
            available_total := available_total + stock_row.quantity - stock_row.reserved;
        END LOOP;
        IF available_total < item_row.quantity THEN
            RAISE EXCEPTION 'Insufficient available stock for product %', item_row.product_id;
        END IF;

        remaining := item_row.quantity;
        FOR stock_row IN
            SELECT id, quantity, reserved FROM stock
            WHERE product_id = item_row.product_id
              AND warehouse_id = transfer_row.source_wh_id
            ORDER BY id FOR UPDATE
        LOOP
            allocation := LEAST(remaining, stock_row.quantity - stock_row.reserved);
            IF allocation > 0 THEN
                UPDATE stock SET quantity = quantity - allocation WHERE id = stock_row.id;
                remaining := remaining - allocation;
            END IF;
            EXIT WHEN remaining = 0;
        END LOOP;
    END LOOP;

    PERFORM set_config('warehouse.dispatch_transfer', 'on', true);
    UPDATE transfers SET status = 'in_transit' WHERE id = p_transfer_id;
    PERFORM set_config('warehouse.dispatch_transfer', 'off', true);
END;
$$;

CREATE OR REPLACE FUNCTION receive_transfer(p_transfer_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    transfer_row transfers%ROWTYPE;
    item_row record;
    stock_id bigint;
BEGIN
    SELECT * INTO transfer_row FROM transfers WHERE id = p_transfer_id FOR UPDATE;
    IF NOT FOUND OR transfer_row.status <> 'in_transit' THEN
        RAISE EXCEPTION 'Transfer % must exist and be in transit', p_transfer_id;
    END IF;

    FOR item_row IN
        SELECT product_id, quantity FROM transfer_items
        WHERE transfer_id = p_transfer_id ORDER BY product_id
    LOOP
        INSERT INTO stock(product_id, warehouse_id, cell_id, quantity, reserved)
        VALUES (item_row.product_id, transfer_row.target_wh_id, NULL, item_row.quantity, 0)
        ON CONFLICT (product_id, warehouse_id, cell_id)
        DO UPDATE SET quantity = stock.quantity + EXCLUDED.quantity
        RETURNING id INTO stock_id;
    END LOOP;

    PERFORM set_config('warehouse.receive_transfer', 'on', true);
    UPDATE transfers SET status = 'received' WHERE id = p_transfer_id;
    PERFORM set_config('warehouse.receive_transfer', 'off', true);
END;
$$;

CREATE OR REPLACE FUNCTION write_off_stock(
    p_warehouse_id smallint,
    p_product_id integer,
    p_quantity integer,
    p_reason varchar
) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    remaining integer := p_quantity;
    stock_row record;
    allocation integer;
    write_off_id bigint;
BEGIN
    IF p_quantity <= 0 THEN
        RAISE EXCEPTION 'Write-off quantity must be positive';
    END IF;

    FOR stock_row IN
        SELECT id, quantity, reserved FROM stock
        WHERE warehouse_id = p_warehouse_id AND product_id = p_product_id
        ORDER BY id FOR UPDATE
    LOOP
        allocation := LEAST(remaining, stock_row.quantity - stock_row.reserved);
        IF allocation > 0 THEN
            UPDATE stock SET quantity = quantity - allocation WHERE id = stock_row.id;
            remaining := remaining - allocation;
        END IF;
        EXIT WHEN remaining = 0;
    END LOOP;
    IF remaining > 0 THEN
        RAISE EXCEPTION 'Insufficient unreserved stock for write-off';
    END IF;

    INSERT INTO write_offs(warehouse_id, product_id, quantity, reason)
    VALUES (p_warehouse_id, p_product_id, p_quantity, p_reason)
    RETURNING id INTO write_off_id;
    RETURN write_off_id;
END;
$$;