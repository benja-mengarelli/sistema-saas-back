-- =====================================================================
-- 12 · Titulares (productos / alquileres) e invitaciones
-- =====================================================================
-- El local tiene dos dueños: uno cobra los PRODUCTOS y otro los ALQUILERES,
-- con un solo cajón y un solo cobrador. Cada peso tiene que saber de quién es:
--   • cada ítem vendido tiene titular (ALQUILER → ALQUILERES; el resto → PRODUCTOS)
--   • un combo mixto define cuánto de su precio es alquiler (precio_alquiler):
--     al venderse se parte en dos líneas, una por titular
--   • cada pago (de venta o de cuenta corriente) tiene titular
--   • el descuento/redondeo se aplica DENTRO de cada titular: ya no se reparte
--     entre productos y alquileres
--   • la caja resume efectivo, transferencia, descuentos e invitaciones por titular
--
-- Invitación: una venta en $0 (descuenta stock, sin pagos). Solo encargado.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. Columnas nuevas
-- ---------------------------------------------------------------------
alter table public.productos
    add column precio_alquiler public.dinero not null default 0 check (precio_alquiler >= 0);
alter table public.productos
    add constraint precio_alquiler_solo_combo check (precio_alquiler = 0 or tipo = 'COMBO'),
    add constraint precio_alquiler_hasta_precio check (precio_alquiler <= precio_venta);

alter table public.venta_items
    add column titular text not null default 'PRODUCTOS' check (titular in ('PRODUCTOS', 'ALQUILERES')),
    -- false en la mitad "alquiler" de un combo mixto: el stock se mueve una sola vez (con la otra mitad)
    add column mueve_stock boolean not null default true;

alter table public.venta_pagos
    add column titular text not null default 'PRODUCTOS' check (titular in ('PRODUCTOS', 'ALQUILERES'));

alter table public.cc_pagos
    add column titular text not null default 'PRODUCTOS' check (titular in ('PRODUCTOS', 'ALQUILERES'));

alter table public.ventas
    add column invitacion boolean not null default false;

insert into privado.permisos (rol, accion) values ('encargado', 'venta.invitar')
on conflict do nothing;


-- ---------------------------------------------------------------------
-- 2. Datos que ya existen
-- ---------------------------------------------------------------------
update public.venta_items set titular = 'ALQUILERES' where tipo = 'ALQUILER';

-- Red de seguridad: un ítem de tipo ALQUILER siempre es de ALQUILERES, venga de donde venga
create or replace function privado.titular_por_tipo()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if new.tipo = 'ALQUILER' then
        new.titular := 'ALQUILERES';
    end if;
    return new;
end;
$$;
create trigger venta_items_titular before insert or update of tipo, titular on public.venta_items
    for each row execute function privado.titular_por_tipo();

-- Pagos de ventas viejas. Si la venta era de un solo titular, el pago es de ese.
-- Si mezclaba, se parte en proporción a lo vendido de cada uno (es lo mismo que
-- hacía el sistema viejo; para cajas viejas es una estimación).
do $$
declare
    pg      record;
    parte   numeric;
begin
    for pg in
        select p.id, p.empresa_id, p.venta_id, p.medio, p.monto,
               s.alq, s.tot
        from public.venta_pagos p
        join (
            select i.venta_id,
                   sum(i.neto) filter (where i.titular = 'ALQUILERES') as alq,
                   sum(i.neto) as tot
            from public.venta_items i group by i.venta_id
        ) s on s.venta_id = p.venta_id
        where coalesce(s.alq, 0) > 0
    loop
        if pg.alq >= pg.tot or pg.tot <= 0 then
            update public.venta_pagos set titular = 'ALQUILERES' where id = pg.id;
        else
            parte := round(pg.monto * pg.alq / pg.tot, 2);
            if parte >= pg.monto then
                update public.venta_pagos set titular = 'ALQUILERES' where id = pg.id;
            elsif parte > 0 then
                update public.venta_pagos set monto = monto - parte where id = pg.id;
                insert into public.venta_pagos (empresa_id, venta_id, medio, monto, titular)
                values (pg.empresa_id, pg.venta_id, pg.medio, parte, 'ALQUILERES');
            end if;
        end if;
    end loop;
end $$;

-- Pagos de cuentas corrientes: igual, según lo consumido en la cuenta
do $$
declare
    pg      record;
    parte   numeric;
begin
    for pg in
        select p.*, s.alq, s.tot
        from public.cc_pagos p
        join (
            select v.cuenta_corriente_id as cuenta_id,
                   sum(i.subtotal) filter (where i.titular = 'ALQUILERES') as alq,
                   sum(i.subtotal) as tot
            from public.venta_items i
            join public.ventas v on v.id = i.venta_id
            where v.estado in ('PENDIENTE', 'LIQUIDADO') and v.cuenta_corriente_id is not null
            group by v.cuenta_corriente_id
        ) s on s.cuenta_id = p.cuenta_id
        where coalesce(s.alq, 0) > 0
    loop
        if pg.alq >= pg.tot or pg.tot <= 0 then
            update public.cc_pagos set titular = 'ALQUILERES' where id = pg.id;
        else
            parte := round(pg.monto * pg.alq / pg.tot, 2);
            if parte >= pg.monto then
                update public.cc_pagos set titular = 'ALQUILERES' where id = pg.id;
            elsif parte > 0 then
                update public.cc_pagos set monto = monto - parte where id = pg.id;
                insert into public.cc_pagos (empresa_id, cuenta_id, clave, medio, monto, operador_id,
                                             creado_en, venta_final_id, anulado_en, titular)
                values (pg.empresa_id, pg.cuenta_id, pg.clave || ':alq', pg.medio, parte, pg.operador_id,
                        pg.creado_en, pg.venta_final_id, pg.anulado_en, 'ALQUILERES');
            end if;
        end if;
    end loop;
end $$;


-- ---------------------------------------------------------------------
-- 3. Líneas de venta con titular
-- ---------------------------------------------------------------------
-- Un combo con precio_alquiler > 0 da dos líneas del mismo producto:
--   PRODUCTOS  a (precio_venta − precio_alquiler)   ← esta mueve el stock
--   ALQUILERES a precio_alquiler                    ← mueve_stock = false
-- Si todo el combo es alquiler, queda una sola línea ALQUILERES que mueve el stock.
create or replace function privado.lineas_venta(p_empresa uuid, p_items jsonb)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
    pedidos     integer;
    encontrados integer;
    resultado   jsonb;
