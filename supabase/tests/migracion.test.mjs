// Prueba de la migración Mongo → Postgres con datos inventados que imitan los casos
// reales (y los raros). Los contadores "de Mongo" (caja.pagos, caja.facturacion,
// cc.totalCargos...) están calculados como lo hacía el back viejo.
import { crearBase, ok } from './_base.mjs';
import assert from 'node:assert/strict';
import { transformar, repartirTotal } from '../migracion/transformar.mjs';
import { escribir } from '../migracion/escribir.mjs';
import { verificar, contar } from '../migracion/verificar.mjs';

const { db, q, uno, rpc } = await crearBase();
// Corre el caso y, si no falla, lo marca como pasado
const prueba = async (texto, fn) => { await fn(); ok(texto); };

// Ids "de Mongo" legibles
const P = { stella: 'p-stella', coca: 'p-coca', cancha: 'p-cancha', mesa: 'p-mesa', combo: 'p-combo', viejo: 'p-viejo', borrado: 'p-borrado' };
const C = { cerrada: 'c-1', abierta: 'c-2' };
const fecha = (d) => new Date(`2026-11-${String(d).padStart(2, '0')}T15:00:00Z`);

const mongo = {
    productos: [
        { _id: P.stella, tipo: 'PRODUCTO', nombre: 'Stella', categoria: 'Bebidas', precioVenta: 1500, precioCompra: 900, stockeable: true, stock: 10, avisarStockMinimo: true, stockMinimo: 2, createdAt: fecha(1) },
        { _id: P.coca, tipo: 'PRODUCTO', nombre: 'Coca', categoria: ' bebidas ', precioVenta: 1500, stockeable: true, stock: -1, createdAt: fecha(1) },
        { _id: P.cancha, tipo: 'ALQUILER', nombre: 'Cancha', categoria: 'Alquileres', precioVenta: 20000, stockeable: false, createdAt: fecha(1) },
        { _id: P.mesa, tipo: 'SERVICIO', nombre: 'Servicio de mesa', precioVenta: 500, stockeable: true, stock: 3, createdAt: fecha(1) },
        { _id: P.combo, tipo: 'COMBO', nombre: 'Combo amigos', categoria: 'COMBOS', precioVenta: 4000, stockeable: false,
          productos: [{ producto: P.stella, cantidad: 2 }, { producto: P.coca, cantidad: 1 }, { producto: P.coca, cantidad: 1 }, { producto: 'no-existe', cantidad: 1 }], createdAt: fecha(1) },
        { _id: P.viejo, tipo: 'PRODUCTO', nombre: 'Gancia', precioVenta: 100, stockeable: true, stock: 0, activo: false, eliminadoEn: fecha(5), createdAt: fecha(1) },
    ],
    cajas: [
        { _id: C.cerrada, fecha: fecha(10), estado: 'cerrada', updatedAt: fecha(11),
          efectivo: { inicial: 5000, final: 20400, esperado: 20500, retirado: 10000, diferencia: -100 },
          pagos: { efectivo: 40000, transferencia: 2000, tarjeta: 0 },
          facturacion: { productos: 7869.57, servicios: 0, alquileres: 34130.43 },
          ingresos: [{ tipo: 'EFECTIVO', monto: 1000, motivo: 'Cambio' }], egresos: [{ tipo: 'EFECTIVO', monto: 500, motivo: 'Hielo' }, { tipo: 'EFECTIVO', monto: 0 }] },
        { _id: C.abierta, fecha: fecha(12), estado: 'abierta',
          efectivo: { inicial: 3000 },
          pagos: { efectivo: 1000, transferencia: 1000, tarjeta: 0 },
          facturacion: { productos: 1500, servicios: 500, alquileres: 0 } },
    ],
    ventas: [
        // Redondeo: 23.000 cobrado a 22.000, repartido 2.869,57 / 19.130,43
        { _id: 'v1', cajaId: C.cerrada, estado: 'COMPLETADO', cliente: 'Consumidor', subtotal: 23000, total: 22000, descuento: 1000, vuelto: 500,
          productos: [{ producto: P.stella, tipo: 'PRODUCTO', nombre: 'Stella', cantidad: 2, subtotal: 3000 }, { producto: P.cancha, tipo: 'ALQUILER', nombre: 'Cancha', cantidad: 1, subtotal: 20000 }],
          pagos: [{ tipoPago: 'EFECTIVO', monto: 20000 }, { tipoPago: 'TRANSFERENCIA', monto: 2000 }], claveIdempotencia: 'clave-v1-abcdef', createdAt: fecha(10) },
        { _id: 'v2', cajaId: C.cerrada, estado: 'ANULADO', subtotal: 1500, total: 1500, anulacion: { fecha: fecha(10) },
          productos: [{ producto: P.coca, tipo: 'PRODUCTO', nombre: 'Coca', cantidad: 1, subtotal: 1500 }], pagos: [{ tipoPago: 'TARJETA', monto: 1500 }], createdAt: fecha(10) },
        // Producto que ya no existe en Mongo, y una línea con cantidad 0
        { _id: 'v3', cajaId: C.cerrada, estado: 'COMPLETADO', subtotal: 5000, total: 5000,
          productos: [{ producto: P.borrado, tipo: 'PRODUCTO', nombre: 'Fernet viejo', cantidad: 1, subtotal: 5000 }, { producto: P.stella, nombre: 'Stella', cantidad: 0, subtotal: 0 }],
          pagos: [{ tipoPago: 'EFECTIVO', monto: 5000 }], createdAt: fecha(10) },
        // Venta de una caja que no existe
        { _id: 'v-huerfana', cajaId: 'c-no-existe', estado: 'COMPLETADO', subtotal: 1, total: 1, productos: [], pagos: [] },
        // Cuenta A: consumo liquidado + cobro final
        { _id: 'v4', cajaId: C.abierta, cuentaCorrienteId: 'cc-a', estado: 'LIQUIDADO', cliente: 'Ana', subtotal: 2000, total: 2000, afectaStock: true,
          productos: [{ producto: P.stella, tipo: 'PRODUCTO', nombre: 'Stella', cantidad: 1, subtotal: 1500 }, { producto: P.mesa, tipo: 'SERVICIO', nombre: 'Servicio de mesa', cantidad: 1, subtotal: 500 }], createdAt: fecha(12) },
        { _id: 'v5', cajaId: C.abierta, cuentaCorrienteId: 'cc-a', estado: 'COMPLETADO', cliente: 'Ana', subtotal: 2000, total: 2000, afectaStock: false,
          productos: [{ producto: P.stella, tipo: 'PRODUCTO', nombre: 'Stella', cantidad: 1, subtotal: 1500 }, { producto: P.mesa, tipo: 'SERVICIO', nombre: 'Servicio de mesa', cantidad: 1, subtotal: 500 }],
          pagos: [{ tipoPago: 'EFECTIVO', monto: 1000 }, { tipoPago: 'TRANSFERENCIA', monto: 1000 }], createdAt: fecha(12) },
        // Cuenta B: consumo pendiente (ya con una devolución) y un cobro anulado
        { _id: 'v6', cajaId: C.abierta, cuentaCorrienteId: 'cc-b', estado: 'PENDIENTE', cliente: 'Beto', subtotal: 1500, total: 1500,
          productos: [{ producto: P.coca, tipo: 'PRODUCTO', nombre: 'Coca', cantidad: 1, subtotal: 1500 }], createdAt: fecha(12) },
        { _id: 'v7', cajaId: C.abierta, cuentaCorrienteId: 'cc-b', estado: 'ANULADO', cliente: 'Beto', subtotal: 3000, total: 3000, afectaStock: false, anulacion: { fecha: fecha(12) },
          productos: [{ producto: P.coca, tipo: 'PRODUCTO', nombre: 'Coca', cantidad: 2, subtotal: 3000 }], pagos: [{ tipoPago: 'EFECTIVO', monto: 500 }], createdAt: fecha(12) },
        // Cuenta de Hugo: consumió 18.000 y se finalizó cobrando 15.000
        { _id: 'v8', cajaId: C.cerrada, cuentaCorrienteId: 'cc-e', estado: 'LIQUIDADO', cliente: 'Hugo', subtotal: 18000, total: 18000,
          productos: [{ producto: P.cancha, tipo: 'ALQUILER', nombre: 'Cancha', cantidad: 1, subtotal: 18000 }], createdAt: fecha(10) },
        { _id: 'v9', cajaId: C.cerrada, cuentaCorrienteId: 'cc-e', estado: 'COMPLETADO', cliente: 'Hugo', subtotal: 18000, total: 15000, descuento: 3000, afectaStock: false,
          productos: [{ producto: P.cancha, tipo: 'ALQUILER', nombre: 'Cancha', cantidad: 1, subtotal: 18000 }],
          pagos: [{ tipoPago: 'EFECTIVO', monto: 15000 }], createdAt: fecha(10) },
    ],
    cuentas: [
        { _id: 'cc-a', cliente: 'Ana', estado: 'SALDADA', ventaFinalId: 'v5', totalCargos: 2000, totalPagado: 2000, saldo: 0,
          cargos: [{ ventaId: 'v4', monto: 2000 }], pagos: [{ clave: 'pa1', tipoPago: 'EFECTIVO', monto: 1000, fecha: fecha(12) }, { clave: 'pa1', tipoPago: 'TRANSFERENCIA', monto: 1000, fecha: fecha(12) }], createdAt: fecha(12), updatedAt: fecha(12) },
        { _id: 'cc-b', cliente: 'Beto', estado: 'PARCIAL', totalCargos: 1500, totalPagado: 300, saldo: 1200,
          cargos: [{ ventaId: 'v6', monto: 1500 }], pagos: [{ clave: 'pb1', tipoPago: 'TARJETA', monto: 300, fecha: fecha(12) }],
          devoluciones: [{ clave: 'd1', ventaId: 'v6', producto: P.coca, nombre: 'Coca', cantidad: 1, monto: 1500, fecha: fecha(12) }],
          cobrosAnulados: [{ ventaId: 'v7', pagos: [{ tipoPago: 'EFECTIVO', monto: 500, fecha: fecha(12) }], fecha: fecha(12) }], createdAt: fecha(12) },
        { _id: 'cc-e', cliente: 'Hugo', estado: 'SALDADA', ventaFinalId: 'v9', totalCargos: 18000, totalPagado: 15000, saldo: 0,
          cargos: [{ ventaId: 'v8', monto: 18000 }], pagos: [{ clave: 'pe1', tipoPago: 'EFECTIVO', monto: 15000 }], createdAt: fecha(12) },
        { _id: 'cc-c', cliente: 'Juan', estado: 'ABIERTA', totalCargos: 0, totalPagado: 0, saldo: 0, createdAt: fecha(12) },
        { _id: 'cc-d', cliente: 'juan', estado: 'ABIERTA', totalCargos: 0, totalPagado: 0, saldo: 0, createdAt: fecha(12) },
    ],
    compras: [
        { _id: 'k1', proveedor: { nombre: 'Distribuidora Sur', cuit: '20-1' }, total: 11300, cajaId: C.cerrada, createdAt: fecha(9),
          productos: [{ producto: P.stella, descripcion: 'Stella', cantidad: 12, costoUnitario: 900, subtotal: 10800 }, { producto: null, descripcion: 'Bolsas', cantidad: 1, costoUnitario: 500, subtotal: 500 }],
          pagos: [{ tipoPago: 'EFECTIVO', monto: 11300 }] },
    ],
    movimientos: [
        { _id: 'm1', tipo: 'VENTA', origen: { tipo: 'CAJA', referenciaId: C.cerrada }, createdAt: fecha(11),
          productos: [{ producto: P.stella, cantidad: -2, stockAnterior: 12, stockActual: 10 }, { producto: P.borrado, cantidad: -5, stockAnterior: 1, stockActual: 0 }] },
        { _id: 'm2', tipo: 'AJUSTE', origen: { tipo: 'AJUSTE' }, createdAt: fecha(11),
          productos: [{ producto: P.coca, cantidad: 0, stockAnterior: 4, stockActual: 4 }] },
    ],
};

