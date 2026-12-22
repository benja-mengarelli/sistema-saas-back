-- =====================================================================
-- 02 · Catálogo: árbol de categorías, productos y composición
-- =====================================================================
-- Dos ejes separados:
--   • tipo      → cómo se COMPORTA el producto (lista fija, ver abajo).
--   • categoría → dónde se UBICA para navegar (árbol editable por empresa,
--                 2 niveles: Bebidas → Alcohol; el producto cuelga de cualquiera).
-- =====================================================================


-- ---------------------------------------------------------------------
-- Dominios: tipos de dato propios, con su regla incluida
-- ---------------------------------------------------------------------
-- numeric(12,2) es un número EXACTO con 2 decimales (nada de 0.1 + 0.2 = 0.30000004).
-- Al definirlo una vez como "dinero", todas las columnas de plata comparten la regla.
create domain public.dinero as numeric(12, 2);

-- Cantidades con 3 decimales: alcanzan para 0,150 kg de lechuga.
create domain public.cantidad as numeric(12, 3);

create domain public.medio_pago as text
    check (value in ('EFECTIVO', 'TRANSFERENCIA', 'TARJETA'));


-- ---------------------------------------------------------------------
-- Categorías (árbol)
-- ---------------------------------------------------------------------
-- padre_id apunta a otra fila de la MISMA tabla: así se arma un árbol.
-- padre_id null = categoría de primer nivel (Bebidas, Comidas...).
create table public.categorias (
    id          uuid primary key default gen_random_uuid(),
    empresa_id  uuid not null references public.empresas (id) on delete cascade,
    -- on delete restrict: no se puede borrar una categoría que tiene hijas
    padre_id    uuid references public.categorias (id) on delete restrict,
    nombre      text not null check (length(trim(nombre)) > 0),
    orden       integer not null default 0,
    creada_en   timestamptz not null default now(),
    check (padre_id is distinct from id)
);

-- No se repite el nombre entre hermanas (sin importar mayúsculas).
-- "nulls not distinct": dos categorías de primer nivel (padre null) también cuentan como hermanas.
create unique index categorias_nombre_unico
    on public.categorias (empresa_id, padre_id, lower(nombre)) nulls not distinct;

create index categorias_por_padre on public.categorias (padre_id);

-- Reglas que un "check" no puede expresar porque miran OTRAS filas:
-- la madre tiene que ser de la misma empresa, y el árbol tiene como máximo 2 niveles.
create or replace function privado.validar_categoria()
returns trigger
language plpgsql
as $$
declare
    madre public.categorias;
begin
    if new.padre_id is null then
        return new;
    end if;

    select * into madre from public.categorias where id = new.padre_id;

    if madre.empresa_id <> new.empresa_id then
        raise exception 'La categoría madre es de otra empresa';
    end if;
    if madre.padre_id is not null then
        raise exception 'Solo hay 2 niveles: "%" ya es una subcategoría', madre.nombre;
    end if;
    if exists (select 1 from public.categorias where padre_id = new.id) then
        raise exception 'Una categoría con subcategorías no puede pasar a ser subcategoría';
    end if;
    return new;
end;
$$;

create trigger categorias_validar
    before insert or update of padre_id, empresa_id on public.categorias
    for each row execute function privado.validar_categoria();


