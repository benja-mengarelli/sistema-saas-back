import { db } from '../config/firebase.config.js';

// Misma fuente que usa el front (AuthContext): users/{uid}/empresas
export const mostrarEmpresas = async (uid) => {
    const snap = await db.collection('users').doc(uid).collection('empresas').get();
    return snap.docs.map((doc) => ({ id: doc.id, nombre: doc.data().nombre, rol: doc.data().rol }));
};
