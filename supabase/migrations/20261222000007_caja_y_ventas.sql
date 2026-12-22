-- =====================================================================
-- 07 · Caja y ventas
-- =====================================================================
-- Cada función pública es UNA transacción: si algo falla en el medio
-- (falta stock, la caja se cerró, un pago no cierra), se deshace todo y
-- no queda nada a medias. Es lo que hacía conTransaccion() en Node, pero
-- acá viene gratis: toda función corre dentro de una transacción.
-- =====================================================================


-- ---------------------------------------------------------------------
-- abrir_caja
-- ---------------------------------------------------------------------
create or replace function public.abrir_caja(p_sesion text, p_efectivo_inicial numeric)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'caja.abrir');
    nueva   public.cajas;
begin
    if p_efectivo_inicial is null or p_efectivo_inicial < 0 then
        perform privado.fallar(400, 'El efectivo inicial debe ser un número mayor o igual a 0');
    end if;
    insert into public.cajas (empresa_id, efectivo_inicial, abierta_por)
    values (a.empresa_id, round(p_efectivo_inicial, 2), a.operador_id)
    returning * into nueva;
    perform privado.auditar(a, 'caja.abrir', nueva.id, jsonb_build_object('efectivo_inicial', nueva.efectivo_inicial));
    return to_jsonb(nueva);
exception
    -- el índice "una caja abierta por empresa" ya lo impide
    when unique_violation then
        perform privado.fallar(409, 'Ya hay una caja abierta');
end;
$$;


-- ---------------------------------------------------------------------
-- movimiento_caja: ingreso o egreso manual (ej. "pago de hielo")
-- ---------------------------------------------------------------------
create or replace function public.movimiento_caja(p_sesion text, p_tipo text, p_medio text, p_monto numeric, p_motivo text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'caja.movimiento');
    caja    uuid := privado.caja_abierta(a.empresa_id);
    id_mov  uuid;
begin
    if p_monto is null or p_monto <= 0 then
        perform privado.fallar(400, 'El monto debe ser mayor a 0');
    end if;
    insert into public.caja_movimientos (empresa_id, caja_id, tipo, medio, monto, motivo, operador_id)
    values (a.empresa_id, caja, p_tipo, p_medio, round(p_monto, 2), coalesce(trim(p_motivo), ''), a.operador_id)
    returning id into id_mov;
    perform privado.auditar(a, 'caja.movimiento', id_mov);
    return id_mov;
exception
    when check_violation then
        perform privado.fallar(400, 'Tipo (INGRESO/EGRESO) o medio de pago inválido');
end;
$$;


-- ---------------------------------------------------------------------
-- registrar_venta: el corazón del punto de venta
-- ---------------------------------------------------------------------
-- Devuelve: { venta, vuelto, repetida, stock: [{producto_id, stock}] }
-- "stock" trae SOLO los productos que cambiaron: el front los actualiza sin
-- volver a pedir la lista entera (ahorra casi todo el tráfico).
create or replace function public.registrar_venta(
    p_sesion            text,
    p_clave             text,
    p_items             jsonb,
    p_pagos             jsonb,
    p_monto_a_cobrar    numeric default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'venta.crear');
    existente   uuid;
    caja        uuid;
    lineas      jsonb;
    subtotal    numeric;
    cobro       jsonb;
    stock       jsonb;
    id_venta    uuid;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;

    -- Idempotencia: si esta clave ya generó una venta, se devuelve esa (reintento tras un corte)
    select id into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if existente is not null then
        return jsonb_build_object('venta', privado.venta_json(existente), 'vuelto',
               (select vuelto from public.ventas where id = existente), 'repetida', true, 'stock', '[]'::jsonb);
    end if;

    caja := privado.caja_abierta(a.empresa_id);
    lineas := privado.lineas_venta(a.empresa_id, p_items);
    select sum((l ->> 'subtotal')::numeric) into subtotal from jsonb_array_elements(lineas) l;
    cobro := privado.calcular_cobro(subtotal, p_monto_a_cobrar, p_pagos);

    -- Descuenta stock (falla con 409 si no alcanza) y junta los stocks nuevos
    select coalesce(jsonb_agg(jsonb_build_object('producto_id', m.producto_id, 'stock', m.stock_actual)), '[]'::jsonb)
      into stock
      from privado.mover_stock(a.empresa_id, lineas, -1) m;

    id_venta := privado.insertar_venta(
        a, caja, 'COMPLETADO', null, null,
        privado.repartir(lineas, (cobro ->> 'total')::numeric),
        subtotal, (cobro ->> 'total')::numeric, (cobro ->> 'vuelto')::numeric,
        cobro -> 'pagos', p_clave, true
    );

    return jsonb_build_object(
        'venta', privado.venta_json(id_venta),
        'vuelto', (cobro ->> 'vuelto')::numeric,
        'repetida', false,
        'stock', stock
    );
exception
    -- Dos pedidos con la misma clave al mismo tiempo: el segundo choca con el índice único.
    when unique_violation then
        perform privado.fallar(409, 'Esta venta ya se está registrando: reintentá en un momento');
end;
$$;


-- ---------------------------------------------------------------------
-- anular_venta (solo encargado, o con su PIN de autorización)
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
    items   jsonb;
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
        select jsonb_agg(jsonb_build_object('producto_id', i.producto_id, 'cantidad', i.cantidad))
          into items from public.venta_items i where i.venta_id = v.id;
        select coalesce(jsonb_agg(jsonb_build_object('producto_id', m.producto_id, 'stock', m.stock_actual)), '[]'::jsonb)
          into stock from privado.mover_stock(a.empresa_id, items, 1) m;
    end if;

    update public.ventas
       set estado = 'ANULADO', anulada_en = now(), anulada_por = coalesce(a.autorizado_por, a.operador_id)
     where id = v.id;
    perform privado.auditar(a, 'venta.anular', v.id, jsonb_build_object('total', v.total));
    return jsonb_build_object('venta', privado.venta_json(v.id), 'repetida', false, 'stock', stock);
end;
$$;


-- ---------------------------------------------------------------------
-- cerrar_caja
-- ---------------------------------------------------------------------
-- Además de la foto del efectivo, registra UN movimiento de stock tipo VENTA
-- con todo lo que salió en la caja (como hacía cerrarVentasDelDia en Node).
-- El stock ya se descontó en cada venta; el movimiento es el registro histórico.
create or replace function public.cerrar_caja(p_sesion text, p_efectivo_en_caja numeric, p_efectivo_retirado numeric default 0)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'caja.cerrar');
    caja        uuid := privado.caja_abierta(a.empresa_id, 'update');   -- espera a las ventas en curso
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

    -- Todo lo que salió del stock en esta caja: ventas cobradas y consumos de CC
    select jsonb_agg(jsonb_build_object('producto_id', i.producto_id, 'cantidad', i.cantidad))
      into vendido
      from public.venta_items i
      join public.ventas v on v.id = i.venta_id
     where v.caja_id = caja and v.afecta_stock and v.estado in ('COMPLETADO', 'PENDIENTE', 'LIQUIDADO');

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
           efectivo_esperado = en_cajon - retirado,       -- lo que debía quedar
           diferencia = (final + retirado) - en_cajon      -- + sobrante, − faltante
     where id = caja;

    perform privado.auditar(a, 'caja.cerrar', caja, jsonb_build_object('diferencia', (final + retirado) - en_cajon));
    return (select to_jsonb(r) from public.cajas_resumen r where r.caja_id = caja);
end;
$$;
