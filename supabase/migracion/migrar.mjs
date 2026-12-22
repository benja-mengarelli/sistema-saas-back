// ---------------------------------------------------------------------------
// Migración Mongo → Supabase (Postgres) de UNA empresa.
//
// Uso (desde backend/):
//   node supabase/migracion/migrar.mjs --empresa club_telefono            ← ensayo (no guarda nada)
//   node supabase/migracion/migrar.mjs --empresa club_telefono --aplicar  ← guarda
//
// Opciones:
//   --empresa <id>     empresaId en Mongo (el id de Firestore, ej. club_telefono)
//   --slug <slug>      slug de la empresa en Supabase (por defecto, el mismo id)
//   --aplicar          confirma la transacción (sin esto, se deshace al final)
//   --aceptar-diferencias  aplica aunque los chequeos encuentren diferencias
//
// Variables en backend/.env:
//   MONGO_URI        la de siempre
//   SUPABASE_DB_URL  cadena de conexión de Postgres (Supabase → Connect → Session pooler)
//
// Todo pasa en UNA transacción: si algo falla a mitad de camino, no queda nada a medias.
// ---------------------------------------------------------------------------
import 'dotenv/config';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import mongoose from 'mongoose';
import pg from 'pg';
import { transformar } from './transformar.mjs';
import { escribir } from './escribir.mjs';
import { verificar, contar } from './verificar.mjs';

const args = process.argv.slice(2);
const opcion = (nombre) => { const i = args.indexOf(`--${nombre}`); return i >= 0 ? args[i + 1] : undefined; };
const bandera = (nombre) => args.includes(`--${nombre}`);

// También acepta el id suelto (npm run migrar club_telefono): en PowerShell el "--"
// de "npm run migrar -- --empresa x" se pierde y npm se queda con --empresa.
const suelto = args.find((a, i) => !a.startsWith('--') && !(i > 0 && ['--empresa', '--slug'].includes(args[i - 1])));
const empresaMongo = opcion('empresa') || suelto;
const slug = opcion('slug') || empresaMongo;
const aplicar = bandera('aplicar');
const aceptarDiferencias = bandera('aceptar-diferencias');

function salir(mensaje) {
    console.error(`\n✖ ${mensaje}\n`);
    process.exit(1);
}

if (!empresaMongo) salir('Falta --empresa <empresaId de Mongo>. Ej: --empresa club_telefono');
if (!process.env.MONGO_URI) salir('Falta MONGO_URI en backend/.env');
if (!process.env.SUPABASE_DB_URL) salir('Falta SUPABASE_DB_URL en backend/.env (Supabase → Connect → Session pooler)');

// Colecciones: mongoose las nombra en minúscula y plural a partir del modelo
const COLECCIONES = {
    productos: 'products', cajas: 'cajas', ventas: 'ventas',
    cuentas: 'cuentacorrientes', compras: 'compras', movimientos: 'movimientostocks',
};

async function leerMongo() {
    await mongoose.connect(process.env.MONGO_URI);
    const db = mongoose.connection.db;
    const datos = {};
    for (const [clave, coleccion] of Object.entries(COLECCIONES)) {
        // Lectura cruda (sin los modelos): así se ve el dato tal cual está guardado
        datos[clave] = await db.collection(coleccion).find({ empresaId: empresaMongo }).sort({ createdAt: 1 }).toArray();
    }
    await mongoose.disconnect();
    return datos;
}

const $ = (n) => n.toLocaleString('es-AR', { minimumFractionDigits: 2, maximumFractionDigits: 2 });

