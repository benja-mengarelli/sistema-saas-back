// Prueba de las funciones (npm run test:db): un día completo de un local, llamando
// a las funciones exactamente como lo va a hacer el front.
import assert from 'node:assert/strict';
import { crearBase, ok } from './_base.mjs';

const { q, uno, rpc, falla, db, como } = await crearBase();
const n = (v) => Number(v);
let k = 0;
const clave = () => `clave-prueba-${String(++k).padStart(4, '0')}`;
const stockDe = async (id) => n((await uno(`select stock from productos where id = $1`, [id])).stock);

const U1 = '11111111-1111-1111-1111-111111111111';
const U2 = '22222222-2222-2222-2222-222222222222';
const U3 = '33333333-3333-3333-3333-333333333333';
await q(`insert into auth.users values ($1, 'dueno@x.com'), ($2, 'otro@x.com'), ($3, 'caja@x.com')`, [U1, U2, U3]);

console.log('0. Cuentas: dueño y local');
await falla(rpc(U1, 'crear_empresa', ['Club Telefono', 'club_telefono']), 'PT403', /no puede crear/);
ok('una cuenta sin límite asignado no puede crear empresas');
await q(`select privado.fijar_limite('dueno@x.com', 2), privado.fijar_limite('otro@x.com', 1)`);
assert.deepEqual(await rpc(U1, 'mi_cuenta'), { max_empresas: 2, empresas_propias: 0 });

