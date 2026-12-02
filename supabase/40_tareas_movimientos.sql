-- =====================================================================
-- Sistema Siembra tu Futuro — 40_tareas_movimientos.sql
-- Ejecutar DESPUÉS de 39_espera_automatica.sql. Se puede volver a ejecutar sin problema.
--
-- DOS PESTAÑAS NUEVAS EN ADMINISTRACIÓN (solo el administrador)
--   * TAREAS: todas las tareas aprobadas de todas las personas, en todos los niveles (incluidas
--     repeticiones): total, hoy, últimos 7 días y por nivel. Filtro por red.
--   * MOVIMIENTOS: tareas RECIBIDAS por los socios 001, 002 y 003 de una red, desde el nivel 5
--     (por orden: Crecer) en adelante, incluidas repeticiones. Total de los 3, ya chequeadas,
--     nuevas por verificar, botón "Marcar como chequeadas", 25% chequeado e historial.
--   Una tarea cuenta cuando el recibidor la aprueba (tabla tareas_historial).
--   "Hoy" y "últimos 7 días" se calculan con la hora de Ecuador.
-- =====================================================================

-- Historial de chequeos (cada vez que el admin toca "Marcar como chequeadas")
create table if not exists public.tareas_chequeos (
  id           bigint generated always as identity primary key,
  red_id       integer not null references public.redes (id) on delete cascade,
  total        integer not null check (total >= 0),    -- total chequeado hasta este chequeo
  nuevas       integer not null check (nuevas > 0),     -- tareas chequeadas en este chequeo
  creado_en    timestamptz not null default now(),
  admin_id     uuid,
  admin_nombre text
);
create index if not exists tareas_chequeos_red_idx on public.tareas_chequeos (red_id, creado_en desc);
alter table public.tareas_chequeos enable row level security;
revoke all on table public.tareas_chequeos from anon, authenticated;
create index if not exists tareas_historial_aprobada_idx on public.tareas_historial (aprobada_en);
create index if not exists tareas_historial_recibidor_nivel_idx on public.tareas_historial (recibidor_id, nivel_id);

-- Nivel desde el que cuentan los Movimientos (orden 5 = Crecer)
create or replace function public.movimientos_orden_desde()
returns integer
language sql
immutable
set search_path = ''
as $$
  select 5;
$$;

-- Total recibido por 001, 002 y 003 de una red desde el nivel 5 (interna)
create or replace function public.movimientos_total(p_red_id integer)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::int
  from public.tareas_historial t
  join public.perfiles pe on pe.id = t.recibidor_id and pe.red_id = p_red_id and pe.numero_red in (1, 2, 3)
  join public.niveles n on n.id = t.nivel_id and n.orden >= public.movimientos_orden_desde();
$$;

-- =====================================================================
-- PESTAÑA "TAREAS"
-- =====================================================================
create or replace function public.admin_tareas_resumen(p_red_id integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_hoy timestamptz := (date_trunc('day', now() at time zone 'America/Guayaquil')) at time zone 'America/Guayaquil';
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver las tareas.';
  end if;
  return (
    with t as (
      select th.nivel_id, th.aprobada_en
      from public.tareas_historial th
      join public.perfiles pe on pe.id = th.regalador_id
      where p_red_id is null or pe.red_id = p_red_id
    )
    select jsonb_build_object(
      'total',  (select count(*) from t),
      'hoy',    (select count(*) from t where aprobada_en >= v_hoy),
      'semana', (select count(*) from t where aprobada_en >= v_hoy - interval '6 days'),
      'por_nivel', (
        select coalesce(jsonb_agg(jsonb_build_object('nivel_id', n.id, 'orden', n.orden, 'nombre', n.nombre,
                                                     'tareas', (select count(*) from t where t.nivel_id = n.id))
                                  order by n.orden), '[]'::jsonb)
        from public.niveles n)
    )
  );
end;
$$;

-- =====================================================================
-- PESTAÑA "MOVIMIENTOS"
-- =====================================================================
create or replace function public.admin_movimientos(p_red_id integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_red    public.redes;
  v_total  integer;
  v_cheq   integer;
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver los movimientos.';
  end if;
  select * into v_red from public.redes
  where id = coalesce(p_red_id, (select id from public.redes order by numero limit 1));
  if not found then
    raise exception 'Esa red no existe.';
  end if;

  v_total := public.movimientos_total(v_red.id);
  select coalesce(max(total), 0) into v_cheq from public.tareas_chequeos where red_id = v_red.id;

  return jsonb_build_object(
    'red_id', v_red.id,
    'red', v_red.letra,
    'nivel_desde', (select n.orden || '. ' || n.nombre from public.niveles n
                    where n.orden >= public.movimientos_orden_desde() order by n.orden limit 1),
    'codigos', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'socio', public.socio_de_red(v_red.letra, x.n),
               'nombre_usuario', pe.nombre_usuario,
               'recibidas', (select count(*) from public.tareas_historial t
                             join public.niveles nv on nv.id = t.nivel_id and nv.orden >= public.movimientos_orden_desde()
                             where t.recibidor_id = pe.id)) order by x.n), '[]'::jsonb)
      from generate_series(1, 3) as x(n)
      left join public.perfiles pe on pe.red_id = v_red.id and pe.numero_red = x.n),
    'total', v_total,
    'chequeadas', v_cheq,
    'nuevas', greatest(v_total - v_cheq, 0),
    'historial', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'creado_en', c.creado_en, 'nuevas', c.nuevas, 'total', c.total, 'admin', c.admin_nombre)
             order by c.creado_en desc), '[]'::jsonb)
      from (select * from public.tareas_chequeos where red_id = v_red.id order by creado_en desc limit 200) c)
  );
