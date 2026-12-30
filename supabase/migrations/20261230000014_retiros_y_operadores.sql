-- =====================================================================
-- 14 · Retiro por dueño al cerrar caja · eliminar operadores
-- =====================================================================
-- Al cerrar, el efectivo que queda en caja sigue siendo uno solo (el cajón
-- es uno), pero lo que se retira se anota por dueño: cuánto se llevó el de
-- productos y cuánto el de alquileres. efectivo_retirado queda como la suma.
--
-- Un operador eliminado no se borra (sus ventas y cajas lo siguen nombrando):
-- se marca con eliminado_en, se desactiva, libera su PIN y deja de listarse.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Retiro por dueño
-- ---------------------------------------------------------------------
alter table public.cajas
    add column retirado_productos  public.dinero check (retirado_productos >= 0),
    add column retirado_alquileres public.dinero check (retirado_alquileres >= 0);

-- Cajas cerradas antes de este cambio: no se sabe de quién fue el retiro
-- (quedan en null y la pantalla muestra solo el total).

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
    coalesce(f.invitaciones, 0)         as invitaciones,
    c.retirado_productos,
    c.retirado_alquileres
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


drop function public.cerrar_caja(text, numeric, numeric);
create function public.cerrar_caja(
    p_sesion                text,
    p_efectivo_en_caja      numeric,
    p_retirado_productos    numeric default 0,
    p_retirado_alquileres   numeric default 0
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'caja.cerrar');
    caja        uuid := privado.caja_abierta(a.empresa_id, 'update');
    en_cajon    numeric;
    ret_prod    numeric := round(coalesce(p_retirado_productos, 0), 2);
    ret_alq     numeric := round(coalesce(p_retirado_alquileres, 0), 2);
    retirado    numeric := ret_prod + ret_alq;
    final       numeric := round(p_efectivo_en_caja, 2);
    vendido     jsonb;
    mov_items   jsonb;
begin
    if final is null or final < 0 or ret_prod < 0 or ret_alq < 0 then
        perform privado.fallar(400, 'El efectivo en caja y los retiros deben ser números mayores o iguales a 0');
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
           retirado_productos = ret_prod,
           retirado_alquileres = ret_alq,
           efectivo_esperado = en_cajon - retirado,
           diferencia = (final + retirado) - en_cajon
     where id = caja;

    perform privado.auditar(a, 'caja.cerrar', caja, jsonb_build_object(
        'diferencia', (final + retirado) - en_cajon,
        'retirado_productos', ret_prod, 'retirado_alquileres', ret_alq));
    return (select to_jsonb(r) from public.cajas_resumen r where r.caja_id = caja);
end;
$$;


-- ---------------------------------------------------------------------
-- 2. Eliminar operadores
-- ---------------------------------------------------------------------
alter table public.operadores
    add column eliminado_en timestamptz,
    add constraint eliminado_inactivo check (eliminado_en is null or not activo);

grant select (eliminado_en) on public.operadores to authenticated;

create function public.eliminar_operador(p_empresa uuid, p_sesion text, p_operador uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'operadores.gestionar');
    op      public.operadores;
begin
    if a.empresa_id <> p_empresa then
        perform privado.fallar(403, 'El turno es de otra empresa');
    end if;
    select * into op from public.operadores
     where id = p_operador and empresa_id = p_empresa and eliminado_en is null
     for update;
    if not found then
        perform privado.fallar(404, 'Operador no encontrado');
    end if;
    if op.id = a.operador_id then
        perform privado.fallar(409, 'No podés eliminarte a vos mismo: entrá con otro encargado');
    end if;
    if op.rol = 'encargado' and op.activo and not exists (
        select 1 from public.operadores
         where empresa_id = p_empresa and rol = 'encargado' and activo and id <> op.id
    ) then
        perform privado.fallar(409, 'Tiene que quedar al menos un encargado activo');
    end if;

    update public.operadores
       set activo = false, eliminado_en = now(), actualizado_en = now()
     where id = op.id;
    delete from privado.turnos where operador_id = op.id;

    perform privado.auditar(a, 'operador.eliminar', op.id, jsonb_build_object('nombre', op.nombre, 'rol', op.rol));
end;
$$;

-- Un operador eliminado no se puede volver a editar ni activar
create or replace function privado.operador_no_eliminado()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if old.eliminado_en is not null and new.eliminado_en is not distinct from old.eliminado_en then
        perform privado.fallar(404, 'Operador no encontrado');
    end if;
    return new;
end;
$$;
create trigger operadores_no_eliminado
    before update on public.operadores
    for each row execute function privado.operador_no_eliminado();


-- ---------------------------------------------------------------------
-- 3. Permisos de ejecución
-- ---------------------------------------------------------------------
revoke execute on all functions in schema privado from public, anon, authenticated;
revoke execute on function
    public.cerrar_caja(text, numeric, numeric, numeric),
    public.eliminar_operador(uuid, text, uuid)
from public, anon;
grant execute on function
    public.cerrar_caja(text, numeric, numeric, numeric),
    public.eliminar_operador(uuid, text, uuid)
to authenticated;