async function main() {
    console.log(`\nMigración de "${empresaMongo}" → Supabase (${aplicar ? 'APLICAR' : 'ensayo: no se guarda nada'})\n`);

    console.log('1. Leyendo Mongo…');
    const mongo = await leerMongo();
    for (const [k, v] of Object.entries(mongo)) console.log(`   ${k.padEnd(12)} ${v.length}`);
    if (mongo.productos.length === 0) salir(`No hay productos con empresaId "${empresaMongo}" en Mongo. ¿Está bien escrito?`);

    console.log('\n2. Conectando a Supabase…');
    // Supabase firma los certificados del pooler con su propia autoridad; la conexión
    // va cifrada igual, pero sin el archivo de esa autoridad no se puede validar.
    const db = new pg.Client({ connectionString: process.env.SUPABASE_DB_URL, ssl: { rejectUnauthorized: false } });
    await db.connect();

    try {
        const { rows: [empresa] } = await db.query('select id, nombre from public.empresas where slug = $1', [slug]);
        if (!empresa) salir(`No existe la empresa con slug "${slug}" en Supabase. Creala primero desde la app (o pasá --slug).`);
        console.log(`   Empresa: ${empresa.nombre} (${empresa.id})`);

        const { rows: [ocupada] } = await db.query(
            `select (select count(*) from public.productos where empresa_id = $1)
                  + (select count(*) from public.cajas where empresa_id = $1) as n`, [empresa.id]);
        if (Number(ocupada.n) > 0) salir('La empresa ya tiene productos o cajas en Supabase: la migración es solo para una empresa vacía.');

        console.log('\n3. Transformando…');
        const resultado = transformar(mongo, { empresaId: empresa.id });

        await db.query('begin');
        console.log('4. Insertando (dentro de una transacción)…');
        await escribir(db, resultado);

        console.log('5. Verificando contra los totales de Mongo…');
        const diferencias = await verificar(db, mongo, empresa.id);
        const conteo = await contar(db, empresa.id);

        // ---- Informe
        console.log('\n── Filas en Supabase ──');
        for (const [t, n] of Object.entries(conteo)) console.log(`   ${t.padEnd(18)} ${n}`);

        if (resultado.avisos.length) {
            console.log(`\n── Avisos (${resultado.avisos.length}): datos raros que se corrigieron ──`);
            for (const a of resultado.avisos.slice(0, 40)) console.log(`   [${a.tipo}] ${a.texto}`);
            if (resultado.avisos.length > 40) console.log(`   … y ${resultado.avisos.length - 40} más (ver el informe)`);
        }

        if (diferencias.length) {
            console.log(`\n── Diferencias (${diferencias.length}) ──`);
            for (const d of diferencias.slice(0, 40)) {
                console.log(d.mongo == null
                    ? `   [${d.tipo}] ${d.quien}: ${d.campo}`
                    : `   [${d.tipo}] ${d.quien} · ${d.campo}: Mongo ${$(d.mongo)} / Postgres ${$(d.postgres)}`);
            }
            if (diferencias.length > 40) console.log(`   … y ${diferencias.length - 40} más (ver el informe)`);
        } else {
            console.log('\n✔ Todos los totales coinciden con Mongo (cajas, cuentas corrientes y stock).');
        }

        // Informe completo en un archivo (queda fuera de git: tiene datos del negocio)
        const carpeta = join(dirname(fileURLToPath(import.meta.url)), 'informes');
        mkdirSync(carpeta, { recursive: true });
        const archivo = join(carpeta, `${empresaMongo}-${new Date().toISOString().replace(/[:.]/g, '-')}.json`);
        writeFileSync(archivo, JSON.stringify({ empresa, aplicar, conteo, avisos: resultado.avisos, diferencias }, null, 2));
        console.log(`\nInforme completo: ${archivo}`);

        if (!aplicar) {
            await db.query('rollback');
            console.log('\nEnsayo terminado: se deshizo todo. Para guardar, repetí con --aplicar.\n');
        } else if (diferencias.length && !aceptarDiferencias) {
            await db.query('rollback');
            salir('Hay diferencias: no se guardó nada. Revisalas; si son esperables, repetí con --aplicar --aceptar-diferencias.');
        } else {
            await db.query('commit');
            console.log('\n✔ Migración guardada.\n');
        }
    } catch (e) {
        await db.query('rollback').catch(() => {});
        throw e;
    } finally {
        await db.end();
    }
}

main().catch((e) => {
    console.error('\n✖ La migración falló y no se guardó nada:\n ', e.message, '\n');
    process.exit(1);
});
