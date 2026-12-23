-- =====================================================================
-- 13 · Mesas
-- =====================================================================
-- Una mesa es una cuenta corriente con número: se abre sola al cargarle
-- la primera tanda y se libera al cobrarla. Cada cuenta guarda qué
-- operador la abrió, y cada tanda (venta PENDIENTE) ya guarda el suyo.
--
-- cobrar_cc cobra una cuenta en un solo paso: registra lo que falta pagar
-- (por titular, con vuelto) y la finaliza, todo en la misma transacción.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Columnas
-- ---------------------------------------------------------------------
alter table public.empresas
    add column mesas integer not null default 30 check (mesas between 0 and 300);

alter table public.cuentas_corrientes
    add column mesa        integer check (mesa > 0),
    add column abierta_por uuid references public.operadores (id);

-- Una mesa no puede tener dos cuentas abiertas a la vez
create unique index cuentas_mesa_abierta
    on public.cuentas_corrientes (empresa_id, mesa)
    where estado = 'ABIERTA' and mesa is not null;


-- ---------------------------------------------------------------------
-- 2. Vista: se agregan mesa, quién la abrió y su nombre (al final)
-- ---------------------------------------------------------------------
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
        as saldo_alquileres,
    cc.mesa,
    cc.abierta_por,
    op.nombre as abierta_por_nombre
from public.cuentas_corrientes cc
left join public.operadores op on op.id = cc.abierta_por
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
-- 3. cargar_cc: además de cuenta existente o cliente nuevo, acepta una mesa
-- ---------------------------------------------------------------------
drop function public.cargar_cc(text, text, jsonb, uuid, text);
create function public.cargar_cc(
    p_sesion    text,
    p_clave     text,
    p_items     jsonb,
    p_cuenta    uuid default null,
    p_cliente   text default null,
    p_mesa      integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'cc.cargar');
    existente   public.ventas;
    caja        uuid;
    cc          public.cuentas_corrientes;
    max_mesas   integer;
    lineas      jsonb;
    subtotal    numeric;
    stock       jsonb;
    id_venta    uuid;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    select * into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if found then
        return jsonb_build_object('venta', privado.venta_json(existente.id), 'cuenta', privado.cuenta_json(existente.cuenta_corriente_id),
                                  'repetida', true, 'stock', '[]'::jsonb);
    end if;

    caja := privado.caja_abierta(a.empresa_id);

    if p_cuenta is not null then
        cc := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
        if cc.estado <> 'ABIERTA' then
            perform privado.fallar(409, 'Esa cuenta ya no está abierta');
        end if;
    elsif p_mesa is not null then
        select mesas into max_mesas from public.empresas where id = a.empresa_id;
        if p_mesa < 1 or p_mesa > max_mesas then
            perform privado.fallar(400, format('La mesa tiene que ser del 1 al %s', max_mesas));
        end if;
        -- La mesa ya está ocupada: se suma a su cuenta. Si no, se abre.
        select * into cc from public.cuentas_corrientes
         where empresa_id = a.empresa_id and mesa = p_mesa and estado = 'ABIERTA'
         for update;
        if not found then
            begin
                insert into public.cuentas_corrientes (empresa_id, cliente, mesa, abierta_por)
                values (a.empresa_id, 'Mesa ' || p_mesa, p_mesa, a.operador_id)
                returning * into cc;
            exception when unique_violation then
                -- Otro operador la abrió en el mismo instante, o hay una cuenta llamada "Mesa N"
                select * into cc from public.cuentas_corrientes
                 where empresa_id = a.empresa_id and mesa = p_mesa and estado = 'ABIERTA';
                if not found then
                    perform privado.fallar(409, format('Ya hay una cuenta abierta llamada "Mesa %s": cambiale el nombre o cobrala', p_mesa));
                end if;
            end;
        end if;
    elsif coalesce(trim(p_cliente), '') <> '' then
        begin
            insert into public.cuentas_corrientes (empresa_id, cliente, abierta_por)
            values (a.empresa_id, trim(p_cliente), a.operador_id)
            returning * into cc;
        exception when unique_violation then
            perform privado.fallar(409, format('Ya hay una cuenta abierta a nombre de "%s": elegila de la lista', trim(p_cliente)));
        end;
    else
        perform privado.fallar(400, 'Elegí una cuenta o escribí el nombre del cliente');
    end if;

    lineas := privado.lineas_venta(a.empresa_id, p_items);
    select sum((l ->> 'subtotal')::numeric) into subtotal from jsonb_array_elements(lineas) l;

    select coalesce(jsonb_agg(jsonb_build_object('producto_id', m.producto_id, 'stock', m.stock_actual)), '[]'::jsonb)
      into stock from privado.mover_stock(a.empresa_id, lineas, -1) m;

    id_venta := privado.insertar_venta(a, caja, 'PENDIENTE', cc.id, cc.cliente, lineas,
                                       subtotal, subtotal, 0, null, p_clave, true);
    perform privado.auditar(a, 'cc.cargar', id_venta,
        jsonb_build_object('cuenta', cc.id, 'mesa', cc.mesa, 'total', subtotal));

    return jsonb_build_object('venta', privado.venta_json(id_venta), 'cuenta', privado.cuenta_json(cc.id),
                              'repetida', false, 'stock', stock);
