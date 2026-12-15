import mongoose from "mongoose"

const CCSchema = new mongoose.Schema({
    empresaId: { type: String, required: true, index: true },
    cliente: { type: String, default: "C/C" },

    cargos: [{
        ventaId: { type: mongoose.Schema.Types.ObjectId, ref: "Venta", required: true },
        monto: { type: Number, required: true },
        fecha: { type: Date, default: Date.now }
    }],

    pagos: [{
        clave: { type: String, required: true },
        tipoPago: { type: String, enum: ["EFECTIVO", "TRANSFERENCIA", "TARJETA"], required: true },
        monto: { type: Number, required: true },
        fecha: { type: Date, default: Date.now }
    }],

    // Productos devueltos de una cuenta abierta (historial; el cargo ya quedó descontado)
    devoluciones: [{
        clave: { type: String, required: true },
        ventaId: { type: mongoose.Schema.Types.ObjectId, ref: "Venta", required: true },
        producto: { type: mongoose.Schema.Types.ObjectId, ref: "Product", required: true },
        nombre: String,
        cantidad: { type: Number, required: true },
        monto: { type: Number, required: true },
        fecha: { type: Date, default: Date.now },
        por: String
    }],

    // Cobros anulados: la venta final se anuló y los pagos que tenía se revirtieron
    cobrosAnulados: [{
        ventaId: { type: mongoose.Schema.Types.ObjectId, ref: "Venta", required: true },
        pagos: [{
            tipoPago: { type: String, enum: ["EFECTIVO", "TRANSFERENCIA", "TARJETA"] },
            monto: Number,
            fecha: Date
        }],
        fecha: { type: Date, default: Date.now },
        por: String
    }],

    totalCargos: { type: Number, default: 0 },
    totalPagado: { type: Number, default: 0 },
    saldo: { type: Number, default: 0 },

    estado: { type: String, enum: ["ABIERTA", "PARCIAL", "SALDADA", "ANULADA"], default: "ABIERTA" },
    ventaFinalId: { type: mongoose.Schema.Types.ObjectId, ref: "Venta" }
}, { timestamps: true });

CCSchema.index(
    { empresaId: 1, cliente: 1 },
    { unique: true, partialFilterExpression: { estado: { $in: ["ABIERTA", "PARCIAL"] } } }
);

export default mongoose.model("CuentaCorriente", CCSchema);