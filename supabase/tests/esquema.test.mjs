// Prueba del esquema (npm run test:db): aplica las migraciones sobre un Postgres real (PGlite) y verifica reglas y RLS
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { readFileSync, readdirSync } from 'node:fs';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';

// Corre las migraciones de supabase/migrations en orden
const DIR = fileURLToPath(new URL('../migrations', import.meta.url));
const db = new PGlite({ extensions: { pgcrypto } });

// --- Lo mínimo de Supabase que el esquema necesita ---
await db.exec(`
  create schema auth;
  create table auth.users (id uuid primary key);
  create function auth.uid() returns uuid language sql stable
    as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
  create role anon nologin;
  create role authenticated nologin;
  grant usage on schema public, auth to anon, authenticated;
  grant execute on function auth.uid() to anon, authenticated;
`);

for (const f of readdirSync(DIR).filter((f) => f.endsWith('.sql')).sort()) {
  try { await db.exec(readFileSync(`${DIR}/${f}`, 'utf8')); console.log('migración ok:', f); }
  catch (e) { console.error('FALLA en', f, '→', e.message); process.exit(1); }
}

const q = async (sql, params) => (await db.query(sql, params)).rows;
const uno = async (sql, params) => (await q(sql, params))[0];
const falla = async (sql, patron, params) => {
  await assert.rejects(() => db.query(sql, params), (e) => {
    if (patron) assert.match(e.message, patron, `mensaje inesperado: ${e.message}`);
    return true;
  }, `debía fallar: ${sql}`);
};
const ok = (t) => console.log('  ✓', t);

// --- Datos de base: 2 empresas, 1 cuenta en cada una ---
const U1 = '11111111-1111-1111-1111-111111111111', U2 = '22222222-2222-2222-2222-222222222222';
await q(`insert into auth.users values ($1), ($2)`, [U1, U2]);
const E1 = (await uno(`insert into empresas (nombre, slug) values ('Club Telefono', 'club_telefono') returning id`)).id;
const E2 = (await uno(`insert into empresas (nombre, slug) values ('Otra', 'otra') returning id`)).id;
await q(`insert into miembros (empresa_id, user_id) values ($1, $2), ($3, $4)`, [E1, U1, E2, U2]);

console.log('\n1. Empresas y operadores');
await falla(`insert into empresas (nombre, slug) values ('X', 'Con Espacios')`, /check/);
ok('el slug solo acepta minúsculas, números, - y _');
const pin = async (p) => (await uno(`select privado.hmac_pin($1) as h`, [p])).h;
assert.equal(await pin('1234'), await pin('1234')); assert.notEqual(await pin('1234'), await pin('1235'));
ok('el HMAC del PIN es determinístico y distinto por PIN');
const OP = (await uno(`insert into operadores (empresa_id, nombre, rol, pin_hmac) values ($1, 'Agustín', 'cajero', $2) returning id`, [E1, await pin('1234')])).id;
await falla(`insert into operadores (empresa_id, nombre, rol, pin_hmac) values ($1, 'Otro', 'mozo', $2)`, /operadores_pin_unico/, [E1, await pin('1234')]);
ok('no se repite el PIN entre operadores activos de la misma empresa');
await q(`insert into operadores (empresa_id, nombre, rol, pin_hmac) values ($1, 'Otro', 'mozo', $2)`, [E2, await pin('1234')]);
ok('otra empresa sí puede usar el mismo PIN');
await falla(`insert into operadores (empresa_id, nombre, rol, pin_hmac) values ($1, 'X', 'gerente', 'h')`, /check/, [E1]);
ok('el rol tiene que ser encargado, cajero o mozo');

console.log('\n2. Árbol de categorías');
const BEB = (await uno(`insert into categorias (empresa_id, nombre) values ($1, 'Bebidas') returning id`, [E1])).id;
const ALC = (await uno(`insert into categorias (empresa_id, padre_id, nombre) values ($1, $2, 'Alcohol') returning id`, [E1, BEB])).id;
await falla(`insert into categorias (empresa_id, padre_id, nombre) values ($1, $2, 'Cervezas')`, /2 niveles/, [E1, ALC]);
ok('máximo 2 niveles');
await falla(`insert into categorias (empresa_id, nombre) values ($1, 'BEBIDAS')`, /categorias_nombre_unico/, [E1]);
ok('no se repite el nombre entre hermanas (sin importar mayúsculas)');
await falla(`insert into categorias (empresa_id, padre_id, nombre) values ($1, $2, 'Ajena')`, /otra empresa/, [E2, BEB]);
ok('la madre tiene que ser de la misma empresa');
await falla(`delete from categorias where id = $1`, /foreign key/, [BEB]);
ok('no se borra una categoría que tiene subcategorías');

