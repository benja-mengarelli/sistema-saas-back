-- =====================================================================
-- 03 · Operaciones: cajas, ventas, cuentas corrientes, compras y stock
-- =====================================================================
-- Diferencia grande con Mongo: lo que antes eran arrays ADENTRO de un
-- documento (productos y pagos de una venta, cargos de una CC...) acá son
-- tablas aparte, una fila por elemento, unidas por clave foránea.
--
-- Y los TOTALES no se guardan como contadores ($inc): se calculan sumando
-- las filas (ver las vistas en el archivo 04). Un contador se puede
-- desincronizar con un bug; una suma de las filas reales, no.
--
-- Todas las tablas hijas repiten empresa_id. Es a propósito: las reglas de
-- seguridad (RLS) filtran por esa columna sin tener que unir con la madre.
-- =====================================================================


-- ---------------------------------------------------------------------
-- Cajas
-- ---------------------------------------------------------------------
create table public.cajas (
    id                  uuid primary key default gen_random_uuid(),
    empresa_id          uuid not null references public.empresas (id) on delete cascade,
    estado              text not null default 'abierta' check (estado in ('abierta', 'cerrada')),
    abierta_en          timestamptz not null default now(),
    abierta_por         uuid references public.operadores (id),
    efectivo_inicial    public.dinero not null default 0 check (efectivo_inicial >= 0),

    -- Foto del cierre: se guarda una vez y no cambia más
    cerrada_en          timestamptz,
    cerrada_por         uuid references public.operadores (id),
    efectivo_esperado   public.dinero,   -- lo que debía quedar en caja (ya descontado el retiro)
    efectivo_final      public.dinero,   -- lo que se contó que queda
    efectivo_retirado   public.dinero,
    diferencia          public.dinero,   -- (final + retirado) - esperado antes del retiro

    legacy_id           text,

    -- abierta ⇔ sin fecha de cierre
    check ((estado = 'abierta') = (cerrada_en is null)),
    -- cerrada ⇒ la foto del cierre está completa
    check (estado = 'abierta' or (
        efectivo_esperado is not null and efectivo_final is not null
        and efectivo_retirado is not null and diferencia is not null
    ))
);

-- Una sola caja abierta por empresa (igual que el índice parcial de Mongo)
create unique index cajas_una_abierta on public.cajas (empresa_id) where estado = 'abierta';
create index cajas_por_fecha on public.cajas (empresa_id, abierta_en desc);

-- Ingresos y egresos manuales de la caja (antes: arrays ingresos/egresos)
create table public.caja_movimientos (
    id          uuid primary key default gen_random_uuid(),
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    caja_id     uuid not null references public.cajas (id) on delete cascade,
    tipo        text not null check (tipo in ('INGRESO', 'EGRESO')),
    medio       public.medio_pago not null,
    monto       public.dinero not null check (monto > 0),
    motivo      text not null default '',
    operador_id uuid references public.operadores (id),
    creado_en   timestamptz not null default now()
);

create index caja_movimientos_por_caja on public.caja_movimientos (caja_id);


-- ---------------------------------------------------------------------
-- Cuentas corrientes
-- ---------------------------------------------------------------------
-- Ya no hay array "cargos": un cargo ES una venta en estado PENDIENTE que
-- apunta a la cuenta. Los totales (cargos, pagado, saldo) salen de sumar.
-- "PARCIAL" tampoco se guarda: es una cuenta ABIERTA con algún pago (vista).
create table public.cuentas_corrientes (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    cliente         text not null check (length(trim(cliente)) > 0),
    estado          text not null default 'ABIERTA' check (estado in ('ABIERTA', 'SALDADA', 'ANULADA')),
    venta_final_id  uuid,   -- la clave foránea se agrega más abajo (ventas todavía no existe)
    abierta_en      timestamptz not null default now(),
    cerrada_en      timestamptz,
    legacy_id       text,
    check ((estado = 'ABIERTA') = (cerrada_en is null)),
    check (estado <> 'SALDADA' or venta_final_id is not null)
);

-- No puede haber dos cuentas ABIERTAS con el mismo cliente (sin importar mayúsculas)
create unique index cuentas_cliente_abierta
    on public.cuentas_corrientes (empresa_id, lower(cliente))
    where estado = 'ABIERTA';


