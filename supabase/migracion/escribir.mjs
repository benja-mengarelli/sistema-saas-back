// ---------------------------------------------------------------------------
// Inserta las filas en Postgres, en orden de dependencias.
//
// "db" es cualquier objeto con query(sql, params) → { rows }: sirve tanto el
// cliente de "pg" (base real) como PGlite (pruebas).
//
// Truco para insertar miles de filas en una sola consulta:
//   jsonb_populate_recordset(null::public.tabla, $1)
// convierte un array JSON en filas con los tipos de esa tabla.
// ---------------------------------------------------------------------------

// Orden: cada tabla después de las que referencia
const ORDEN = [
    'categorias', 'productos', 'componentes',
    'cajas', 'caja_movimientos',
    'cuentas_corrientes', 'ventas', 'venta_items', 'venta_pagos',
    'cc_pagos', 'cc_devoluciones',
    'compras', 'compra_items', 'compra_pagos',
    'movimientos_stock', 'movimiento_items',
];
const LOTE = 1000;

async function insertar(db, tabla, filas) {
    if (filas.length === 0) return 0;
    // Columnas = las claves de las filas (las generadas, como ventas.ajuste, no vienen)
    const columnas = Object.keys(filas[0]).map((c) => `"${c}"`).join(', ');
    for (let i = 0; i < filas.length; i += LOTE) {
        const lote = filas.slice(i, i + LOTE);
        await db.query(
            `insert into public.${tabla} (${columnas})
             select ${columnas} from jsonb_populate_recordset(null::public.${tabla}, $1::jsonb)`,
            [JSON.stringify(lote)]
        );
    }
    return filas.length;
}

export async function escribir(db, { filas, cuentasVentaFinal }) {
    const saldadas = new Set(cuentasVentaFinal.map((c) => c.id));
    // Una cuenta SALDADA exige su venta final, pero la venta todavía no existe:
    // entra como ANULADA (también cerrada) y se corrige al final.
    const tablas = {
        ...filas,
        cuentas_corrientes: filas.cuentas_corrientes.map((c) => (saldadas.has(c.id) ? { ...c, estado: 'ANULADA' } : c)),
    };

    const insertadas = {};
    for (const tabla of ORDEN) {
        try {
            insertadas[tabla] = await insertar(db, tabla, tablas[tabla]);
        } catch (e) {
            e.message = `Al insertar en ${tabla}: ${e.message}`;
            throw e;
        }
    }

    if (cuentasVentaFinal.length) {
        await db.query(
            `update public.cuentas_corrientes c
                set estado = 'SALDADA', venta_final_id = x.venta_final_id
               from jsonb_to_recordset($1::jsonb) as x(id uuid, venta_final_id uuid)
              where c.id = x.id`,
            [JSON.stringify(cuentasVentaFinal)]
        );
    }
    return insertadas;
}
