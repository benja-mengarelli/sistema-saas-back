import Venta from "./ventaModel.js";
import Product from "../Productos/productModel.js";
import { errorHttp } from "../utils/errores.js"

const redondear2 = (n) => Math.round(n * 100) / 100;
const aCentavos = (n) => Math.round(n * 100);
const deCentavos = (c) => c / 100;

export async function obtenerVentaPorId(empresaId, ventaId, session) {
    return Venta.findOne({ _id: ventaId, empresaId }).session(session ?? null);
}

// Atómica: solo anula si sigue COMPLETADO y no es de cuenta corriente
export async function marcarVentaAnulada(empresaId, ventaId, anuladaPor, session) {
    return Venta.findOneAndUpdate(
        { _id: ventaId, empresaId, estado: 'COMPLETADO', cuentaCorrienteId: null },
        { $set: { estado: 'ANULADO', anulacion: { fecha: new Date(), por: anuladaPor } } },
        { session, returnDocument: 'after' }
    );
}

// Anula la venta final de una cuenta corriente (la que imputó el cobro a la caja)
export async function marcarVentaFinalCCAnulada(empresaId, ventaId, anuladaPor, session) {
    return Venta.findOneAndUpdate(
        { _id: ventaId, empresaId, estado: 'COMPLETADO', cuentaCorrienteId: { $ne: null } },
        { $set: { estado: 'ANULADO', anulacion: { fecha: new Date(), por: anuladaPor } } },
        { session, returnDocument: 'after' }
    );
}

export async function obtenerVentaPendienteCC(empresaId, ventaId, cuentaId, session) {
    return Venta.findOne({ _id: ventaId, empresaId, cuentaCorrienteId: cuentaId, estado: 'PENDIENTE' }).session(session);
}

export async function listarVentasDeCaja(empresaId, cajaId) {
    const ventas = await Venta.find({ empresaId, cajaId, estado: { $in: ['COMPLETADO', 'ANULADO'] } })
        .select('cliente productos pagos total vuelto descuento recargo estado cuentaCorrienteId createdAt')
        .sort({ createdAt: -1 })
        .lean();
    return ventas.map(conAjustePorLinea);
}

export const buscarVentaPorClave = (empresaId, claveIdempotencia) =>
    Venta.findOne({ empresaId, claveIdempotencia });

// Los precios salen siempre de la base, nunca del cliente
export async function construirLineasVenta(empresaId, items, session) {
    const ids = items.map((i) => i.producto);
    const productos = await Product
        .find({ _id: { $in: ids }, empresaId, activo: { $ne: false } })
        .session(session);
    const porId = new Map(productos.map((p) => [p._id.toString(), p]));

    let subtotalGeneral = 0;
    const lineas = items.map((item) => {
        const prod = porId.get(String(item.producto));
        if (!prod) throw errorHttp(404, `Producto ${item.producto} no encontrado`);
        const subtotal = redondear2(prod.precioVenta * item.cantidad);
        subtotalGeneral += subtotal;
        return { producto: prod._id, tipo: prod.tipo, nombre: prod.nombre, cantidad: item.cantidad, subtotal };
    });

    return { lineas, subtotalGeneral: redondear2(subtotalGeneral) };
}

// pagos = lo que entregó el cliente. El vuelto solo puede salir del efectivo.
// montoACobrar (opcional) permite redondear: la diferencia con el subtotal es descuento o recargo.
export function calcularCobro({ subtotal, montoACobrar, pagos }) {
    const subtotalC = aCentavos(subtotal);
    const totalC = montoACobrar == null ? subtotalC : aCentavos(montoACobrar);
    if (!(totalC > 0)) throw errorHttp(400, 'El monto a cobrar debe ser mayor a 0');

    const diferenciaC = totalC - subtotalC; // + recargo, - descuento

    const porTipo = new Map();
    for (const p of pagos) porTipo.set(p.tipoPago, (porTipo.get(p.tipoPago) || 0) + aCentavos(p.monto));

    const entregadoC = [...porTipo.values()].reduce((s, v) => s + v, 0);
    const efectivoC = porTipo.get('EFECTIVO') || 0;

    if (entregadoC < totalC) {
        throw errorHttp(400, `Los pagos no cubren el total (faltan ${deCentavos(totalC - entregadoC)})`);
    }
    const excesoC = entregadoC - totalC;
    if (excesoC > efectivoC) throw errorHttp(400, 'El vuelto solo puede salir de lo pagado en efectivo');
    if (excesoC > 0) porTipo.set('EFECTIVO', efectivoC - excesoC);

    return {
        total: deCentavos(totalC),
        descuento: diferenciaC < 0 ? deCentavos(-diferenciaC) : 0,
        recargo: diferenciaC > 0 ? deCentavos(diferenciaC) : 0,
        pagos: [...porTipo.entries()]
            .filter(([, c]) => c > 0)
            .map(([tipoPago, c]) => ({ tipoPago, monto: deCentavos(c) })),
        vuelto: deCentavos(excesoC),
    };
}

// Reparte el total realmente cobrado entre las líneas en proporción a su subtotal.
// Así un descuento/recargo por redondeo queda imputado a cada producto o alquiler,
// y la facturación por tipo suma exactamente lo mismo que los pagos.
// neto = lo cobrado por esa línea; ajuste = neto - subtotal (negativo = descuento).
export function repartirTotal(lineas, total) {
    const base = lineas.reduce((s, l) => s + l.subtotal, 0);
    let acumulado = 0;
    return lineas.map((l, i) => {
        const neto = i === lineas.length - 1
            ? redondear2(total - acumulado)
            : redondear2(base > 0 ? (l.subtotal * total) / base : 0);
        acumulado += neto;
        return { neto, ajuste: redondear2(neto - l.subtotal) };
    });
}

export function lineasParaFacturar(lineas, total) {
    return repartirTotal(lineas, total).map((r, i) => ({ tipo: lineas[i].tipo, subtotal: r.neto }));
}

// Agrega neto/ajuste a cada línea de una venta (objeto lean). Se calcula al leer con la
// misma función que se usó al facturar, por eso coincide con lo que se cargó en la caja.
export function conAjustePorLinea(venta) {
    const reparto = repartirTotal(venta.productos, venta.total);
    return { ...venta, productos: venta.productos.map((p, i) => ({ ...p, ...reparto[i] })) };
}

export async function crearDocumentoVenta(data, session) {
    const [venta] = await Venta.create([data], { session });
    return venta;
}
