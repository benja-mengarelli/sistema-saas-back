-- =====================================================================
-- 05 · Turnos de operador, permisos y auditoría
-- =====================================================================
-- Cómo se identifica QUIÉN hace cada cosa:
--
--   1. El dispositivo del local tiene iniciada la sesión de la cuenta
--      principal (Supabase Auth). Eso solo dice "este dispositivo es del local".
--   2. El operador pone su PIN → iniciar_turno() devuelve un token de turno.
--   3. Cada acción (vender, cerrar caja...) manda ese token. La función lo
--      convierte en "operador X, rol Y" y revisa si el rol tiene permiso.
--   4. Si no lo tiene, puede mandar el PIN de un encargado que autorice.
--
-- El token se guarda hasheado (como una contraseña) y vence solo después
-- de un rato sin uso; cada acción lo renueva.
--
-- Errores: "raise exception using errcode = 'PT409'" hace que la API de
-- Supabase (PostgREST) responda con HTTP 409. PT400, PT401, PT403, PT404
-- funcionan igual. El front lee el mensaje tal cual.
-- =====================================================================


-- Minutos sin uso hasta que el turno pide el PIN de nuevo (configurable por empresa)
alter table public.empresas
    add column turno_minutos integer not null default 120 check (turno_minutos between 5 and 1440);


-- ---------------------------------------------------------------------
-- Helper de errores
-- ---------------------------------------------------------------------
create or replace function privado.fallar(p_status integer, p_mensaje text)
returns void
language plpgsql
as $$
begin
    raise exception using errcode = 'PT' || p_status, message = p_mensaje;
end;
$$;


-- ---------------------------------------------------------------------
-- Permisos: qué acciones puede hacer cada rol
-- ---------------------------------------------------------------------
-- El encargado puede todo (regla en privado.puede). Acá se listan las de los demás.
-- Sumar un permiso = insertar una fila; no hay que tocar ninguna función.
create table privado.permisos (
    rol     text not null,
    accion  text not null,
    primary key (rol, accion)
);

insert into privado.permisos (rol, accion) values
    ('cajero', 'caja.abrir'),
    ('cajero', 'caja.cerrar'),
    ('cajero', 'caja.movimiento'),
    ('cajero', 'venta.crear'),
    ('cajero', 'cc.cargar'),
    ('cajero', 'cc.pagar'),
    ('cajero', 'cc.finalizar'),
    ('cajero', 'cc.devolver'),
    ('mozo',   'venta.crear'),
    ('mozo',   'cc.cargar');
-- Solo encargado: venta.anular, cc.anular_cobro, productos.editar, categorias.editar,
-- stock.ajustar, compras.crear, operadores.gestionar

create or replace function privado.puede(p_rol text, p_accion text)
returns boolean
language sql
stable
set search_path = ''
as $$
    select p_rol = 'encargado'
        or exists (select 1 from privado.permisos where rol = p_rol and accion = p_accion);
$$;


-- ---------------------------------------------------------------------
-- Turnos abiertos e intentos de PIN
-- ---------------------------------------------------------------------
create table privado.turnos (
    token_hash  text primary key,
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    operador_id uuid not null references public.operadores (id) on delete cascade,
    user_id     uuid not null,   -- cuenta (dispositivo) donde se abrió: el token no sirve en otra
    creado_en   timestamptz not null default now(),
    expira_en   timestamptz not null
);

-- Intentos fallidos, para frenar a quien prueba PINs al azar
create table privado.intentos_pin (
    user_id     uuid not null,
    empresa_id  uuid not null,
    creado_en   timestamptz not null default now()
);
create index intentos_pin_recientes on privado.intentos_pin (user_id, empresa_id, creado_en);

create or replace function privado.hash_token(p_token text)
returns text
language sql
immutable
set search_path = ''
as $$
    select encode(extensions.digest(p_token, 'sha256'), 'hex');
$$;


-- ---------------------------------------------------------------------
-- Auditoría: quién hizo qué (y quién lo autorizó)
-- ---------------------------------------------------------------------
create table public.auditoria (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    accion          text not null,
    operador_id     uuid references public.operadores (id),
    autorizado_por  uuid references public.operadores (id),
    referencia_id   uuid,
    detalle         jsonb,
    creado_en       timestamptz not null default now()
);
create index auditoria_por_fecha on public.auditoria (empresa_id, creado_en desc);

alter table public.auditoria enable row level security;
create policy "miembros leen" on public.auditoria
    for select to authenticated using (public.es_miembro(empresa_id));
