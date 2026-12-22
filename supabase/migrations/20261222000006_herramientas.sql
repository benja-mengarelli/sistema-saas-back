-- =====================================================================
-- 06 · Herramientas internas: líneas de venta, stock, cobro y reparto
-- =====================================================================
-- Estas funciones viven en "privado": no se pueden llamar desde el front,
-- solo desde las funciones públicas de los archivos 07 y 08.
--
-- Los ítems y pagos llegan del front como JSON:
--   items: [{"producto_id": "...", "cantidad": 2}, ...]
--   pagos: [{"medio": "EFECTIVO", "monto": 5000}, ...]
-- jsonb_to_recordset() convierte ese JSON en filas para poder consultarlo con SQL.
-- =====================================================================


-- ---------------------------------------------------------------------
-- Líneas de una venta: valida los ítems y les pone nombre, tipo y precio
-- ---------------------------------------------------------------------
-- Si el mismo producto viene dos veces, se suma en una sola línea.
-- Devuelve un JSON ordenado por nombre:
--   [{"producto_id", "nombre", "tipo", "cantidad", "precio_unitario", "subtotal"}]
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

    -- "with" arma pasos con nombre dentro de una misma consulta (CTE)
    with pedido as (
        select i.producto_id, sum(i.cantidad) as cantidad
        from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric)
        group by i.producto_id
    )
    select count(*), count(p.id),
           jsonb_agg(jsonb_build_object(
               'producto_id', p.id,
               'nombre', p.nombre,
               'tipo', p.tipo,
               'cantidad', pe.cantidad,
               'precio_unitario', p.precio_venta,
               'subtotal', round(p.precio_venta * pe.cantidad, 2)
           ) order by p.nombre, p.id) filter (where p.id is not null)
      into pedidos, encontrados, resultado
      from pedido pe
      left join public.productos p
        on p.id = pe.producto_id
       and p.empresa_id = p_empresa
       and p.activo
       and p.tipo <> 'INSUMO';

    if encontrados <> pedidos then
        perform privado.fallar(400, 'Algún producto no existe, está eliminado o no se vende');
    end if;
    return resultado;
end;
$$;


-- ---------------------------------------------------------------------
-- Consumo de stock: qué productos CON stock se mueven y cuánto
-- ---------------------------------------------------------------------
-- Consulta RECURSIVA: arranca con lo vendido y, en cada vuelta, reemplaza
-- combos y elaborados por sus componentes (multiplicando cantidades).
--   1 Combo burger → 1 Hamburguesa + 1 Stella → (1 Pan + 1 Medallón) + 1 Stella
-- Al final se queda solo con los productos que controlan stock.
create or replace function privado.consumo_stock(p_empresa uuid, p_items jsonb)
returns table (producto_id uuid, cantidad numeric)
language sql
stable
set search_path = ''
as $$
    with recursive arbol (id, cant) as (
        select i.producto_id, i.cantidad::numeric
        from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric)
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
-- Mover stock: descuenta (p_signo = -1) o repone (+1) lo que consume p_items
-- ---------------------------------------------------------------------
-- El update descuenta SOLO si alcanza ("and stock >= cantidad"): es atómico,
-- dos ventas simultáneas no pueden dejar el stock negativo.
-- Se recorre en orden de id: si dos transacciones bloquean las mismas filas,
-- lo hacen en el mismo orden y no se traban entre sí (deadlock).
create or replace function privado.mover_stock(p_empresa uuid, p_items jsonb, p_signo integer)
returns table (producto_id uuid, nombre text, delta numeric, stock_anterior numeric, stock_actual numeric)
language plpgsql
set search_path = ''
as $$
declare
    c       record;
    actual  numeric;
    nom     text;
begin
    for c in
        select cs.producto_id, cs.cantidad from privado.consumo_stock(p_empresa, p_items) cs order by cs.producto_id
    loop
        update public.productos p
           set stock = p.stock + p_signo * c.cantidad
         where p.id = c.producto_id
           and (p_signo > 0 or p.stock >= c.cantidad)
        returning p.stock, p.nombre into actual, nom;

        if not found then
            select p.nombre, p.stock into nom, actual from public.productos p where p.id = c.producto_id;
            perform privado.fallar(409, format('No hay stock suficiente de "%s" (quedan %s)', nom, trim_scale(actual)));
        end if;

        producto_id := c.producto_id;
        nombre := nom;
        delta := p_signo * c.cantidad;
        stock_actual := actual;
        stock_anterior := actual - p_signo * c.cantidad;
        return next;   -- agrega esta fila al resultado y sigue
    end loop;
