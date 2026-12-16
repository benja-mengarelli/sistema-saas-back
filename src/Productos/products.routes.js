import { Router } from 'express';
import { getProducts, getProductById, createProduct, updateProduct, updateProductsBulk, deleteProduct } from "./product.controller.js";
import { requireAuth, requireRole, requireEmpresa } from '../middlewares/auth.js';

const router = Router();

router.get(
    '/:empresaId', 
    requireAuth,
    requireEmpresa(),
    getProducts
);

router.get(
    '/:empresaId/:pid', 
    requireAuth,
    requireEmpresa(), 
    getProductById
);

router.post(
    '/:empresaId', 
    requireAuth,
    requireEmpresa(), 
    requireRole(['admin']), 
    createProduct
);

// Edición en lote: { cambios: [{ id, nombre?, precioVenta?, categoria? }] }
router.patch(
    '/:empresaId',
    requireAuth,
    requireEmpresa(),
    requireRole(['admin']),
    updateProductsBulk
);

router.put(
    '/:empresaId/:pid', 
    requireAuth,
    requireEmpresa(), 
    requireRole(['admin']), 
    updateProduct
);

router.delete(
    '/:empresaId/:pid', 
    requireAuth,
    requireEmpresa(), 
    requireRole(['admin']), 
    deleteProduct
);



export default router;