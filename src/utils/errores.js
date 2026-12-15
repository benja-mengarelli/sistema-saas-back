export const errorHttp = (status, message) => Object.assign(new Error(message), { status });

// El detalle de los 500 queda en los logs del server, nunca en la respuesta al cliente
export const responderError = (res, error) => {
    if (error.name === 'ValidationError') return res.status(400).json({ message: error.message });
    if (error.name === 'CastError') return res.status(400).json({ message: 'Id inválido' });
    const status = error.status || 500;
    if (status >= 500) console.error('ERROR 500:', error);
    res.status(status).json({ message: status >= 500 ? 'Error del servidor' : error.message });
};