end;
$$;

-- Botón "Marcar como chequeadas". p_total_visto = el total que el admin estaba viendo:
-- se chequea exactamente eso (si mientras tanto llegaron más, quedan como nuevas).
create or replace function public.admin_marcar_chequeadas(p_red_id integer, p_total_visto integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_red    public.redes;
  v_total  integer;
  v_cheq   integer;
  v_nuevas integer;
  v_admin  text;
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede chequear tareas.';
  end if;
  select * into v_red from public.redes where id = p_red_id for update;   -- un chequeo a la vez
  if not found then
    raise exception 'Esa red no existe.';
  end if;

  v_total := public.movimientos_total(v_red.id);
  select coalesce(max(total), 0) into v_cheq from public.tareas_chequeos where red_id = v_red.id;
  if p_total_visto is null or p_total_visto > v_total then
    raise exception 'Los números cambiaron. Recarga la pestaña Movimientos y vuelve a intentar.';
  end if;
  v_nuevas := p_total_visto - v_cheq;
  if v_nuevas <= 0 then
    raise exception 'No hay tareas nuevas por verificar.';
  end if;

  v_admin := coalesce((select nombre_usuario from public.perfiles where id = (select auth.uid())),
                      (select email::text from auth.users where id = (select auth.uid())), 'administrador');
  insert into public.tareas_chequeos (red_id, total, nuevas, admin_id, admin_nombre)
  values (v_red.id, p_total_visto, v_nuevas, (select auth.uid()), v_admin);

  perform public.registrar_admin('Tareas chequeadas', null,
    format('Red %s · 001, 002 y 003 · %s tareas nuevas', v_red.letra, v_nuevas),
    v_cheq::text, p_total_visto::text);

  return jsonb_build_object('nuevas', v_nuevas, 'total', p_total_visto);
end;
$$;

-- =====================================================================
-- PERMISOS
-- =====================================================================
revoke execute on function public.movimientos_total(integer)                 from public, anon, authenticated;
grant  execute on function public.movimientos_orden_desde()                  to authenticated;
revoke execute on function public.admin_tareas_resumen(integer)              from public, anon;
revoke execute on function public.admin_movimientos(integer)                 from public, anon;
revoke execute on function public.admin_marcar_chequeadas(integer, integer)  from public, anon;
grant  execute on function public.admin_tareas_resumen(integer)              to authenticated;
grant  execute on function public.admin_movimientos(integer)                 to authenticated;
grant  execute on function public.admin_marcar_chequeadas(integer, integer)  to authenticated;

notify pgrst, 'reload schema';

-- Comprobación: tareas de toda la plataforma y de 001, 002 y 003 (red A) desde el nivel 5
select (select count(*) from public.tareas_historial) as tareas_totales,
       public.movimientos_total((select id from public.redes order by numero limit 1)) as movimientos_red_a;
