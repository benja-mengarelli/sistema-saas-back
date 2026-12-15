import express from 'express';
import mongoose from 'mongoose';
import './config/firebase.config.js';
import dotenv from 'dotenv';
import cors from 'cors';
import router from './routes/index.js';
import { responderError } from './utils/errores.js';

/*! importar el front url  */

dotenv.config();

const app = express();
const PORT = process.env.PORT || 3000;

// Middlewares para parsear el cuerpo de las solicitudes
app.use(express.json());
app.use(express.urlencoded({ extended: true }));

app.use(cors({ origin: [process.env.FRONT_URL, 'http://localhost:5173'] }));

// Para el ping que mantiene despierto el server: no toca Mongo ni Firebase
app.get('/health', (req, res) => res.send('ok'));

//! Rutas
app.use("/", router);

// Cualquier error que llegue por next(e) o que tire un handler async (Express 5) responde JSON
app.use((err, req, res, next) => {
    if (res.headersSent) return next(err);
    if (err.type === 'entity.parse.failed') return res.status(400).json({ message: 'JSON inválido' });
    responderError(res, err);
});

// Conexión a MongoDB
try {
    console.log('Conectando a MongoDB...');
    await mongoose.connect(process.env.MONGO_URI);
    console.log('Conectado a MongoDB');

    // Iniciar el servidor
    app.listen(PORT, () => {
        console.log(`Servidor escuchando en el puerto http://localhost:${PORT}`);
    });

} catch (error) {
    console.error('Error al conectar a MongoDB:', error);
}