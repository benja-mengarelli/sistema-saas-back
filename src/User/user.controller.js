import { mostrarEmpresas } from './user.service.js';
import { manejar } from '../helper/manejar.js';

export const mostrarEmpresasController = manejar(async (req, res) =>
    res.json(await mostrarEmpresas(req.user.uid)));
