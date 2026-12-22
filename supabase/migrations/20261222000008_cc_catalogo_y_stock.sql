-- =====================================================================
-- 08 · Cuentas corrientes, catálogo, compras y conteo de stock
-- =====================================================================


-- =====================================================================
-- CUENTAS CORRIENTES
-- =====================================================================
-- Recordatorio del modelo:
--   cargo        = venta PENDIENTE que apunta a la cuenta (el stock sale en el momento)
--   pago parcial = fila en cc_pagos (NO entra a la caja todavía)
--   finalizar    = venta COMPLETADO que lleva todos los pagos a la caja; los cargos pasan a LIQUIDADO
-- =====================================================================

-- Cuenta abierta de la empresa, bloqueada para modificarla
create or replace function privado.cuenta_para_modificar(p_empresa uuid, p_cuenta uuid)
returns public.cuentas_corrientes
language plpgsql
set search_path = ''
as $$
declare
    cc public.cuentas_corrientes;
begin
    select * into cc from public.cuentas_corrientes where id = p_cuenta and empresa_id = p_empresa for update;
    if not found then
        perform privado.fallar(404, 'Cuenta corriente no encontrada');
    end if;
    return cc;
end;
$$;

create or replace function privado.cuenta_json(p_cuenta uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
    select to_jsonb(r) from public.cuentas_corrientes_resumen r where r.id = p_cuenta;
$$;


-- ---------------------------------------------------------------------
-- cargar_cc: agrega el carrito a una cuenta existente (p_cuenta) o nueva (p_cliente)
-- ---------------------------------------------------------------------
create or replace function public.cargar_cc(
    p_sesion    text,
    p_clave     text,
    p_items     jsonb,
    p_cuenta    uuid default null,
    p_cliente   text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'cc.cargar');
    existente   public.ventas;
    caja        uuid;
    cc          public.cuentas_corrientes;
    lineas      jsonb;
    subtotal    numeric;
    stock       jsonb;
    id_venta    uuid;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    select * into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if found then
        return jsonb_build_object('venta', privado.venta_json(existente.id), 'cuenta', privado.cuenta_json(existente.cuenta_corriente_id),
                                  'repetida', true, 'stock', '[]'::jsonb);
    end if;

    caja := privado.caja_abierta(a.empresa_id);

    if p_cuenta is not null then
        cc := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
        if cc.estado <> 'ABIERTA' then
            perform privado.fallar(409, 'Esa cuenta ya no está abierta');
        end if;
    elsif coalesce(trim(p_cliente), '') <> '' then
        begin
            insert into public.cuentas_corrientes (empresa_id, cliente) values (a.empresa_id, trim(p_cliente))
            returning * into cc;
        exception when unique_violation then
            perform privado.fallar(409, format('Ya hay una cuenta abierta a nombre de "%s": elegila de la lista', trim(p_cliente)));
        end;
    else
        perform privado.fallar(400, 'Elegí una cuenta o escribí el nombre del cliente');
    end if;

    lineas := privado.lineas_venta(a.empresa_id, p_items);
    select sum((l ->> 'subtotal')::numeric) into subtotal from jsonb_array_elements(lineas) l;

    select coalesce(jsonb_agg(jsonb_build_object('producto_id', m.producto_id, 'stock', m.stock_actual)), '[]'::jsonb)
      into stock from privado.mover_stock(a.empresa_id, lineas, -1) m;

    id_venta := privado.insertar_venta(a, caja, 'PENDIENTE', cc.id, cc.cliente, lineas,
                                       subtotal, subtotal, 0, null, p_clave, true);
    perform privado.auditar(a, 'cc.cargar', id_venta, jsonb_build_object('cuenta', cc.id, 'total', subtotal));

    return jsonb_build_object('venta', privado.venta_json(id_venta), 'cuenta', privado.cuenta_json(cc.id),
                              'repetida', false, 'stock', stock);
end;
$$;


-- ---------------------------------------------------------------------
-- pagar_cc: pago parcial (se guarda el monto APLICADO; el vuelto lo resuelve el front)
-- ---------------------------------------------------------------------
create or replace function public.pagar_cc(p_sesion text, p_cuenta uuid, p_clave text, p_medio text, p_monto numeric)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'cc.pagar');
    cc      public.cuentas_corrientes := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    saldo   numeric;
