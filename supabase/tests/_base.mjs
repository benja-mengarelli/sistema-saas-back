// Base común de las pruebas: un Postgres real en memoria (PGlite) con lo mínimo
// de Supabase que usan las migraciones, y helpers para consultar.
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';

const DIR = fileURLToPath(new URL('../migrations', import.meta.url));

export async function crearBase() {
    const db = new PGlite({ extensions: { pgcrypto } });

    // Lo que en Supabase ya existe: el esquema auth, auth.uid() y los roles del front
    await db.exec(`
        create schema auth;
        create table auth.users (id uuid primary key, email text);
        create function auth.uid() returns uuid language sql stable
            as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
        create role anon nologin;
        create role authenticated nologin;
        grant usage on schema public, auth to anon, authenticated;
        grant execute on function auth.uid() to anon, authenticated;
    `);

    for (const f of readdirSync(DIR).filter((f) => f.endsWith('.sql')).sort()) {
        try {
            await db.exec(readFileSync(`${DIR}/${f}`, 'utf8'));
        } catch (e) {
            throw new Error(`Falla la migración ${f}: ${e.message}`);
        }
    }

    const q = async (sql, params) => (await db.query(sql, params)).rows;
    const uno = async (sql, params) => (await q(sql, params))[0];

    // Corre una consulta como lo haría el front: rol "authenticated" y la cuenta uid
    const como = async (uid, sql, params) => {
        await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${uid}', false);`);
        try {
            return await q(sql, params);
        } finally {
            await db.exec(`reset role; select set_config('request.jwt.claim.sub', '', false);`);
        }
    };

    // Llama a una función pública como el front: rpc(uid, 'registrar_venta', [args...])
    // Los objetos/arrays se mandan como jsonb.
    const rpc = async (uid, fn, args = []) => {
        const marcas = args.map((v, i) => (v !== null && typeof v === 'object' ? `$${i + 1}::jsonb` : `$${i + 1}`));
        const valores = args.map((v) => (v !== null && typeof v === 'object' ? JSON.stringify(v) : v));
        const filas = await como(uid, `select public.${fn}(${marcas.join(', ')}) as r`, valores);
        return filas[0].r;
    };

    // Espera que falle con un código (ej. 'PT409') y, opcional, un texto en el mensaje
    const falla = async (promesa, codigo, patron) => {
        await assert.rejects(promesa, (e) => {
            if (codigo) assert.equal(e.code, codigo, `código ${e.code} (esperaba ${codigo}): ${e.message}`);
            if (patron) assert.match(e.message, patron, `mensaje inesperado: ${e.message}`);
            return true;
        });
    };

    return { db, q, uno, como, rpc, falla };
}

export const ok = (texto) => console.log('  ✓', texto);
