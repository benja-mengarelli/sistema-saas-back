-- =====================================================================
-- 09 · Saldo de las cuentas corrientes cerradas
-- =====================================================================
-- Una cuenta que se finaliza con descuento (ej. consumió 18.000 y se cobró
-- 15.000) quedaba SALDADA pero con saldo 3.000, porque la vista calculaba
-- siempre consumido − pagado. El descuento ya está imputado en la venta final:
-- una cuenta SALDADA o ANULADA no debe nada.
--
-- Las migraciones ya aplicadas no se editan: esta reemplaza la vista.
-- "create or replace view" exige mantener las mismas columnas en el mismo orden.
-- =====================================================================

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
    end as saldo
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
