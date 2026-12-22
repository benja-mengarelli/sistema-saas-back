-- =====================================================================
-- 10 · PIN del encargado en cada acción de encargado
-- =====================================================================
-- Problema: si un encargado abre su turno y se va sin cerrarlo, el próximo
-- que use el dispositivo opera con sus permisos.
--
-- Solución, en dos partes:
--   1. Las acciones que solo puede hacer un encargado (anular, editar productos,
--      ajustar stock, compras, operadores) piden SIEMPRE el PIN de un encargado,
--      aunque el turno sea de un encargado. confirmar_encargado() lo valida y deja
--      el turno "confirmado" por 90 segundos (alcanza para una acción que hace
--      varias llamadas seguidas, como guardar una categoría y después el producto).
--   2. El turno vence a los 30 minutos sin uso (antes, 120). El front además lo
--      bloquea por inactividad mucho antes; esto es el respaldo del servidor.
--
-- Si falta la confirmación, la base responde 428 ("falta el PIN del encargado"):
-- el front abre el teclado, confirma y repite la acción.
-- =====================================================================

alter table public.empresas alter column turno_minutos set default 30;
update public.empresas set turno_minutos = 30 where turno_minutos = 120;

alter table privado.turnos
    add column confirmado_por   uuid references public.operadores (id) on delete set null,
    add column confirmado_hasta timestamptz;

-- Acción de encargado = ningún otro rol la tiene en privado.permisos
create or replace function privado.es_de_encargado(p_accion text)
returns boolean
language sql
stable
set search_path = ''
as $$
    select not exists (select 1 from privado.permisos where accion = p_accion);
$$;

-- Igual que antes, con una regla más: las acciones de encargado (o las que el rol
-- del turno no tiene) necesitan un PIN de encargado: el que viene en p_pin_autoriza,
-- o una confirmación reciente hecha con confirmar_encargado().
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

    select tu.empresa_id, tu.operador_id, tu.expira_en, tu.confirmado_por, tu.confirmado_hasta, o.nombre, o.rol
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

    update privado.turnos
       set expira_en = now() + make_interval(mins => (select turno_minutos from public.empresas where id = t.empresa_id))
     where token_hash = privado.hash_token(p_sesion);

    if privado.es_de_encargado(p_accion) or not privado.puede(t.rol, p_accion) then
        if p_pin_autoriza is not null and p_pin_autoriza <> '' then
            select o.id into autoriza
              from public.operadores o
             where o.empresa_id = t.empresa_id and o.activo
               and o.pin_hmac = privado.hmac_pin(p_pin_autoriza)
               and privado.puede(o.rol, p_accion);
            if autoriza is null then
                perform privado.fallar(403, 'El PIN de autorización no es válido');
            end if;
        elsif t.confirmado_hasta > now()
              and exists (select 1 from public.operadores o
                           where o.id = t.confirmado_por and o.activo and privado.puede(o.rol, p_accion)) then
            autoriza := t.confirmado_por;
        else
            perform privado.fallar(428, 'Hace falta el PIN de un encargado');
        end if;
    end if;

    -- Toda autorización queda registrada (quién hizo, quién autorizó, qué acción).
    -- Si la acción después falla, la transacción se deshace y este registro también.
    if autoriza is not null then
        insert into public.auditoria (empresa_id, accion, operador_id, autorizado_por, detalle)
        values (t.empresa_id, 'autorizacion', t.operador_id, autoriza, jsonb_build_object('accion', p_accion));
    end if;

    return (t.empresa_id, t.operador_id, t.nombre, t.rol, autoriza)::privado.actor;
end;
$$;

-- confirmar_encargado: el PIN de un encargado habilita las acciones de encargado
-- en este turno durante 90 segundos. Devuelve el nombre del encargado, o null si
-- el PIN no es de un encargado activo (sin lanzar error, para que el intento
-- fallido quede registrado y cuente para el freno de 5 por minuto).
create or replace function public.confirmar_encargado(p_sesion text, p_pin text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    t       record;
    enc     public.operadores;
begin
    select tu.token_hash, tu.empresa_id, tu.expira_en
      into t
      from privado.turnos tu
      join public.operadores o on o.id = tu.operador_id
     where tu.token_hash = privado.hash_token(coalesce(p_sesion, ''))
       and tu.user_id = auth.uid()
       and o.activo;
    if not found or t.expira_en < now() then
        perform privado.fallar(401, 'Tu turno venció: ingresá el PIN de nuevo');
    end if;

    if (select count(*) from privado.intentos_pin
         where user_id = auth.uid() and empresa_id = t.empresa_id
           and creado_en > now() - interval '1 minute') >= 5 then
        perform privado.fallar(429, 'Demasiados intentos: esperá un minuto');
    end if;

    select * into enc from public.operadores
     where empresa_id = t.empresa_id and activo and rol = 'encargado'
       and pin_hmac = privado.hmac_pin(coalesce(p_pin, ''));
    if not found then
        insert into privado.intentos_pin (user_id, empresa_id) values (auth.uid(), t.empresa_id);
        return null;
    end if;

    update privado.turnos
       set confirmado_por = enc.id, confirmado_hasta = now() + interval '90 seconds'
     where token_hash = t.token_hash;

    return jsonb_build_object('encargado', enc.nombre, 'segundos', 90);
end;
$$;

revoke execute on function public.confirmar_encargado(text, text) from public, anon;
grant execute on function public.confirmar_encargado(text, text) to authenticated;