console.log('1. Empresa y operadores');
const E = await rpc(U1, 'crear_empresa', ['Club Telefono', 'club_telefono']);
await falla(rpc(U1, 'crear_empresa', ['Otro', 'club_telefono']), 'PT409');
ok('la cuenta crea su empresa y queda como miembro; el identificador no se repite');
const E2 = await rpc(U2, 'crear_empresa', ['Otra', 'otra']);
await falla(rpc(U2, 'crear_empresa', ['Tercera', 'tercera']), 'PT403', /límite de tu plan \(1/);
ok('el dueño crea empresas hasta su límite');
const E3 = await rpc(U1, 'crear_empresa', ['Segunda de U1', 'segunda_u1']);
assert.equal((await rpc(U1, 'mi_cuenta')).empresas_propias, 2);

await q(`select privado.agregar_miembro('caja@x.com', 'club_telefono')`);
const vistasLocal = await como(U3, `select id from empresas order by nombre`);
assert.deepEqual(vistasLocal.map((r) => r.id), [E]);
assert.equal((await uno(`select rol from miembros where user_id = $1`, [U3])).rol, 'local');
await falla(rpc(U3, 'crear_empresa', ['De la caja', 'de_la_caja']), 'PT403');
ok('la cuenta de local ve solo su empresa y no crea empresas');
const vistasDueno = await como(U1, `select id from empresas`);
assert.equal(vistasDueno.length, 2);
assert.ok(!vistasDueno.some((r) => r.id === E2));
ok('el dueño ve todas sus empresas y ninguna ajena');
await q(`select privado.quitar_miembro('caja@x.com', 'club_telefono')`);
assert.equal((await como(U3, `select id from empresas`)).length, 0);
ok('quitar_miembro le saca el acceso');
await falla(q(`select privado.agregar_miembro('nadie@x.com', 'club_telefono')`), null, /No hay una cuenta/);
void E3;

await falla(rpc(U1, 'guardar_operador', [E, null, null, 'Agus', 'cajero', '2222']), 'PT400', /primer operador/);
const ENC = await rpc(U1, 'guardar_operador', [E, null, null, 'Benja', 'encargado', '1111']);
await falla(rpc(U1, 'guardar_operador', [E, null, null, 'Otro', 'encargado', '9999']), 'PT401');
ok('el primer operador lo crea la cuenta sin turno (y tiene que ser encargado); los siguientes, no');
await falla(rpc(U2, 'guardar_operador', [E, null, null, 'Intruso', 'encargado', '1234']), 'PT401');
ok('otra cuenta no puede meterse a crear operadores');

const turno = async (pin, uid = U1, empresa = E) => (await rpc(uid, 'iniciar_turno', [empresa, pin]))?.sesion;
const S_ENC = await turno('1111');
assert.ok(S_ENC && S_ENC.length === 48);
// Las acciones de encargado piden SIEMPRE el PIN de un encargado (aunque el turno sea suyo)
await falla(rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Agus', 'cajero', '2222']), 'PT428', /PIN de un encargado/);
assert.equal(await rpc(U1, 'confirmar_encargado', [S_ENC, '9999']), null);
assert.equal((await rpc(U1, 'confirmar_encargado', [S_ENC, '1111'])).encargado, 'Benja');
ok('acción de encargado sin confirmar → 428; con el PIN del encargado queda confirmada 90 segundos');
const CAJ = await rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Agus', 'cajero', '2222']);
await rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Lu', 'mozo', '3333']);
await falla(rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Repe', 'mozo', '2222']), 'PT409', /PIN ya lo usa/);
await falla(rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Corto', 'mozo', '12']), 'PT400', /4 a 6/);
ok('el encargado crea cajero y mozo; PIN repetido o corto se rechaza');
const S_CAJ = await turno('2222');
const S_MOZO = await turno('3333');

assert.equal(await rpc(U1, 'iniciar_turno', [E, '0000']), null);
ok('un PIN incorrecto devuelve null (no error)');
await falla(rpc(U2, 'abrir_caja', [S_CAJ, 0]), 'PT401');
ok('el token de turno no sirve desde otra cuenta');
await falla(turno('1111', U2), 'PT403');
ok('una cuenta no puede iniciar turno en una empresa ajena');

console.log('\n2. Catálogo');
await falla(rpc(U1, 'guardar_categoria', [S_CAJ, null, 'Bebidas']), 'PT428', /PIN de un encargado/);
const BEB = await rpc(U1, 'guardar_categoria', [S_ENC, null, 'Bebidas']);
const ALC = await rpc(U1, 'guardar_categoria', [S_ENC, null, 'Alcohol', BEB]);
await falla(rpc(U1, 'guardar_categoria', [S_ENC, null, 'Cervezas', ALC]), 'P0001', /2 niveles/);
await falla(rpc(U1, 'guardar_categoria', [S_ENC, null, 'bebidas']), 'PT409');
ok('categorías: solo encargado, 2 niveles, sin nombres repetidos');

const crear = (datos, s = S_ENC) => rpc(U1, 'crear_producto', [s, datos]);
const STELLA = (await crear({ nombre: 'Stella', tipo: 'REVENTA', categoria_id: ALC, precio_venta: 3000, controla_stock: true, stock: 10 })).id;
const PAN = (await crear({ nombre: 'Pan', tipo: 'INSUMO', controla_stock: true, stock: 50 })).id;
const MED = (await crear({ nombre: 'Medallón', tipo: 'INSUMO', controla_stock: true, stock: 20, unidad: 'UNIDAD' })).id;
const BURGER = (await crear({ nombre: 'Hamburguesa', tipo: 'ELABORADO', precio_venta: 8000,
    componentes: [{ componente_id: PAN, cantidad: 1 }, { componente_id: MED, cantidad: 1 }] })).id;
const COMBO = (await crear({ nombre: 'Combo burger', tipo: 'COMBO', precio_venta: 10000,
    componentes: [{ componente_id: BURGER, cantidad: 1 }, { componente_id: STELLA, cantidad: 1 }] })).id;
const CANCHA = (await crear({ nombre: 'Cancha', tipo: 'ALQUILER', precio_venta: 20000 })).id;
await falla(crear({ nombre: 'Combo vacío', tipo: 'COMBO', precio_venta: 1 }), 'PT400', /componente/);
await falla(crear({ nombre: 'Raro', tipo: 'ALQUILER', controla_stock: true }), 'PT400', /sin_stock_propio/);
await falla(crear({ nombre: 'X', tipo: 'REVENTA' }, S_CAJ), 'PT428');
const movInicial = await uno(`select count(*) from movimientos_stock where tipo = 'AJUSTE' and empresa_id = $1`, [E]);
assert.equal(n(movInicial.count), 3);
ok('productos de cada tipo con componentes; el stock inicial queda como ajuste; validaciones');

console.log('\n3. Caja y ventas');
const vender = (items, pagos, monto = null, s = S_CAJ, c = clave(), montos = null) => rpc(U1, 'registrar_venta', [s, c, items, pagos, monto, montos]);
await falla(vender([{ producto_id: STELLA, cantidad: 1 }], [{ medio: 'EFECTIVO', monto: 3000 }]), 'PT409', /caja abierta/);
const CAJA = (await rpc(U1, 'abrir_caja', [S_CAJ, 1000])).id;
await falla(rpc(U1, 'abrir_caja', [S_CAJ, 0]), 'PT409', /Ya hay una caja/);
ok('sin caja no se vende; una sola caja abierta');

// 1 Combo (10000, productos) + 1 Cancha (20000, alquileres). Productos se cobra 9000 (redondeo −1000)
// y paga con 10000 en efectivo → vuelto 1000; la cancha se paga 20000 con tarjeta.
const mixto = [{ producto_id: COMBO, cantidad: 1 }, { producto_id: CANCHA, cantidad: 1 }];
await falla(vender(mixto, [{ medio: 'EFECTIVO', monto: 30000 }]), 'PT400', /productos o de alquileres/);
await falla(vender(mixto, [{ medio: 'EFECTIVO', monto: 30000, titular: 'PRODUCTOS' }], 29000), 'PT400', /por separado/);
await falla(vender(mixto, [{ medio: 'EFECTIVO', monto: 30000, titular: 'PRODUCTOS' }]), 'PT400', /Falta el pago de alquileres/);
ok('con productos y alquileres cada pago dice de quién es y el redondeo va por parte');
const c1 = clave();
const r1 = await vender(mixto,
    [{ medio: 'EFECTIVO', monto: 10000, titular: 'PRODUCTOS' }, { medio: 'TARJETA', monto: 20000, titular: 'ALQUILERES' }],
    null, S_CAJ, c1, { PRODUCTOS: 9000 });
assert.equal(n(r1.vuelto), 1000);
assert.equal(n(r1.venta.total), 29000);
assert.equal(n(r1.venta.ajuste), -1000);
const it = Object.fromEntries(r1.venta.items.map((i) => [i.nombre, [i.titular, n(i.ajuste)]]));
assert.deepEqual(it, { 'Cancha': ['ALQUILERES', 0], 'Combo burger': ['PRODUCTOS', -1000] });
const pagos1 = Object.fromEntries(r1.venta.pagos.map((p) => [p.medio, [p.titular, n(p.monto)]]));
assert.deepEqual(pagos1, { EFECTIVO: ['PRODUCTOS', 9000], TARJETA: ['ALQUILERES', 20000] });
ok('venta mixta: el redondeo de productos queda en productos, cada pago con su titular, efectivo sin el vuelto');
assert.deepEqual([await stockDe(STELLA), await stockDe(PAN), await stockDe(MED)], [9, 49, 19]);
assert.equal(r1.stock.length, 3);
ok('el combo descuenta sus componentes, y el elaborado los suyos (Stella, Pan, Medallón)');
ok('la respuesta trae solo los 3 stocks que cambiaron');

const rep = await vender([{ producto_id: STELLA, cantidad: 5 }], [{ medio: 'EFECTIVO', monto: 15000 }], null, S_CAJ, c1);
assert.equal(rep.repetida, true);
assert.equal(await stockDe(STELLA), 9);
ok('reintento con la misma clave: devuelve la venta original, no duplica');

await falla(vender([{ producto_id: STELLA, cantidad: 20 }], [{ medio: 'EFECTIVO', monto: 60000 }]), 'PT409', /stock suficiente de "Stella"/);
await falla(vender([{ producto_id: STELLA, cantidad: 1 }], [{ medio: 'EFECTIVO', monto: 2000 }]), 'PT400', /faltan 1000/);
await falla(vender([{ producto_id: STELLA, cantidad: 1 }], [{ medio: 'TARJETA', monto: 5000 }]), 'PT400', /vuelto/);
await falla(vender([{ producto_id: PAN, cantidad: 1 }], [{ medio: 'EFECTIVO', monto: 0 }]), 'PT400', /no se vende/);
await falla(vender([{ producto_id: STELLA, cantidad: 1 }], [{ medio: 'CHEQUE', monto: 3000 }]), 'PT400');
assert.equal(await stockDe(STELLA), 9);
ok('sin stock, pago corto, vuelto con tarjeta, insumo o medio inválido: rechazado y sin tocar nada');

await falla(rpc(U1, 'anular_venta', [S_MOZO, r1.venta.id]), 'PT428', /PIN de un encargado/);
await falla(rpc(U1, 'anular_venta', [S_MOZO, r1.venta.id, '2222']), 'PT403', /no es válido/);
const an = await rpc(U1, 'anular_venta', [S_MOZO, r1.venta.id, '1111']);
assert.equal(an.venta.estado, 'ANULADO');
assert.deepEqual([await stockDe(STELLA), await stockDe(PAN), await stockDe(MED)], [10, 50, 20]);
const aud = await uno(`select operador_id, autorizado_por from auditoria where accion = 'venta.anular'`);
assert.equal(aud.autorizado_por, ENC);
ok('anular: el mozo necesita el PIN de un encargado; el stock vuelve y la auditoría guarda quién autorizó');
assert.equal((await rpc(U1, 'anular_venta', [S_ENC, r1.venta.id])).repetida, true);
ok('anular dos veces no hace nada');

await vender([{ producto_id: STELLA, cantidad: 2 }], [{ medio: 'EFECTIVO', monto: 6000 }]);   // 6000 en efectivo justo

console.log('\n4. Cuenta corriente');
const cargar = (items, cuenta, cliente, c = clave()) => rpc(U1, 'cargar_cc', [S_MOZO, c, items, cuenta, cliente]);
const g1 = await cargar([{ producto_id: BURGER, cantidad: 1 }], null, 'Juan');
const CC = g1.cuenta.id;
await cargar([{ producto_id: STELLA, cantidad: 2 }], CC, null);
await falla(cargar([{ producto_id: STELLA, cantidad: 1 }], null, 'JUAN'), 'PT409', /Ya hay una cuenta abierta/);
const cuenta = async () => uno(`select * from cuentas_corrientes_resumen where id = $1`, [CC]);
assert.equal(n((await cuenta()).total_cargos), 14000);
assert.deepEqual([await stockDe(STELLA), await stockDe(PAN)], [6, 49]);
ok('el mozo carga consumos a una cuenta nueva y a una existente; el stock sale en el momento');

const pagar = (medio, monto, s = S_CAJ) => rpc(U1, 'pagar_cc', [s, CC, clave(), medio, monto]);
await falla(pagar('EFECTIVO', 5000, S_MOZO), 'PT428');
await pagar('EFECTIVO', 5000);
await falla(pagar('EFECTIVO', 20000), 'PT400', /supera el saldo/);
assert.equal((await cuenta()).estado_visible, 'PARCIAL');
ok('pago parcial (el mozo no cobra); no se puede pagar más que el saldo; queda PARCIAL');

const consumoStella = (await uno(`select v.id from ventas v join venta_items i on i.venta_id = v.id
    where v.cuenta_corriente_id = $1 and i.producto_id = $2`, [CC, STELLA])).id;
const dev = await rpc(U1, 'devolver_cc', [S_CAJ, CC, clave(), consumoStella, STELLA, 1]);
assert.equal(n(dev.cuenta.total_cargos), 11000);
assert.equal(await stockDe(STELLA), 7);
ok('devolución parcial: baja la deuda y el stock vuelve');

const fin = (monto, c = clave()) => rpc(U1, 'finalizar_cc', [S_CAJ, CC, c, monto]);
await falla(fin(10000), 'PT400', /faltan 5000/i);
await pagar('TRANSFERENCIA', 5000);
const f = await fin(10000);   // 11000 consumido, cobra 10000 (redondeo -1000)
assert.equal(f.venta.estado, 'COMPLETADO');
assert.equal(f.venta.afecta_stock, false);
assert.equal(n(f.venta.ajuste), -1000);
assert.equal(f.venta.items.reduce((s, i) => s + n(i.neto), 0), 10000);
const cs = await cuenta();
assert.deepEqual([cs.estado, n(cs.total_cargos), n(cs.saldo)], ['SALDADA', 11000, 0]);   // el descuento quedó en la venta final: no debe nada
ok('finalizar: venta final con los pagos, ajuste repartido, cuenta SALDADA y cargos LIQUIDADOS');

let res = await uno(`select * from cajas_resumen where caja_id = $1`, [CAJA]);
assert.deepEqual([n(res.cobrado_efectivo), n(res.cobrado_transferencia), n(res.cobrado_tarjeta)], [11000, 5000, 0]);
ok('la caja suma la venta de 6000 + los pagos de la cuenta (la venta anulada no cuenta)');

await falla(rpc(U1, 'anular_cobro_cc', [S_CAJ, CC]), 'PT428');
const ac = await rpc(U1, 'anular_cobro_cc', [S_ENC, CC]);
assert.deepEqual([ac.cuenta.estado, n(ac.cuenta.total_cargos), n(ac.cuenta.total_pagado)], ['ABIERTA', 11000, 0]);
res = await uno(`select * from cajas_resumen where caja_id = $1`, [CAJA]);
assert.deepEqual([n(res.cobrado_efectivo), n(res.cobrado_transferencia)], [6000, 0]);
assert.equal((await rpc(U1, 'anular_cobro_cc', [S_ENC, CC])).repetida, true);
ok('anular cobro (encargado): la cuenta vuelve a ABIERTA con todo el saldo y la caja se revierte');

await pagar('EFECTIVO', 4000);
const consumoBurger = (await uno(`select v.id from ventas v join venta_items i on i.venta_id = v.id
    where v.cuenta_corriente_id = $1 and i.producto_id = $2 and v.estado = 'PENDIENTE'`, [CC, BURGER])).id;
await falla(rpc(U1, 'devolver_cc', [S_CAJ, CC, clave(), consumoBurger, BURGER, 1]), 'PT409', /pagos por 4000/);
assert.equal(n((await cuenta()).total_cargos), 11000);
assert.equal(await stockDe(PAN), 49);
ok('una devolución que dejaría saldo a favor se rechaza y no cambia nada');

console.log('\n5. Cierre de caja');
await rpc(U1, 'movimiento_caja', [S_CAJ, 'EGRESO', 'EFECTIVO', 500, 'hielo']);
// En el cajón: 1000 inicial + 6000 venta − 500 hielo = 6500. Queda 4500 y se retiran 2000 → sin diferencia
const cierre = await rpc(U1, 'cerrar_caja', [S_CAJ, 4500, 2000, 0]);
assert.deepEqual([n(cierre.efectivo_esperado), n(cierre.diferencia), cierre.estado], [4500, 0, 'cerrada']);
const vendidoCierre = await q(`select p.nombre, mi.cantidad from movimiento_items mi
    join movimientos_stock m on m.id = mi.movimiento_id join productos p on p.id = mi.producto_id
    where m.tipo = 'VENTA' and m.origen_id = $1 order by p.nombre`, [CAJA]);
assert.deepEqual(vendidoCierre.map((r) => [r.nombre, n(r.cantidad)]), [['Medallón', -1], ['Pan', -1], ['Stella', -3]]);
ok('cerrar: efectivo esperado y diferencia; un movimiento VENTA con lo que salió (sin lo anulado ni lo devuelto)');
await falla(vender([{ producto_id: STELLA, cantidad: 1 }], [{ medio: 'EFECTIVO', monto: 3000 }]), 'PT409');
ok('con la caja cerrada no se vende');

const consumoStella2 = (await uno(`select v.id from ventas v join venta_items i on i.venta_id = v.id
    where v.cuenta_corriente_id = $1 and i.producto_id = $2 and v.estado = 'PENDIENTE'`, [CC, STELLA])).id;
await rpc(U1, 'devolver_cc', [S_CAJ, CC, clave(), consumoStella2, STELLA, 1]);
const devMov = await uno(`select count(*) from movimientos_stock where tipo = 'DEVOLUCION' and origen_id = $1`, [consumoStella2]);
assert.equal(n(devMov.count), 1);
ok('una devolución de un consumo de una caja ya cerrada deja un movimiento DEVOLUCION');

console.log('\n6. Catálogo, conteo y compras');
await falla(rpc(U1, 'actualizar_productos', [S_ENC, [{ id: STELLA, precio_venta: 3500 }, { id: CANCHA, nombre: ' ' }]]), 'PT400', /Fila 2/);
assert.equal(n((await uno(`select precio_venta from productos where id = $1`, [STELLA])).precio_venta), 3000);
const up = await rpc(U1, 'actualizar_productos', [S_ENC, [{ id: STELLA, precio_venta: 3500, nombre: 'Stella 1L' }, { id: CANCHA, categoria_id: null }]]);
assert.equal(up.actualizados, 2);
ok('modo edición: todo o nada');

await falla(rpc(U1, 'eliminar_producto', [S_ENC, PAN]), 'PT409', /Hamburguesa/);
await rpc(U1, 'eliminar_producto', [S_ENC, CANCHA]);
ok('no se elimina un componente en uso; el resto se elimina (borrado lógico)');

await falla(rpc(U1, 'ajustar_stock', [S_CAJ, [{ producto_id: STELLA, stock_contado: 5 }]]), 'PT428');
const aj = await rpc(U1, 'ajustar_stock', [S_ENC, [{ producto_id: STELLA, stock_contado: 5 }, { producto_id: PAN, stock_contado: 49 }]]);
assert.equal(aj.ajustados, 1);
assert.equal(await stockDe(STELLA), 5);
ok('conteo: solo encargado; ajusta lo que cambió');

const compra = await rpc(U1, 'registrar_compra', [S_ENC, { nombre: 'Panadería' },
    [{ producto_id: PAN, cantidad: 10, costo_unitario: 100, actualizar_precio_compra: true }, { descripcion: 'Bolsas', cantidad: 1, costo_unitario: 500 }],
    [{ medio: 'EFECTIVO', monto: 1500 }]]);
assert.equal(await stockDe(PAN), 59);
assert.equal(n((await uno(`select precio_compra from productos where id = $1`, [PAN])).precio_compra), 100);
assert.equal(n((await uno(`select total from compras where id = $1`, [compra])).total), 1500);
await falla(rpc(U1, 'registrar_compra', [S_ENC, {}, [{ producto_id: COMBO, cantidad: 1, costo_unitario: 1 }]]), 'PT400');
ok('compra: suma stock, actualiza el costo, acepta ítems libres y rechaza combos');

console.log('\n7. Turnos y seguridad');
await q(`update privado.turnos set expira_en = now() - interval '1 minute' where operador_id = $1`, [CAJ]);
await falla(rpc(U1, 'abrir_caja', [S_CAJ, 0]), 'PT401', /venció/);
ok('turno vencido: pide el PIN de nuevo');
await rpc(U1, 'guardar_operador', [E, S_ENC, CAJ, 'Agus', 'cajero', null, false]);
assert.equal(await rpc(U1, 'iniciar_turno', [E, '2222']), null);
ok('operador dado de baja: su PIN deja de funcionar');

// La confirmación vence: pasados los 90 segundos, el encargado vuelve a poner su PIN
await q(`update privado.turnos set confirmado_hasta = now() - interval '1 second'`);
await falla(rpc(U1, 'eliminar_producto', [S_ENC, PAN]), 'PT428');
// Un mozo no confirma con su propio PIN; un encargado sí lo autoriza en el turno del mozo
assert.equal(await rpc(U1, 'confirmar_encargado', [S_MOZO, '3333']), null);
await rpc(U1, 'confirmar_encargado', [S_MOZO, '1111']);
await rpc(U1, 'ajustar_stock', [S_MOZO, [{ producto_id: STELLA, stock_contado: 9 }]]);
const audAjuste = await uno(`select o.nombre as hizo, e.nombre as autorizo from public.auditoria a
                        join public.operadores o on o.id = a.operador_id join public.operadores e on e.id = a.autorizado_por
                       where a.accion = 'autorizacion' and a.detalle->>'accion' = 'stock.ajustar' order by a.creado_en desc limit 1`);
assert.deepEqual([audAjuste.hizo, audAjuste.autorizo], ['Lu', 'Benja']);
ok('la confirmación vence; un encargado autoriza en el turno de un mozo y queda en la auditoría');
await q(`delete from privado.intentos_pin`);   // arrancar el conteo de cero
for (let i = 0; i < 5; i++) await rpc(U1, 'iniciar_turno', [E, '0000']);
await falla(rpc(U1, 'iniciar_turno', [E, '1111']), 'PT429');
ok('5 PIN incorrectos en un minuto: hay que esperar');
await db.exec('set role authenticated');
await falla(db.query(`select privado.hmac_pin('1')`), null, /permission denied/);
await db.exec('reset role');
ok('el front no puede llamar a las funciones internas');
assert.equal((await rpc(U2, 'iniciar_turno', [E2, '1111'])), null);
ok('el PIN de una empresa no abre turno en otra');

console.log('\n8. Titulares e invitación');
await q(`delete from privado.intentos_pin`);
await rpc(U1, 'confirmar_encargado', [S_ENC, '1111']);
const CAJA2 = (await rpc(U1, 'abrir_caja', [S_ENC, 0])).id;
const PADEL = (await crear({ nombre: 'Pádel', tipo: 'ALQUILER', precio_venta: 40000 })).id;
await falla(crear({ nombre: 'Mal', tipo: 'COMBO', precio_venta: 1000, precio_alquiler: 2000,
    componentes: [{ componente_id: STELLA, cantidad: 1 }] }), 'PT400', /no puede superar/);
// 12 hamburguesas + pádel = 50000, de los cuales 40000 son del alquiler
const PROMO = (await crear({ nombre: 'Promo pádel', tipo: 'COMBO', precio_venta: 50000, precio_alquiler: 40000,
    componentes: [{ componente_id: BURGER, cantidad: 12 }, { componente_id: PADEL, cantidad: 1 }] })).id;
const panAntes = await stockDe(PAN);
const v8 = await vender([{ producto_id: PROMO, cantidad: 1 }],
    [{ medio: 'EFECTIVO', monto: 10000, titular: 'PRODUCTOS' }, { medio: 'TRANSFERENCIA', monto: 40000, titular: 'ALQUILERES' }], null, S_ENC);
assert.deepEqual(v8.venta.items.map((i) => [i.titular, n(i.subtotal), i.mueve_stock]).sort(),
    [['ALQUILERES', 40000, false], ['PRODUCTOS', 10000, true]]);
assert.equal(await stockDe(PAN), panAntes - 12);
ok('combo mixto: se parte en dos líneas (10000 productos / 40000 alquiler) y el stock sale una sola vez');
const an8 = await rpc(U1, 'anular_venta', [S_ENC, v8.venta.id]);
assert.equal(await stockDe(PAN), panAntes);
void an8;
ok('al anularlo el stock vuelve una sola vez');

// Invitación: solo encargado, en $0, descuenta stock
await q(`update privado.turnos set confirmado_hasta = null`);
await falla(rpc(U1, 'registrar_venta', [S_MOZO, clave(), [{ producto_id: STELLA, cantidad: 1 }], null, null, null, true]), 'PT428');
const stellaAntes = await stockDe(STELLA);
await rpc(U1, 'confirmar_encargado', [S_ENC, '1111']);
const inv = await rpc(U1, 'registrar_venta', [S_ENC, clave(), [{ producto_id: STELLA, cantidad: 2 }, { producto_id: PADEL, cantidad: 1 }], null, null, null, true]);
assert.deepEqual([n(inv.venta.total), inv.venta.invitacion, inv.venta.pagos.length], [0, true, 0]);
assert.equal(await stockDe(STELLA), stellaAntes - 2);
ok('invitación: el encargado la registra en $0, sin pagos, y el stock baja');

// Cuenta corriente con productos y alquileres
const g8 = await rpc(U1, 'cargar_cc', [S_ENC, clave(), [{ producto_id: STELLA, cantidad: 1 }, { producto_id: PADEL, cantidad: 1 }], null, 'Cancha 1 20hs']);
const CC8 = g8.cuenta.id;
assert.deepEqual([n(g8.cuenta.cargos_productos), n(g8.cuenta.cargos_alquileres)], [3500, 40000]);
await falla(rpc(U1, 'pagar_cc', [S_ENC, CC8, clave(), 'EFECTIVO', 1000]), 'PT400', /productos o de alquileres/);
await falla(rpc(U1, 'pagar_cc', [S_ENC, CC8, clave(), 'EFECTIVO', 5000, 'PRODUCTOS']), 'PT400', /saldo de productos/);
await rpc(U1, 'pagar_cc', [S_ENC, CC8, clave(), 'EFECTIVO', 3000, 'PRODUCTOS']);
await rpc(U1, 'pagar_cc', [S_ENC, CC8, clave(), 'TRANSFERENCIA', 38000, 'ALQUILERES']);
await falla(rpc(U1, 'finalizar_cc', [S_ENC, CC8, clave()]), 'PT400', /Productos: faltan 500/);
const f8 = await rpc(U1, 'finalizar_cc', [S_ENC, CC8, clave(), null, { PRODUCTOS: 3000, ALQUILERES: 38000 }]);
const aj8 = {};
for (const i of f8.venta.items) aj8[i.titular] = (aj8[i.titular] || 0) + n(i.ajuste);
assert.deepEqual(aj8, { PRODUCTOS: -500, ALQUILERES: -2000 });
ok('cuenta mixta: pagos por titular, y al finalizar cada parte tiene su propio redondeo');

const r8 = await uno(`select * from cajas_resumen where caja_id = $1`, [CAJA2]);
assert.deepEqual(
    [r8.productos_efectivo, r8.productos_transferencia, r8.productos_descuentos, r8.productos_invitado,
     r8.alquileres_efectivo, r8.alquileres_transferencia, r8.alquileres_descuentos, r8.alquileres_invitado, r8.descuentos].map(Number),
    [3000, 0, 500, 7000, 0, 38000, 2000, 40000, 2500]);
ok('la caja separa por titular: efectivo, transferencia, descuentos e invitaciones (la venta anulada no cuenta)');

console.log('\n9. Mesas');
await q(`delete from privado.intentos_pin`);
const M_MOZO = await turno('3333');
await rpc(U1, 'confirmar_encargado', [S_ENC, '1111']);
await rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Agus', 'cajero', '4444']);
const M_CAJ = await turno('4444');
assert.ok(M_MOZO && M_CAJ);
const mesa = (m, items, s = M_MOZO, c = clave()) => rpc(U1, 'cargar_cc', [s, c, items, null, null, m]);
const m1 = await mesa(5, [{ producto_id: STELLA, cantidad: 2 }]);
assert.deepEqual([m1.cuenta.mesa, m1.cuenta.cliente, m1.cuenta.abierta_por_nombre, n(m1.cuenta.saldo)], [5, 'Mesa 5', 'Lu', 7000]);
const m2 = await mesa(5, [{ producto_id: STELLA, cantidad: 1 }], M_CAJ);
assert.equal(m2.cuenta.id, m1.cuenta.id);
assert.equal(n(m2.cuenta.saldo), 10500);
const tandas = await q(`select o.nombre from ventas v join operadores o on o.id = v.operador_id
                        where v.cuenta_corriente_id = $1 order by o.nombre`, [m1.cuenta.id]);
assert.deepEqual(tandas.map((t) => t.nombre).sort(), ['Agus', 'Lu']);
ok('la primera tanda abre la mesa a nombre del mozo; la segunda se suma y queda a nombre de quien la cargó');
await falla(mesa(31, [{ producto_id: STELLA, cantidad: 1 }]), 'PT400', /del 1 al 30/);
ok('solo existen las mesas configuradas (30)');

await falla(rpc(U1, 'cobrar_cc', [M_MOZO, m1.cuenta.id, clave(), [{ medio: 'EFECTIVO', monto: 20000 }]]), 'PT428');
await rpc(U1, 'pagar_cc', [M_CAJ, m1.cuenta.id, clave(), 'EFECTIVO', 2500]);
await falla(rpc(U1, 'cobrar_cc', [M_CAJ, m1.cuenta.id, clave(), [{ medio: 'EFECTIVO', monto: 5000 }]]), 'PT400', /faltan 3000/);
const cm = clave();
const cob1 = await rpc(U1, 'cobrar_cc', [M_CAJ, m1.cuenta.id, cm, [{ medio: 'EFECTIVO', monto: 10000 }], 10000]);
assert.deepEqual([n(cob1.venta.total), n(cob1.vuelto)], [10000, 2500]);
const pm = await q(`select medio, monto from cc_pagos where cuenta_id = $1 and anulado_en is null order by monto`, [m1.cuenta.id]);
assert.deepEqual(pm.map((x) => n(x.monto)), [2500, 7500]);
assert.equal((await rpc(U1, 'cobrar_cc', [M_CAJ, m1.cuenta.id, cm, [{ medio: 'EFECTIVO', monto: 10000 }], 10000])).repetida, true);
ok('cobrar directo: respeta el pago parcial, cobra lo que falta (con redondeo y vuelto) y finaliza en un paso');

const m3 = await mesa(5, [{ producto_id: STELLA, cantidad: 1 }]);
assert.notEqual(m3.cuenta.id, m1.cuenta.id);
ok('cobrada la mesa, se libera: la próxima tanda abre una cuenta nueva');

const m4 = await mesa(6, [{ producto_id: STELLA, cantidad: 1 }, { producto_id: PADEL, cantidad: 1 }]);
const c4 = await rpc(U1, 'cobrar_cc', [M_CAJ, m4.cuenta.id, clave(),
    [{ medio: 'EFECTIVO', monto: 5000, titular: 'PRODUCTOS' }, { medio: 'TRANSFERENCIA', monto: 40000, titular: 'ALQUILERES' }],
    null, { PRODUCTOS: 3000, ALQUILERES: 40000 }]);
assert.deepEqual([n(c4.venta.total), n(c4.vuelto)], [43000, 2000]);
assert.deepEqual(c4.venta.pagos.map((x) => [x.titular, x.medio, n(x.monto)]).sort(),
    [['ALQUILERES', 'TRANSFERENCIA', 40000], ['PRODUCTOS', 'EFECTIVO', 3000]]);
ok('mesa mixta: cada titular cobra lo suyo, con su redondeo, en un solo paso');

console.log('\n10. Retiro por dueño y eliminar operadores');
const enCajon = n((await uno(`select efectivo_en_cajon from cajas_resumen where caja_id = $1`, [CAJA2])).efectivo_en_cajon);
await falla(rpc(U1, 'cerrar_caja', [M_CAJ, 0, -1, 0]), 'PT400', /mayores o iguales/);
const cierre2 = await rpc(U1, 'cerrar_caja', [M_CAJ, enCajon - 3000, 2000, 1000]);
assert.deepEqual([n(cierre2.retirado_productos), n(cierre2.retirado_alquileres), n(cierre2.efectivo_retirado), n(cierre2.diferencia)],
    [2000, 1000, 3000, 0]);
ok('al cerrar, cada dueño anota su retiro; el total retirado es la suma y la diferencia cierra');

await rpc(U1, 'confirmar_encargado', [S_ENC, '1111']);
const AGUS2 = (await uno(`select id from operadores where nombre = 'Agus' and activo`)).id;
await falla(rpc(U1, 'eliminar_operador', [E, S_ENC, ENC]), 'PT409', /vos mismo/);
await rpc(U1, 'eliminar_operador', [E, S_ENC, AGUS2]);
assert.equal(await rpc(U1, 'iniciar_turno', [E, '4444']), null);
await falla(rpc(U1, 'cerrar_caja', [M_CAJ, 0, 0, 0]), 'PT401');
await falla(rpc(U1, 'guardar_operador', [E, S_ENC, AGUS2, 'Agus', 'cajero', null, true]), 'PT404');
const listados = await como(U1, `select id from operadores where eliminado_en is null and empresa_id = '${E}'`);
assert.ok(!listados.some((o) => o.id === AGUS2));
await rpc(U1, 'guardar_operador', [E, S_ENC, null, 'Nuevo', 'cajero', '4444']);
ok('eliminar operador: no puede entrar, no se puede reactivar, deja de listarse y libera su PIN; nadie se elimina a sí mismo');

console.log('\nTODO OK');
