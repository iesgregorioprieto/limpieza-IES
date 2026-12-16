-- =====================================================================
--  PERSONAL NO DOCENTE · IES Gregorio Prieto
--  Añade conserjes, administrativos y otro personal al fichaje.
--  Ejecutar UNA vez en Supabase → SQL Editor. Se puede repetir sin problema.
--  No borra nada: todos los que ya están quedan como 'limpieza'.
-- =====================================================================

-- Puesto de cada persona: limpieza, conserjería, administración u otros
alter table limpieza_trabajadores add column if not exists categoria text not null default 'limpieza';
alter table limpieza_trabajadores drop constraint if exists limpieza_trabajadores_categoria_ok;
alter table limpieza_trabajadores add constraint limpieza_trabajadores_categoria_ok
  check (categoria in ('limpieza','conserjeria','administracion','otros'));
grant select (categoria), insert (categoria), update (categoria)
  on limpieza_trabajadores to anon, authenticated;

-- Gestión del terminal: muestra el puesto y usa el mismo sector que la app
create or replace function terminal_admin(p_token text, p_pin text, p_accion text, p_datos jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_ll text; v_n int := 0; v_nom text; v_id uuid;
  v_per int; v_ini date; v_fin date; v_sec uuid;
begin
  if not _terminal_ok(p_token) then return jsonb_build_object('ok', false, 'error', 'terminal'); end if;
  if not _terminal_pin_ok(p_pin) then return jsonb_build_object('ok', false, 'error', 'pin'); end if;

  -- Solo comprobar el PIN
  if p_accion = 'login' then return jsonb_build_object('ok', true); end if;

  -- Todos los datos de gestión
  if p_accion = 'datos' then
    return jsonb_build_object('ok', true,
      'trabajadores', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'nombre', t.nombre,
                         'llavero', t.llavero, 'baja', coalesce(t.baja,false),
                         'categoria', t.categoria,
                         'sector_id', t.sector_id) order by t.nombre)
                        from limpieza_trabajadores t where t.activo is not false), '[]'),
      'sectores', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) order by orden, nombre)
                        from limpieza_sectores where activo is not false), '[]'),
      'profesores', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'activo', activo)
                         order by activo desc, nombre) from limpieza_profesores), '[]'),
      'llaves', coalesce((select jsonb_agg(jsonb_build_object('id', ll.id, 'nombre', ll.nombre,
                         'llavero', ll.llavero, 'activa', ll.activa,
                         'prestada_a', ps.profesor_nombre, 'desde', ps.prestada_at, 'prestamo_id', ps.id)
                         order by ll.activa desc, ll.nombre)
                        from limpieza_llaves ll
                        left join limpieza_prestamos ps on ps.llave_id = ll.id and ps.devuelta_at is null), '[]'),
      'historial', coalesce((select jsonb_agg(jsonb_build_object('llave', ll.nombre, 'profesor', ps.profesor_nombre,
                         'desde', ps.prestada_at, 'hasta', ps.devuelta_at, 'manual', ps.devuelta_manual)
                         order by ps.prestada_at desc)
                        from limpieza_prestamos ps join limpieza_llaves ll on ll.id = ps.llave_id
                        where ps.prestada_at > now() - interval '30 days'), '[]')
    );
  end if;

  -- Asignar un llavero a un trabajador o a una llave
  -- (si ese llavero estaba en otro sitio, se le quita allí)
  if p_accion = 'asignar_llavero' then
    v_ll := upper(trim(p_datos->>'llavero'));
    v_id := (p_datos->>'id')::uuid;
    if v_ll is null or length(v_ll) < 4 or v_id is null then
      return jsonb_build_object('ok', false, 'error', 'datos');
    end if;
    update limpieza_trabajadores set llavero = null where llavero = v_ll;
    update limpieza_llaves       set llavero = null where llavero = v_ll;
    if p_datos->>'destino' = 'trabajador' then
      update limpieza_trabajadores set llavero = v_ll where id = v_id;
    else
      update limpieza_llaves set llavero = v_ll where id = v_id;
    end if;
    return jsonb_build_object('ok', true);
  end if;

  if p_accion = 'quitar_llavero' then
    v_id := (p_datos->>'id')::uuid;
    if p_datos->>'destino' = 'trabajador' then
      update limpieza_trabajadores set llavero = null where id = v_id;
    else
      update limpieza_llaves set llavero = null where id = v_id;
    end if;
    return jsonb_build_object('ok', true);
  end if;

  -- Sector fijo de un trabajador (null = sin sector)
  if p_accion = 'asignar_sector' then
    v_id  := (p_datos->>'id')::uuid;
    v_sec := nullif(p_datos->>'sector_id','')::uuid;
    if v_id is null then return jsonb_build_object('ok', false, 'error', 'datos'); end if;
    -- El sector que manda es el de la ficha (el mismo que se ve en la app de gestión)
    update limpieza_trabajadores set sector_id = v_sec where id = v_id;
    v_per := _terminal_periodo();
    if v_per is null then
      -- Aún no hay reparto: se crea un periodo único para todo el curso y se deja la rotación pausada
      select curso_inicio, curso_fin into v_ini, v_fin from limpieza_config limit 1;
      v_ini := coalesce(v_ini, current_date);
      v_fin := coalesce(v_fin, (current_date + interval '1 year')::date);
      v_per := 1;
      update limpieza_config set rotacion_activa = false, rotacion_periodo_fijo = 1 where true;
    else
      select periodo_inicio, periodo_fin into v_ini, v_fin
        from limpieza_rotaciones where periodo_num = v_per limit 1;
    end if;
    delete from limpieza_rotaciones where trabajador_id = v_id and periodo_num = v_per;
    if v_sec is not null then
      insert into limpieza_rotaciones(trabajador_id, sector_id, periodo_num, periodo_inicio, periodo_fin)
      values (v_id, v_sec, v_per, v_ini, v_fin);
    end if;
    return jsonb_build_object('ok', true);
  end if;

  -- Importar profesores (lista de nombres; no duplica)
  if p_accion = 'importar_profesores' then
    for v_nom in select trim(x) from jsonb_array_elements_text(p_datos->'nombres') x loop
      if v_nom <> '' and not exists (select 1 from limpieza_profesores where lower(nombre) = lower(v_nom)) then
        insert into limpieza_profesores(nombre) values (v_nom);
        v_n := v_n + 1;
      end if;
    end loop;
    return jsonb_build_object('ok', true, 'nuevos', v_n);
  end if;

  if p_accion = 'editar_profesor' then
    update limpieza_profesores
       set nombre = coalesce(nullif(trim(p_datos->>'nombre'),''), nombre),
           activo = coalesce((p_datos->>'activo')::boolean, activo)
     where id = (p_datos->>'id')::uuid;
    return jsonb_build_object('ok', true);
  end if;

  if p_accion = 'alta_llave' then
    v_nom := nullif(trim(p_datos->>'nombre'), '');
    if v_nom is null then return jsonb_build_object('ok', false, 'error', 'datos'); end if;
    insert into limpieza_llaves(nombre) values (v_nom) returning id into v_id;
    return jsonb_build_object('ok', true, 'id', v_id);
  end if;

  if p_accion = 'editar_llave' then
    update limpieza_llaves
       set nombre = coalesce(nullif(trim(p_datos->>'nombre'),''), nombre),
           activa = coalesce((p_datos->>'activa')::boolean, activa)
     where id = (p_datos->>'id')::uuid;
    return jsonb_build_object('ok', true);
  end if;

  -- Devolver a mano (llave perdida, olvido…)
  if p_accion = 'devolver' then
    update limpieza_prestamos set devuelta_at = now(), devuelta_manual = true
     where id = (p_datos->>'id')::uuid and devuelta_at is null;
    return jsonb_build_object('ok', true);
  end if;

  -- Desactivar este terminal (p. ej. si se cambia de PC)
  if p_accion = 'desactivar_terminal' then
    update limpieza_terminales set activo = false where token = p_token;
    return jsonb_build_object('ok', true);
  end if;

  return jsonb_build_object('ok', false, 'error', 'accion');
end $$;

grant execute on function terminal_admin(text, text, text, jsonb) to anon, authenticated;

-- Comprobación: debe salir cada puesto con su número de personas
select categoria, count(*) as personas from limpieza_trabajadores
 where activo is not false group by categoria;