begin
    if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
        perform privado.fallar(400, 'Agregá al menos un producto');
    end if;
    if exists (
        select 1 from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric)
        where i.producto_id is null or i.cantidad is null or i.cantidad <= 0
    ) then
        perform privado.fallar(400, 'Cada ítem necesita un producto y una cantidad mayor a 0');
    end if;

    with pedido as (
        select i.producto_id, sum(i.cantidad) as cantidad
        from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric)
        group by i.producto_id
    ),
    prod as (
        select pe.producto_id as pedido_id, pe.cantidad, p.*
        from pedido pe
        left join public.productos p
          on p.id = pe.producto_id and p.empresa_id = p_empresa and p.activo and p.tipo <> 'INSUMO'
    ),
    -- Cada producto aporta 1 o 2 partes (una por titular)
    partes as (
        select pr.id, pr.nombre, pr.tipo, pr.cantidad, x.titular, x.precio, x.mueve
        from prod pr
        cross join lateral (values
            ('PRODUCTOS',
             case when pr.tipo = 'ALQUILER' then null else pr.precio_venta - pr.precio_alquiler end,
             true),
            ('ALQUILERES',
             case when pr.tipo = 'ALQUILER' then pr.precio_venta
                  when pr.precio_alquiler > 0 then pr.precio_alquiler end,
             -- mueve stock solo si no hay parte de productos que lo haga
             pr.tipo = 'ALQUILER' or pr.precio_alquiler >= pr.precio_venta)
        ) as x(titular, precio, mueve)
        where pr.id is not null
          and x.precio is not null
          -- la parte de productos de un combo 100% alquiler no existe
          and not (x.titular = 'PRODUCTOS' and pr.precio_alquiler > 0 and pr.precio_alquiler >= pr.precio_venta)
    )
    select (select count(*) from prod), (select count(*) from prod where id is not null),
           (select jsonb_agg(jsonb_build_object(
                'producto_id', pa.id,
                'nombre', pa.nombre,
                'tipo', pa.tipo,
                'titular', pa.titular,
                'mueve_stock', pa.mueve,
                'cantidad', pa.cantidad,
                'precio_unitario', pa.precio,
                'subtotal', round(pa.precio * pa.cantidad, 2)
            ) order by pa.nombre, pa.id, pa.titular desc) from partes pa)
      into pedidos, encontrados, resultado;

    if encontrados <> pedidos then
        perform privado.fallar(400, 'Algún producto no existe, está eliminado o no se vende');
    end if;
    return resultado;
end;
$$;

-- Consumo de stock: ignora las líneas marcadas con mueve_stock = false
create or replace function privado.consumo_stock(p_empresa uuid, p_items jsonb)
returns table (producto_id uuid, cantidad numeric)
language sql
stable
set search_path = ''
as $$
    with recursive arbol (id, cant) as (
        select i.producto_id, i.cantidad::numeric
        from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric, mueve_stock boolean)
        where coalesce(i.mueve_stock, true)
        union all
        select c.componente_id, a.cant * c.cantidad
        from arbol a
        join public.componentes c on c.producto_id = a.id and c.empresa_id = p_empresa
    )
    select a.id, sum(a.cant)
    from arbol a
    join public.productos p on p.id = a.id and p.empresa_id = p_empresa
    where p.controla_stock
    group by a.id;
$$;


-- ---------------------------------------------------------------------
-- 4. Reparto del ajuste por titular
-- ---------------------------------------------------------------------
-- p_montos: {"PRODUCTOS": 9000, "ALQUILERES": 40000}. El descuento de cada titular
-- se reparte solo entre SUS líneas.
create or replace function privado.repartir_titulares(p_lineas jsonb, p_montos jsonb)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
    t       text;
    grupo   jsonb;
    salida  jsonb := '[]'::jsonb;
begin
    foreach t in array array['PRODUCTOS', 'ALQUILERES'] loop
        select jsonb_agg(l) into grupo from jsonb_array_elements(p_lineas) l where l ->> 'titular' = t;
        if grupo is not null then
            salida := salida || privado.repartir(grupo, coalesce((p_montos ->> t)::numeric, 0));
        end if;
    end loop;
    return salida;
end;
$$;