begin
    if exists (select 1 from public.cc_pagos where cuenta_id = cc.id and clave = p_clave) then
        return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', true);
    end if;
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Esa cuenta ya no está abierta');
    end if;
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    if p_monto is null or round(p_monto, 2) <= 0 then
        perform privado.fallar(400, 'El monto debe ser mayor a 0');
    end if;

    select r.saldo into saldo from public.cuentas_corrientes_resumen r where r.id = cc.id;
    if round(p_monto, 2) > saldo then
        perform privado.fallar(400, format('El pago supera el saldo de la cuenta (%s)', saldo));
    end if;

    insert into public.cc_pagos (empresa_id, cuenta_id, clave, medio, monto, operador_id)
    values (a.empresa_id, cc.id, p_clave, p_medio, round(p_monto, 2), a.operador_id);
    perform privado.auditar(a, 'cc.pagar', cc.id, jsonb_build_object('medio', p_medio, 'monto', round(p_monto, 2)));
    return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', false);
exception
    when check_violation then
        perform privado.fallar(400, 'Medio de pago inválido');
end;
$$;


-- ---------------------------------------------------------------------
-- finalizar_cc: cobra la cuenta en la caja abierta (puede redondear hacia abajo)
-- ---------------------------------------------------------------------
create or replace function public.finalizar_cc(p_sesion text, p_cuenta uuid, p_clave text, p_monto_a_cobrar numeric default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'cc.finalizar');
    existente   uuid;
    cc          public.cuentas_corrientes;
    caja        uuid;
    cargos      numeric;
    pagado      numeric;
    monto       numeric;
    lineas      jsonb;
    pagos       jsonb;
    id_venta    uuid;
begin
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    select id into existente from public.ventas where empresa_id = a.empresa_id and clave_idempotencia = p_clave;
    if existente is not null then
        return jsonb_build_object('venta', privado.venta_json(existente), 'repetida', true);
    end if;

    cc := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Esa cuenta ya no está abierta');
    end if;
    caja := privado.caja_abierta(a.empresa_id);

    select r.total_cargos, r.total_pagado into cargos, pagado from public.cuentas_corrientes_resumen r where r.id = cc.id;
    if cargos <= 0 then
        perform privado.fallar(400, 'La cuenta no tiene consumos para cobrar');
    end if;
    monto := round(coalesce(p_monto_a_cobrar, cargos), 2);
    if monto <= 0 or monto > cargos then
        perform privado.fallar(400, 'El monto a cobrar tiene que ser mayor a 0 y no superar el total de la cuenta');
    end if;
    if pagado < monto then
        perform privado.fallar(400, format('Faltan %s: registrá otro pago antes de finalizar', monto - pagado));
    end if;
    if pagado > monto then
        perform privado.fallar(400, format('Los pagos superan el monto a cobrar por %s: subí el monto', pagado - monto));
    end if;

    -- Las líneas de la venta final: todo lo consumido, agrupado por producto
    select jsonb_agg(jsonb_build_object(
               'producto_id', g.producto_id, 'nombre', g.nombre, 'tipo', g.tipo, 'cantidad', g.cantidad,
               'precio_unitario', round(g.subtotal / g.cantidad, 2), 'subtotal', g.subtotal
           ) order by g.nombre, g.producto_id)
      into lineas
      from (
          select i.producto_id, i.nombre, i.tipo, sum(i.cantidad) as cantidad, sum(i.subtotal) as subtotal
          from public.venta_items i
          join public.ventas v on v.id = i.venta_id
          where v.cuenta_corriente_id = cc.id and v.estado = 'PENDIENTE'
          group by i.producto_id, i.nombre, i.tipo
      ) g;

    select jsonb_agg(jsonb_build_object('medio', g.medio, 'monto', g.monto))
      into pagos
      from (
          select p.medio, sum(p.monto) as monto
          from public.cc_pagos p
          where p.cuenta_id = cc.id and p.anulado_en is null
          group by p.medio
      ) g;

    -- afecta_stock = false: el stock ya salió con cada consumo
    id_venta := privado.insertar_venta(a, caja, 'COMPLETADO', cc.id, cc.cliente, privado.repartir(lineas, monto),
                                       cargos, monto, 0, pagos, p_clave, false);

    update public.cc_pagos set venta_final_id = id_venta
     where cuenta_id = cc.id and anulado_en is null and venta_final_id is null;
    update public.ventas set estado = 'LIQUIDADO'
     where cuenta_corriente_id = cc.id and estado = 'PENDIENTE';
    update public.cuentas_corrientes
       set estado = 'SALDADA', venta_final_id = id_venta, cerrada_en = now()
     where id = cc.id;

    perform privado.auditar(a, 'cc.finalizar', cc.id, jsonb_build_object('venta', id_venta, 'monto', monto));
    return jsonb_build_object('venta', privado.venta_json(id_venta), 'repetida', false);
