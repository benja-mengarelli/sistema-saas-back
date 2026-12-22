// ---------------------------------------------------------------------------
// Chequeos después de insertar: lo que dicen las vistas de Postgres tiene que
// coincidir con los contadores que Mongo tenía guardados.
//
//   - cada caja: cobrado por medio de pago y facturado por tipo
//   - cada cuenta corriente: total consumido, pagado y saldo
//   - cada producto: el stock
//
// Devuelve una lista de diferencias. Vacía = todo cuadra.
// ---------------------------------------------------------------------------

const r2 = (v) => Math.round((Number(v) || 0) * 100) / 100;
const distinto = (a, b, tolerancia = 0.011) => Math.abs(r2(a) - r2(b)) > tolerancia;
const id = (x) => String(x);

export async function verificar(db, mongo, empresaId) {
    const diferencias = [];
    const anotar = (tipo, quien, campo, mongoVal, pgVal) =>
        diferencias.push({ tipo, quien, campo, mongo: r2(mongoVal), postgres: r2(pgVal) });

    // ---- Cajas
    const { rows: cajas } = await db.query(
        `select c.legacy_id, r.* from public.cajas_resumen r join public.cajas c on c.id = r.caja_id
          where r.empresa_id = $1`, [empresaId]);
    const cajaPg = new Map(cajas.map((c) => [c.legacy_id, c]));
    for (const c of mongo.cajas) {
        const pg = cajaPg.get(id(c._id));
        if (!pg) { diferencias.push({ tipo: 'caja', quien: id(c._id), campo: 'no se migró' }); continue; }
        const quien = `caja del ${new Date(c.fecha).toLocaleDateString('es-AR')}`;
        const p = c.pagos || {};
        const f = c.facturacion || {};
        if (distinto(p.efectivo, pg.cobrado_efectivo)) anotar('caja', quien, 'cobrado en efectivo', p.efectivo, pg.cobrado_efectivo);
        if (distinto(p.transferencia, pg.cobrado_transferencia)) anotar('caja', quien, 'cobrado por transferencia', p.transferencia, pg.cobrado_transferencia);
        if (distinto(p.tarjeta, pg.cobrado_tarjeta)) anotar('caja', quien, 'cobrado con tarjeta', p.tarjeta, pg.cobrado_tarjeta);
        if (distinto(f.productos, pg.facturado_productos)) anotar('caja', quien, 'facturado en productos', f.productos, pg.facturado_productos);
        if (distinto(f.servicios, pg.facturado_servicios)) anotar('caja', quien, 'facturado en servicios', f.servicios, pg.facturado_servicios);
        if (distinto(f.alquileres, pg.facturado_alquileres)) anotar('caja', quien, 'facturado en alquileres', f.alquileres, pg.facturado_alquileres);
    }

    // ---- Cuentas corrientes
    const { rows: cuentas } = await db.query(
        `select c.legacy_id, r.* from public.cuentas_corrientes_resumen r join public.cuentas_corrientes c on c.id = r.id
          where r.empresa_id = $1`, [empresaId]);
    const cuentaPg = new Map(cuentas.map((c) => [c.legacy_id, c]));
    for (const cc of mongo.cuentas) {
        const pg = cuentaPg.get(id(cc._id));
        if (!pg) { diferencias.push({ tipo: 'cuenta', quien: cc.cliente, campo: 'no se migró' }); continue; }
        const quien = `cuenta de ${cc.cliente}`;
        if (distinto(cc.totalCargos, pg.total_cargos)) anotar('cuenta', quien, 'total consumido', cc.totalCargos, pg.total_cargos);
        if (distinto(cc.totalPagado, pg.total_pagado)) anotar('cuenta', quien, 'pagado', cc.totalPagado, pg.total_pagado);
        if (distinto(cc.saldo, pg.saldo)) anotar('cuenta', quien, 'saldo', cc.saldo, pg.saldo);
    }

    // ---- Stock
    const { rows: productos } = await db.query(
        'select legacy_id, nombre, stock, controla_stock from public.productos where empresa_id = $1', [empresaId]);
    const prodPg = new Map(productos.map((p) => [p.legacy_id, p]));
    for (const p of mongo.productos) {
        const pg = prodPg.get(id(p._id));
        if (!pg) continue; // ya avisado al transformar (tipo desconocido)
        if (pg.controla_stock && distinto(Math.max(0, p.stock || 0), pg.stock, 0.0005)) {
            anotar('stock', p.nombre, 'stock', p.stock, pg.stock);
        }
    }

    return diferencias;
}

// Cantidad de filas por tabla para esta empresa (para el resumen final)
export async function contar(db, empresaId) {
    const tablas = ['categorias', 'productos', 'componentes', 'cajas', 'caja_movimientos', 'cuentas_corrientes',
        'ventas', 'venta_items', 'venta_pagos', 'cc_pagos', 'cc_devoluciones', 'compras', 'compra_items',
        'compra_pagos', 'movimientos_stock', 'movimiento_items'];
    const salida = {};
    for (const t of tablas) {
        const { rows } = await db.query(`select count(*)::int as n from public.${t} where empresa_id = $1`, [empresaId]);
        salida[t] = rows[0].n;
    }
    return salida;
}