console.log('\n3. Productos y componentes');
const prod = async (nombre, tipo, extra = {}) => (await uno(
  `insert into productos (empresa_id, nombre, tipo, precio_venta, controla_stock, stock, categoria_id)
   values ($1, $2, $3, $4, $5, $6, $7) returning id`,
  [extra.empresa ?? E1, nombre, tipo, extra.precio ?? 0, extra.stockeable ?? false, extra.stock ?? 0, extra.cat ?? null])).id;
const STELLA = await prod('Stella', 'REVENTA', { precio: 3000, stockeable: true, stock: 10, cat: ALC });
const PAN = await prod('Pan', 'INSUMO', { stockeable: true, stock: 50 });
const BURGER = await prod('Hamburguesa', 'ELABORADO', { precio: 8000 });
const COMBO = await prod('Combo burger', 'COMBO', { precio: 10000 });
const CANCHA = await prod('Cancha', 'ALQUILER', { precio: 20000 });
await falla(`update productos set stock = -1 where id = $1`, /check/, [STELLA]);
ok('el stock no puede quedar negativo');
await falla(`update productos set controla_stock = true where id = $1`, /sin_stock_propio/, [CANCHA]);
ok('un alquiler no puede controlar stock');
await falla(`insert into productos (empresa_id, nombre, tipo, categoria_id) values ($1, 'X', 'REVENTA', $2)`, /otra empresa/, [E2, BEB]);
ok('la categoría tiene que ser de la misma empresa');
await q(`insert into componentes (empresa_id, producto_id, componente_id, cantidad) values ($1, $2, $3, 1)`, [E1, BURGER, PAN]);
await q(`insert into componentes (empresa_id, producto_id, componente_id, cantidad) values ($1, $2, $3, 1), ($1, $2, $4, 1)`, [E1, COMBO, BURGER, STELLA]);
ok('elaborado con insumo y combo con elaborado + reventa');
await falla(`insert into componentes (empresa_id, producto_id, componente_id, cantidad) values ($1, $2, $3, 1)`, /no puede llevar/, [E1, COMBO, PAN]);
ok('un combo no lleva insumos');
await falla(`insert into componentes (empresa_id, producto_id, componente_id, cantidad) values ($1, $2, $3, 1)`, /no es un combo ni un elaborado/, [E1, STELLA, PAN]);
ok('un producto de reventa no lleva componentes');
await falla(`delete from productos where id = $1`, /foreign key/, [PAN]);
ok('no se borra un producto que es componente de otro');

console.log('\n4. Caja, ventas y vistas');
const CAJA = (await uno(`insert into cajas (empresa_id, efectivo_inicial, abierta_por) values ($1, 1000, $2) returning id`, [E1, OP])).id;
await falla(`insert into cajas (empresa_id) values ($1)`, /cajas_una_abierta/, [E1]);
ok('una sola caja abierta por empresa');
// Venta: 1 Stella (3000) + 1 Cancha (20000) = 23000, cobrada 22000 → -1000 repartido -130,43 / -869,57
const V = (await uno(`insert into ventas (empresa_id, caja_id, subtotal, total, vuelto, clave_idempotencia, operador_id)
  values ($1, $2, 23000, 22000, 500, 'k1', $3) returning id, ajuste`, [E1, CAJA, OP]));
assert.equal(Number(V.ajuste), -1000);
ok('el ajuste de la venta se calcula solo (total − subtotal)');
await falla(`update ventas set ajuste = 0 where id = $1`, /can only be updated to DEFAULT/, [V.id]);
ok('el ajuste no se puede escribir a mano');
await q(`insert into venta_items (empresa_id, venta_id, producto_id, nombre, tipo, cantidad, precio_unitario, subtotal, ajuste) values
  ($1, $2, $3, 'Stella', 'REVENTA', 1, 3000, 3000, -130.43), ($1, $2, $4, 'Cancha', 'ALQUILER', 1, 20000, 20000, -869.57)`, [E1, V.id, STELLA, CANCHA]);
