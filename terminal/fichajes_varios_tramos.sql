-- =====================================================================
--  FICHAJE EN VARIOS TRAMOS AL DÍA · Terminal de conserjería
--  Ejecutar UNA vez en Supabase → SQL Editor. Se puede repetir sin problema.
--  Cada pasada del llavero alterna ENTRADA / SALIDA:
--    entrada 08:00 → salida 11:00 → entrada 11:30 → salida 14:00 ...
--  No borra ningún fichaje existente.
-- =====================================================================

-- 0. Varios tramos de fichaje al día: quitar cualquier restricción
--    "una fila por trabajador y fecha" en limpieza_fichajes
do $$
declare r record;
begin
  for r in select conname from pg_constraint
            where conrelid = 'limpieza_fichajes'::regclass and contype = 'u' loop
    execute format('alter table limpieza_fichajes drop constraint %I', r.conname);
  end loop;
  for r in select i.relname from pg_index x join pg_class i on i.oid = x.indexrelid
            where x.indrelid = 'limpieza_fichajes'::regclass and x.indisunique and not x.indisprimary loop
    execute format('drop index if exists %I', r.relname);
  end loop;
end $$;
create index if not exists ix_fichajes_trab_fecha on limpieza_fichajes(trabajador_id, fecha);


create or replace function terminal_leer(p_token text, p_llavero text, p_momento timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_ll text := upper(trim(p_llavero));
  v_now timestamptz := now();
  v_offline boolean := false;
  v_fecha date;
  w record; f record; k record; p record;
  v_frec jsonb;
  v_min int; v_n int;
begin
  if not _terminal_ok(p_token) then
    return jsonb_build_object('ok', false, 'error', 'terminal');
  end if;
  if v_ll is null or length(v_ll) < 4 then
    return jsonb_build_object('ok', false, 'error', 'lectura');
  end if;

  if p_momento is not null and p_momento <= now() and p_momento > now() - interval '24 hours' then
    v_now := p_momento; v_offline := true;
  end if;
  -- Misma convención de fecha que la app de limpieza
  v_fecha := (v_now at time zone 'UTC')::date;

  -- ¿Es un llavero de personal de limpieza? → FICHAJE
  select id, nombre, baja into w
    from limpieza_trabajadores
   where llavero = v_ll and activo is not false
   limit 1;

  if found then
    -- VARIOS TRAMOS AL DÍA: cada pasada alterna entrada / salida.
    -- ¿Tiene un tramo abierto hoy (entrada sin salida)?
    select * into f from limpieza_fichajes
     where trabajador_id = w.id and fecha = v_fecha and hora_salida is null
     order by hora_entrada desc limit 1;

    if found then
      -- Pasó el llavero dos veces seguidas: no cerrar el tramo por error
      if v_now - f.hora_entrada < interval '10 minutes' then
        return jsonb_build_object('ok', true, 'tipo', 'fichaje', 'accion', 'ya_dentro',
                                  'nombre', w.nombre, 'hora', f.hora_entrada);
      end if;
      update limpieza_fichajes set hora_salida = v_now where id = f.id;
      update limpieza_jornadas set hora_fin = v_now
       where trabajador_id = w.id and fecha = v_fecha and hora_fin is null;
      select coalesce(round(sum(extract(epoch from (hora_salida - hora_entrada)) / 60)), 0)::int, count(*)
        into v_min, v_n
        from limpieza_fichajes
       where trabajador_id = w.id and fecha = v_fecha and hora_salida is not null;
      return jsonb_build_object('ok', true, 'tipo', 'fichaje', 'accion', 'salida',
                                'nombre', w.nombre, 'hora', v_now, 'entrada', f.hora_entrada,
                                'total_min', v_min, 'tramos', v_n);
    end if;

    -- Sin tramo abierto. ¿Acaba de fichar la salida? (doble pasada sin querer)
    select * into f from limpieza_fichajes
     where trabajador_id = w.id and fecha = v_fecha and hora_salida is not null
     order by hora_salida desc limit 1;
    if found and v_now >= f.hora_salida and v_now - f.hora_salida < interval '2 minutes' then
      return jsonb_build_object('ok', true, 'tipo', 'fichaje', 'accion', 'repetido',
                                'nombre', w.nombre, 'hora', f.hora_salida);
    end if;

    -- Nueva entrada (primer tramo del día o vuelta al trabajo)
    insert into limpieza_fichajes(trabajador_id, fecha, hora_entrada, dispositivo)
    values (w.id, v_fecha, v_now, case when v_offline then 'TERMINAL-SINRED' else 'TERMINAL' end);
    select count(*) into v_n from limpieza_fichajes where trabajador_id = w.id and fecha = v_fecha;
    -- Si vuelve tras una salida, su jornada en la app se reabre
    update limpieza_jornadas set hora_fin = null where trabajador_id = w.id and fecha = v_fecha;
    return jsonb_build_object('ok', true, 'tipo', 'fichaje', 'accion', 'entrada',
                              'nombre', w.nombre, 'hora', v_now, 'baja', coalesce(w.baja,false),
                              'tramo', v_n);
  end if;

  -- ¿Es el llavero de una LLAVE?
  select * into k from limpieza_llaves where llavero = v_ll and activa limit 1;
  if found then
    select * into p from limpieza_prestamos where llave_id = k.id and devuelta_at is null;
    if found then
      update limpieza_prestamos set devuelta_at = v_now where id = p.id;
      return jsonb_build_object('ok', true, 'tipo', 'llave', 'accion', 'devuelta',
                                'llave', k.nombre, 'profesor', p.profesor_nombre,
                                'desde', p.prestada_at, 'hora', v_now);
    end if;

    if v_offline then
      return jsonb_build_object('ok', true, 'tipo', 'llave', 'accion', 'sin_prestamo', 'llave', k.nombre);
    end if;

    -- Profesores que más se llevan esta llave (aparecen primero)
    select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nombre', x.nombre) order by x.n desc, x.nombre), '[]')
      into v_frec
      from (select pr.id, pr.nombre, count(*) n
              from limpieza_prestamos ps join limpieza_profesores pr on pr.id = ps.profesor_id
             where ps.llave_id = k.id and pr.activo
             group by pr.id, pr.nombre
             order by n desc limit 6) x;

    return jsonb_build_object('ok', true, 'tipo', 'llave', 'accion', 'elegir',
                              'llave_id', k.id, 'llave', k.nombre, 'frecuentes', v_frec);
  end if;

  return jsonb_build_object('ok', true, 'tipo', 'desconocido', 'llavero', v_ll);
end $$;

create or replace function terminal_estado(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_fecha date := (now() at time zone 'UTC')::date;
begin
  if not _terminal_ok(p_token) then return jsonb_build_object('ok', false, 'error', 'terminal'); end if;
  return jsonb_build_object(
    'ok', true,
    'ahora', now(),
    'fuera', coalesce((
      select jsonb_agg(jsonb_build_object('id', ps.id, 'llave', ll.nombre,
                                          'profesor', ps.profesor_nombre, 'desde', ps.prestada_at)
                       order by ps.prestada_at)
        from limpieza_prestamos ps join limpieza_llaves ll on ll.id = ps.llave_id
       where ps.devuelta_at is null), '[]'),
    'profesores', coalesce((
      select jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) order by nombre)
        from limpieza_profesores where activo), '[]'),
    'codigos_llaves', coalesce((
      select jsonb_agg(llavero) from limpieza_llaves where activa and llavero is not null), '[]'),
    'personal', coalesce((
      select jsonb_agg(jsonb_build_object('nombre', t.nombre,
               'entrada', f.entrada, 'salida', f.salida) order by t.nombre)
        from limpieza_trabajadores t
        left join lateral (select min(hora_entrada) entrada,
                                  case when bool_or(hora_salida is null) then null else max(hora_salida) end salida
                             from limpieza_fichajes
                            where trabajador_id = t.id and fecha = v_fecha) f on true
       where t.activo is not false and coalesce(t.baja,false) = false and t.llavero is not null), '[]')
  );
end $$;

grant execute on function terminal_leer(text, text, timestamptz) to anon, authenticated;
grant execute on function terminal_estado(text)                  to anon, authenticated;

-- Comprobación: debe salir 'ok'
select 'ok' as varios_tramos_instalado;