end;
$$;


-- ---------------------------------------------------------------------
-- anular_cobro_cc: deshace finalizar_cc; la cuenta vuelve a quedar abierta
-- ---------------------------------------------------------------------
-- Los pagos quedan como historial (anulado_en) y la cuenta vuelve con el saldo completo.
create or replace function public.anular_cobro_cc(p_sesion text, p_cuenta uuid, p_pin_autoriza text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'cc.anular_cobro', p_pin_autoriza);
    cc      public.cuentas_corrientes := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    vf      public.ventas;
    caja    uuid;
begin
    if cc.estado = 'ABIERTA' then
        return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', true);
    end if;
    if cc.estado <> 'SALDADA' then
        perform privado.fallar(409, 'Solo se puede anular el cobro de una cuenta saldada');
    end if;

    select * into vf from public.ventas where id = cc.venta_final_id for update;
    caja := privado.caja_abierta(a.empresa_id);
    if caja <> vf.caja_id then
        perform privado.fallar(409, 'La caja de ese cobro ya está cerrada');
    end if;

    update public.ventas
       set estado = 'ANULADO', anulada_en = now(), anulada_por = coalesce(a.autorizado_por, a.operador_id)
     where id = vf.id;
    update public.cc_pagos set anulado_en = now() where venta_final_id = vf.id;
    update public.ventas set estado = 'PENDIENTE'
     where cuenta_corriente_id = cc.id and estado = 'LIQUIDADO';

    begin
        update public.cuentas_corrientes
           set estado = 'ABIERTA', venta_final_id = null, cerrada_en = null
         where id = cc.id;
    exception when unique_violation then
        perform privado.fallar(409, format('Hay otra cuenta abierta a nombre de "%s": cerrala o renombrala primero', cc.cliente));
    end;

    perform privado.auditar(a, 'cc.anular_cobro', cc.id, jsonb_build_object('venta', vf.id, 'total', vf.total));
    return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', false);
end;
$$;


-- ---------------------------------------------------------------------
-- devolver_cc: devuelve un producto (todo o parte) de un consumo de una cuenta abierta
-- ---------------------------------------------------------------------
create or replace function public.devolver_cc(
    p_sesion    text,
    p_cuenta    uuid,
    p_clave     text,
    p_venta     uuid,
    p_producto  uuid,
    p_cantidad  numeric
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'cc.devolver');
    cc          public.cuentas_corrientes := privado.cuenta_para_modificar(a.empresa_id, p_cuenta);
    v           public.ventas;
    it          public.venta_items;
    monto       numeric;
    caja_abierta boolean;
    movidos     jsonb;
    stock       jsonb;
    resumen     record;
