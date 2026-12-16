import mongoose from 'mongoose';
import Product from './productModel.js';
import FamiliaProductos from './familia_productosModel.js';
import { errorHttp } from '../utils/errores.js';
import { explotarItems } from '../helper/explotarProductos.js';
import { conTransaccion } from '../utils/transaccion.js';

const ACTIVO = { $ne: false }; // incluye docs viejos que no tienen el campo
const escapar = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const modeloPorTipo = (tipo) => (tipo === 'COMBO' ? FamiliaProductos : Product);

const sanitizar = (data = {}, extra = []) => {
    const copia = { ...data };
    for (const k of ['_id', 'empresaId', 'activo', 'eliminadoEn', 'createdAt', 'updatedAt', ...extra]) {
        delete copia[k];
    }
    return copia;
};

const validarId = (id) => {
    if (!mongoose.isValidObjectId(id)) throw errorHttp(400, 'Id inválido');
};

// Componentes de un combo: existen, son de la empresa, están activos y no son combos
async function validarComponentes(empresaId, componentes) {
    if (!Array.isArray(componentes) || componentes.length === 0) {
        throw errorHttp(400, 'El combo necesita al menos un producto');
    }
    const ids = componentes.map((c) => c.producto);
    ids.forEach(validarId);
    if (new Set(ids.map(String)).size !== ids.length) {
        throw errorHttp(400, 'Hay productos repetidos en el combo');
    }
    if (componentes.some((c) => !(Number(c.cantidad) > 0))) {
        throw errorHttp(400, 'Cada cantidad debe ser mayor a 0');
    }
    const encontrados = await Product.countDocuments({
        _id: { $in: ids }, empresaId, activo: ACTIVO, tipo: { $ne: 'COMBO' },
    });
    if (encontrados !== ids.length) {
        throw errorHttp(400, 'Algún producto del combo no existe, está eliminado o es otro combo');
    }
}

export const getProducts = async (empresaId, q) => {
    const filtro = { empresaId, activo: ACTIVO };
    if (typeof q === 'string' && q.trim()) {
        filtro.nombre = { $regex: escapar(q.trim()), $options: 'i' };
    }
    return Product.find(filtro).sort({ nombre: 1 });
};

export const getProductById = async (empresaId, pid) => {
    validarId(pid);
    const product = await Product.findOne({ _id: pid, empresaId, activo: ACTIVO });
    if (!product) throw errorHttp(404, 'Producto no encontrado');
    return product;
};

export const createProduct = async (empresaId, productData) => {
    const data = sanitizar(productData);

    if (data.tipo === 'COMBO') await validarComponentes(empresaId, data.productos);
    if (data.tipo === 'SERVICIO') { data.stockeable = false; data.stock = 0; }

    // new + save a propósito: Product.create({ tipo: 'PRODUCTO' }) puede fallar con
    // "Discriminator not found" porque solo COMBO está registrado como discriminator.
    const Modelo = modeloPorTipo(data.tipo);
    const nuevo = new Modelo({ ...data, empresaId });
    await nuevo.save();
    return nuevo;
};

export const updateProduct = async (empresaId, pid, productData) => {
    validarId(pid);
    const existente = await Product.findOne({ _id: pid, empresaId, activo: ACTIVO }).select('tipo');
    if (!existente) throw errorHttp(404, 'Producto no encontrado');

    // tipo y stock no se editan por acá: el stock solo se mueve con movimientos
    const cambios = sanitizar(productData, ['tipo', 'stock']);
    if (existente.tipo === 'COMBO' && cambios.productos !== undefined) {
        await validarComponentes(empresaId, cambios.productos);
    }

    const Modelo = modeloPorTipo(existente.tipo);
    return Modelo.findOneAndUpdate(
        { _id: pid, empresaId },
        { $set: cambios },
        { new: true, runValidators: true }
    );
};

// Edición en lote (modo edición de la pantalla de productos): solo nombre, precio de venta y categoría.
// Se valida todo antes de escribir: si una fila está mal, no se guarda ninguna.
const MAX_LOTE = 500;

