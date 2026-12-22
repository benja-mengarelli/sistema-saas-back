-- =====================================================================
-- 04 · Seguridad (RLS), permisos y vistas de totales
-- =====================================================================
-- Cómo se protege cada dato, en tres capas:
--
-- 1. PERMISOS (grant/revoke): qué puede hacer cada ROL de la base sobre cada
--    tabla. Supabase usa dos roles para los pedidos del front:
--      anon          → sin sesión iniciada
--      authenticated → con sesión iniciada
--    Acá: anon no puede nada; authenticated solo puede LEER.
--
-- 2. RLS (Row Level Security): de lo que puede leer, QUÉ FILAS ve. Cada tabla
--    tiene una "policy" que se agrega sola a cada consulta como un where
--    invisible: "solo filas de empresas donde soy miembro activo".
--
-- 3. FUNCIONES: toda escritura (vender, cerrar caja, editar productos...) pasa
--    por funciones del archivo siguiente, que validan el PIN del operador, su
--    rol, el stock y la caja en una sola transacción. El front no puede hacer
--    un insert/update directo en ninguna tabla.
-- =====================================================================


-- ---------------------------------------------------------------------
-- ¿Soy miembro activo de esta empresa?
-- ---------------------------------------------------------------------
-- auth.uid() es el id de la cuenta que hace el pedido (lo pone Supabase a partir
-- del token de sesión). security definer: lee "miembros" sin pasar por su RLS.
create or replace function public.es_miembro(p_empresa uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1 from public.miembros m
        where m.empresa_id = p_empresa
          and m.user_id = auth.uid()
          and m.activo
    );
$$;


-- ---------------------------------------------------------------------
-- Permisos base
-- ---------------------------------------------------------------------
-- Supabase, por defecto, les da todos los permisos a anon y authenticated sobre
-- las tablas de "public" y confía en RLS. Acá lo cerramos explícito: aunque
-- alguna policy quedara mal, nadie podría escribir directo.
revoke all on all tables in schema public from anon, authenticated;
grant select on all tables in schema public to authenticated;

-- Las tablas que se creen en el futuro arrancan igual de cerradas
alter default privileges in schema public revoke all on tables from anon, authenticated;

-- El esquema privado (secreto del PIN, funciones internas) no se toca desde afuera
revoke all on schema privado from public;
revoke all on all functions in schema privado from public;

-- operadores: se pueden leer nombre y rol, NUNCA el hash del PIN.
-- Permiso por COLUMNA: se le saca el select general y se da columna por columna.
revoke select on public.operadores from authenticated;
grant select (id, empresa_id, nombre, rol, activo, creado_en) on public.operadores to authenticated;


-- ---------------------------------------------------------------------
-- RLS: activar y definir quién ve qué
-- ---------------------------------------------------------------------
-- Con RLS activado y SIN policies, una tabla no devuelve ninguna fila.
-- Cada policy abre exactamente lo que dice.

alter table public.empresas enable row level security;
create policy "miembros ven su empresa" on public.empresas
    for select to authenticated
    using (public.es_miembro(id));

alter table public.miembros enable row level security;
create policy "cada cuenta ve sus membresías" on public.miembros
    for select to authenticated
    using (user_id = auth.uid());

-- Todas las demás tablas tienen empresa_id y la misma regla. En vez de escribir
-- 17 veces lo mismo, un bloque "do" (código que corre una sola vez) recorre la lista.
do $$
declare
    tabla text;
begin
    foreach tabla in array array[
        'operadores', 'categorias', 'productos', 'componentes',
        'cajas', 'caja_movimientos', 'cuentas_corrientes',
        'ventas', 'venta_items', 'venta_pagos', 'cc_pagos', 'cc_devoluciones',
        'compras', 'compra_items', 'compra_pagos',
        'movimientos_stock', 'movimiento_items'
    ]
    loop
        execute format('alter table public.%I enable row level security', tabla);
        execute format(
            'create policy "miembros leen" on public.%I for select to authenticated using (public.es_miembro(empresa_id))',
            tabla
        );
    end loop;
end;
$$;


-- ---------------------------------------------------------------------
-- Vistas: los totales que antes eran contadores
-- ---------------------------------------------------------------------
-- Una vista es una consulta guardada con nombre: se lee como una tabla, pero
-- cada vez calcula desde las filas reales.
-- security_invoker = true: la vista respeta el RLS de QUIEN consulta. Sin esto,
-- correría con los permisos del dueño y mostraría datos de todas las empresas.

-- Resumen de cada caja: cobros por medio, facturación por tipo y efectivo esperado.
-- "left join lateral (...) on true" = para cada caja, corré esta subconsulta.
-- "sum(...) filter (where ...)" = sumá solo las filas que cumplen la condición.
create view public.cajas_resumen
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
    -- lo que debería haber AHORA en el cajón (antes de cualquier retiro de cierre)
    c.efectivo_inicial + coalesce(p.efectivo, 0) + coalesce(m.ingresos, 0) - coalesce(m.egresos, 0)
                                   as efectivo_en_cajon,
    c.efectivo_esperado,
    c.efectivo_final,
    c.efectivo_retirado,
    c.diferencia
from public.cajas c
left join lateral (
    select
        sum(vp.monto) filter (where vp.medio = 'EFECTIVO')      as efectivo,
        sum(vp.monto) filter (where vp.medio = 'TRANSFERENCIA') as transferencia,
        sum(vp.monto) filter (where vp.medio = 'TARJETA')       as tarjeta
    from public.ventas v
    join public.venta_pagos vp on vp.venta_id = v.id
    where v.caja_id = c.id and v.estado = 'COMPLETADO'
) p on true
left join lateral (
    select
        sum(i.neto) filter (where i.tipo in ('REVENTA', 'ELABORADO', 'COMBO')) as productos,
        sum(i.neto) filter (where i.tipo = 'ALQUILER')                         as alquileres,
        sum(i.neto) filter (where i.tipo = 'SERVICIO')                         as servicios,
        -sum(i.ajuste) filter (where i.ajuste < 0)                             as descuentos,
        sum(i.ajuste) filter (where i.ajuste > 0)                              as recargos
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

-- Resumen de cada cuenta corriente: cargos, pagado, saldo y estado "visible"
create view public.cuentas_corrientes_resumen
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
    coalesce(cg.cargos, 0) - coalesce(pg.pagado, 0) as saldo
from public.cuentas_corrientes cc
left join lateral (
    select sum(v.total) as cargos
    from public.ventas v
    where v.cuenta_corriente_id = cc.id and v.estado in ('PENDIENTE', 'LIQUIDADO')
) cg on true
left join lateral (
    select sum(p.monto) as pagado
    from public.cc_pagos p
    where p.cuenta_id = cc.id and p.anulado_en is null
) pg on true;

grant select on public.cajas_resumen, public.cuentas_corrientes_resumen to authenticated;
