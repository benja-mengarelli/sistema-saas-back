import mongoose from 'mongoose';
import { errorHttp } from '../utils/errores.js';
import { conTransaccion } from '../utils/transaccion.js';
import { registrarCompra, cerrarVentasDelDia, registrarDevolucionCliente } from '../MovStock/movimientoStock.service.js';
import {
    construirLineasCompra, validarProductosCompra,
    crearDocumentoCompra, actualizarPrecioCompra,
} from '../Compras/compra.service.js';
import { obtenerCajaAbierta, cerrarCaja, calcularResumen, cajaEstaAbierta } from '../Caja/caja.service.js';
import { descontarStockVenta, reponerStockVenta } from '../Productos/product.service.js'; 
import {
    buscarVentaPorClave, construirLineasVenta, calcularCobro,
    lineasParaFacturar, crearDocumentoVenta, obtenerVentaPorId, marcarVentaAnulada, listarVentasDeCaja,
    marcarVentaFinalCCAnulada, obtenerVentaPendienteCC,
} from '../Ventas/venta.service.js';
import { aplicarFacturacion, revertirFacturacion } from '../helper/facturacionCaja.service.js';
import {
    crearCC, obtenerCCAbierta, obtenerCCPorId, agregarCargo, agregarPago, ventasDeCargos, unificarProductos,
    liquidarVentas, cerrarCC, obtenerCCConCobro, reabrirCC, reactivarVentas, recalcularCC,
} from '../CtaCorriente/cuentaCorriente.service.js';


const TIPOS_PAGO = ['EFECTIVO', 'TRANSFERENCIA', 'TARJETA'];
const redondear2 = (n) => Math.round(n * 100) / 100;

function normalizarCompra(body = {}) {
    const { items } = body;
    if (!Array.isArray(items) || items.length === 0) throw errorHttp(400, 'La compra necesita al menos un ítem');
    if (items.length > 100) throw errorHttp(400, 'Demasiados ítems en una sola compra');

    const normalizados = items.map((i, n) => {
        const cantidad = Number(i?.cantidad);
        const costoUnitario = Number(i?.costoUnitario);
        if (!Number.isFinite(cantidad) || cantidad <= 0) throw errorHttp(400, `Ítem ${n + 1}: la cantidad debe ser mayor a 0`);
        if (!Number.isFinite(costoUnitario) || costoUnitario < 0) throw errorHttp(400, `Ítem ${n + 1}: el costo no es válido`);

        const descripcion = typeof i.descripcion === 'string' ? i.descripcion.trim().slice(0, 120) : '';
        if (i.producto) {
            if (!mongoose.isValidObjectId(i.producto)) throw errorHttp(400, `Ítem ${n + 1}: producto inválido`);
        } else if (!descripcion) {
            throw errorHttp(400, `Ítem ${n + 1}: indicá un producto o una descripción`);
        }

        return {
            producto: i.producto || null,
            descripcion,
            cantidad,
            costoUnitario,
            actualizarPrecioCompra: Boolean(i.producto && i.actualizarPrecioCompra),
        };
    });

    const nombre = typeof body.proveedor?.nombre === 'string' ? body.proveedor.nombre.trim().slice(0, 100) : '';
    return { items: normalizados, proveedor: nombre ? { nombre } : undefined };
}

export async function procesarCompra(empresaId, body) {
    const { items, proveedor } = normalizarCompra(body);

    return conTransaccion(async (session) => {
        const porId = await validarProductosCompra(empresaId, items, session);

        // Para los ítems del catálogo, guardamos el nombre de ese momento redondear2
        for (const item of items) {
            if (item.producto) item.descripcion = porId.get(item.producto.toString()).nombre;
        }

        const { lineas, total } = construirLineasCompra(items);
        const compra = await crearDocumentoCompra({ empresaId, proveedor, productos: lineas, total }, session);

        const itemsStock = items
            .filter((i) => i.producto)
            .map((i) => ({ producto: i.producto, cantidad: i.cantidad }));

        await registrarCompra(
            { empresaId, items: itemsStock, origen: { tipo: 'COMPRA', referenciaId: compra._id } },
            session
        );
        await actualizarPrecioCompra(empresaId, items, session);

        return compra;
    });
}