begin
    if exists (select 1 from public.cc_devoluciones where cuenta_id = cc.id and clave = p_clave) then
        return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', true, 'stock', '[]'::jsonb);
    end if;
    if p_clave is null or length(p_clave) < 8 then
        perform privado.fallar(400, 'Falta la clave de idempotencia');
    end if;
    if cc.estado <> 'ABIERTA' then
        perform privado.fallar(409, 'Solo se devuelve de una cuenta abierta');
    end if;

    select * into v from public.ventas
     where id = p_venta and cuenta_corriente_id = cc.id and estado = 'PENDIENTE' for update;
    if not found then
        perform privado.fallar(404, 'Ese consumo no está en la cuenta');
    end if;
    select * into it from public.venta_items
     where venta_id = v.id and producto_id = p_producto order by id limit 1 for update;
    if not found then
        perform privado.fallar(404, 'Ese producto no está en el consumo');
    end if;
    if p_cantidad is null or p_cantidad <= 0 or p_cantidad > it.cantidad then
        perform privado.fallar(400, format('La cantidad tiene que ser mayor a 0 y como máximo %s', trim_scale(it.cantidad)));
    end if;

    monto := case when p_cantidad = it.cantidad then it.subtotal else round(it.subtotal * p_cantidad / it.cantidad, 2) end;

    if p_cantidad = it.cantidad then
        delete from public.venta_items where id = it.id;
    else
        update public.venta_items set cantidad = cantidad - p_cantidad, subtotal = subtotal - monto where id = it.id;
    end if;
    update public.ventas set subtotal = subtotal - monto, total = total - monto where id = v.id;
    if not exists (select 1 from public.venta_items where venta_id = v.id) then
        update public.ventas set estado = 'ANULADO', anulada_en = now(), anulada_por = a.operador_id where id = v.id;
    end if;

    -- No puede quedar saldo a favor del cliente
    select r.total_cargos, r.total_pagado into resumen from public.cuentas_corrientes_resumen r where r.id = cc.id;
    if resumen.total_cargos < resumen.total_pagado then
        perform privado.fallar(409, format('La cuenta ya tiene pagos por %s: no se puede devolver tanto', resumen.total_pagado));
    end if;

    -- Stock: vuelve. Si la caja del consumo ya cerró, además queda un movimiento DEVOLUCION
    -- (si sigue abierta no hace falta: el movimiento VENTA del cierre ya no lo va a contar).
    select (c.estado = 'abierta') into caja_abierta from public.cajas c where c.id = v.caja_id;
    select coalesce(jsonb_agg(to_jsonb(m)), '[]'::jsonb) into movidos
      from privado.mover_stock(a.empresa_id, jsonb_build_array(jsonb_build_object('producto_id', p_producto, 'cantidad', p_cantidad)), 1) m;
    if not caja_abierta then
        perform privado.registrar_movimiento(a, 'DEVOLUCION', 'VENTA', v.id, movidos);
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('producto_id', m ->> 'producto_id', 'stock', (m ->> 'stock_actual')::numeric)), '[]'::jsonb)
      into stock from jsonb_array_elements(movidos) m;

    insert into public.cc_devoluciones (empresa_id, cuenta_id, clave, venta_id, producto_id, nombre, cantidad, monto, operador_id)
    values (a.empresa_id, cc.id, p_clave, v.id, p_producto, it.nombre, p_cantidad, monto, a.operador_id);

    -- Sin consumos ni pagos, la cuenta no tiene sentido: queda anulada
    if resumen.total_cargos = 0 and resumen.total_pagado = 0 then
        update public.cuentas_corrientes set estado = 'ANULADA', cerrada_en = now() where id = cc.id;
    end if;

    perform privado.auditar(a, 'cc.devolver', cc.id, jsonb_build_object('producto', p_producto, 'cantidad', p_cantidad, 'monto', monto));
    return jsonb_build_object('cuenta', privado.cuenta_json(cc.id), 'repetida', false, 'stock', stock);
end;
$$;


-- =====================================================================
-- CATÁLOGO
-- =====================================================================

-- ---------------------------------------------------------------------
-- guardar_categoria: alta (p_categoria null) o modificación
-- ---------------------------------------------------------------------
create or replace function public.guardar_categoria(
    p_sesion    text,
    p_categoria uuid,
    p_nombre    text,
    p_padre     uuid default null,
    p_orden     integer default 0
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'categorias.editar');
    id_cat  uuid;
begin
    if p_categoria is null then
        insert into public.categorias (empresa_id, padre_id, nombre, orden)
        values (a.empresa_id, p_padre, trim(p_nombre), coalesce(p_orden, 0))
        returning id into id_cat;
    else
        update public.categorias
           set nombre = trim(p_nombre), padre_id = p_padre, orden = coalesce(p_orden, 0)
         where id = p_categoria and empresa_id = a.empresa_id
        returning id into id_cat;
        if id_cat is null then
            perform privado.fallar(404, 'Categoría no encontrada');
        end if;
    end if;
    return id_cat;
exception
    when unique_violation then
        perform privado.fallar(409, 'Ya hay una categoría con ese nombre en ese nivel');
    when check_violation then
        perform privado.fallar(400, 'Nombre de categoría inválido');
end;
$$;

