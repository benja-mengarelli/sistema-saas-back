-- =====================================================================
-- 11 · Multiempresa: cuentas de dueño y de local, límite de empresas
-- =====================================================================
-- Dos tipos de cuenta (login):
--   dueno: ve todas sus empresas y puede crear nuevas hasta su límite.
--   local: la cuenta que queda abierta en el mostrador. Ve UNA empresa y no crea nada.
-- Quién escribe sigue dependiendo del operador (PIN), que es de una sola empresa:
-- el PIN de la empresa 2 no sirve en la empresa 1.
--
-- Los dueños y los límites se manejan a mano desde el SQL Editor de Supabase
-- con las funciones de abajo (privado.fijar_limite, privado.agregar_miembro…).


-- ---------------------------------------------------------------------
-- Rol de la cuenta en la empresa
-- ---------------------------------------------------------------------
alter table public.miembros drop constraint if exists miembros_rol_check;
update public.miembros set rol = 'dueno' where rol = 'admin';
alter table public.miembros alter column rol set default 'local';
alter table public.miembros add constraint miembros_rol_check check (rol in ('dueno', 'local'));


-- ---------------------------------------------------------------------
-- Límite de empresas por dueño (lo fija el superadmin)
-- ---------------------------------------------------------------------
-- Sin fila = la cuenta no puede crear empresas.
create table privado.limites (
    user_id         uuid primary key references auth.users (id) on delete cascade,
    max_empresas    integer not null default 1 check (max_empresas >= 0),
    actualizado_en  timestamptz not null default now()
);

-- Los dueños que ya existen quedan con un límite igual a las empresas que tienen
insert into privado.limites (user_id, max_empresas)
select user_id, count(*) from public.miembros where rol = 'dueno' group by user_id
on conflict (user_id) do nothing;


-- ---------------------------------------------------------------------
-- mi_cuenta: qué puede hacer la cuenta con sesión (para mostrar o no "Nueva empresa")
-- ---------------------------------------------------------------------
create or replace function public.mi_cuenta()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
    select jsonb_build_object(
        'max_empresas', coalesce((select l.max_empresas from privado.limites l where l.user_id = auth.uid()), 0),
        'empresas_propias', (select count(*) from public.miembros m where m.user_id = auth.uid() and m.rol = 'dueno')
    );
$$;


-- ---------------------------------------------------------------------
-- crear_empresa: solo un dueño con lugar en su límite
-- ---------------------------------------------------------------------
create or replace function public.crear_empresa(p_nombre text, p_slug text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    nueva   uuid;
    limite  integer;
    usadas  integer;
begin
    if auth.uid() is null then
        perform privado.fallar(401, 'Iniciá sesión');
    end if;
    -- "for update": dos altas al mismo tiempo no pueden pasarse del límite
    select max_empresas into limite from privado.limites where user_id = auth.uid() for update;
    select count(*) into usadas from public.miembros where user_id = auth.uid() and rol = 'dueno';
    if coalesce(limite, 0) <= usadas then
        perform privado.fallar(403, case when coalesce(limite, 0) = 0
            then 'Esta cuenta no puede crear empresas'
            else format('Llegaste al límite de tu plan (%s empresas)', limite) end);
    end if;

    insert into public.empresas (nombre, slug) values (trim(p_nombre), lower(trim(p_slug)))
    returning id into nueva;
    insert into public.miembros (empresa_id, user_id, rol) values (nueva, auth.uid(), 'dueno');
    return nueva;
exception
    when unique_violation then
        perform privado.fallar(409, 'Ya existe una empresa con ese identificador');
    when check_violation then
        perform privado.fallar(400, 'Nombre o identificador inválido (usá minúsculas, números, - o _)');
end;
$$;


-- ---------------------------------------------------------------------
-- Herramientas del superadmin (SQL Editor de Supabase; no se exponen a la API)
-- ---------------------------------------------------------------------
--   select privado.fijar_limite('dueno@mail.com', 3);
--   select privado.agregar_miembro('caja-club@mail.com', 'club_telefono', 'local');
--   select privado.agregar_miembro('dueno@mail.com', 'club_telefono', 'dueno');
--   select privado.quitar_miembro('yo@mail.com', 'club_telefono');
create or replace function privado.usuario_por_mail(p_email text)
returns uuid
language plpgsql
stable
set search_path = ''
as $$
declare
    uid uuid;
begin
    select id into uid from auth.users where lower(email) = lower(trim(p_email));
    if uid is null then
        raise exception 'No hay una cuenta con el mail %: creala primero en Authentication → Users', p_email;
    end if;
    return uid;
end;
$$;

create or replace function privado.empresa_por_slug(p_slug text)
returns uuid
language plpgsql
stable
set search_path = ''
as $$
declare
    eid uuid;
begin
    select id into eid from public.empresas where slug = lower(trim(p_slug));
    if eid is null then
        raise exception 'No hay una empresa con el identificador %', p_slug;
    end if;
    return eid;
end;
$$;

create or replace function privado.fijar_limite(p_email text, p_max integer)
returns text
language plpgsql
set search_path = ''
as $$
begin
    insert into privado.limites (user_id, max_empresas)
    values (privado.usuario_por_mail(p_email), p_max)
    on conflict (user_id) do update set max_empresas = excluded.max_empresas, actualizado_en = now();
    return format('%s puede tener hasta %s empresas', p_email, p_max);
end;
$$;

create or replace function privado.agregar_miembro(p_email text, p_slug text, p_rol text default 'local')
returns text
language plpgsql
set search_path = ''
as $$
begin
    insert into public.miembros (empresa_id, user_id, rol, activo)
    values (privado.empresa_por_slug(p_slug), privado.usuario_por_mail(p_email), p_rol, true)
    on conflict (empresa_id, user_id) do update set rol = excluded.rol, activo = true;
    return format('%s es %s de %s', p_email, p_rol, p_slug);
end;
$$;

create or replace function privado.quitar_miembro(p_email text, p_slug text)
returns text
language plpgsql
set search_path = ''
as $$
begin
    delete from public.miembros
     where empresa_id = privado.empresa_por_slug(p_slug) and user_id = privado.usuario_por_mail(p_email);
    return format('%s ya no tiene acceso a %s', p_email, p_slug);
end;
$$;


-- ---------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------
revoke execute on all functions in schema privado from public, anon, authenticated;
revoke execute on function public.mi_cuenta() from public, anon;
grant execute on function public.mi_cuenta() to authenticated;
revoke execute on function public.crear_empresa(text, text) from public, anon;
grant execute on function public.crear_empresa(text, text) to authenticated;