end;
$$;


-- ---------------------------------------------------------------------
-- 4. cobrar_cc: paga lo que falta y finaliza, en un solo paso
-- ---------------------------------------------------------------------
-- p_pagos: [{medio, monto, titular}] con lo que entrega el cliente (puede
-- sobrar efectivo: se devuelve como vuelto). Los pagos parciales que ya
-- tenía la cuenta se respetan: solo se cobra la diferencia.
-- p_monto / p_montos: como en finalizar_cc (redondeo por titular).
create function public.cobrar_cc(
    p_sesion    text,
    p_cuenta    uuid,
    p_clave     text,
    p_pagos     jsonb default null,
    p_monto     numeric default null,
    p_montos    jsonb default null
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
    t           text;
    cargos_t    numeric;
    pagado_t    numeric;
    monto_t     numeric;
    titulares   integer;
    montos      jsonb := '{}'::jsonb;
    faltas      jsonb := '{}'::jsonb;
    hay_falta   boolean := false;
    cobro       jsonb;
    p           jsonb;
    resultado   jsonb;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    select id into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if existente is not null then
        return jsonb_build_object('venta', privado.venta_json(existente), 'vuelto', 0, 'repetida', true);
    end if;

    cc := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Esa cuenta ya no está abierta');
    end if;
    -- Bloquea la cuenta: dos cobros a la vez no pueden pagar dos veces
    perform 1 from public.cuentas_corrientes where id = cc.id for update;

    select * into r from public.cuentas_corrientes_resumen x where x.id = cc.id;
    if r.total_cargos <= 0 then
        perform privado.fallar(400, 'La cuenta no tiene consumos para cobrar');
    end if;
    titulares := (r.cargos_productos > 0)::int + (r.cargos_alquileres > 0)::int;
    if titulares > 1 and p_monto is not null then
        perform privado.fallar(400, 'Con productos y alquileres, el monto se ajusta por separado en cada parte');
    end if;

    foreach t in array array['PRODUCTOS', 'ALQUILERES'] loop
        cargos_t := case when t = 'PRODUCTOS' then r.cargos_productos else r.cargos_alquileres end;
        pagado_t := case when t = 'PRODUCTOS' then r.pagado_productos else r.pagado_alquileres end;
        if cargos_t <= 0 then
            continue;
        end if;
        monto_t := round(coalesce((p_montos ->> t)::numeric, p_monto, cargos_t), 2);
        if monto_t <= 0 or monto_t > cargos_t then
            perform privado.fallar(400, format('%s: el monto tiene que ser mayor a 0 y no superar %s', initcap(lower(t)), trim_scale(cargos_t)));
        end if;
        if pagado_t > monto_t then
            perform privado.fallar(400, format('%s: ya se pagaron %s, más que el monto a cobrar', initcap(lower(t)), trim_scale(pagado_t)));
        end if;
        montos := montos || jsonb_build_object(t, monto_t);
        faltas := faltas || jsonb_build_object(t, monto_t - pagado_t);
        hay_falta := hay_falta or monto_t > pagado_t;
    end loop;

    -- Solo los titulares a los que les falta algo reciben pagos
    select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into faltas
      from jsonb_each(faltas) where value::numeric > 0;

    if hay_falta then
        cobro := privado.cobro_titulares(faltas, p_pagos, null, null);
        for p in select * from jsonb_array_elements(cobro -> 'pagos') loop
            if (p ->> 'monto')::numeric > 0 then
                insert into public.cc_pagos (empresa_id, cuenta_id, clave, medio, monto, operador_id, titular)
                values (a.empresa_id, cc.id, p_clave || ':' || (p ->> 'titular') || ':' || (p ->> 'medio'),
                        p ->> 'medio', (p ->> 'monto')::numeric, a.operador_id, p ->> 'titular');
            end if;
        end loop;
    elsif p_pagos is not null and jsonb_array_length(p_pagos) > 0 then
        perform privado.fallar(400, 'La cuenta ya está paga: finalizala sin cargar pagos');
    end if;

    resultado := public.finalizar_cc(p_sesion, cc.id, p_clave, null, montos);
    return resultado || jsonb_build_object('vuelto', coalesce((cobro ->> 'vuelto')::numeric, 0));
end;
$$;


-- ---------------------------------------------------------------------
-- 5. Permisos de ejecución
-- ---------------------------------------------------------------------
revoke execute on all functions in schema privado from public, anon, authenticated;
revoke execute on function
    public.cargar_cc(text, text, jsonb, uuid, text, integer),
    public.cobrar_cc(text, uuid, text, jsonb, numeric, jsonb)
from public, anon;
grant execute on function
    public.cargar_cc(text, text, jsonb, uuid, text, integer),
    public.cobrar_cc(text, uuid, text, jsonb, numeric, jsonb)
to authenticated;