end;
$$;

-- Registra un movimiento de stock con sus ítems (a partir del resultado de mover_stock)
create or replace function privado.registrar_movimiento(
    a           privado.actor,
    p_tipo      text,
    p_origen    text,
    p_origen_id uuid,
    p_items     jsonb   -- [{producto_id, delta, stock_anterior, stock_actual}]
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    mov uuid;
begin
    if p_items is null or jsonb_array_length(p_items) = 0 then
        return null;
    end if;
    insert into public.movimientos_stock (empresa_id, tipo, origen_tipo, origen_id, operador_id)
    values (a.empresa_id, p_tipo, p_origen, p_origen_id, a.operador_id)
    returning id into mov;

    insert into public.movimiento_items (empresa_id, movimiento_id, producto_id, cantidad, stock_anterior, stock_actual)
    select a.empresa_id, mov, i.producto_id, i.delta, i.stock_anterior, i.stock_actual
    from jsonb_to_recordset(p_items) as i(producto_id uuid, delta numeric, stock_anterior numeric, stock_actual numeric)
    where i.delta <> 0;
    return mov;
end;
$$;


-- ---------------------------------------------------------------------
-- Cobro: valida los pagos, calcula el vuelto y descuenta el vuelto del efectivo
-- ---------------------------------------------------------------------
-- Misma lógica que calcularCobro() del back de Node:
--   • total = monto a cobrar (redondeado) o, si no viene, el subtotal
--   • lo entregado tiene que cubrir el total
--   • el vuelto solo puede salir del efectivo
--   • se guarda lo APLICADO: el efectivo queda sin el vuelto
-- Acá no hace falta trabajar en centavos: numeric es exacto.
create or replace function privado.calcular_cobro(p_subtotal numeric, p_monto_a_cobrar numeric, p_pagos jsonb)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
    total       numeric := round(coalesce(p_monto_a_cobrar, p_subtotal), 2);
    entregado   numeric;
    efectivo    numeric;
    exceso      numeric;
    pagos       jsonb;
begin
    if total <= 0 then
        perform privado.fallar(400, 'El monto a cobrar debe ser mayor a 0');
    end if;
    if p_pagos is null or jsonb_typeof(p_pagos) <> 'array' or jsonb_array_length(p_pagos) = 0 then
        perform privado.fallar(400, 'Falta el pago');
    end if;
    if exists (
        select 1 from jsonb_to_recordset(p_pagos) as x(medio text, monto numeric)
        where x.medio is null or x.medio not in ('EFECTIVO', 'TRANSFERENCIA', 'TARJETA')
           or x.monto is null or x.monto < 0
    ) then
        perform privado.fallar(400, 'Pago inválido: medio desconocido o monto negativo');
    end if;

    select coalesce(sum(round(x.monto, 2)), 0),
           coalesce(sum(round(x.monto, 2)) filter (where x.medio = 'EFECTIVO'), 0)
      into entregado, efectivo
      from jsonb_to_recordset(p_pagos) as x(medio text, monto numeric);

    if entregado < total then
        perform privado.fallar(400, format('Los pagos no cubren el total (faltan %s)', total - entregado));
    end if;
    exceso := entregado - total;
    if exceso > efectivo then
        perform privado.fallar(400, 'El vuelto solo puede salir de lo pagado en efectivo');
    end if;

    -- Agrupar por medio y restar el vuelto del efectivo
    select coalesce(jsonb_agg(jsonb_build_object('medio', g.medio, 'monto', g.monto) order by g.medio), '[]'::jsonb)
      into pagos
      from (
          select x.medio,
                 sum(round(x.monto, 2)) - case when x.medio = 'EFECTIVO' then exceso else 0 end as monto
          from jsonb_to_recordset(p_pagos) as x(medio text, monto numeric)
          group by x.medio
      ) g
     where g.monto > 0;

    return jsonb_build_object('total', total, 'vuelto', exceso, 'pagos', pagos);
end;
$$;


-- ---------------------------------------------------------------------
-- Reparto del ajuste: imputa el descuento/recargo a cada línea en proporción
-- ---------------------------------------------------------------------
-- Igual que repartirTotal() de Node: la última línea absorbe el redondeo,
-- así la suma de los netos da EXACTO el total cobrado.
-- Recibe las líneas de lineas_venta() y devuelve las mismas con "ajuste".
create or replace function privado.repartir(p_lineas jsonb, p_total numeric)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
    base        numeric;
    acumulado   numeric := 0;
    n           integer := jsonb_array_length(p_lineas);
    i           integer;
    l           jsonb;
    neto        numeric;
    salida      jsonb := '[]'::jsonb;
begin
    select coalesce(sum((x ->> 'subtotal')::numeric), 0) into base from jsonb_array_elements(p_lineas) x;
    for i in 0 .. n - 1 loop
        l := p_lineas -> i;
        if i = n - 1 then
            neto := p_total - acumulado;
        elsif base > 0 then
            neto := round((l ->> 'subtotal')::numeric * p_total / base, 2);
        else
            neto := 0;
        end if;
        acumulado := acumulado + neto;
        -- jsonb_build_array(...) para agregar UN elemento: "array || objeto || objeto" agregaría dos
        salida := salida || jsonb_build_array(l || jsonb_build_object('ajuste', neto - (l ->> 'subtotal')::numeric));
    end loop;
    return salida;
end;
$$;


-- ---------------------------------------------------------------------
-- Caja abierta de la empresa
-- ---------------------------------------------------------------------
-- "for share" la bloquea en modo compartido: muchas ventas pueden tenerla a la vez,
-- pero cerrar_caja (que pide "for update") espera a que terminen. Así una venta
-- nunca queda registrada en una caja que se cerró a mitad de camino.
create or replace function privado.caja_abierta(p_empresa uuid, p_bloqueo text default 'share')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    id_caja uuid;
begin
    if p_bloqueo = 'update' then
        select id into id_caja from public.cajas where empresa_id = p_empresa and estado = 'abierta' for update;
    else
        select id into id_caja from public.cajas where empresa_id = p_empresa and estado = 'abierta' for share;
    end if;
    if id_caja is null then
        perform privado.fallar(409, 'No hay una caja abierta');
    end if;
    return id_caja;
end;
$$;


-- ---------------------------------------------------------------------
-- Una venta completa como JSON (con ítems y pagos), para devolverle al front
-- ---------------------------------------------------------------------
create or replace function privado.venta_json(p_venta uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
    select to_jsonb(v)
        || jsonb_build_object(
            'items', coalesce((select jsonb_agg(to_jsonb(i) - 'empresa_id' order by i.nombre)
                                 from public.venta_items i where i.venta_id = v.id), '[]'::jsonb),
            'pagos', coalesce((select jsonb_agg(jsonb_build_object('medio', p.medio, 'monto', p.monto) order by p.medio)
                                 from public.venta_pagos p where p.venta_id = v.id), '[]'::jsonb)
        )
    from public.ventas v
    where v.id = p_venta;
$$;

-- Inserta una venta con sus ítems (ya repartidos) y pagos. Devuelve el id.
create or replace function privado.insertar_venta(
    a               privado.actor,
    p_caja          uuid,
    p_estado        text,
    p_cuenta        uuid,
    p_cliente       text,
    p_lineas        jsonb,   -- salida de repartir()
    p_subtotal      numeric,
    p_total         numeric,
    p_vuelto        numeric,
    p_pagos         jsonb,
    p_clave         text,
    p_afecta_stock  boolean
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    id_venta uuid;
begin
    insert into public.ventas (empresa_id, caja_id, cuenta_corriente_id, estado, cliente, subtotal, total,
                               vuelto, afecta_stock, clave_idempotencia, operador_id)
    values (a.empresa_id, p_caja, p_cuenta, p_estado, coalesce(p_cliente, 'Consumidor'), p_subtotal, p_total,
            p_vuelto, p_afecta_stock, p_clave, a.operador_id)
    returning id into id_venta;

    insert into public.venta_items (empresa_id, venta_id, producto_id, nombre, tipo, cantidad, precio_unitario, subtotal, ajuste)
    select a.empresa_id, id_venta, l.producto_id, l.nombre, l.tipo, l.cantidad, l.precio_unitario, l.subtotal, coalesce(l.ajuste, 0)
    from jsonb_to_recordset(p_lineas) as l(producto_id uuid, nombre text, tipo text, cantidad numeric,
                                           precio_unitario numeric, subtotal numeric, ajuste numeric);

    insert into public.venta_pagos (empresa_id, venta_id, medio, monto)
    select a.empresa_id, id_venta, x.medio, x.monto
    from jsonb_to_recordset(coalesce(p_pagos, '[]'::jsonb)) as x(medio text, monto numeric)
    where x.monto > 0;

    return id_venta;
end;
$$;