export async function cerrarCajaPOS(empresaId, { efectivoEnCaja, efectivoRetirado, cerradaPor }) {
    if (typeof efectivoRetirado !== 'number' || !Number.isFinite(efectivoRetirado) || efectivoRetirado < 0) {
        throw errorHttp(400, 'El efectivo contado debe ser un número mayor o igual a 0');
    }

    return conTransaccion(async (session) => {
        const caja = await obtenerCajaAbierta(empresaId, session);
        if (!caja) throw errorHttp(404, 'No hay una caja abierta');

        await cerrarVentasDelDia({ empresaId, cajaId: caja._id }, session); // movimiento de stock agrupado
        const cerrada = await cerrarCaja({ caja, efectivoEnCaja, efectivoRetirado, cerradaPor }, session);

        return { caja: cerrada, resumen: calcularResumen(cerrada) };
    });
}



/*! VENTAS  */
function validarClave(c) {
    if (typeof c !== 'string' || c.length < 8 || c.length > 64) throw errorHttp(400, 'Clave de operación inválida');
    return c;
}

function normalizarItems(items) {
    if (!Array.isArray(items) || items.length === 0) throw errorHttp(400, 'Hace falta al menos un producto');
    if (items.length > 100) throw errorHttp(400, 'Demasiados productos en una sola operación');
    const porProducto = new Map();
    items.forEach((i, n) => {
        if (!mongoose.isValidObjectId(i?.producto)) throw errorHttp(400, `Producto ${n + 1} inválido`);
        const cantidad = Number(i.cantidad);
        if (!Number.isFinite(cantidad) || cantidad <= 0) throw errorHttp(400, `Producto ${n + 1}: cantidad inválida`);
        porProducto.set(String(i.producto), (porProducto.get(String(i.producto)) || 0) + cantidad);
    });
    return [...porProducto].map(([producto, cantidad]) => ({ producto, cantidad }));
}



function normalizarVenta(body = {}) {
    const { claveIdempotencia, items, pagos, montoACobrar, cliente } = body;

    if (typeof claveIdempotencia !== 'string' || claveIdempotencia.length < 8 || claveIdempotencia.length > 64) throw errorHttp(400, 'Clave de operación inválida');
    if (!Array.isArray(items) || items.length === 0) throw errorHttp(400, 'Hace falta al menos un producto');
    if (items.length > 100) throw errorHttp(400, 'Demasiados productos en una sola operación');
    const porProducto = new Map();
    items.forEach((i, n) => {
        if (!mongoose.isValidObjectId(i?.producto)) throw errorHttp(400, `Producto ${n + 1} inválido`);
        const cantidad = Number(i.cantidad);
        if (!Number.isFinite(cantidad) || cantidad <= 0) throw errorHttp(400, `Producto ${n + 1}: cantidad inválida`);
        porProducto.set(String(i.producto), (porProducto.get(String(i.producto)) || 0) + cantidad);
    });

    if (!Array.isArray(pagos) || pagos.length === 0 || pagos.length > 10) throw errorHttp(400, 'Pagos inválidos');
    const pagosOk = pagos.map((p, n) => {
        const monto = Number(p?.monto);
        if (!TIPOS_PAGO.includes(p?.tipoPago)) throw errorHttp(400, `Pago ${n + 1}: tipo inválido`);
        if (!Number.isFinite(monto) || monto <= 0) throw errorHttp(400, `Pago ${n + 1}: monto inválido`);
        return { tipoPago: p.tipoPago, monto };
    });

    let monto;
    if (montoACobrar != null) {
        monto = Number(montoACobrar);
        if (!Number.isFinite(monto) || monto <= 0) throw errorHttp(400, 'El monto a cobrar es inválido');
    }

    const nombre = typeof cliente === 'string' ? cliente.trim().slice(0, 80) : '';

    return {
        claveIdempotencia,
        items: [...porProducto].map(([producto, cantidad]) => ({ producto, cantidad })),
        pagos: pagosOk,
        montoACobrar: monto,
        cliente: nombre || undefined,
    };
}

