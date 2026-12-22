// ---------------------------------------------------------------------------
// Mongo → filas de Postgres.
//
// Función pura: recibe los documentos tal cual salen de Mongo y devuelve las filas
// listas para insertar, más una lista de avisos (datos raros que se corrigieron).
// No toca ninguna base: así se puede probar con datos inventados.
//
// Los ids nuevos (uuid) se generan acá, y cada fila guarda el id de Mongo en
// legacy_id cuando la tabla lo tiene: cualquier dato se puede rastrear a su origen.
// ---------------------------------------------------------------------------
import { randomUUID } from 'node:crypto';

const MEDIOS = new Set(['EFECTIVO', 'TRANSFERENCIA', 'TARJETA']);
const TIPOS_VIEJOS = { PRODUCTO: 'REVENTA', SERVICIO: 'SERVICIO', ALQUILER: 'ALQUILER', COMBO: 'COMBO' };

const id = (x) => (x == null ? null : String(x));
const r2 = (v) => Math.round((Number(v) || 0) * 100) / 100;
const r3 = (v) => Math.round((Number(v) || 0) * 1000) / 1000;
const fecha = (...opciones) => {
    for (const f of opciones) {
        const d = f ? new Date(f) : null;
        if (d && !Number.isNaN(d.getTime())) return d.toISOString();
    }
    return new Date().toISOString();
};
const medio = (m) => (MEDIOS.has(m) ? m : 'EFECTIVO');

// Mismo reparto que usaba el back viejo al cargar la caja (en el MISMO orden de
// líneas): la última línea absorbe el centavo que sobra. Así la facturación por
// tipo migrada coincide con la que ya estaba sumada en cada caja.
export function repartirTotal(subtotales, total) {
    const base = subtotales.reduce((s, x) => s + x, 0);
    let acumulado = 0;
    return subtotales.map((sub, i) => {
        const neto = i === subtotales.length - 1
            ? r2(total - acumulado)
            : r2(base > 0 ? (sub * total) / base : 0);
        acumulado = r2(acumulado + neto);
        return r2(neto - sub);
    });
}