grant select on public.auditoria to authenticated;


-- ---------------------------------------------------------------------
-- El "actor": quién está haciendo la acción y si puede
-- ---------------------------------------------------------------------
-- Un tipo compuesto es como una fila con nombre: varias columnas juntas.
create type privado.actor as (
    empresa_id      uuid,
    operador_id     uuid,
    nombre          text,
    rol             text,
    autorizado_por  uuid
);

-- Todas las funciones que escriben empiezan llamando a esta.
create or replace function privado.actor(p_sesion text, p_accion text, p_pin_autoriza text default null)
returns privado.actor
language plpgsql
security definer
set search_path = ''
as $$
declare
    t           record;
    autoriza    uuid;
begin
    if p_sesion is null or p_sesion = '' then
        perform privado.fallar(401, 'Ingresá tu PIN de operador');
    end if;

    -- "for update" bloquea la fila del turno hasta que termine la transacción:
    -- dos pedidos simultáneos con el mismo token no se pisan al renovarlo.
    select tu.empresa_id, tu.operador_id, tu.expira_en, o.nombre, o.rol
      into t
      from privado.turnos tu
      join public.operadores o on o.id = tu.operador_id
     where tu.token_hash = privado.hash_token(p_sesion)
       and tu.user_id = auth.uid()
       and o.activo
       for update of tu;

    if not found or t.expira_en < now() then
        perform privado.fallar(401, 'Tu turno venció: ingresá el PIN de nuevo');
    end if;
    if not public.es_miembro(t.empresa_id) then
        perform privado.fallar(403, 'Esta cuenta ya no tiene acceso a la empresa');
    end if;

    -- Renovar: el turno vence después de X minutos SIN uso
    update privado.turnos
       set expira_en = now() + make_interval(mins => (select turno_minutos from public.empresas where id = t.empresa_id))
     where token_hash = privado.hash_token(p_sesion);

    if not privado.puede(t.rol, p_accion) then
        if p_pin_autoriza is null or p_pin_autoriza = '' then
            perform privado.fallar(403, 'Necesitás la autorización de un encargado');
        end if;
        select o.id into autoriza
          from public.operadores o
         where o.empresa_id = t.empresa_id
           and o.activo
           and o.pin_hmac = privado.hmac_pin(p_pin_autoriza)
           and privado.puede(o.rol, p_accion);
        if autoriza is null then
            perform privado.fallar(403, 'El PIN de autorización no es válido');
        end if;
    end if;

    return (t.empresa_id, t.operador_id, t.nombre, t.rol, autoriza)::privado.actor;
end;
$$;

create or replace function privado.auditar(a privado.actor, p_accion text, p_ref uuid, p_detalle jsonb default null)
returns void
language sql
security definer
set search_path = ''
as $$
    insert into public.auditoria (empresa_id, accion, operador_id, autorizado_por, referencia_id, detalle)
    values (a.empresa_id, p_accion, a.operador_id, a.autorizado_por, p_ref, p_detalle);
$$;

create or replace function privado.validar_pin(p_pin text)
returns void
language plpgsql
as $$
begin
    if p_pin is null or p_pin !~ '^[0-9]{4,6}$' then
        perform privado.fallar(400, 'El PIN tiene que ser de 4 a 6 números');
    end if;
end;
$$;


-- =====================================================================
-- Funciones públicas (las que llama el front)
-- =====================================================================