-- Subtotal de cada titular: {"PRODUCTOS": 10000, "ALQUILERES": 40000} (solo los que tienen líneas)
create or replace function privado.subtotales(p_lineas jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
    select coalesce(jsonb_object_agg(t, s), '{}'::jsonb)
    from (
        select l ->> 'titular' as t, sum((l ->> 'subtotal')::numeric) as s
        from jsonb_array_elements(p_lineas) l group by 1
    ) x;
$$;

-- Cobro de varios titulares: calcular_cobro() para cada uno, con sus pagos.
-- p_pagos: [{medio, monto, titular}]. Si hay un solo titular, el titular del pago es opcional.
-- p_monto: ajuste para el caso de un solo titular. p_montos: un monto por titular.
-- Devuelve {montos, total, vuelto, pagos: [{medio, monto, titular}]}
create or replace function privado.cobro_titulares(p_subtotales jsonb, p_pagos jsonb, p_monto numeric, p_montos jsonb)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
    t           text;
    unico       text;
    sub         numeric;
    monto       numeric;
    pagos_t     jsonb;
    cobro       jsonb;
    montos      jsonb := '{}'::jsonb;
    pagos       jsonb := '[]'::jsonb;
    vuelto      numeric := 0;
    total       numeric := 0;
begin
    if (select count(*) from jsonb_object_keys(p_subtotales)) = 1 then
        select k into unico from jsonb_object_keys(p_subtotales) k;
    elsif p_monto is not null then
        perform privado.fallar(400, 'Con productos y alquileres, el monto se ajusta por separado en cada parte');
    end if;
    if p_pagos is null or jsonb_typeof(p_pagos) <> 'array' or jsonb_array_length(p_pagos) = 0 then
        perform privado.fallar(400, 'Falta el pago');
    end if;
    if exists (
        select 1 from jsonb_array_elements(p_pagos) x
        where coalesce(x ->> 'titular', unico) is null
           or coalesce(x ->> 'titular', unico) not in (select jsonb_object_keys(p_subtotales))
    ) then
        perform privado.fallar(400, 'Cada pago tiene que indicar si es de productos o de alquileres');
    end if;

    for t, sub in select key, value::numeric from jsonb_each_text(p_subtotales) loop
        monto := coalesce((p_montos ->> t)::numeric, case when t = unico then p_monto end, sub);
        select jsonb_agg(x) into pagos_t from jsonb_array_elements(p_pagos) x where coalesce(x ->> 'titular', unico) = t;
        if sub = 0 and monto = 0 and pagos_t is null then
            continue;   -- parte en $0 (combo con un lado en cero)
        end if;
        if pagos_t is null then
            perform privado.fallar(400, format('Falta el pago de %s', lower(t)));
        end if;
        cobro := privado.calcular_cobro(sub, monto, pagos_t);
        montos := montos || jsonb_build_object(t, (cobro ->> 'total')::numeric);
        total := total + (cobro ->> 'total')::numeric;
        vuelto := vuelto + (cobro ->> 'vuelto')::numeric;
        select pagos || coalesce(jsonb_agg(p || jsonb_build_object('titular', t)), '[]'::jsonb)
          into pagos from jsonb_array_elements(cobro -> 'pagos') p;
    end loop;

    return jsonb_build_object('montos', montos, 'total', total, 'vuelto', vuelto, 'pagos', pagos);
end;
$$;


-- ---------------------------------------------------------------------
-- 5. insertar_venta: guarda titular, mueve_stock e invitación
-- ---------------------------------------------------------------------
drop function privado.insertar_venta(privado.actor, uuid, text, uuid, text, jsonb, numeric, numeric, numeric, jsonb, text, boolean);
create function privado.insertar_venta(
    a               privado.actor,
    p_caja          uuid,
    p_estado        text,
    p_cuenta        uuid,
    p_cliente       text,
    p_lineas        jsonb,   -- salida de repartir()/repartir_titulares()
    p_subtotal      numeric,
    p_total         numeric,
    p_vuelto        numeric,
    p_pagos         jsonb,   -- [{medio, monto, titular}]
    p_clave         text,
    p_afecta_stock  boolean,
    p_invitacion    boolean default false
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    id_venta uuid;
begin
    insert into public.ventas (empresa_id, caja_id, cuenta_corriente_id, estado, cliente, subtotal, total,
                               vuelto, afecta_stock, clave_idempotencia, operador_id, invitacion)
    values (a.empresa_id, p_caja, p_cuenta, p_estado, coalesce(p_cliente, 'Consumidor'), p_subtotal, p_total,
            p_vuelto, p_afecta_stock, p_clave, a.operador_id, p_invitacion)
    returning id into id_venta;

    insert into public.venta_items (empresa_id, venta_id, producto_id, nombre, tipo, cantidad, precio_unitario,
                                    subtotal, ajuste, titular, mueve_stock)
    select a.empresa_id, id_venta, l.producto_id, l.nombre, l.tipo, l.cantidad, l.precio_unitario, l.subtotal,
           coalesce(l.ajuste, 0), coalesce(l.titular, 'PRODUCTOS'), coalesce(l.mueve_stock, true)
    from jsonb_to_recordset(p_lineas) as l(producto_id uuid, nombre text, tipo text, cantidad numeric,
                                           precio_unitario numeric, subtotal numeric, ajuste numeric,
                                           titular text, mueve_stock boolean);

    insert into public.venta_pagos (empresa_id, venta_id, medio, monto, titular)
    select a.empresa_id, id_venta, x.medio, x.monto, coalesce(x.titular, 'PRODUCTOS')
    from jsonb_to_recordset(coalesce(p_pagos, '[]'::jsonb)) as x(medio text, monto numeric, titular text)
    where x.monto > 0;

    return id_venta;
end;
$$;

-- La venta como JSON: los pagos ahora dicen de qué titular son
create or replace function privado.venta_json(p_venta uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
    select to_jsonb(v)
        || jsonb_build_object(
            'items', coalesce((select jsonb_agg(to_jsonb(i) - 'empresa_id' order by i.nombre, i.titular desc)
                                 from public.venta_items i where i.venta_id = v.id), '[]'::jsonb),
            'pagos', coalesce((select jsonb_agg(jsonb_build_object('medio', p.medio, 'monto', p.monto, 'titular', p.titular)
                                                order by p.titular desc, p.medio)
                                 from public.venta_pagos p where p.venta_id = v.id), '[]'::jsonb)
        )
    from public.ventas v
    where v.id = p_venta;
$$;

-- Ítems de una venta en el formato que espera mover_stock / consumo_stock
create or replace function privado.items_de_venta(p_venta uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
    select coalesce(jsonb_agg(jsonb_build_object('producto_id', i.producto_id, 'cantidad', i.cantidad,
                                                 'mueve_stock', i.mueve_stock)), '[]'::jsonb)
    from public.venta_items i where i.venta_id = p_venta;
$$;


-- ---------------------------------------------------------------------
-- 6. registrar_venta: cobro por titular e invitación
-- ---------------------------------------------------------------------
drop function public.registrar_venta(text, text, jsonb, jsonb, numeric);
create function public.registrar_venta(
    p_sesion            text,
    p_clave             text,
    p_items             jsonb,
    p_pagos             jsonb default null,     -- [{medio, monto, titular}]
    p_monto_a_cobrar    numeric default null,   -- ajuste si hay un solo titular
    p_montos            jsonb default null,     -- {"PRODUCTOS": n, "ALQUILERES": n}
    p_invitacion        boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, case when p_invitacion then 'venta.invitar' else 'venta.crear' end);
    existente   uuid;
    caja        uuid;
    lineas      jsonb;
    subs        jsonb;
    subtotal    numeric;
    cobro       jsonb;
    stock       jsonb;
    id_venta    uuid;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;

    select id into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if existente is not null then
        return jsonb_build_object('venta', privado.venta_json(existente), 'vuelto',
               (select vuelto from public.ventas where id = existente), 'repetida', true, 'stock', '[]'::jsonb);
    end if;

    caja := privado.caja_abierta(a.empresa_id);
    lineas := privado.lineas_venta(a.empresa_id, p_items);
    subs := privado.subtotales(lineas);
    select sum((l ->> 'subtotal')::numeric) into subtotal from jsonb_array_elements(lineas) l;

    if p_invitacion then
        -- Todo en $0: el ajuste de cada línea es −subtotal, sin pagos ni vuelto
        cobro := jsonb_build_object('montos', '{}'::jsonb, 'total', 0, 'vuelto', 0, 'pagos', '[]'::jsonb);
    else
        cobro := privado.cobro_titulares(subs, p_pagos, p_monto_a_cobrar, p_montos);
    end if;

    select coalesce(jsonb_agg(jsonb_build_object('producto_id', m.producto_id, 'stock', m.stock_actual)), '[]'::jsonb)
      into stock
      from privado.mover_stock(a.empresa_id, lineas, -1) m;

    id_venta := privado.insertar_venta(
        a, caja, 'COMPLETADO', null, null,
        privado.repartir_titulares(lineas, cobro -> 'montos'),
        subtotal, (cobro ->> 'total')::numeric, (cobro ->> 'vuelto')::numeric,
        cobro -> 'pagos', p_clave, true, p_invitacion
    );
    if p_invitacion then
        perform privado.auditar(a, 'venta.invitar', id_venta, jsonb_build_object('subtotal', subtotal));
    end if;

    return jsonb_build_object(
        'venta', privado.venta_json(id_venta),
        'vuelto', (cobro ->> 'vuelto')::numeric,
        'repetida', false,
        'stock', stock
    );
exception
    when unique_violation then
        perform privado.fallar(409, 'Esta venta ya se está registrando: reintentá en un momento');
end;
$$;


-- ---------------------------------------------------------------------
-- 7. anular_venta: repone el stock sin contar dos veces los combos mixtos
-- ---------------------------------------------------------------------
create or replace function public.anular_venta(p_sesion text, p_venta uuid, p_pin_autoriza text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'venta.anular', p_pin_autoriza);
    v       public.ventas;
    caja    uuid;
    stock   jsonb := '[]'::jsonb;
begin
    select * into v from public.ventas where id = p_venta and empresa_id = a.empresa_id for update;
    if not found then
        perform privado.fallar(404, 'Venta no encontrada');
    end if;
    if v.estado = 'ANULADO' then
        return jsonb_build_object('venta', privado.venta_json(v.id), 'repetida', true, 'stock', stock);
    end if;
    if v.estado <> 'COMPLETADO' then
        perform privado.fallar(409, 'Solo se anulan ventas cobradas');
    end if;
    if v.cuenta_corriente_id is not null then
        perform privado.fallar(409, 'Es el cobro de una cuenta corriente: usá "anular cobro"');
    end if;

    caja := privado.caja_abierta(a.empresa_id);
    if caja <> v.caja_id then
        perform privado.fallar(409, 'La caja de esa venta ya está cerrada');
    end if;

    if v.afecta_stock then
        select coalesce(jsonb_agg(jsonb_build_object('producto_id', m.producto_id, 'stock', m.stock_actual)), '[]'::jsonb)
          into stock from privado.mover_stock(a.empresa_id, privado.items_de_venta(v.id), 1) m;
    end if;

    update public.ventas
       set estado = 'ANULADO', anulada_en = now(), anulada_por = coalesce(a.autorizado_por, a.operador_id)
     where id = v.id;
    perform privado.auditar(a, 'venta.anular', v.id, jsonb_build_object('total', v.total));
    return jsonb_build_object('venta', privado.venta_json(v.id), 'repetida', false, 'stock', stock);
end;
$$;


-- ---------------------------------------------------------------------
-- 8. Vistas: caja y cuentas corrientes por titular
-- ---------------------------------------------------------------------
-- Columnas nuevas al final (una vista no puede cambiar el orden de las que ya tiene).
-- "descuentos" y "recargos" ya no incluyen las invitaciones: van aparte.
create or replace view public.cajas_resumen
with (security_invoker = true) as
select
    c.id as caja_id,
    c.empresa_id,
    c.estado,
    c.abierta_en,
    c.cerrada_en,
    c.efectivo_inicial,
    coalesce(p.efectivo, 0)        as cobrado_efectivo,
    coalesce(p.transferencia, 0)   as cobrado_transferencia,
    coalesce(p.tarjeta, 0)         as cobrado_tarjeta,
    coalesce(p.efectivo, 0) + coalesce(p.transferencia, 0) + coalesce(p.tarjeta, 0) as cobrado_total,
    coalesce(f.productos, 0)       as facturado_productos,
    coalesce(f.alquileres, 0)      as facturado_alquileres,
    coalesce(f.servicios, 0)       as facturado_servicios,
    coalesce(f.descuentos, 0)      as descuentos,
    coalesce(f.recargos, 0)        as recargos,
    coalesce(m.ingresos, 0)        as ingresos_efectivo,
    coalesce(m.egresos, 0)         as egresos_efectivo,
    c.efectivo_inicial + coalesce(p.efectivo, 0) + coalesce(m.ingresos, 0) - coalesce(m.egresos, 0)
                                   as efectivo_en_cajon,
    c.efectivo_esperado,
    c.efectivo_final,
    c.efectivo_retirado,
    c.diferencia,
    -- Por titular: lo cobrado por medio, lo vendido (neto), descuentos, recargos e invitado
    coalesce(p.prod_efectivo, 0)        as productos_efectivo,
    coalesce(p.prod_transferencia, 0)   as productos_transferencia,
    coalesce(p.prod_tarjeta, 0)         as productos_tarjeta,
    coalesce(f.prod_vendido, 0)         as productos_vendido,
    coalesce(f.prod_descuentos, 0)      as productos_descuentos,
    coalesce(f.prod_recargos, 0)        as productos_recargos,
    coalesce(f.prod_invitado, 0)        as productos_invitado,
    coalesce(p.alq_efectivo, 0)         as alquileres_efectivo,
    coalesce(p.alq_transferencia, 0)    as alquileres_transferencia,
    coalesce(p.alq_tarjeta, 0)          as alquileres_tarjeta,
    coalesce(f.alq_vendido, 0)          as alquileres_vendido,
    coalesce(f.alq_descuentos, 0)       as alquileres_descuentos,
    coalesce(f.alq_recargos, 0)         as alquileres_recargos,
    coalesce(f.alq_invitado, 0)         as alquileres_invitado,
    coalesce(f.invitaciones, 0)         as invitaciones
from public.cajas c
left join lateral (
    select
        sum(vp.monto) filter (where vp.medio = 'EFECTIVO')      as efectivo,
        sum(vp.monto) filter (where vp.medio = 'TRANSFERENCIA') as transferencia,
        sum(vp.monto) filter (where vp.medio = 'TARJETA')       as tarjeta,
        sum(vp.monto) filter (where vp.titular = 'PRODUCTOS'  and vp.medio = 'EFECTIVO')      as prod_efectivo,
        sum(vp.monto) filter (where vp.titular = 'PRODUCTOS'  and vp.medio = 'TRANSFERENCIA') as prod_transferencia,
        sum(vp.monto) filter (where vp.titular = 'PRODUCTOS'  and vp.medio = 'TARJETA')       as prod_tarjeta,
        sum(vp.monto) filter (where vp.titular = 'ALQUILERES' and vp.medio = 'EFECTIVO')      as alq_efectivo,
        sum(vp.monto) filter (where vp.titular = 'ALQUILERES' and vp.medio = 'TRANSFERENCIA') as alq_transferencia,
        sum(vp.monto) filter (where vp.titular = 'ALQUILERES' and vp.medio = 'TARJETA')       as alq_tarjeta
    from public.ventas v
    join public.venta_pagos vp on vp.venta_id = v.id
    where v.caja_id = c.id and v.estado = 'COMPLETADO'
) p on true
left join lateral (
    select
        sum(i.neto) filter (where i.tipo in ('REVENTA', 'ELABORADO', 'COMBO') and i.titular = 'PRODUCTOS') as productos,
        sum(i.neto) filter (where i.titular = 'ALQUILERES')                                               as alquileres,
        sum(i.neto) filter (where i.tipo = 'SERVICIO')                                                    as servicios,
        -sum(i.ajuste) filter (where i.ajuste < 0 and not v.invitacion)                                   as descuentos,
        sum(i.ajuste) filter (where i.ajuste > 0)                                                         as recargos,
        sum(i.neto) filter (where i.titular = 'PRODUCTOS')                                                as prod_vendido,
        -sum(i.ajuste) filter (where i.titular = 'PRODUCTOS' and i.ajuste < 0 and not v.invitacion)       as prod_descuentos,
        sum(i.ajuste) filter (where i.titular = 'PRODUCTOS' and i.ajuste > 0)                             as prod_recargos,
        sum(i.subtotal) filter (where i.titular = 'PRODUCTOS' and v.invitacion)                           as prod_invitado,
        sum(i.neto) filter (where i.titular = 'ALQUILERES')                                               as alq_vendido,
        -sum(i.ajuste) filter (where i.titular = 'ALQUILERES' and i.ajuste < 0 and not v.invitacion)      as alq_descuentos,
        sum(i.ajuste) filter (where i.titular = 'ALQUILERES' and i.ajuste > 0)                            as alq_recargos,
        sum(i.subtotal) filter (where i.titular = 'ALQUILERES' and v.invitacion)                          as alq_invitado,
        sum(i.subtotal) filter (where v.invitacion)                                                       as invitaciones
    from public.ventas v
    join public.venta_items i on i.venta_id = v.id
    where v.caja_id = c.id and v.estado = 'COMPLETADO'
) f on true
left join lateral (
    select
        sum(cm.monto) filter (where cm.tipo = 'INGRESO' and cm.medio = 'EFECTIVO') as ingresos,
        sum(cm.monto) filter (where cm.tipo = 'EGRESO'  and cm.medio = 'EFECTIVO') as egresos
    from public.caja_movimientos cm
    where cm.caja_id = c.id
) m on true;

create or replace view public.cuentas_corrientes_resumen
with (security_invoker = true) as
select
    cc.id,
    cc.empresa_id,
    cc.cliente,
    cc.estado,
    case
        when cc.estado = 'ABIERTA' and coalesce(pg.pagado, 0) > 0 then 'PARCIAL'
        else cc.estado
    end as estado_visible,
    cc.venta_final_id,
    cc.abierta_en,
    cc.cerrada_en,
    coalesce(cg.cargos, 0) as total_cargos,
    coalesce(pg.pagado, 0) as total_pagado,
    case
        when cc.estado = 'ABIERTA' then coalesce(cg.cargos, 0) - coalesce(pg.pagado, 0)
        else 0
    end as saldo,
    coalesce(cg.cargos_prod, 0) as cargos_productos,
    coalesce(cg.cargos_alq, 0)  as cargos_alquileres,
    coalesce(pg.pagado_prod, 0) as pagado_productos,
    coalesce(pg.pagado_alq, 0)  as pagado_alquileres,
    case when cc.estado = 'ABIERTA' then coalesce(cg.cargos_prod, 0) - coalesce(pg.pagado_prod, 0) else 0 end
        as saldo_productos,
    case when cc.estado = 'ABIERTA' then coalesce(cg.cargos_alq, 0) - coalesce(pg.pagado_alq, 0) else 0 end
        as saldo_alquileres
from public.cuentas_corrientes cc
left join lateral (
    select sum(v.total) as cargos,
           sum((select sum(i.subtotal) from public.venta_items i where i.venta_id = v.id and i.titular = 'PRODUCTOS'))  as cargos_prod,
           sum((select sum(i.subtotal) from public.venta_items i where i.venta_id = v.id and i.titular = 'ALQUILERES')) as cargos_alq
    from public.ventas v
    where v.cuenta_corriente_id = cc.id and v.estado in ('PENDIENTE', 'LIQUIDADO')
) cg on true
left join lateral (
    select sum(p.monto) as pagado,
           sum(p.monto) filter (where p.titular = 'PRODUCTOS')  as pagado_prod,
           sum(p.monto) filter (where p.titular = 'ALQUILERES') as pagado_alq
    from public.cc_pagos p
    where p.cuenta_id = cc.id and p.anulado_en is null
) pg on true;


-- ---------------------------------------------------------------------
-- 9. Cuentas corrientes por titular
-- ---------------------------------------------------------------------

-- pagar_cc: el pago es de un titular (si la cuenta tiene uno solo, se deduce)
drop function public.pagar_cc(text, uuid, text, text, numeric);
create function public.pagar_cc(
    p_sesion    text,
    p_cuenta    uuid,
    p_clave     text,
    p_medio     text,
    p_monto     numeric,
    p_titular   text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'cc.pagar');
    cc      public.cuentas_corrientes := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    r       public.cuentas_corrientes_resumen;
    titular text := p_titular;
    saldo   numeric;
begin
    if exists (select 1 from public.cc_pagos where cuenta_id = cc.id and clave = p_clave) then
        return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', true);
    end if;
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Esa cuenta ya no está abierta');
    end if;
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    if p_monto is null or round(p_monto, 2) <= 0 then
        perform privado.fallar(400, 'El monto debe ser mayor a 0');
    end if;

    select * into r from public.cuentas_corrientes_resumen x where x.id = cc.id;
    if titular is null then
        if r.cargos_alquileres > 0 and r.cargos_productos > 0 then
            perform privado.fallar(400, 'Indicá si el pago es de productos o de alquileres');
        end if;
        titular := case when r.cargos_alquileres > 0 then 'ALQUILERES' else 'PRODUCTOS' end;
    elsif titular not in ('PRODUCTOS', 'ALQUILERES') then
        perform privado.fallar(400, 'Titular inválido');
    end if;
    saldo := case when titular = 'ALQUILERES' then r.saldo_alquileres else r.saldo_productos end;
    if round(p_monto, 2) > saldo then
        perform privado.fallar(400, format('El pago supera el saldo de %s (%s)', lower(titular), trim_scale(saldo)));
    end if;

    insert into public.cc_pagos (empresa_id, cuenta_id, clave, medio, monto, operador_id, titular)
    values (a.empresa_id, cc.id, p_clave, p_medio, round(p_monto, 2), a.operador_id, titular);
    perform privado.auditar(a, 'cc.pagar', cc.id,
        jsonb_build_object('medio', p_medio, 'monto', round(p_monto, 2), 'titular', titular));
    return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', false);
exception
    when check_violation then
        perform privado.fallar(400, 'Medio de pago inválido');
end;
$$;

-- finalizar_cc: cada titular se cobra con su monto (redondeo propio) y sus pagos
drop function public.finalizar_cc(text, uuid, text, numeric);
create function public.finalizar_cc(
    p_sesion            text,
    p_cuenta            uuid,
    p_clave             text,
    p_monto_a_cobrar    numeric default null,   -- si la cuenta tiene un solo titular
    p_montos            jsonb default null      -- {"PRODUCTOS": n, "ALQUILERES": n}
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'cc.finalizar');
    existente   uuid;
    cc          public.cuentas_corrientes;
    r           public.cuentas_corrientes_resumen;
    caja        uuid;
    t           text;
    cargos_t    numeric;
    pagado_t    numeric;
    monto_t     numeric;
    montos      jsonb := '{}'::jsonb;
    total       numeric := 0;
    titulares   integer;
    lineas      jsonb;
    pagos       jsonb;
    id_venta    uuid;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    select id into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if existente is not null then
        return jsonb_build_object('venta', privado.venta_json(existente), 'repetida', true);
    end if;

    cc := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Esa cuenta ya no está abierta');
    end if;
    caja := privado.caja_abierta(a.empresa_id);

    select * into r from public.cuentas_corrientes_resumen x where x.id = cc.id;
    if r.total_cargos <= 0 then
        perform privado.fallar(400, 'La cuenta no tiene consumos para cobrar');
    end if;
    titulares := (r.cargos_productos > 0)::int + (r.cargos_alquileres > 0)::int;
    if titulares > 1 and p_monto_a_cobrar is not null then
        perform privado.fallar(400, 'Con productos y alquileres, el monto se ajusta por separado en cada parte');
    end if;

    foreach t in array array['PRODUCTOS', 'ALQUILERES'] loop
        cargos_t := case when t = 'PRODUCTOS' then r.cargos_productos else r.cargos_alquileres end;
        pagado_t := case when t = 'PRODUCTOS' then r.pagado_productos else r.pagado_alquileres end;
        if cargos_t <= 0 then
            continue;
        end if;
        monto_t := round(coalesce((p_montos ->> t)::numeric, p_monto_a_cobrar, cargos_t), 2);
        if monto_t <= 0 or monto_t > cargos_t then
            perform privado.fallar(400, format('%s: el monto tiene que ser mayor a 0 y no superar %s', initcap(lower(t)), trim_scale(cargos_t)));
        end if;
        if pagado_t < monto_t then
            perform privado.fallar(400, format('%s: faltan %s, registrá otro pago antes de finalizar', initcap(lower(t)), trim_scale(monto_t - pagado_t)));
        end if;
        if pagado_t > monto_t then
            perform privado.fallar(400, format('%s: los pagos superan el monto a cobrar por %s', initcap(lower(t)), trim_scale(pagado_t - monto_t)));
        end if;
        montos := montos || jsonb_build_object(t, monto_t);
        total := total + monto_t;
    end loop;

    -- Las líneas de la venta final: todo lo consumido, agrupado por producto y titular
    select jsonb_agg(jsonb_build_object(
               'producto_id', g.producto_id, 'nombre', g.nombre, 'tipo', g.tipo, 'cantidad', g.cantidad,
               'titular', g.titular, 'mueve_stock', g.mueve_stock,
               'precio_unitario', round(g.subtotal / g.cantidad, 2), 'subtotal', g.subtotal
           ) order by g.nombre, g.producto_id, g.titular desc)
      into lineas
      from (
          select i.producto_id, i.nombre, i.tipo, i.titular, i.mueve_stock,
                 sum(i.cantidad) as cantidad, sum(i.subtotal) as subtotal
          from public.venta_items i
          join public.ventas v on v.id = i.venta_id
          where v.cuenta_corriente_id = cc.id and v.estado = 'PENDIENTE'
          group by i.producto_id, i.nombre, i.tipo, i.titular, i.mueve_stock
      ) g;

    select jsonb_agg(jsonb_build_object('medio', g.medio, 'monto', g.monto, 'titular', g.titular))
      into pagos
      from (
          select p.medio, p.titular, sum(p.monto) as monto
          from public.cc_pagos p
          where p.cuenta_id = cc.id and p.anulado_en is null
          group by p.medio, p.titular
      ) g;

    -- afecta_stock = false: el stock ya salió con cada consumo
    id_venta := privado.insertar_venta(a, caja, 'COMPLETADO', cc.id, cc.cliente,
                                       privado.repartir_titulares(lineas, montos),
                                       r.total_cargos, total, 0, pagos, p_clave, false);

    update public.cc_pagos set venta_final_id = id_venta
     where cuenta_id = cc.id and anulado_en is null and venta_final_id is null;
    update public.ventas set estado = 'LIQUIDADO'
     where cuenta_corriente_id = cc.id and estado = 'PENDIENTE';
    update public.cuentas_corrientes
       set estado = 'SALDADA', venta_final_id = id_venta, cerrada_en = now()
     where id = cc.id;

    perform privado.auditar(a, 'cc.finalizar', cc.id, jsonb_build_object('venta', id_venta, 'montos', montos));
    return jsonb_build_object('venta', privado.venta_json(id_venta), 'repetida', false);
end;
$$;

-- devolver_cc: en un combo mixto se devuelven las dos partes juntas
create or replace function public.devolver_cc(
    p_sesion    text,
    p_cuenta    uuid,
    p_clave     text,
    p_venta     uuid,
    p_producto  uuid,
    p_cantidad  numeric
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'cc.devolver');
    cc          public.cuentas_corrientes := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    v           public.ventas;
    it          public.venta_items;
    max_cant    numeric;
    nombre_prod text;
    parte       numeric;
    monto       numeric := 0;
    caja_abierta boolean;
    movidos     jsonb;
    stock       jsonb;
    r           public.cuentas_corrientes_resumen;
begin
    if exists (select 1 from public.cc_devoluciones where cuenta_id = cc.id and clave = p_clave) then
        return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', true, 'stock', '[]'::jsonb);
    end if;
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Solo se devuelve de una cuenta abierta');
    end if;

    select * into v from public.ventas
     where id = p_venta and cuenta_corriente_id = cc.id and estado = 'PENDIENTE' for update;
    if not found then
        perform privado.fallar(404, 'Ese consumo no está en la cuenta');
    end if;
    select min(i.cantidad), min(i.nombre) into max_cant, nombre_prod
      from public.venta_items i where i.venta_id = v.id and i.producto_id = p_producto;
    if max_cant is null then
        perform privado.fallar(404, 'Ese producto no está en el consumo');
    end if;
    if p_cantidad is null or p_cantidad <= 0 or p_cantidad > max_cant then
        perform privado.fallar(400, format('La cantidad tiene que ser mayor a 0 y como máximo %s', trim_scale(max_cant)));
    end if;

    -- Cada parte (una o dos, según el titular) baja en la misma proporción
    for it in select * from public.venta_items i where i.venta_id = v.id and i.producto_id = p_producto for update loop
        parte := case when p_cantidad = it.cantidad then it.subtotal else round(it.subtotal * p_cantidad / it.cantidad, 2) end;
        if p_cantidad = it.cantidad then
            delete from public.venta_items where id = it.id;
        else
            update public.venta_items set cantidad = cantidad - p_cantidad, subtotal = subtotal - parte where id = it.id;
        end if;
        monto := monto + parte;
    end loop;
    update public.ventas set subtotal = subtotal - monto, total = total - monto where id = v.id;
    if not exists (select 1 from public.venta_items where venta_id = v.id) then
        update public.ventas set estado = 'ANULADO', anulada_en = now(), anulada_por = a.operador_id where id = v.id;
    end if;

    -- No puede quedar saldo a favor del cliente en ningún titular
    select * into r from public.cuentas_corrientes_resumen x where x.id = cc.id;
    if r.cargos_productos < r.pagado_productos or r.cargos_alquileres < r.pagado_alquileres then
        perform privado.fallar(409, format('La cuenta ya tiene pagos por %s: no se puede devolver tanto', r.total_pagado));
    end if;

    select (c.estado = 'abierta') into caja_abierta from public.cajas c where c.id = v.caja_id;
    select coalesce(jsonb_agg(to_jsonb(m)), '[]'::jsonb) into movidos
      from privado.mover_stock(a.empresa_id, jsonb_build_array(jsonb_build_object('producto_id', p_producto, 'cantidad', p_cantidad)), 1) m;
    if not caja_abierta then
        perform privado.registrar_movimiento(a, 'DEVOLUCION', 'VENTA', v.id, movidos);
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('producto_id', m ->> 'producto_id', 'stock', (m ->> 'stock_actual')::numeric)), '[]'::jsonb)
      into stock from jsonb_array_elements(movidos) m;

    insert into public.cc_devoluciones (empresa_id, cuenta_id, clave, venta_id, producto_id, nombre, cantidad, monto, operador_id)
    values (a.empresa_id, cc.id, p_clave, v.id, p_producto, nombre_prod, p_cantidad, monto, a.operador_id);

    if r.total_cargos = 0 and r.total_pagado = 0 then
        update public.cuentas_corrientes set estado = 'ANULADA', cerrada_en = now() where id = cc.id;
    end if;

    perform privado.auditar(a, 'cc.devolver', cc.id, jsonb_build_object('producto', p_producto, 'cantidad', p_cantidad, 'monto', monto));
    return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', false, 'stock', stock);
end;
$$;


-- ---------------------------------------------------------------------
-- 10. cerrar_caja: el movimiento de stock no cuenta dos veces los combos mixtos
-- ---------------------------------------------------------------------
create or replace function public.cerrar_caja(p_sesion text, p_efectivo_en_caja numeric, p_efectivo_retirado numeric default 0)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'caja.cerrar');
    caja        uuid := privado.caja_abierta(a.empresa_id, 'update');
    en_cajon    numeric;
    retirado    numeric := round(coalesce(p_efectivo_retirado, 0), 2);
    final       numeric := round(p_efectivo_en_caja, 2);
    vendido     jsonb;
    mov_items   jsonb;
begin
    if final is null or final < 0 or retirado < 0 then
        perform privado.fallar(400, 'El efectivo en caja y el retirado deben ser números mayores o iguales a 0');
    end if;

    select r.efectivo_en_cajon into en_cajon from public.cajas_resumen r where r.caja_id = caja;

    select jsonb_agg(jsonb_build_object('producto_id', i.producto_id, 'cantidad', i.cantidad))
      into vendido
      from public.venta_items i
      join public.ventas v on v.id = i.venta_id
     where v.caja_id = caja and v.afecta_stock and i.mueve_stock
       and v.estado in ('COMPLETADO', 'PENDIENTE', 'LIQUIDADO');

    if vendido is not null then
        select jsonb_agg(jsonb_build_object(
                   'producto_id', cs.producto_id,
                   'delta', -cs.cantidad,
                   'stock_actual', p.stock,
                   'stock_anterior', p.stock + cs.cantidad))
          into mov_items
          from privado.consumo_stock(a.empresa_id, vendido) cs
          join public.productos p on p.id = cs.producto_id;
        perform privado.registrar_movimiento(a, 'VENTA', 'CAJA', caja, mov_items);
    end if;

    update public.cajas
       set estado = 'cerrada',
           cerrada_en = now(),
           cerrada_por = a.operador_id,
           efectivo_final = final,
           efectivo_retirado = retirado,
           efectivo_esperado = en_cajon - retirado,
           diferencia = (final + retirado) - en_cajon
     where id = caja;

    perform privado.auditar(a, 'caja.cerrar', caja, jsonb_build_object('diferencia', (final + retirado) - en_cajon));
    return (select to_jsonb(r) from public.cajas_resumen r where r.caja_id = caja);
end;
$$;


-- ---------------------------------------------------------------------
-- 11. Catálogo: precio_alquiler en altas y en el modo edición
-- ---------------------------------------------------------------------
create or replace function public.crear_producto(p_sesion text, p_datos jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'productos.editar');
    p       public.productos;
    comps   jsonb := coalesce(p_datos -> 'componentes', '[]'::jsonb);
begin
    insert into public.productos (empresa_id, nombre, tipo, categoria_id, unidad, precio_venta, precio_compra,
                                  controla_stock, stock, stock_minimo, precio_alquiler)
    values (
        a.empresa_id,
        trim(p_datos ->> 'nombre'),
        p_datos ->> 'tipo',
        nullif(p_datos ->> 'categoria_id', '')::uuid,
        coalesce(p_datos ->> 'unidad', 'UNIDAD'),
        coalesce((p_datos ->> 'precio_venta')::numeric, 0),
        coalesce((p_datos ->> 'precio_compra')::numeric, 0),
        coalesce((p_datos ->> 'controla_stock')::boolean, false),
        coalesce((p_datos ->> 'stock')::numeric, 0),
        (p_datos ->> 'stock_minimo')::numeric,
        coalesce((p_datos ->> 'precio_alquiler')::numeric, 0)
    )
    returning * into p;

    if p.tipo in ('COMBO', 'ELABORADO') then
        if jsonb_array_length(comps) = 0 then
            perform privado.fallar(400, 'Un combo o elaborado necesita al menos un componente');
        end if;
        insert into public.componentes (empresa_id, producto_id, componente_id, cantidad)
        select a.empresa_id, p.id, c.componente_id, c.cantidad
        from jsonb_to_recordset(comps) as c(componente_id uuid, cantidad numeric);
    end if;

    if p.stock > 0 then
        perform privado.registrar_movimiento(a, 'AJUSTE', 'AJUSTE', p.id, jsonb_build_array(jsonb_build_object(
            'producto_id', p.id, 'delta', p.stock, 'stock_anterior', 0, 'stock_actual', p.stock)));
    end if;

    perform privado.auditar(a, 'producto.crear', p.id, jsonb_build_object('nombre', p.nombre, 'tipo', p.tipo));
    return to_jsonb(p);
exception
    when check_violation or not_null_violation then
        perform privado.fallar(400, case
            when sqlerrm like '%precio_alquiler_hasta_precio%' then 'La parte de alquiler no puede superar el precio del combo'
            when sqlerrm like '%precio_alquiler_solo_combo%' then 'Solo un combo puede tener una parte de alquiler'
            else 'Datos del producto inválidos (' || sqlerrm || ')' end);
    when unique_violation then
        perform privado.fallar(400, 'Hay componentes repetidos');
    when foreign_key_violation then
        perform privado.fallar(400, 'Algún componente o la categoría no existe');
end;
$$;

create or replace function public.actualizar_productos(p_sesion text, p_cambios jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'productos.editar');
    c       jsonb;
    n       integer := 0;
begin
    if p_cambios is null or jsonb_typeof(p_cambios) <> 'array' or jsonb_array_length(p_cambios) = 0 then
        perform privado.fallar(400, 'No hay cambios para guardar');
    end if;

    for c in select * from jsonb_array_elements(p_cambios) loop
        update public.productos
           set nombre          = case when c ? 'nombre'          then trim(c ->> 'nombre')                  else nombre end,
               precio_venta    = case when c ? 'precio_venta'    then (c ->> 'precio_venta')::numeric       else precio_venta end,
               precio_compra   = case when c ? 'precio_compra'   then (c ->> 'precio_compra')::numeric      else precio_compra end,
               precio_alquiler = case when c ? 'precio_alquiler' then (c ->> 'precio_alquiler')::numeric    else precio_alquiler end,
               categoria_id    = case when c ? 'categoria_id'    then nullif(c ->> 'categoria_id', '')::uuid else categoria_id end,
               stock_minimo    = case when c ? 'stock_minimo'    then (c ->> 'stock_minimo')::numeric       else stock_minimo end
         where id = (c ->> 'id')::uuid and empresa_id = a.empresa_id and activo;
        if not found then
            perform privado.fallar(404, format('Fila %s: el producto no existe o fue eliminado', n + 1));
        end if;
        n := n + 1;
    end loop;

    perform privado.auditar(a, 'productos.actualizar', null, jsonb_build_object('cambios', p_cambios));
    return jsonb_build_object('actualizados', n);
exception
    when check_violation or not_null_violation then
        perform privado.fallar(400, format('Fila %s: datos inválidos (nombre vacío, precio negativo o parte de alquiler mayor al precio)', n + 1));
end;
$$;


-- ---------------------------------------------------------------------
-- 12. Permisos de las funciones nuevas o con firma nueva
-- ---------------------------------------------------------------------
revoke execute on all functions in schema privado from public, anon, authenticated;
revoke execute on function
    public.registrar_venta(text, text, jsonb, jsonb, numeric, jsonb, boolean),
    public.pagar_cc(text, uuid, text, text, numeric, text),
    public.finalizar_cc(text, uuid, text, numeric, jsonb)
from public, anon;
grant execute on function
    public.registrar_venta(text, text, jsonb, jsonb, numeric, jsonb, boolean),
    public.pagar_cc(text, uuid, text, text, numeric, text),
    public.finalizar_cc(text, uuid, text, numeric, jsonb)
to authenticated;