export function transformar(mongo, { empresaId }) {
    const avisos = [];
    const avisar = (tipo, texto) => avisos.push({ tipo, texto });

    const filas = {
        categorias: [], productos: [], componentes: [],
        cajas: [], caja_movimientos: [],
        cuentas_corrientes: [], ventas: [], venta_items: [], venta_pagos: [],
        cc_pagos: [], cc_devoluciones: [],
        compras: [], compra_items: [], compra_pagos: [],
        movimientos_stock: [], movimiento_items: [],
    };
    // Se aplican al final: la cuenta apunta a su venta final, que se inserta después
    const cuentasVentaFinal = [];

    // Mapas id de Mongo → uuid nuevo
    const mapa = { productos: new Map(), cajas: new Map(), cuentas: new Map(), ventas: new Map(), compras: new Map() };

    // ---------------- Categorías (texto libre → primer nivel del árbol) -------
    const categorias = new Map(); // nombre en minúsculas → uuid
    const idCategoria = (texto) => {
        const limpio = (texto || '').trim();
        if (!limpio) return null;
        const k = limpio.toLowerCase();
        if (!categorias.has(k)) {
            const nueva = { id: randomUUID(), empresa_id: empresaId, padre_id: null, nombre: limpio, orden: categorias.size };
            categorias.set(k, nueva.id);
            filas.categorias.push(nueva);
        }
        return categorias.get(k);
    };

    // ---------------- Productos ----------------------------------------------
    const tipoProducto = new Map(); // uuid → tipo nuevo
    for (const p of mongo.productos) {
        const tipo = TIPOS_VIEJOS[p.tipo];
        if (!tipo) { avisar('producto', `"${p.nombre}" tiene un tipo desconocido (${p.tipo}): no se migra`); continue; }
        const nuevo = randomUUID();
        mapa.productos.set(id(p._id), nuevo);
        tipoProducto.set(nuevo, tipo);

        // Solo los de reventa llevan stock propio (combos, alquileres y servicios no)
        const controla = tipo === 'REVENTA' && Boolean(p.stockeable);
        let stock = controla ? r3(p.stock) : 0;
        if (stock < 0) {
            avisar('stock', `"${p.nombre}" tenía stock negativo (${stock}): queda en 0`);
            stock = 0;
        }
        const activo = p.activo !== false && !p.eliminadoEn;
        filas.productos.push({
            id: nuevo,
            empresa_id: empresaId,
            nombre: (p.nombre || '').trim() || 'Sin nombre',
            tipo,
            categoria_id: idCategoria(p.categoria),
            unidad: 'UNIDAD',
            precio_venta: Math.max(0, r2(p.precioVenta)),
            precio_compra: Math.max(0, r2(p.precioCompra)),
            controla_stock: controla,
            stock,
            stock_minimo: controla && p.avisarStockMinimo ? Math.max(0, r3(p.stockMinimo)) : null,
            activo,
            eliminado_en: activo ? null : fecha(p.eliminadoEn, p.updatedAt),
            legacy_id: id(p._id),
            creado_en: fecha(p.createdAt),
            actualizado_en: fecha(p.updatedAt, p.createdAt),
        });
    }

    // Productos que ya no existen en Mongo pero aparecen en ventas o movimientos:
    // se crean dados de baja, para que el historial no pierda la referencia.
    const fantasma = (legacy, nombre, tipoViejo) => {
        const k = id(legacy);
        if (mapa.productos.has(k)) return mapa.productos.get(k);
        const nuevo = randomUUID();
        const tipo = TIPOS_VIEJOS[tipoViejo] || 'REVENTA';
        mapa.productos.set(k, nuevo);
        tipoProducto.set(nuevo, tipo);
        filas.productos.push({
            id: nuevo, empresa_id: empresaId, nombre: nombre || 'Producto eliminado', tipo,
            categoria_id: null, unidad: 'UNIDAD', precio_venta: 0, precio_compra: 0,
            controla_stock: false, stock: 0, stock_minimo: null,
            activo: false, eliminado_en: new Date().toISOString(),
            legacy_id: k, creado_en: new Date().toISOString(), actualizado_en: new Date().toISOString(),
        });
        avisar('producto', `"${nombre || k}" ya no existía pero tiene historial: se creó dado de baja`);
        return nuevo;
    };

    // Componentes de los combos (se suman si el mismo producto aparece dos veces)
    for (const p of mongo.productos.filter((x) => x.tipo === 'COMBO')) {
        const padre = mapa.productos.get(id(p._id));
        const suma = new Map();
        for (const c of p.productos || []) {
            const hijo = mapa.productos.get(id(c.producto));
            if (!hijo) { avisar('combo', `"${p.nombre}" lleva un producto que ya no existe: se omite`); continue; }
            if (!(Number(c.cantidad) > 0)) continue;
            if (tipoProducto.get(hijo) === 'COMBO') { avisar('combo', `"${p.nombre}" llevaba otro combo: se omite`); continue; }
            suma.set(hijo, r3((suma.get(hijo) || 0) + Number(c.cantidad)));
        }
        for (const [hijo, cantidad] of suma) {
            filas.componentes.push({ empresa_id: empresaId, producto_id: padre, componente_id: hijo, cantidad });
        }
    }

    // ---------------- Cajas ---------------------------------------------------
    const sumaMov = (lista, tipo) => (lista || []).filter((x) => medio(x.tipo) === tipo).reduce((s, x) => s + (Number(x.monto) || 0), 0);
    for (const c of mongo.cajas) {
        const nuevo = randomUUID();
        mapa.cajas.set(id(c._id), nuevo);
        const ef = c.efectivo || {};
        const cerrada = c.estado === 'cerrada';
        const inicial = Math.max(0, r2(ef.inicial));
        const retirado = r2(ef.retirado);
        // Cajas viejas sin "esperado": se recalcula igual que lo hacía el back
        const esperadoAntes = r2(inicial + (c.pagos?.efectivo || 0) + sumaMov(c.ingresos, 'EFECTIVO') - sumaMov(c.egresos, 'EFECTIVO'));
        filas.cajas.push({
            id: nuevo,
            empresa_id: empresaId,
            estado: cerrada ? 'cerrada' : 'abierta',
            abierta_en: fecha(c.fecha, c.createdAt),
            abierta_por: null,
            efectivo_inicial: inicial,
            cerrada_en: cerrada ? fecha(c.updatedAt, c.fecha) : null,
            cerrada_por: null,
            efectivo_esperado: cerrada ? (ef.esperado != null ? r2(ef.esperado) : r2(esperadoAntes - retirado)) : null,
            efectivo_final: cerrada ? r2(ef.final) : null,
            efectivo_retirado: cerrada ? retirado : null,
            diferencia: cerrada ? r2(ef.diferencia) : null,
            legacy_id: id(c._id),
        });
        for (const [lista, tipo] of [[c.ingresos, 'INGRESO'], [c.egresos, 'EGRESO']]) {
            for (const m of lista || []) {
                if (!(Number(m.monto) > 0)) continue;
                filas.caja_movimientos.push({
                    id: randomUUID(), empresa_id: empresaId, caja_id: nuevo, tipo, medio: medio(m.tipo),
                    monto: r2(m.monto), motivo: m.motivo || '', operador_id: null, creado_en: fecha(c.fecha, c.createdAt),
                });
            }
        }
    }
    if (filas.cajas.filter((c) => c.estado === 'abierta').length > 1) {
        avisar('caja', 'Hay más de una caja abierta en Mongo: Postgres solo admite una');
    }

    // ---------------- Cuentas corrientes (sin venta final todavía) -----------
    const nombresAbiertos = new Set();
    for (const cc of mongo.cuentas) {
        const nuevo = randomUUID();
        mapa.cuentas.set(id(cc._id), nuevo);
        const abierta = cc.estado === 'ABIERTA' || cc.estado === 'PARCIAL';
        let cliente = (cc.cliente || '').trim() || 'C/C';
        if (abierta) {
            // En Postgres no puede haber dos cuentas abiertas con el mismo nombre (sin importar mayúsculas)
            let n = 2;
            const base = cliente;
            while (nombresAbiertos.has(cliente.toLowerCase())) cliente = `${base} (${n++})`;
            if (cliente !== base) avisar('cuenta', `Había dos cuentas abiertas "${base}": una quedó como "${cliente}"`);
            nombresAbiertos.add(cliente.toLowerCase());
        }
        filas.cuentas_corrientes.push({
            id: nuevo, empresa_id: empresaId, cliente,
            estado: abierta ? 'ABIERTA' : cc.estado,
            venta_final_id: null,
            abierta_en: fecha(cc.createdAt),
            cerrada_en: abierta ? null : fecha(cc.updatedAt, cc.createdAt),
            legacy_id: id(cc._id),
        });
    }

    // ---------------- Ventas --------------------------------------------------
    for (const v of mongo.ventas) {
        const caja = mapa.cajas.get(id(v.cajaId));
        if (!caja) { avisar('venta', `Venta ${id(v._id)} de una caja que no existe: no se migra`); continue; }
        const cuenta = v.cuentaCorrienteId ? mapa.cuentas.get(id(v.cuentaCorrienteId)) ?? null : null;
        let estado = v.estado || 'COMPLETADO';
        if ((estado === 'PENDIENTE' || estado === 'LIQUIDADO') && !cuenta) {
            avisar('venta', `Venta ${id(v._id)} (${estado}) sin cuenta corriente válida: no se migra`);
            continue;
        }

        const lineas = (v.productos || []).filter((l) => Number(l.cantidad) > 0);
        if (lineas.length !== (v.productos || []).length) avisar('venta', `Venta ${id(v._id)}: se omitieron líneas con cantidad 0`);
        const subtotales = lineas.map((l) => r2(l.subtotal));
        const subtotal = v.subtotal != null ? r2(v.subtotal) : r2(subtotales.reduce((s, x) => s + x, 0));
        const total = r2(v.total);
        if (Math.abs(r2(total - subtotal) - r2((v.recargo || 0) - (v.descuento || 0))) > 0.011) {
            avisar('venta', `Venta ${id(v._id)}: total (${total}) − subtotal (${subtotal}) no coincide con recargo − descuento`);
        }
        // Las ventas de cuenta corriente sin cobrar no tienen ajuste; las demás reparten el redondeo
        const ajustes = estado === 'PENDIENTE' || estado === 'LIQUIDADO'
            ? subtotales.map(() => 0)
            : repartirTotal(subtotales, total);

        const nuevo = randomUUID();
        mapa.ventas.set(id(v._id), nuevo);
        const anulada = estado === 'ANULADO';
        filas.ventas.push({
            id: nuevo, empresa_id: empresaId, caja_id: caja, cuenta_corriente_id: cuenta, estado,
            cliente: v.cliente || 'Consumidor', subtotal, total,
            vuelto: Math.max(0, r2(v.vuelto)), afecta_stock: v.afectaStock !== false,
            clave_idempotencia: v.claveIdempotencia || null, operador_id: null,
            creada_en: fecha(v.createdAt),
            anulada_en: anulada ? fecha(v.anulacion?.fecha, v.updatedAt) : null,
            anulada_por: null, legacy_id: id(v._id),
        });
        lineas.forEach((l, i) => {
            const cantidad = r3(l.cantidad);
            filas.venta_items.push({
                id: randomUUID(), empresa_id: empresaId, venta_id: nuevo,
                producto_id: fantasma(l.producto, l.nombre, l.tipo),
                nombre: l.nombre || 'Producto',
                tipo: TIPOS_VIEJOS[l.tipo] || tipoProducto.get(mapa.productos.get(id(l.producto))) || 'REVENTA',
                cantidad, precio_unitario: r2(subtotales[i] / cantidad), subtotal: subtotales[i], ajuste: ajustes[i],
            });
        });
        for (const p of v.pagos || []) {
            if (!(Number(p.monto) > 0)) continue;
            filas.venta_pagos.push({ id: randomUUID(), empresa_id: empresaId, venta_id: nuevo, medio: medio(p.tipoPago), monto: r2(p.monto) });
        }
    }

    // ---------------- Pagos, devoluciones y venta final de cada cuenta --------
    for (const cc of mongo.cuentas) {
        const cuenta = mapa.cuentas.get(id(cc._id));
        const fila = filas.cuentas_corrientes.find((c) => c.id === cuenta);
        const ventaFinal = cc.ventaFinalId ? mapa.ventas.get(id(cc.ventaFinalId)) ?? null : null;
        if (fila.estado === 'SALDADA') {
            if (ventaFinal) cuentasVentaFinal.push({ id: cuenta, venta_final_id: ventaFinal });
            else {
                avisar('cuenta', `Cuenta "${fila.cliente}" saldada sin su venta final: queda anulada`);
                fila.estado = 'ANULADA';
            }
        }

        const claves = new Set();
        const claveUnica = (c) => {
            let k = c || randomUUID();
            while (claves.has(k)) k = `${k}-${claves.size}`;
            claves.add(k);
            return k;
        };
        for (const p of cc.pagos || []) {
            if (!(Number(p.monto) > 0)) continue;
            filas.cc_pagos.push({
                id: randomUUID(), empresa_id: empresaId, cuenta_id: cuenta, clave: claveUnica(p.clave),
                medio: medio(p.tipoPago), monto: r2(p.monto), operador_id: null, creado_en: fecha(p.fecha, cc.createdAt),
                venta_final_id: fila.estado === 'SALDADA' ? ventaFinal : null, anulado_en: null,
            });
        }
        // Cobros anulados: los pagos revertidos se guardan marcados con anulado_en
        for (const cobro of cc.cobrosAnulados || []) {
            const vf = mapa.ventas.get(id(cobro.ventaId)) ?? null;
            for (const p of cobro.pagos || []) {
                if (!(Number(p.monto) > 0)) continue;
                filas.cc_pagos.push({
                    id: randomUUID(), empresa_id: empresaId, cuenta_id: cuenta, clave: claveUnica(`anulado-${id(cobro.ventaId)}`),
                    medio: medio(p.tipoPago), monto: r2(p.monto), operador_id: null, creado_en: fecha(p.fecha, cobro.fecha),
                    venta_final_id: vf, anulado_en: fecha(cobro.fecha),
                });
            }
        }
        for (const d of cc.devoluciones || []) {
            const venta = mapa.ventas.get(id(d.ventaId));
            if (!venta || !(Number(d.cantidad) > 0)) { avisar('cuenta', `Devolución de "${d.nombre}" sin su consumo: no se migra`); continue; }
            filas.cc_devoluciones.push({
                id: randomUUID(), empresa_id: empresaId, cuenta_id: cuenta, clave: claveUnica(d.clave),
                venta_id: venta, producto_id: fantasma(d.producto, d.nombre, 'PRODUCTO'),
                nombre: d.nombre || 'Producto', cantidad: r3(d.cantidad), monto: Math.max(0, r2(d.monto)),
                operador_id: null, creado_en: fecha(d.fecha, cc.updatedAt),
            });
        }
    }

    // ---------------- Compras -------------------------------------------------
    for (const c of mongo.compras) {
        const nuevo = randomUUID();
        mapa.compras.set(id(c._id), nuevo);
        filas.compras.push({
            id: nuevo, empresa_id: empresaId,
            proveedor_nombre: c.proveedor?.nombre || 'Proveedor',
            proveedor_cuit: c.proveedor?.cuit || null, proveedor_contacto: c.proveedor?.contacto || null,
            total: Math.max(0, r2(c.total)), caja_id: c.cajaId ? mapa.cajas.get(id(c.cajaId)) ?? null : null,
            estado: c.estado === 'ANULADA' ? 'ANULADA' : 'REGISTRADA', operador_id: null,
            creada_en: fecha(c.createdAt), legacy_id: id(c._id),
        });
        for (const l of c.productos || []) {
            if (!(Number(l.cantidad) > 0)) continue;
            const producto = l.producto ? fantasma(l.producto, l.descripcion, 'PRODUCTO') : null;
            filas.compra_items.push({
                id: randomUUID(), empresa_id: empresaId, compra_id: nuevo, producto_id: producto,
                descripcion: l.descripcion || (producto ? null : 'Ítem'),
                cantidad: r3(l.cantidad), costo_unitario: Math.max(0, r2(l.costoUnitario)), subtotal: Math.max(0, r2(l.subtotal)),
            });
        }
        for (const p of c.pagos || []) {
            if (!(Number(p.monto) > 0)) continue;
            filas.compra_pagos.push({ id: randomUUID(), empresa_id: empresaId, compra_id: nuevo, medio: medio(p.tipoPago), monto: r2(p.monto) });
        }
    }

    // ---------------- Movimientos de stock ------------------------------------
    const origenes = { VENTA: mapa.ventas, COMPRA: mapa.compras, CAJA: mapa.cajas };
    for (const m of mongo.movimientos) {
        const nuevo = randomUUID();
        const origenTipo = m.origen?.tipo || null;
        filas.movimientos_stock.push({
            id: nuevo, empresa_id: empresaId, tipo: m.tipo, origen_tipo: origenTipo,
            origen_id: origenTipo && m.origen?.referenciaId ? origenes[origenTipo]?.get(id(m.origen.referenciaId)) ?? null : null,
            operador_id: null, creado_en: fecha(m.createdAt), legacy_id: id(m._id),
        });
        for (const l of m.productos || []) {
            const anterior = r3(l.stockAnterior);
            const actual = r3(l.stockActual);
            const cantidad = r3(actual - anterior); // se recalcula: Postgres exige actual = anterior + cantidad
            if (cantidad === 0) continue;
            if (Math.abs(cantidad - r3(l.cantidad)) > 0.0005) avisar('movimiento', `Movimiento ${id(m._id)}: la cantidad no cerraba con los stocks, se recalculó`);
            filas.movimiento_items.push({
                id: randomUUID(), empresa_id: empresaId, movimiento_id: nuevo,
                producto_id: fantasma(l.producto, null, 'PRODUCTO'),
                cantidad, stock_anterior: anterior, stock_actual: actual,
            });
        }
    }

    return { filas, cuentasVentaFinal, mapa, avisos };
}