await q(`insert into venta_pagos (empresa_id, venta_id, medio, monto) values ($1, $2, 'EFECTIVO', 2000), ($1, $2, 'TARJETA', 20000)`, [E1, V.id]);
await falla(`insert into ventas (empresa_id, caja_id, subtotal, total, clave_idempotencia) values ($1, $2, 1, 1, 'k1')`, /ventas_idempotencia/, [E1, CAJA]);
ok('la misma clave de idempotencia no genera dos ventas');
await falla(`insert into venta_pagos (empresa_id, venta_id, medio, monto) values ($1, $2, 'CHEQUE', 5)`, /medio_pago/, [E1, V.id]);
ok('el medio de pago tiene que ser efectivo, transferencia o tarjeta');
await q(`insert into caja_movimientos (empresa_id, caja_id, tipo, medio, monto, motivo) values ($1, $2, 'EGRESO', 'EFECTIVO', 300, 'hielo')`, [E1, CAJA]);
const R = await uno(`select * from cajas_resumen where caja_id = $1`, [CAJA]);
assert.deepEqual(
  [R.cobrado_efectivo, R.cobrado_tarjeta, R.cobrado_total, R.facturado_productos, R.facturado_alquileres, R.descuentos, R.egresos_efectivo, R.efectivo_en_cajon].map(Number),
  [2000, 20000, 22000, 2869.57, 19130.43, 1000, 300, 2700]
);
ok('cajas_resumen: cobros por medio, facturación por tipo con el descuento imputado, efectivo en cajón');
await falla(`update cajas set estado = 'cerrada' where id = $1`, /check/, [CAJA]);
ok('no se cierra una caja sin la foto del cierre');
const MOV = (await uno(`insert into movimientos_stock (empresa_id, tipo) values ($1, 'AJUSTE') returning id`, [E1])).id;
await falla(`insert into movimiento_items (empresa_id, movimiento_id, producto_id, cantidad, stock_anterior, stock_actual)
  values ($1, $2, $3, -1, 10, 8)`, /movimiento_items_check/, [E1, MOV, STELLA]);
await q(`insert into movimiento_items (empresa_id, movimiento_id, producto_id, cantidad, stock_anterior, stock_actual)
  values ($1, $2, $3, -2, 10, 8)`, [E1, MOV, STELLA]);
ok('un movimiento de stock tiene que cerrar la cuenta (anterior + cantidad = actual)');

console.log('\n5. Cuenta corriente');
const CC = (await uno(`insert into cuentas_corrientes (empresa_id, cliente) values ($1, 'Juan') returning id`, [E1])).id;
await falla(`insert into cuentas_corrientes (empresa_id, cliente) values ($1, 'JUAN')`, /cuentas_cliente_abierta/, [E1]);
ok('no hay dos cuentas abiertas con el mismo cliente');
await falla(`insert into ventas (empresa_id, caja_id, subtotal, total, estado) values ($1, $2, 1, 1, 'PENDIENTE')`, /check/, [E1, CAJA]);
ok('un consumo pendiente tiene que pertenecer a una cuenta');
await q(`insert into ventas (empresa_id, caja_id, cuenta_corriente_id, estado, subtotal, total) values ($1, $2, $3, 'PENDIENTE', 6000, 6000), ($1, $2, $3, 'PENDIENTE', 3000, 3000)`, [E1, CAJA, CC]);
await q(`insert into cc_pagos (empresa_id, cuenta_id, clave, medio, monto) values ($1, $2, 'p1', 'EFECTIVO', 4000)`, [E1, CC]);
const C = await uno(`select * from cuentas_corrientes_resumen where id = $1`, [CC]);
assert.deepEqual([C.total_cargos, C.total_pagado, C.saldo].map(Number), [9000, 4000, 5000]);
assert.equal(C.estado_visible, 'PARCIAL');
ok('cuentas_corrientes_resumen: cargos, pagado, saldo y estado PARCIAL calculados');

console.log('\n6. Seguridad (RLS y permisos) vista desde el front');
const comoUsuario = async (uid, fn) => {
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${uid}', false);`);
  try { return await fn(); } finally { await db.exec(`reset role; select set_config('request.jwt.claim.sub', '', false);`); }
};
await prod('Ajena', 'REVENTA', { empresa: E2, precio: 1 });
await comoUsuario(U1, async () => {
  const empresas = await q(`select slug from empresas`);
  assert.deepEqual(empresas.map((e) => e.slug), ['club_telefono']);
  const nombres = (await q(`select nombre from productos order by nombre`)).map((p) => p.nombre);
  assert.ok(!nombres.includes('Ajena') && nombres.includes('Stella'));
  ok('la cuenta 1 solo ve su empresa y sus productos');
  assert.equal((await q(`select * from cajas_resumen`)).length, 1);
  ok('las vistas también respetan el RLS');
  await falla(`update productos set precio_venta = 1 where id = $1`, /permission denied/, [STELLA]);
  await falla(`insert into ventas (empresa_id, caja_id, subtotal, total) values ($1, $2, 1, 1)`, /permission denied/, [E1, CAJA]);
  ok('no puede escribir directo en ninguna tabla (todo pasa por funciones)');
  await falla(`select pin_hmac from operadores`, /permission denied/);
  assert.equal((await q(`select nombre, rol from operadores`)).length, 1);
  ok('ve nombre y rol de sus operadores, nunca el hash del PIN');
  await falla(`select * from privado.config`, /permission denied/);
  ok('no puede leer el secreto de los PIN');
});
await comoUsuario(U2, async () => {
  assert.equal((await q(`select * from ventas`)).length, 0);
  ok('la cuenta 2 no ve ninguna venta de la empresa 1');
});
await db.exec(`set role anon;`);
await falla(`select * from productos`, /permission denied/);
await db.exec(`reset role;`);
ok('sin sesión no se puede leer nada');

console.log('\nTODO OK');