export async function procesarVenta(empresaId, body) {
    const datos = normalizarVenta(body);

    // Si la operación ya se hizo (reintento tras un timeout), devolvemos la misma venta
    const previa = await buscarVentaPorClave(empresaId, datos.claveIdempotencia);
    if (previa) return { venta: previa, repetida: true };

    try {
        const venta = await conTransaccion(async (session) => {
            const caja = await obtenerCajaAbierta(empresaId, session);
            if (!caja) throw errorHttp(409, 'No hay una caja abierta');

            const { lineas, subtotalGeneral } = await construirLineasVenta(empresaId, datos.items, session);
            const cobro = calcularCobro({
                subtotal: subtotalGeneral, montoACobrar: datos.montoACobrar, pagos: datos.pagos,
            });

            await descontarStockVenta(datos.items, session);

            const nueva = await crearDocumentoVenta({
                empresaId,
                cajaId: caja._id,
                cliente: datos.cliente,
                productos: lineas,
                subtotal: subtotalGeneral,
                descuento: cobro.descuento,
                recargo: cobro.recargo,
                total: cobro.total,
                pagos: cobro.pagos,
                vuelto: cobro.vuelto,
                pagoCompleto: true,
                estado: 'COMPLETADO',
                claveIdempotencia: datos.claveIdempotencia,
            }, session);

            await aplicarFacturacion({
                cajaId: caja._id,
                pagos: cobro.pagos,
                lineas: lineasParaFacturar(lineas, cobro.total),
            }, session);

            return nueva;
        });
        return { venta, repetida: false };
    } catch (error) {
        // Dos pedidos simultáneos con la misma clave: gana uno, el otro devuelve esa venta
        if (error.code === 11000) {
            const existente = await buscarVentaPorClave(empresaId, datos.claveIdempotencia);
            if (existente) return { venta: existente, repetida: true };
        }
        throw error;
    }
}


/*! CUENTA CORRIENTE  */
function normalizarCargoCC(body = {}) {
    const { claveIdempotencia, items, cuentaId, cliente } = body;
    if (cuentaId != null && !mongoose.isValidObjectId(cuentaId)) throw errorHttp(400, 'Cuenta corriente inválida');
    const nombre = typeof cliente === 'string' ? cliente.trim().slice(0, 80) : '';
    if (cuentaId == null && !nombre) throw errorHttp(400, 'Indicá una cuenta existente o el nombre de una nueva');
    return {
        claveIdempotencia: validarClave(claveIdempotencia),
        items: normalizarItems(items),
        cuentaId: cuentaId ?? undefined,   // si vienen los dos, manda cuentaId
        cliente: nombre || undefined,
    };
}

// Carrito → cuenta corriente (existente o nueva). Descuenta stock y deja una venta PENDIENTE.
export async function procesarCargoCC(empresaId, body) {
    const datos = normalizarCargoCC(body);

    const previa = await buscarVentaPorClave(empresaId, datos.claveIdempotencia);
    if (previa) {
        return { venta: previa, cuenta: await obtenerCCPorId(empresaId, previa.cuentaCorrienteId), repetida: true };
    }

    try {
        return await conTransaccion(async (session) => {
            const caja = await obtenerCajaAbierta(empresaId, session);
            if (!caja) throw errorHttp(409, 'No hay una caja abierta');

            const cc = datos.cuentaId
                ? await obtenerCCAbierta(empresaId, datos.cuentaId, session)
                : await crearCC(empresaId, datos.cliente, session);

            const { lineas, subtotalGeneral } = await construirLineasVenta(empresaId, datos.items, session);
            await descontarStockVenta(datos.items, session);

            const venta = await crearDocumentoVenta({
                empresaId,
                cajaId: caja._id,            // caja abierta cuando el producto salió
                cliente: cc.cliente,
                productos: lineas,
                subtotal: subtotalGeneral,
                total: subtotalGeneral,
                descuento: 0,
                recargo: 0,
                pagos: [],
                vuelto: 0,
                pagoCompleto: false,
                estado: 'PENDIENTE',
                cuentaCorrienteId: cc._id,
                claveIdempotencia: datos.claveIdempotencia,
            }, session);

            await agregarCargo(cc, venta._id, subtotalGeneral, session);
            return { venta, cuenta: cc, repetida: false };
        });
    } catch (error) {
        if (error.code === 11000) {
            if (error.keyPattern?.claveIdempotencia) {
                const existente = await buscarVentaPorClave(empresaId, datos.claveIdempotencia);
                if (existente) {
                    return { venta: existente, cuenta: await obtenerCCPorId(empresaId, existente.cuentaCorrienteId), repetida: true };
                }
            }
            if (error.keyPattern?.cliente) throw errorHttp(409, 'Ya hay una cuenta corriente abierta con ese nombre');
        }
        throw error;
    }
}