-- ---------------------------------------------------------------------
-- crear_empresa: la cuenta que la crea queda como miembro admin
-- ---------------------------------------------------------------------
create or replace function public.crear_empresa(p_nombre text, p_slug text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    nueva uuid;
begin
    if auth.uid() is null then
        perform privado.fallar(401, 'Iniciá sesión');
    end if;
    insert into public.empresas (nombre, slug) values (trim(p_nombre), lower(trim(p_slug)))
    returning id into nueva;
    insert into public.miembros (empresa_id, user_id) values (nueva, auth.uid());
    return nueva;
exception
    when unique_violation then
        perform privado.fallar(409, 'Ya existe una empresa con ese identificador');
    when check_violation then
        perform privado.fallar(400, 'Nombre o identificador inválido (usá minúsculas, números, - o _)');
end;
$$;


-- ---------------------------------------------------------------------
-- guardar_operador: alta (p_operador null) o modificación
-- ---------------------------------------------------------------------
-- Lo hace un encargado. Excepción: si la empresa todavía no tiene ningún
-- operador, la cuenta admin puede crear el primero (tiene que ser encargado).
create or replace function public.guardar_operador(
    p_empresa   uuid,
    p_sesion    text,
    p_operador  uuid,
    p_nombre    text,
    p_rol       text,
    p_pin       text default null,   -- null en una modificación = no cambia el PIN
    p_activo    boolean default true
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor;
    id_op   uuid;
begin
    if not exists (select 1 from public.operadores where empresa_id = p_empresa) then
        -- Primer operador de la empresa
        if not public.es_miembro(p_empresa) then
            perform privado.fallar(403, 'Sin acceso a la empresa');
        end if;
        if p_rol <> 'encargado' then
            perform privado.fallar(400, 'El primer operador tiene que ser encargado');
        end if;
        a := (p_empresa, null, null, null, null)::privado.actor;
    else
        a := privado.actor(p_sesion, 'operadores.gestionar');
        if a.empresa_id <> p_empresa then
            perform privado.fallar(403, 'El turno es de otra empresa');
        end if;
    end if;

    if p_operador is null then
        perform privado.validar_pin(p_pin);
        insert into public.operadores (empresa_id, nombre, rol, pin_hmac, activo)
        values (p_empresa, trim(p_nombre), p_rol, privado.hmac_pin(p_pin), p_activo)
        returning id into id_op;
    else
        if p_pin is not null then perform privado.validar_pin(p_pin); end if;
        update public.operadores
           set nombre   = trim(p_nombre),
               rol      = p_rol,
               activo   = p_activo,
               pin_hmac = coalesce(privado.hmac_pin(p_pin), pin_hmac)
         where id = p_operador and empresa_id = p_empresa
        returning id into id_op;
        if id_op is null then
            perform privado.fallar(404, 'Operador no encontrado');
        end if;
        -- Al darlo de baja, se le cierran los turnos abiertos
        if not p_activo then
            delete from privado.turnos where operador_id = id_op;
        end if;
    end if;

    perform privado.auditar(a, case when p_operador is null then 'operador.crear' else 'operador.editar' end,
                            id_op, jsonb_build_object('nombre', p_nombre, 'rol', p_rol, 'activo', p_activo));
    return id_op;
exception
    when unique_violation then
        perform privado.fallar(409, 'Ese PIN ya lo usa otro operador');
    when check_violation then
        perform privado.fallar(400, 'Datos del operador inválidos');
end;
$$;


-- ---------------------------------------------------------------------
-- iniciar_turno: PIN → token de turno
-- ---------------------------------------------------------------------
-- Ojo: un PIN incorrecto NO lanza error, devuelve null. Si lanzara error, la
-- transacción se desharía y el intento fallido no quedaría registrado.
create or replace function public.iniciar_turno(p_empresa uuid, p_pin text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    op          public.operadores;
    token       text;
    minutos     integer;
begin
    if not public.es_miembro(p_empresa) then
        perform privado.fallar(403, 'Sin acceso a la empresa');
    end if;

    -- Más de 5 fallos en el último minuto desde esta cuenta → esperar
    if (select count(*) from privado.intentos_pin
         where user_id = auth.uid() and empresa_id = p_empresa
           and creado_en > now() - interval '1 minute') >= 5 then
        perform privado.fallar(429, 'Demasiados intentos: esperá un minuto');
    end if;

    select * into op from public.operadores
     where empresa_id = p_empresa and activo and pin_hmac = privado.hmac_pin(coalesce(p_pin, ''));

    if not found then
        insert into privado.intentos_pin (user_id, empresa_id) values (auth.uid(), p_empresa);
        return null;
    end if;

    -- De paso, limpiar turnos vencidos e intentos viejos de esta empresa
    delete from privado.turnos where empresa_id = p_empresa and expira_en < now();
    delete from privado.intentos_pin where empresa_id = p_empresa and creado_en < now() - interval '1 day';

    select turno_minutos into minutos from public.empresas where id = p_empresa;
    token := encode(extensions.gen_random_bytes(24), 'hex');
    insert into privado.turnos (token_hash, empresa_id, operador_id, user_id, expira_en)
    values (privado.hash_token(token), p_empresa, op.id, auth.uid(), now() + make_interval(mins => minutos));

    return jsonb_build_object(
        'sesion', token,
        'operador', jsonb_build_object('id', op.id, 'nombre', op.nombre, 'rol', op.rol),
        'minutos', minutos
    );
end;
$$;

create or replace function public.cerrar_turno(p_sesion text)
returns void
language sql
security definer
set search_path = ''
as $$
    delete from privado.turnos where token_hash = privado.hash_token(p_sesion) and user_id = auth.uid();
$$;