// ---------------------------------------------------------------------------
console.log('\nMigración Mongo → Postgres');

await prueba('el reparto del redondeo es el mismo que usaba el back viejo', () => {
    assert.deepEqual(repartirTotal([3000, 20000], 22000), [-130.43, -869.57]);
    assert.deepEqual(repartirTotal([1000, 1000, 1000], 2000), [-333.33, -333.33, -333.34]);
});

// La empresa se crea como en la vida real: desde la app, con la cuenta del local
const U = '00000000-0000-0000-0000-0000000000aa';
await q('insert into auth.users values ($1)', [U]);
await q('insert into privado.limites (user_id, max_empresas) values ($1, 1)', [U]);
const empresaId = await rpc(U, 'crear_empresa', ['Club Teléfono', 'club_telefono']);
const resultado = transformar(mongo, { empresaId });
const avisos = resultado.avisos.map((a) => a.texto).join('\n');

await prueba('avisa de los datos raros que corrige', () => {
    assert.match(avisos, /"Coca" tenía stock negativo/);
    assert.match(avisos, /"Fernet viejo" ya no existía/);
    assert.match(avisos, /Venta v-huerfana de una caja que no existe/);
    assert.match(avisos, /líneas con cantidad 0/);
    assert.match(avisos, /dos cuentas abiertas "juan"/i);
    assert.match(avisos, /Combo amigos" lleva un producto que ya no existe/);
    assert.match(avisos, /Movimiento m1: la cantidad no cerraba/);
});

await db.query('begin');
await escribir(db, resultado);

const diferencias = await verificar(db, mongo, empresaId);
await prueba('todos los totales coinciden con los contadores de Mongo', () => {
    assert.deepEqual(diferencias, []);
});

const conteo = await contar(db, empresaId);
await prueba('migra todas las filas esperadas', () => {
    assert.equal(conteo.productos, 7);          // 6 + el fantasma "Fernet viejo"
    assert.equal(conteo.categorias, 3);         // Bebidas (= " bebidas "), Alquileres, COMBOS
    assert.equal(conteo.componentes, 2);        // Stella ×2 y Coca ×2 (sumadas)
    assert.equal(conteo.cajas, 2);
    assert.equal(conteo.caja_movimientos, 2);   // el egreso de $0 no
    assert.equal(conteo.ventas, 9);             // la huérfana no
    assert.equal(conteo.cuentas_corrientes, 5);
    assert.equal(conteo.cc_pagos, 5);           // 2 de Ana, 1 de Beto, 1 anulado de Beto, 1 de Hugo
    assert.equal(conteo.cc_devoluciones, 1);
    assert.equal(conteo.compra_items, 2);
    assert.equal(conteo.movimiento_items, 2);   // el de cantidad 0 no
});

await prueba('productos: tipos, stock y bajas', async () => {
    const filas = await q('select nombre, tipo, controla_stock, stock, stock_minimo, activo from public.productos order by nombre');
    const por = Object.fromEntries(filas.map((f) => [f.nombre, f]));
    assert.equal(por.Stella.tipo, 'REVENTA');
    assert.equal(Number(por.Stella.stock_minimo), 2);
    assert.equal(Number(por.Coca.stock), 0);
    assert.equal(por['Servicio de mesa'].controla_stock, false);   // un servicio no lleva stock
    assert.equal(por.Gancia.activo, false);
    assert.equal(por['Fernet viejo'].activo, false);
});

await prueba('el redondeo queda imputado a cada línea', async () => {
    const filas = await q(`select i.nombre, i.ajuste, i.neto from public.venta_items i join public.ventas v on v.id = i.venta_id where v.legacy_id = 'v1' order by i.nombre`);
    assert.deepEqual(filas.map((f) => [f.nombre, Number(f.ajuste), Number(f.neto)]), [['Cancha', -869.57, 19130.43], ['Stella', -130.43, 2869.57]]);
});

await prueba('caja cerrada: efectivo y diferencia', async () => {
    const c = await uno(`select r.* from public.cajas_resumen r join public.cajas c on c.id = r.caja_id where c.legacy_id = $1`, [C.cerrada]);
    assert.equal(Number(c.efectivo_en_cajon), 45500);   // 5000 + 40000 + 1000 − 500
    assert.equal(Number(c.diferencia), -100);
    assert.equal(Number(c.efectivo_esperado), 20500);
});

await prueba('cuentas corrientes: saldada, parcial con cobro anulado, nombre repetido', async () => {
    const filas = await q(`select c.legacy_id, r.cliente, r.estado, r.estado_visible, r.saldo, r.venta_final_id is not null as con_final
                             from public.cuentas_corrientes_resumen r join public.cuentas_corrientes c on c.id = r.id order by c.legacy_id`);
    const por = Object.fromEntries(filas.map((f) => [f.legacy_id, f]));
    assert.equal(por['cc-a'].estado, 'SALDADA');
    assert.equal(por['cc-a'].con_final, true);
    assert.equal(por['cc-b'].estado_visible, 'PARCIAL');
    assert.equal(Number(por['cc-b'].saldo), 1200);
    assert.equal(por['cc-d'].cliente, 'juan (2)');
    // Saldada con descuento (consumió 18.000, se cobró 15.000): no debe nada
    assert.deepEqual([por['cc-e'].estado, Number(por['cc-e'].saldo)], ['SALDADA', 0]);
    const anulados = await uno(`select count(*)::int as n from public.cc_pagos where anulado_en is not null`);
    assert.equal(anulados.n, 1);
});

await prueba('compra con ítem libre y movimiento con origen', async () => {
    const libre = await uno(`select descripcion from public.compra_items where producto_id is null`);
    assert.equal(libre.descripcion, 'Bolsas');
    const m = await uno(`select m.origen_tipo, m.origen_id = c.id as apunta from public.movimientos_stock m, public.cajas c where m.legacy_id = 'm1' and c.legacy_id = $1`, [C.cerrada]);
    assert.equal(m.apunta, true);
});

await prueba('detecta una diferencia si Mongo no cuadra', async () => {
    const alterado = structuredClone(mongo);
    alterado.cajas[0].pagos.efectivo = 99999;
    alterado.cuentas[1].saldo = 1;
    const d = await verificar(db, alterado, empresaId);
    assert.equal(d.length, 2);
    assert.match(d.map((x) => x.campo).join(','), /cobrado en efectivo/);
    assert.match(d.map((x) => x.campo).join(','), /saldo/);
});

await prueba('la app sigue operando sobre lo migrado: PIN, venta en la caja abierta, pago a una cuenta', async () => {
    // La caja abierta de Mongo es LA caja abierta en Postgres
    const abiertas = await uno(`select count(*)::int as n from public.cajas where estado = 'abierta' and empresa_id = $1`, [empresaId]);
    assert.equal(abiertas.n, 1);

    await rpc(U, 'guardar_operador', [empresaId, null, null, 'Benja', 'encargado', '1111']);
    const { sesion } = await rpc(U, 'iniciar_turno', [empresaId, '1111']);
    const stella = await uno(`select id from public.productos where legacy_id = $1`, [P.stella]);

    const r = await rpc(U, 'registrar_venta', [sesion, 'venta-post-migracion', [{ producto_id: stella.id, cantidad: 3 }], [{ medio: 'EFECTIVO', monto: 5000 }], null]);
    assert.equal(Number(r.venta.total), 4500);
    assert.equal(Number(r.vuelto), 500);
    assert.deepEqual(r.stock.map((x) => Number(x.stock)), [7]);   // 10 migrado − 3

    const beto = await uno(`select id from public.cuentas_corrientes where legacy_id = 'cc-b'`);
    await rpc(U, 'pagar_cc', [sesion, beto.id, 'pago-post-migracion', 'EFECTIVO', 200]);
    const saldo = await uno(`select saldo from public.cuentas_corrientes_resumen where id = $1`, [beto.id]);
    assert.equal(Number(saldo.saldo), 1000);   // 1200 migrado − 200

    // Una cuenta saldada migrada se puede reabrir (anular su cobro) en la caja abierta
    const ana = await uno(`select id from public.cuentas_corrientes where legacy_id = 'cc-a'`);
    await rpc(U, 'confirmar_encargado', [sesion, '1111']);   // anular pide el PIN del encargado
    const re = await rpc(U, 'anular_cobro_cc', [sesion, ana.id, null]);
    assert.equal(re.cuenta.estado, 'ABIERTA');
});

await db.query('rollback');
await prueba('todo queda dentro de una transacción: el rollback no deja nada', async () => {
    const n = await uno('select count(*)::int as n from public.productos');
    assert.equal(n.n, 0);
});