// Pago parcial: solo queda en la CC, no toca la caja
export async function registrarPagoCC(empresaId, cuentaId, body = {}) {
    if (!mongoose.isValidObjectId(cuentaId)) throw errorHttp(400, 'Cuenta corriente inválida');
    const clave = validarClave(body.claveIdempotencia);
    if (!TIPOS_PAGO.includes(body.tipoPago)) throw errorHttp(400, 'Tipo de pago inválido');
    const monto = redondear2(Number(body.monto));
    if (!Number.isFinite(monto) || monto <= 0) throw errorHttp(400, 'Monto inválido');

    return conTransaccion(async (session) => {
        const cc = await obtenerCCAbierta(empresaId, cuentaId, session);
        if (cc.pagos.some((p) => p.clave === clave)) return { cuenta: cc, repetido: true };
        if (monto > cc.saldo) throw errorHttp(400, `El pago supera el saldo pendiente (${cc.saldo})`);
        await agregarPago(cc, { clave, tipoPago: body.tipoPago, monto }, session);
        return { cuenta: cc, repetido: false };
    });
}

// Finaliza: unifica todo en una venta COMPLETADO imputada a la caja abierta
export async function finalizarCC(empresaId, cuentaId, body = {}) {
    if (!mongoose.isValidObjectId(cuentaId)) throw errorHttp(400, 'Cuenta corriente inválida');
    const claveIdempotencia = validarClave(body.claveIdempotencia);

    let montoACobrar;
    if (body.montoACobrar != null) {
        montoACobrar = Number(body.montoACobrar);
        if (!Number.isFinite(montoACobrar) || montoACobrar <= 0) throw errorHttp(400, 'El monto a cobrar es inválido');
    }

    const previa = await buscarVentaPorClave(empresaId, claveIdempotencia);
    if (previa) return { venta: previa, repetida: true };

    try {
        const venta = await conTransaccion(async (session) => {
            const caja = await obtenerCajaAbierta(empresaId, session);
            if (!caja) throw errorHttp(409, 'Para finalizar una cuenta corriente tiene que haber una caja abierta');

            const cc = await obtenerCCAbierta(empresaId, cuentaId, session);
            const componentes = await ventasDeCargos(empresaId, cc, session);
            const productos = unificarProductos(componentes);

            const cobro = calcularCobro({
                subtotal: cc.totalCargos,
                montoACobrar,
                pagos: cc.pagos.map((p) => ({ tipoPago: p.tipoPago, monto: p.monto })),
            });
            // en la CC los pagos ya se guardan como monto aplicado: no puede haber vuelto
            if (cobro.vuelto > 0) throw errorHttp(400, 'Los pagos superan el total a cobrar');

            const nueva = await crearDocumentoVenta({
                empresaId,
                cajaId: caja._id,
                cliente: cc.cliente,
                productos,
                subtotal: cc.totalCargos,
                descuento: cobro.descuento,
                recargo: cobro.recargo,
                total: cobro.total,
                pagos: cobro.pagos,
                vuelto: 0,
                pagoCompleto: true,
                estado: 'COMPLETADO',
                afectaStock: false,           // el stock ya salió con cada cargo
                cuentaCorrienteId: cc._id,
                claveIdempotencia,
            }, session);

            await aplicarFacturacion({
                cajaId: caja._id,
                pagos: cobro.pagos,
                lineas: lineasParaFacturar(productos, cobro.total),
            }, session);

            await liquidarVentas(componentes.map((v) => v._id), session);
            await cerrarCC(cc, nueva._id, session);
            return nueva;
        });
        return { venta, repetida: false };
    } catch (error) {
        if (error.code === 11000 && error.keyPattern?.claveIdempotencia) {
            const existente = await buscarVentaPorClave(empresaId, claveIdempotencia);
            if (existente) return { venta: existente, repetida: true };
        }
        throw error;
    }
}