-- ---------------------------------------------------------------------
-- Productos
-- ---------------------------------------------------------------------
--   REVENTA    se compra y se vende tal cual; stock propio (Coca, Stella)
--   ELABORADO  se arma con insumos; descuenta sus componentes (Hamburguesa)
--   INSUMO     no se vende; stock propio (pan, lechuga, medallón)
--   COMBO      agrupa productos vendibles; descuenta sus componentes
--   ALQUILER   sin stock (cancha)
--   SERVICIO   sin stock (servicio de mesa)
create table public.productos (
    id              uuid primary key default gen_random_uuid(),
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    nombre          text not null check (length(trim(nombre)) > 0),
    tipo            text not null check (tipo in ('REVENTA', 'ELABORADO', 'INSUMO', 'COMBO', 'ALQUILER', 'SERVICIO')),
    -- on delete set null: si se borra la categoría, el producto queda "sin categoría"
    categoria_id    uuid references public.categorias (id) on delete set null,
    unidad          text not null default 'UNIDAD' check (unidad in ('UNIDAD', 'KG', 'LITRO')),
    precio_venta    public.dinero not null default 0 check (precio_venta >= 0),
    precio_compra   public.dinero not null default 0 check (precio_compra >= 0),
    controla_stock  boolean not null default false,
    -- El stock nunca puede quedar negativo: si una venta lo dejaría en -1, la base la rechaza.
    stock           public.cantidad not null default 0 check (stock >= 0),
    -- null = sin aviso de stock bajo (reemplaza al par avisarStockMinimo + stockMinimo)
    stock_minimo    public.cantidad check (stock_minimo >= 0),
    activo          boolean not null default true,
    eliminado_en    timestamptz,
    -- _id del documento en Mongo, para rastrear cualquier dato migrado hasta su origen
    legacy_id       text,
    creado_en       timestamptz not null default now(),
    actualizado_en  timestamptz not null default now(),

    -- Los que no tienen stock propio no pueden tenerlo activado
    constraint sin_stock_propio check (
        not (tipo in ('ELABORADO', 'COMBO', 'ALQUILER', 'SERVICIO') and controla_stock)
    ),
    -- Sin control de stock, el stock y el mínimo no significan nada: quedan en 0 / null
    constraint stock_solo_con_control check (
        controla_stock or (stock = 0 and stock_minimo is null)
    ),
    constraint eliminado_coherente check (activo = (eliminado_en is null))
);

-- Índice PARCIAL: solo indexa los activos, que son los que se listan siempre.
create index productos_activos on public.productos (empresa_id, nombre) where activo;
create index productos_por_categoria on public.productos (categoria_id);
create unique index productos_legacy on public.productos (empresa_id, legacy_id) where legacy_id is not null;

create trigger productos_actualizado
    before update on public.productos
    for each row execute function privado.tocar_actualizado();

-- La categoría tiene que ser de la misma empresa que el producto
create or replace function privado.validar_producto()
returns trigger
language plpgsql
as $$
begin
    if new.categoria_id is not null and not exists (
        select 1 from public.categorias c
        where c.id = new.categoria_id and c.empresa_id = new.empresa_id
    ) then
        raise exception 'La categoría es de otra empresa';
    end if;
    return new;
end;
$$;

create trigger productos_validar
    before insert or update of categoria_id, empresa_id on public.productos
    for each row execute function privado.validar_producto();


-- ---------------------------------------------------------------------
-- Componentes: de qué está hecho un COMBO o un ELABORADO
-- ---------------------------------------------------------------------
-- Tabla "intermedia": cada fila dice "producto X lleva N de componente Y".
-- En Mongo era un array dentro del combo; acá es una tabla aparte, y por eso
-- la base puede garantizar que el componente existe (clave foránea).
create table public.componentes (
    empresa_id      uuid not null references public.empresas (id) on delete cascade,
    producto_id     uuid not null references public.productos (id) on delete cascade,
    -- restrict: no se puede borrar un producto que es componente de otro
    componente_id   uuid not null references public.productos (id) on delete restrict,
    cantidad        public.cantidad not null check (cantidad > 0),
    primary key (producto_id, componente_id),
    check (producto_id <> componente_id)
);

create index componentes_por_componente on public.componentes (componente_id);

-- Qué puede llevar cada cosa:
--   COMBO      → cualquier vendible menos otro combo
--   ELABORADO  → insumos o productos de reventa (ej. el pan de la hamburguesa)
create or replace function privado.validar_componente()
returns trigger
language plpgsql
as $$
declare
    padre public.productos;
    hijo  public.productos;
begin
    select * into padre from public.productos where id = new.producto_id;
    select * into hijo  from public.productos where id = new.componente_id;

    if padre.empresa_id <> new.empresa_id or hijo.empresa_id <> new.empresa_id then
        raise exception 'Los componentes tienen que ser de la misma empresa';
    end if;
    if padre.tipo not in ('COMBO', 'ELABORADO') then
        raise exception '"%" no es un combo ni un elaborado: no lleva componentes', padre.nombre;
    end if;
    if padre.tipo = 'COMBO' and hijo.tipo in ('COMBO', 'INSUMO') then
        raise exception 'Un combo no puede llevar "%" (%)', hijo.nombre, hijo.tipo;
    end if;
    if padre.tipo = 'ELABORADO' and hijo.tipo not in ('INSUMO', 'REVENTA') then
        raise exception 'Un elaborado solo lleva insumos o productos de reventa, no "%" (%)', hijo.nombre, hijo.tipo;
    end if;
    return new;
end;
$$;

create trigger componentes_validar
    before insert or update on public.componentes
    for each row execute function privado.validar_componente();