-- ---------------------------------------------------------------------
-- Ventas
-- ---------------------------------------------------------------------
--   COMPLETADO  venta cobrada (incluye la venta final que salda una CC)
--   PENDIENTE   consumo cargado a una CC, todavía sin cobrar
--   LIQUIDADO   consumo de una CC que ya se cobró con la venta final
--   ANULADO     anulada
create table public.ventas (
    id                  uuid primary key default gen_random_uuid(),
    empresa_id          uuid not null references public.empresas (id) on delete cascade,
    caja_id             uuid not null references public.cajas (id),
    cuenta_corriente_id uuid references public.cuentas_corrientes (id),
    estado              text not null default 'COMPLETADO'
                        check (estado in ('COMPLETADO', 'PENDIENTE', 'LIQUIDADO', 'ANULADO')),
    cliente             text not null default 'Consumidor',
    subtotal            public.dinero not null check (subtotal >= 0),   -- suma a precio de lista
    total               public.dinero not null check (total >= 0),      -- lo que se cobró
    -- Columna GENERADA: la base la calcula sola y no se puede escribir a mano.
    -- Negativo = descuento, positivo = recargo.
    ajuste              public.dinero generated always as (total - subtotal) stored,
    vuelto              public.dinero not null default 0 check (vuelto >= 0),
    -- false en la venta final de una CC: el stock ya salió con cada consumo
    afecta_stock        boolean not null default true,
    clave_idempotencia  text,
    operador_id         uuid references public.operadores (id),
    creada_en           timestamptz not null default now(),
    anulada_en          timestamptz,
    anulada_por         uuid references public.operadores (id),
    legacy_id           text,

    check ((estado = 'ANULADO') = (anulada_en is not null)),
    -- un consumo pendiente o liquidado siempre pertenece a una cuenta
    check (estado not in ('PENDIENTE', 'LIQUIDADO') or cuenta_corriente_id is not null)
);

-- Idempotencia: la misma clave no puede generar dos ventas en la misma empresa.
-- (Varias filas con clave null están permitidas: null nunca choca en un unique.)
create unique index ventas_idempotencia on public.ventas (empresa_id, clave_idempotencia);
create index ventas_por_caja on public.ventas (caja_id);
create index ventas_por_fecha on public.ventas (empresa_id, creada_en desc);
create index ventas_por_cuenta on public.ventas (cuenta_corriente_id) where cuenta_corriente_id is not null;

-- Ahora que existe "ventas", cerramos la referencia circular con la cuenta corriente
alter table public.cuentas_corrientes
    add constraint cuentas_venta_final_fk
    foreign key (venta_final_id) references public.ventas (id);

-- Ítems de cada venta (antes: el array "productos" de la venta)
create table public.venta_items (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    venta_id        uuid not null references public.ventas (id) on delete cascade,
    producto_id     uuid not null references public.productos (id),
    -- Copia del nombre y tipo al momento de vender: si mañana el producto cambia
    -- de nombre o precio, la venta histórica sigue diciendo lo que se vendió.
    nombre          text not null,
    tipo            text not null,
    cantidad        public.cantidad not null check (cantidad > 0),
    precio_unitario public.dinero not null check (precio_unitario >= 0),
    subtotal        public.dinero not null check (subtotal >= 0),
    -- Parte del redondeo/descuento de la venta que le toca a este ítem
    ajuste          public.dinero not null default 0,
    neto            public.dinero generated always as (subtotal + ajuste) stored
);

create index venta_items_por_venta on public.venta_items (venta_id);
create index venta_items_por_producto on public.venta_items (producto_id);

-- Pagos de cada venta. Se guarda lo APLICADO: el efectivo ya viene sin el vuelto,
-- así que la suma de los pagos de una venta cobrada es igual a su total.
create table public.venta_pagos (
    id          uuid primary key default gen_random_uuid(),
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    venta_id    uuid not null references public.ventas (id) on delete cascade,
    medio       public.medio_pago not null,
    monto       public.dinero not null check (monto > 0)
);

create index venta_pagos_por_venta on public.venta_pagos (venta_id);