// Anula el cobro de una cuenta ya finalizada: la venta final se anula, se descuenta de la caja
// (tiene que ser la caja abierta, igual que al anular una venta), los pagos se revierten y la
// cuenta vuelve a quedar abierta debiendo todo lo consumido. El stock no se toca: los productos
// siguen consumidos por el cliente.
export async function anularCobroCC(empresaId, cuentaId, anuladaPor) {
    if (!mongoose.isValidObjectId(cuentaId)) throw errorHttp(400, 'Cuenta corriente inválida');

    try {
        return await conTransaccion(async (session) => {
            const cc = await obtenerCCConCobro(empresaId, cuentaId, session);
            if (!cc) throw errorHttp(404, 'La cuenta corriente no existe');
            // Reintento después de un timeout: ya quedó abierta
            if (['ABIERTA', 'PARCIAL'].includes(cc.estado)) return { cuenta: cc, repetida: true };
            if (cc.estado !== 'SALDADA' || !cc.ventaFinalId) throw errorHttp(409, 'Esta cuenta no tiene un cobro para anular');

            const venta = await marcarVentaFinalCCAnulada(empresaId, cc.ventaFinalId, anuladaPor, session);
            if (!venta) throw errorHttp(409, 'La venta del cobro no se puede anular');

            // Falla con 409 si la caja del cobro ya está cerrada, y se revierte todo
            await revertirFacturacion({
                cajaId: venta.cajaId,
                pagos: venta.pagos,
                lineas: lineasParaFacturar(venta.productos, venta.total),
            }, session);

            await reactivarVentas(cc.cargos.map((c) => c.ventaId), session);
            await reabrirCC(cc, { ventaId: venta._id, por: anuladaPor }, session);
            return { cuenta: cc, repetida: false };
        });
    } catch (error) {
        if (error.code === 11000) throw errorHttp(409, 'Ya hay otra cuenta corriente abierta con ese nombre: finalizala o renombrala antes de reabrir esta');
        throw error;
    }
}

