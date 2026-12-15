import { procesarCargoCC, registrarPagoCC, finalizarCC, anularCobroCC, devolverProductoCC } from "../POS/pos.service.js";
import { detalleCC, listarCCAbiertas } from "./cuentaCorriente.service.js"
import { manejar } from "../helper/manejar.js";

const enviar = (res, r) => res.status(r.repetida || r.repetido ? 200 : 201).json(r);

export const getCuentasCorrientes = manejar(async (req, res) =>
    res.json(await listarCCAbiertas(req.params.empresaId)));

export const getCuentaCorriente = manejar(async (req, res) =>
    res.json(await detalleCC(req.params.empresaId, req.params.cuentaId)));

export const postCargoCC = manejar(async (req, res) =>
    enviar(res, await procesarCargoCC(req.params.empresaId, req.body)));

export const postPagoCC = manejar(async (req, res) =>
    enviar(res, await registrarPagoCC(req.params.empresaId, req.params.cuentaId, req.body)));

export const postFinalizarCC = manejar(async (req, res) =>
    enviar(res, await finalizarCC(req.params.empresaId, req.params.cuentaId, req.body)));

export const postAnularCobroCC = manejar(async (req, res) =>
    enviar(res, await anularCobroCC(req.params.empresaId, req.params.cuentaId, req.user.uid)));

export const postDevolucionCC = manejar(async (req, res) =>
    enviar(res, await devolverProductoCC(req.params.empresaId, req.params.cuentaId, req.body, req.user.uid)));