function cambiosDeFila(c, i) {
    const fila = `Fila ${i + 1}`;
    validarId(c?.id);
    const set = {};
    const unset = {};

    if (c.nombre !== undefined) {
        if (typeof c.nombre !== 'string' || !c.nombre.trim()) throw errorHttp(400, `${fila}: el nombre es obligatorio`);
        set.nombre = c.nombre.trim();
    }
    if (c.precioVenta !== undefined) {
        const precio = typeof c.precioVenta === 'string' && c.precioVenta.trim() === '' ? NaN : Number(c.precioVenta);
        if (c.precioVenta === null || !Number.isFinite(precio) || precio < 0) {
            throw errorHttp(400, `${fila}: el precio de venta no es válido`);
        }
        set.precioVenta = precio;
    }
    if (c.categoria !== undefined) {
        if (c.categoria !== null && typeof c.categoria !== 'string') throw errorHttp(400, `${fila}: categoría inválida`);
        const categoria = c.categoria?.trim();
        if (categoria) set.categoria = categoria;
        else unset.categoria = '';
    }
    if (!Object.keys(set).length && !Object.keys(unset).length) throw errorHttp(400, `${fila}: no hay cambios`);

    const update = {};
    if (Object.keys(set).length) update.$set = set;
    if (Object.keys(unset).length) update.$unset = unset;
    return { id: String(c.id), update };
}

export const updateProductsBulk = async (empresaId, cambios) => {
    if (!Array.isArray(cambios) || cambios.length === 0) throw errorHttp(400, 'No hay cambios para guardar');
    if (cambios.length > MAX_LOTE) throw errorHttp(400, `Como máximo ${MAX_LOTE} productos por vez`);

    const filas = cambios.map(cambiosDeFila);
    const ids = filas.map((f) => f.id);
    if (new Set(ids).size !== ids.length) throw errorHttp(400, 'Hay productos repetidos en los cambios');

    return conTransaccion(async (session) => {
        const existentes = await Product.countDocuments({ _id: { $in: ids }, empresaId, activo: ACTIVO }).session(session);
        if (existentes !== ids.length) throw errorHttp(404, 'Algún producto no existe o fue eliminado: recargá la lista');

        await Product.bulkWrite(
            filas.map((f) => ({ updateOne: { filter: { _id: f.id, empresaId }, update: f.update } })),
            { session }
        );
        return { actualizados: filas.length };
    });
};

// Borrado lógico. No deja eliminar un producto que forma parte de un combo activo.
export const deleteProduct = async (empresaId, pid) => {
    validarId(pid);

    const enCombo = await FamiliaProductos
        .findOne({ empresaId, activo: ACTIVO, 'productos.producto': pid })
        .select('nombre');
    if (enCombo) {
        throw errorHttp(409, `No se puede eliminar: forma parte del combo "${enCombo.nombre}"`);
    }

    const eliminado = await Product.findOneAndUpdate(
        { _id: pid, empresaId, activo: ACTIVO },
        { $set: { activo: false, eliminadoEn: new Date() } },
        { new: true }
    );
    if (!eliminado) throw errorHttp(404, 'Producto no encontrado');
    return eliminado;
};

export async function descontarStockVenta(items, session) {
    const explotados = await explotarItems(items, session);

    for (const { producto, cantidad } of explotados) {
        const actualizado = await Product.findOneAndUpdate(
            { _id: producto, stock: { $gte: cantidad } },
            { $inc: { stock: -cantidad } },
            { session, returnDocument: 'after' }
        );
        if (!actualizado) {
            const p = await Product.findById(producto).select('nombre stock').session(session);
            throw errorHttp(409, `Stock insuficiente: ${p?.nombre ?? producto} (disponible ${p?.stock ?? 0})`);
        }
    }
    return explotados;
}

export async function reponerStockVenta(items, session) {
    const explotados = await explotarItems(items, session);
    for (const { producto, cantidad } of explotados) {
        await Product.updateOne({ _id: producto }, { $inc: { stock: cantidad } }, { session });
    }
    return explotados;
}