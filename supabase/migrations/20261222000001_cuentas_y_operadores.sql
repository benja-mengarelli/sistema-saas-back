-- =====================================================================
-- 01 · Empresas, cuentas y operadores
-- =====================================================================
-- Una "migración" es un archivo SQL que se corre UNA vez, en orden.
-- Supabase guarda cuáles ya corrió; para cambiar algo después se agrega
-- un archivo nuevo, nunca se edita uno que ya se aplicó en producción.
--
-- Conceptos que aparecen acá:
--   create table      → define una tabla: columnas con tipo fijo.
--   primary key       → la columna (o columnas) que identifica cada fila.
--   references        → clave foránea: el valor TIENE que existir en otra tabla.
--   check (...)       → regla que cada fila debe cumplir o la base la rechaza.
--   default ...       → valor que se pone solo si no se manda ninguno.
--   not null          → la columna es obligatoria.
-- =====================================================================

-- pgcrypto trae funciones de hash (hmac) y bytes aleatorios.
-- En Supabase ya viene instalada en el esquema "extensions".
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- Un "esquema" es una carpeta de tablas. Supabase publica en la API solo
-- el esquema "public"; lo que va en "privado" no se puede leer desde el front.
create schema if not exists privado;


-- ---------------------------------------------------------------------
-- Secreto del servidor para los PIN de operador
-- ---------------------------------------------------------------------
-- Los PIN no se guardan tal cual: se guarda HMAC(pin, secreto).
-- Sin el secreto, el hash no sirve para adivinar el PIN, y como el mismo PIN
-- da siempre el mismo HMAC, la base puede impedir que dos operadores de la
-- misma empresa tengan el mismo PIN (con bcrypt eso sería imposible).
create table privado.config (
    clave text primary key,
    valor text not null
);

insert into privado.config (clave, valor)
values ('secreto_pin', encode(extensions.gen_random_bytes(32), 'hex'))
on conflict (clave) do nothing;

-- "security definer" = la función corre con los permisos de quien la creó,
-- no de quien la llama. Así puede leer privado.config aunque el usuario no pueda.
-- "set search_path = ''" obliga a escribir esquema.tabla completo: evita que
-- alguien cree una tabla con el mismo nombre en otro esquema y la "cuele".
create or replace function privado.hmac_pin(p_pin text)
returns text
language sql
stable
security definer
set search_path = ''
as $$
    select encode(
        extensions.hmac(p_pin, (select valor from privado.config where clave = 'secreto_pin'), 'sha256'),
        'hex'
    );
$$;

-- Función genérica para mantener "actualizado_en" al día (se usa con triggers).
-- Un trigger es código que la base corre sola antes/después de un insert/update.
create or replace function privado.tocar_actualizado()
returns trigger
language plpgsql
as $$
begin
    new.actualizado_en := now();
    return new;
end;
$$;


-- ---------------------------------------------------------------------
-- Empresas
-- ---------------------------------------------------------------------
-- uuid: identificador aleatorio de 128 bits (reemplaza al ObjectId de Mongo).
-- gen_random_uuid() lo genera la base al insertar.
create table public.empresas (
    id          uuid primary key default gen_random_uuid(),
    nombre      text not null check (length(trim(nombre)) > 0),
    -- slug: nombre corto legible, como "club_telefono" (el id que usabas en Firestore)
    slug        text not null unique check (slug ~ '^[a-z0-9_-]+$'),
    creada_en   timestamptz not null default now()
);


-- ---------------------------------------------------------------------
-- Miembros: qué cuenta (login) pertenece a qué empresa
-- ---------------------------------------------------------------------
-- auth.users es la tabla de usuarios de Supabase Auth (la maneja Supabase).
-- Esta es la ÚNICA relación cuenta↔empresa: no hay copia invertida como
-- users/{uid}/empresas en Firestore. "Mis empresas" = filtrar por user_id.
create table public.miembros (
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    user_id     uuid not null references auth.users (id) on delete cascade,
    -- admin: cuenta principal del local. Se deja como lista para sumar roles de cuenta a futuro.
    rol         text not null default 'admin' check (rol in ('admin')),
    activo      boolean not null default true,
    creado_en   timestamptz not null default now(),
    -- clave primaria compuesta: una cuenta aparece una sola vez por empresa
    primary key (empresa_id, user_id)
);

-- Postgres NO crea índices solos para las claves foráneas. Este índice hace
-- rápida la consulta "¿de qué empresas soy miembro?", que corre en cada pedido.
create index miembros_por_usuario on public.miembros (user_id);


-- ---------------------------------------------------------------------
-- Operadores: quién está usando la caja (nombre + PIN numérico + rol)
-- ---------------------------------------------------------------------
-- Están atados a la empresa de la cuenta principal. No tienen login propio:
-- el dispositivo ya tiene la sesión de la cuenta, y el operador se identifica con el PIN.
create table public.operadores (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    nombre          text not null check (length(trim(nombre)) > 0),
    rol             text not null check (rol in ('encargado', 'cajero', 'mozo')),
    pin_hmac        text not null,
    activo          boolean not null default true,
    creado_en       timestamptz not null default now(),
    actualizado_en  timestamptz not null default now()
);

-- Índice ÚNICO PARCIAL: el PIN no se puede repetir entre operadores ACTIVOS de la
-- misma empresa. Un operador dado de baja libera su PIN.
create unique index operadores_pin_unico
    on public.operadores (empresa_id, pin_hmac)
    where activo;

create index operadores_por_empresa on public.operadores (empresa_id);

create trigger operadores_actualizado
    before update on public.operadores
    for each row execute function privado.tocar_actualizado();