// Devuelve (total o parcialmente) un producto de un consumo de una cuenta abierta.
// Baja el cargo, repone el stock y deja registro de la devolución.
export async function devolverProductoCC(empresaId, cuentaId, body = {}, por) {
    if (!mongoose.isValidObjectId(cuentaId)) throw errorHttp(400, 'Cuenta corriente inválida');
    const clave = validarClave(body.claveIdempotencia);
    if (!mongoose.isValidObjectId(body.ventaId)) throw errorHttp(400, 'Consumo inválido');
    if (!mongoose.isValidObjectId(body.producto)) throw errorHttp(400, 'Producto inválido');
    const cantidad = Number(body.cantidad);
    if (!Number.isFinite(cantidad) || cantidad <= 0) throw errorHttp(400, 'Cantidad inválida');

    return conTransaccion(async (session) => {
        const cc = await obtenerCCAbierta(empresaId, cuentaId, session);
        if (cc.devoluciones.some((d) => d.clave === clave)) return { cuenta: cc, repetido: true };

        const cargo = cc.cargos.find((c) => String(c.ventaId) === String(body.ventaId));
        const venta = cargo && await obtenerVentaPendienteCC(empresaId, body.ventaId, cc._id, session);
        if (!venta) throw errorHttp(404, 'Ese consumo no está en la cuenta');

        const linea = venta.productos.find((p) => String(p.producto) === String(body.producto));
        if (!linea) throw errorHttp(404, 'Ese producto no está en el consumo');
        if (cantidad > linea.cantidad) throw errorHttp(400, `Solo se pueden devolver hasta ${linea.cantidad}`);

        // Se devuelve al precio al que se cargó, no al precio actual
        const monto = cantidad === linea.cantidad
            ? linea.subtotal
            : redondear2((linea.subtotal * cantidad) / linea.cantidad);

        linea.cantidad = redondear2(linea.cantidad - cantidad);
        linea.subtotal = redondear2(linea.subtotal - monto);
        if (linea.cantidad <= 0) venta.productos.pull(linea._id);

        venta.subtotal = redondear2(venta.subtotal - monto);
        venta.total = redondear2(venta.total - monto);
        if (venta.productos.length === 0) {
            venta.estado = 'ANULADO';
            venta.anulacion = { fecha: new Date(), por };
            cc.cargos.pull(cargo._id);
        } else {
            cargo.monto = redondear2(cargo.monto - monto);
        }

        recalcularCC(cc);
        if (cc.totalCargos < cc.totalPagado) {
            throw errorHttp(409, `La cuenta ya tiene pagos por ${cc.totalPagado}: devolver esto la dejaría con saldo a favor`);
        }

        // Stock: si la caja de ese consumo sigue abierta, el cierre va a registrar la venta ya
        // corregida, así que alcanza con reponer. Si ya cerró, la venta quedó en un movimiento
        // y la devolución necesita su propio movimiento.
        const items = [{ producto: linea.producto, cantidad }];
        if (await cajaEstaAbierta(venta.cajaId, session)) {
            await reponerStockVenta(items, session);
        } else {
            await registrarDevolucionCliente({ empresaId, items, origen: { tipo: 'VENTA', referenciaId: venta._id } }, session);
        }

        cc.devoluciones.push({ clave, ventaId: venta._id, producto: linea.producto, nombre: linea.nombre, cantidad, monto, por });
        // Sin consumos ni pagos la cuenta queda vacía: se anula para liberar el nombre
        if (cc.cargos.length === 0 && cc.pagos.length === 0) cc.estado = 'ANULADA';

        await venta.save({ session });
        await cc.save({ session });
        return { cuenta: cc, repetido: false };
    });
}

/* PAG VENTAS */
export async function ventasDeCaja(empresaId, cajaId) {
    return listarVentasDeCaja(empresaId, cajaId);
}

export async function ventasDeCajaAbierta(empresaId) {
    const caja = await obtenerCajaAbierta(empresaId); // la misma que usa procesarVenta
    if (!caja) return [];
    return listarVentasDeCaja(empresaId, caja._id);
}

export async function anularVenta(empresaId, ventaId, anuladaPor) {
    if (!mongoose.isValidObjectId(ventaId)) throw errorHttp(400, 'Venta inválida');

    return conTransaccion(async (session) => {
        const venta = await marcarVentaAnulada(empresaId, ventaId, anuladaPor, session);

        if (!venta) {
            const actual = await obtenerVentaPorId(empresaId, ventaId, session);
            if (!actual) throw errorHttp(404, 'La venta no existe');
            if (actual.estado === 'ANULADO') return { venta: actual, repetida: true };
            if (actual.cuentaCorrienteId) throw errorHttp(409, 'Las ventas de cuenta corriente no se anulan desde acá');
            throw errorHttp(409, 'Esta venta no se puede anular');
        }

        // Falla con 409 si la caja de la venta ya no está abierta, y la transacción entera se revierte
        await revertirFacturacion({
            cajaId: venta.cajaId,
            pagos: venta.pagos,
            lineas: lineasParaFacturar(venta.productos, venta.total),
        }, session);

        await reponerStockVenta(
            venta.productos.map((p) => ({ producto: p.producto, cantidad: p.cantidad })),
            session
        );

        return { venta, repetida: false };
    });
}