create or replace function public.eliminar_categoria(p_sesion text, p_categoria uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    a privado.actor := privado.actor(p_sesion, 'categorias.editar');
begin
    delete from public.categorias where id = p_categoria and empresa_id = a.empresa_id;
    if not found then
        perform privado.fallar(404, 'Categoría no encontrada');
    end if;
exception
    when foreign_key_violation then
        perform privado.fallar(409, 'Tiene subcategorías: movelas o borralas primero');
end;
$$;


-- ---------------------------------------------------------------------
-- crear_producto
-- ---------------------------------------------------------------------
-- p_datos: { nombre, tipo, categoria_id, unidad, precio_venta, precio_compra,
--            controla_stock, stock, stock_minimo, componentes: [{componente_id, cantidad}] }
create or replace function public.crear_producto(p_sesion text, p_datos jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'productos.editar');
    p       public.productos;
    comps   jsonb := coalesce(p_datos -> 'componentes', '[]'::jsonb);
begin
    insert into public.productos (empresa_id, nombre, tipo, categoria_id, unidad, precio_venta, precio_compra,
                                  controla_stock, stock, stock_minimo)
    values (
        a.empresa_id,
        trim(p_datos ->> 'nombre'),
        p_datos ->> 'tipo',
        nullif(p_datos ->> 'categoria_id', '')::uuid,
        coalesce(p_datos ->> 'unidad', 'UNIDAD'),
        coalesce((p_datos ->> 'precio_venta')::numeric, 0),
        coalesce((p_datos ->> 'precio_compra')::numeric, 0),
        coalesce((p_datos ->> 'controla_stock')::boolean, false),
        coalesce((p_datos ->> 'stock')::numeric, 0),
        (p_datos ->> 'stock_minimo')::numeric
    )
    returning * into p;

    if p.tipo in ('COMBO', 'ELABORADO') then
        if jsonb_array_length(comps) = 0 then
            perform privado.fallar(400, 'Un combo o elaborado necesita al menos un componente');
        end if;
        -- El trigger de componentes valida qué puede llevar cada tipo
        insert into public.componentes (empresa_id, producto_id, componente_id, cantidad)
        select a.empresa_id, p.id, c.componente_id, c.cantidad
        from jsonb_to_recordset(comps) as c(componente_id uuid, cantidad numeric);
    end if;

    -- El stock inicial queda registrado como un ajuste, así el historial cierra desde el día uno
    if p.stock > 0 then
        perform privado.registrar_movimiento(a, 'AJUSTE', 'AJUSTE', p.id, jsonb_build_array(jsonb_build_object(
            'producto_id', p.id, 'delta', p.stock, 'stock_anterior', 0, 'stock_actual', p.stock)));
    end if;

    perform privado.auditar(a, 'producto.crear', p.id, jsonb_build_object('nombre', p.nombre, 'tipo', p.tipo));
    return to_jsonb(p);
exception
    when check_violation or not_null_violation then
        perform privado.fallar(400, 'Datos del producto inválidos (' || sqlerrm || ')');
    when unique_violation then
        perform privado.fallar(400, 'Hay componentes repetidos');
    when foreign_key_violation then
        perform privado.fallar(400, 'Algún componente o la categoría no existe');
end;
$$;


-- ---------------------------------------------------------------------
-- actualizar_productos: el "modo edición" (varios productos de una vez)
-- ---------------------------------------------------------------------
-- p_cambios: [{ id, nombre?, precio_venta?, precio_compra?, categoria_id?, stock_minimo? }]
-- Solo se cambia lo que viene (el operador "?" pregunta si el JSON tiene esa clave).
-- Si una fila está mal, falla toda la función y no se guarda ninguna.
create or replace function public.actualizar_productos(p_sesion text, p_cambios jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'productos.editar');
    c       jsonb;
    n       integer := 0;
begin
    if p_cambios is null or jsonb_typeof(p_cambios) <> 'array' or jsonb_array_length(p_cambios) = 0 then
        perform privado.fallar(400, 'No hay cambios para guardar');
    end if;

    for c in select * from jsonb_array_elements(p_cambios) loop
        update public.productos
           set nombre        = case when c ? 'nombre'        then trim(c ->> 'nombre')                     else nombre end,
               precio_venta  = case when c ? 'precio_venta'  then (c ->> 'precio_venta')::numeric          else precio_venta end,
               precio_compra = case when c ? 'precio_compra' then (c ->> 'precio_compra')::numeric         else precio_compra end,
               categoria_id  = case when c ? 'categoria_id'  then nullif(c ->> 'categoria_id', '')::uuid    else categoria_id end,
               stock_minimo  = case when c ? 'stock_minimo'  then (c ->> 'stock_minimo')::numeric          else stock_minimo end
         where id = (c ->> 'id')::uuid and empresa_id = a.empresa_id and activo;
        if not found then
            perform privado.fallar(404, format('Fila %s: el producto no existe o fue eliminado', n + 1));
        end if;
        n := n + 1;
    end loop;

    perform privado.auditar(a, 'productos.actualizar', null, jsonb_build_object('cambios', p_cambios));
    return jsonb_build_object('actualizados', n);
exception
    when check_violation or not_null_violation then
        perform privado.fallar(400, format('Fila %s: datos inválidos (nombre vacío o precio negativo)', n + 1));
end;
$$;


-- ---------------------------------------------------------------------
-- eliminar_producto (borrado lógico)
-- ---------------------------------------------------------------------
create or replace function public.eliminar_producto(p_sesion text, p_producto uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'productos.editar');
    padre   text;
begin
    select pp.nombre into padre
      from public.componentes c
      join public.productos pp on pp.id = c.producto_id
     where c.componente_id = p_producto and pp.activo
     limit 1;
    if padre is not null then
        perform privado.fallar(409, format('No se puede eliminar: forma parte de "%s"', padre));
    end if;

    update public.productos set activo = false, eliminado_en = now()
     where id = p_producto and empresa_id = a.empresa_id and activo;
    if not found then
        perform privado.fallar(404, 'Producto no encontrado');
    end if;
    perform privado.auditar(a, 'producto.eliminar', p_producto);
end;
$$;


-- =====================================================================
-- STOCK Y COMPRAS
-- =====================================================================

-- ---------------------------------------------------------------------
-- ajustar_stock: el conteo de stock. p_items: [{producto_id, stock_contado}]
-- ---------------------------------------------------------------------
create or replace function public.ajustar_stock(p_sesion text, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    a       privado.actor := privado.actor(p_sesion, 'stock.ajustar');
    x       record;
    antes   numeric;
    items   jsonb := '[]'::jsonb;
begin
    if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
        perform privado.fallar(400, 'No hay productos para ajustar');
    end if;

    for x in
        select i.producto_id, round(i.stock_contado, 3) as contado
        from jsonb_to_recordset(p_items) as i(producto_id uuid, stock_contado numeric)
        order by i.producto_id
    loop
        if x.contado is null or x.contado < 0 then
            perform privado.fallar(400, 'El stock contado tiene que ser un número mayor o igual a 0');
        end if;
        select stock into antes from public.productos
         where id = x.producto_id and empresa_id = a.empresa_id and activo and controla_stock
           for update;
        if not found then
            perform privado.fallar(400, 'Algún producto no existe o no controla stock');
        end if;
        if antes <> x.contado then
            update public.productos set stock = x.contado where id = x.producto_id;
            items := items || jsonb_build_object('producto_id', x.producto_id, 'delta', x.contado - antes,
                                                 'stock_anterior', antes, 'stock_actual', x.contado);
        end if;
    end loop;

    perform privado.registrar_movimiento(a, 'AJUSTE', 'AJUSTE', null, items);
    return jsonb_build_object('ajustados', jsonb_array_length(items));
end;
$$;


-- ---------------------------------------------------------------------
-- registrar_compra
-- ---------------------------------------------------------------------
-- p_proveedor: { nombre, cuit, contacto }
-- p_items:     [{ producto_id?, descripcion?, cantidad, costo_unitario, actualizar_precio_compra? }]
-- p_pagos:     [{ medio, monto }] (opcional)
create or replace function public.registrar_compra(p_sesion text, p_proveedor jsonb, p_items jsonb, p_pagos jsonb default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    a           privado.actor := privado.actor(p_sesion, 'compras.crear');
    id_compra   uuid;
    caja        uuid;
    total       numeric;
    movidos     jsonb;
begin
    if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
        perform privado.fallar(400, 'Agregá al menos un ítem');
    end if;
    if exists (
        select 1 from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric, costo_unitario numeric)
        left join public.productos p on p.id = i.producto_id and p.empresa_id = a.empresa_id and p.activo
        where i.cantidad is null or i.cantidad <= 0 or i.costo_unitario is null or i.costo_unitario < 0
           or (i.producto_id is not null and (p.id is null or p.tipo not in ('REVENTA', 'INSUMO')))
    ) then
        perform privado.fallar(400, 'Ítem inválido: cantidad, costo o producto (solo reventa o insumo)');
    end if;

    select sum(round(i.cantidad * i.costo_unitario, 2)) into total
      from jsonb_to_recordset(p_items) as i(cantidad numeric, costo_unitario numeric);
    select id into caja from public.cajas where empresa_id = a.empresa_id and estado = 'abierta';

    insert into public.compras (empresa_id, proveedor_nombre, proveedor_cuit, proveedor_contacto, total, caja_id, operador_id)
    values (a.empresa_id,
            coalesce(nullif(trim(p_proveedor ->> 'nombre'), ''), 'Proveedor'),
            nullif(trim(p_proveedor ->> 'cuit'), ''),
            nullif(trim(p_proveedor ->> 'contacto'), ''),
            total, caja, a.operador_id)
    returning id into id_compra;

    insert into public.compra_items (empresa_id, compra_id, producto_id, descripcion, cantidad, costo_unitario, subtotal)
    select a.empresa_id, id_compra, i.producto_id, nullif(trim(i.descripcion), ''), i.cantidad, i.costo_unitario,
           round(i.cantidad * i.costo_unitario, 2)
    from jsonb_to_recordset(p_items) as i(producto_id uuid, descripcion text, cantidad numeric, costo_unitario numeric);

    insert into public.compra_pagos (empresa_id, compra_id, medio, monto)
    select a.empresa_id, id_compra, x.medio, round(x.monto, 2)
    from jsonb_to_recordset(coalesce(p_pagos, '[]'::jsonb)) as x(medio text, monto numeric)
    where x.monto > 0;

    update public.productos p
       set precio_compra = i.costo_unitario
      from jsonb_to_recordset(p_items) as i(producto_id uuid, costo_unitario numeric, actualizar_precio_compra boolean)
     where p.id = i.producto_id and coalesce(i.actualizar_precio_compra, false);

    -- Entra stock de los productos que lo controlan
    select coalesce(jsonb_agg(to_jsonb(m)), '[]'::jsonb) into movidos
      from privado.mover_stock(
          a.empresa_id,
          (select coalesce(jsonb_agg(jsonb_build_object('producto_id', i.producto_id, 'cantidad', i.cantidad)), '[]'::jsonb)
             from jsonb_to_recordset(p_items) as i(producto_id uuid, cantidad numeric)
            where i.producto_id is not null),
          1) m;
    perform privado.registrar_movimiento(a, 'COMPRA', 'COMPRA', id_compra, movidos);

    perform privado.auditar(a, 'compra.crear', id_compra, jsonb_build_object('total', total));
    return id_compra;
exception
    when check_violation then
        perform privado.fallar(400, 'Datos de la compra inválidos (' || sqlerrm || ')');
end;
$$;


-- =====================================================================
-- PERMISOS DE EJECUCIÓN
-- =====================================================================
-- En Postgres, una función nueva la puede ejecutar CUALQUIERA (rol "public")
-- salvo que se diga lo contrario. Acá: nadie, y después se habilitan solo
-- las públicas para cuentas con sesión iniciada.
revoke execute on all functions in schema public from public, anon;
revoke execute on all functions in schema privado from public, anon, authenticated;
alter default privileges in schema public revoke execute on functions from public;
alter default privileges in schema privado revoke execute on functions from public;

grant execute on function
    public.es_miembro(uuid),
    public.crear_empresa(text, text),
    public.guardar_operador(uuid, text, uuid, text, text, text, boolean),
    public.iniciar_turno(uuid, text),
    public.cerrar_turno(text),
    public.abrir_caja(text, numeric),
    public.movimiento_caja(text, text, text, numeric, text),
    public.registrar_venta(text, text, jsonb, jsonb, numeric),
    public.anular_venta(text, uuid, text),
    public.cerrar_caja(text, numeric, numeric),
    public.cargar_cc(text, text, jsonb, uuid, text),
    public.pagar_cc(text, uuid, text, text, numeric),
    public.finalizar_cc(text, uuid, text, numeric),
    public.anular_cobro_cc(text, uuid, text),
    public.devolver_cc(text, uuid, text, uuid, uuid, numeric),
    public.guardar_categoria(text, uuid, text, uuid, integer),
    public.eliminar_categoria(text, uuid),
    public.crear_producto(text, jsonb),
    public.actualizar_productos(text, jsonb),
    public.eliminar_producto(text, uuid),
    public.ajustar_stock(text, jsonb),
    public.registrar_compra(text, jsonb, jsonb, jsonb)
to authenticated;