-- ---------------------------------------------------------------------
-- Pagos y devoluciones de cuentas corrientes
-- ---------------------------------------------------------------------
-- Un pago parcial NO entra a la caja en el momento: entra todo junto con la
-- venta final que salda la cuenta (venta_final_id). Si se anula ese cobro,
-- los pagos quedan marcados con anulado_en en vez de moverse a otro array.
create table public.cc_pagos (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    cuenta_id       uuid not null references public.cuentas_corrientes (id) on delete cascade,
    clave           text not null,   -- idempotencia del pago
    medio           public.medio_pago not null,
    monto           public.dinero not null check (monto > 0),
    operador_id     uuid references public.operadores (id),
    creado_en       timestamptz not null default now(),
    venta_final_id  uuid references public.ventas (id),
    anulado_en      timestamptz,
    unique (cuenta_id, clave)
);

create table public.cc_devoluciones (
    id          uuid primary key default gen_random_uuid(),
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    cuenta_id   uuid not null references public.cuentas_corrientes (id) on delete cascade,
    clave       text not null,
    venta_id    uuid not null references public.ventas (id),
    producto_id uuid not null references public.productos (id),
    nombre      text not null,
    cantidad    public.cantidad not null check (cantidad > 0),
    monto       public.dinero not null check (monto >= 0),
    operador_id uuid references public.operadores (id),
    creado_en   timestamptz not null default now(),
    unique (cuenta_id, clave)
);

create index cc_pagos_por_cuenta on public.cc_pagos (cuenta_id);
create index cc_devoluciones_por_cuenta on public.cc_devoluciones (cuenta_id);


-- ---------------------------------------------------------------------
-- Compras
-- ---------------------------------------------------------------------
create table public.compras (
    id                  uuid primary key default gen_random_uuid(),
    empresa_id          uuid not null references public.empresas (id) on delete cascade,
    proveedor_nombre    text not null default 'Proveedor',
    proveedor_cuit      text,
    proveedor_contacto  text,
    total               public.dinero not null check (total >= 0),
    caja_id             uuid references public.cajas (id),
    estado              text not null default 'REGISTRADA' check (estado in ('REGISTRADA', 'ANULADA')),
    operador_id         uuid references public.operadores (id),
    creada_en           timestamptz not null default now(),
    legacy_id           text
);

create index compras_por_fecha on public.compras (empresa_id, creada_en desc);

create table public.compra_items (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    compra_id       uuid not null references public.compras (id) on delete cascade,
    producto_id     uuid references public.productos (id),   -- null = ítem libre (ej. "bolsas")
    descripcion     text,
    cantidad        public.cantidad not null check (cantidad > 0),
    costo_unitario  public.dinero not null check (costo_unitario >= 0),
    subtotal        public.dinero not null check (subtotal >= 0),
    check (producto_id is not null or length(trim(coalesce(descripcion, ''))) > 0)
);

create index compra_items_por_compra on public.compra_items (compra_id);

create table public.compra_pagos (
    id          uuid primary key default gen_random_uuid(),
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    compra_id   uuid not null references public.compras (id) on delete cascade,
    medio       public.medio_pago not null,
    monto       public.dinero not null check (monto > 0)
);

create index compra_pagos_por_compra on public.compra_pagos (compra_id);


-- ---------------------------------------------------------------------
-- Movimientos de stock (el historial de cada cambio de stock)
-- ---------------------------------------------------------------------
create table public.movimientos_stock (
    id          uuid primary key default gen_random_uuid(),
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    tipo        text not null check (tipo in ('VENTA', 'COMPRA', 'AJUSTE', 'MERMA', 'DEVOLUCION')),
    -- De dónde salió: puede ser una venta, una compra, una caja... Por eso no
    -- lleva clave foránea (apuntaría a tablas distintas según el caso).
    origen_tipo text check (origen_tipo in ('VENTA', 'COMPRA', 'AJUSTE', 'TRASLADO', 'CAJA')),
    origen_id   uuid,
    operador_id uuid references public.operadores (id),
    creado_en   timestamptz not null default now(),
    legacy_id   text
);

create index movimientos_por_fecha on public.movimientos_stock (empresa_id, creado_en desc);

create table public.movimiento_items (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    movimiento_id   uuid not null references public.movimientos_stock (id) on delete cascade,
    producto_id     uuid not null references public.productos (id),
    cantidad        public.cantidad not null check (cantidad <> 0),   -- con signo: + entra, − sale
    stock_anterior  public.cantidad not null,
    stock_actual    public.cantidad not null,
    -- La cuenta tiene que cerrar siempre
    check (stock_actual = stock_anterior + cantidad)
);

create index movimiento_items_por_movimiento on public.movimiento_items (movimiento_id);
create index movimiento_items_por_producto on public.movimiento_items (producto_id);
