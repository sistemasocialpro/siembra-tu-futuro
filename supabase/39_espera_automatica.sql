-- =====================================================================
-- Sistema Siembra tu Futuro — 39_espera_automatica.sql
-- Ejecutar DESPUÉS de 38_todos_regaladores.sql. Se puede volver a ejecutar sin problema.
--
-- LA LISTA DE ESPERA SE VACÍA SOLA
--   Problema: en el 38 la entrada automática solo corría del nivel 2 en adelante y solo en el
--   momento exacto en que alguien subía a constructor. Quien ya estaba esperando desde antes,
--   o esperaba en el nivel 1, no subía.
--   Ahora, para cada persona en lista de espera (por orden de llegada):
--     * Si su patrocinador es CONSTRUCTOR en ese nivel y tiene un lugar de regalador libre
--       debajo, entra ahí como regalador (cualquier nivel, también el 1).
--     * Si es referido directo del fundador de la red y su fundador es RECIBIDOR en ese nivel
--       con un constructor libre, entra como constructor (002 y 003).
--     * Solo en el nivel 1: si no, y hay algún lugar de regalador libre en su red, entra por
--       derrame (como al tocar Participar).
--     * Si no hay lugar, sigue esperando (sin avisos repetidos).
--   Cuándo se revisa:
--     1) Al instante, cada vez que alguien queda de constructor o de recibidor, o se libera un
--        lugar de regalador (trigger diferido, al final de la acción).
--     2) Cada 5 minutos con pg_cron (tarea "siembra-lista-espera").
--     3) Cuando el administrador toca "Ubicar automáticamente" en Administración → Lista de espera.
--     4) Una vez al ejecutar este archivo (al final muestra cuántos se ubicaron).
--   Los que están en la lista de espera de su PATROCINADOR (reserva, 3.º referido en adelante)
--   no se tocan: esa lista sigue igual que antes.
-- =====================================================================

-- Revisa la lista de espera (de un nivel o de todos) y ubica a quien ya tiene lugar.
-- Devuelve cuántas personas ubicó.
create or replace function public.procesar_lista_espera(p_nivel_id integer default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_e       record;
  v_slot    uuid;
  v_pos     text;
  v_grupo   uuid;
  v_nivel   text;
  v_rec     uuid;
  v_res     jsonb;
  v_n       integer := 0;
  v_primero boolean;
begin
  for v_e in
    select e.user_id, e.nivel_id, pe.nombre_usuario, pe.invitado_por, pe.referido_estado, pe.red_id
    from public.lista_espera e
    join public.perfiles pe on pe.id = e.user_id
    where p_nivel_id is null or e.nivel_id = p_nivel_id
    order by e.creado_en
  loop
    begin
      -- Ya tiene posición en ese nivel: se limpia la espera
      if exists (select 1 from public.posiciones where user_id = v_e.user_id and nivel_id = v_e.nivel_id) then
        delete from public.lista_espera where user_id = v_e.user_id and nivel_id = v_e.nivel_id;
        continue;
      end if;

      v_slot := null; v_pos := null; v_grupo := null;
      v_primero := public.nivel_anterior(v_e.nivel_id) is null;
      select nombre into v_nivel from public.niveles where id = v_e.nivel_id;

      if v_e.invitado_por is not null and v_e.referido_estado not in ('reserva', 'eliminado') then
        -- 1) Regalador debajo de su patrocinador constructor
        select p.id, p.posicion, p.grupo_id into v_slot, v_pos, v_grupo
        from public.posiciones c
        join public.grupos g on g.id = c.grupo_id and g.estado = 'activo'
        join public.posiciones p on p.grupo_id = c.grupo_id and p.cuelga_de = c.posicion and p.user_id is null
        where c.user_id = v_e.invitado_por and c.nivel_id = v_e.nivel_id and c.posicion like 'constructor%'
        order by p.posicion
        limit 1
        for update of p skip locked;

        -- 2) Referido directo del fundador de la red: constructor debajo de su fundador
        if v_slot is null and not v_primero and v_e.referido_estado = 'activo'
           and public.es_fundador_de_red(v_e.invitado_por) then
          select p.id, p.posicion, p.grupo_id into v_slot, v_pos, v_grupo
          from public.posiciones r
          join public.grupos g on g.id = r.grupo_id and g.estado = 'activo'
          join public.posiciones p on p.grupo_id = r.grupo_id and p.posicion in ('constructor_1', 'constructor_2') and p.user_id is null
          where r.user_id = v_e.invitado_por and r.nivel_id = v_e.nivel_id and r.posicion = 'recibidor'
          order by p.posicion
          limit 1
          for update of p skip locked;
        end if;
      end if;

      if v_slot is not null then
        perform public.ocupar_posicion(v_slot, v_e.user_id, true);   -- también lo saca de la lista de espera
        perform public.notificar_lugar(v_e.user_id, v_pos, v_nivel,
          format('Saliste de la lista de espera: ya ocupas la posición %s en el nivel %s, debajo de tu patrocinador. Ya corre tu plazo.',
                 public.nombre_posicion(v_pos), v_nivel));
        v_rec := public.recibidor_de_grupo(v_grupo);
        if v_rec is not null and v_rec <> v_e.user_id then
          perform public.notificar(v_rec, 'Nueva persona en tu grupo',
            format('%s entró a tu grupo del nivel %s como %s.', v_e.nombre_usuario, v_nivel, public.nombre_posicion(v_pos)));
        end if;
        v_n := v_n + 1;

      elsif v_primero and exists (
          -- 3) Nivel 1: hay algún lugar de regalador libre en su red (derrame)
          select 1
          from public.posiciones p
          join public.grupos g on g.id = p.grupo_id and g.estado = 'activo' and g.red_id = v_e.red_id
          join public.posiciones c on c.grupo_id = p.grupo_id and c.posicion = p.cuelga_de and c.user_id is not null
          where p.nivel_id = v_e.nivel_id and p.user_id is null and p.posicion like 'regalador%') then
        delete from public.lista_espera where user_id = v_e.user_id and nivel_id = v_e.nivel_id;
        v_res := public.participar_usuario(v_e.user_id, v_e.nivel_id);
        if v_res ->> 'resultado' = 'colocado' then
          perform public.notificar(v_e.user_id, 'Saliste de la lista de espera',
            format('Se liberó un lugar: ya estás en el nivel %s. Ya corre tu plazo para hacer la tarea.', v_nivel));
          v_n := v_n + 1;
        end if;
      end if;
    exception when others then
      -- Una persona con problema no frena a las demás
      perform public.notificar_admins('No se pudo sacar a alguien de la lista de espera',
        format('%s (nivel %s): %s. Asígnalo en Administración → Lista de espera.', v_e.nombre_usuario, v_nivel, sqlerrm));
    end;
  end loop;
  return v_n;
end;
$$;

-- Trigger (38) redefinido: revisa la lista de espera del nivel, en TODOS los niveles
create or replace function public.llenar_desde_espera()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (select 1 from public.grupos where id = new.grupo_id and estado = 'activo')
     and exists (select 1 from public.lista_espera where nivel_id = new.nivel_id) then
    perform public.procesar_lista_espera(new.nivel_id);
  end if;
  return null;
exception when others then
  perform public.notificar_admins('No se pudo revisar la lista de espera', sqlerrm);
  return null;
end;
$$;

drop trigger if exists posiciones_llenar_desde_espera on public.posiciones;
create constraint trigger posiciones_llenar_desde_espera
  after insert or update of user_id on public.posiciones
  deferrable initially deferred
  for each row
  when ((new.posicion in ('recibidor', 'constructor_1', 'constructor_2') and new.user_id is not null)
        or (new.posicion like 'regalador%' and new.user_id is null))
  execute function public.llenar_desde_espera();

-- Botón del administrador
create or replace function public.admin_procesar_espera()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede revisar la lista de espera.';
  end if;
  return public.procesar_lista_espera(null);
end;
$$;

revoke execute on function public.procesar_lista_espera(integer) from public, anon, authenticated;
revoke execute on function public.llenar_desde_espera()          from public, anon, authenticated;
revoke execute on function public.admin_procesar_espera()        from public, anon;
grant  execute on function public.admin_procesar_espera()        to authenticated;

-- Cada 5 minutos con pg_cron
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('siembra-lista-espera', '*/5 * * * *', 'select public.procesar_lista_espera(null);');
    raise notice 'Tarea pg_cron "siembra-lista-espera" programada cada 5 minutos.';
  else
    raise notice 'pg_cron NO está activado: la lista se revisará al liberarse lugares y con el botón del admin.';
  end if;
end;
$$;

notify pgrst, 'reload schema';

-- Revisión ahora mismo (ubica a todos los que ya tienen lugar)
select public.procesar_lista_espera(null) as ubicados_ahora;

-- INFORME: quién sigue esperando y por qué (dónde está su patrocinador en ese nivel)
select public.socio_de(pe.id) as socio, pe.nombre_usuario as en_espera, n.nombre as nivel,
       pat.nombre_usuario as patrocinador,
       coalesce((select public.nombre_posicion(p.posicion) from public.posiciones p
                 join public.grupos g on g.id = p.grupo_id and g.estado = 'activo'
                 where p.user_id = pe.invitado_por and p.nivel_id = e.nivel_id limit 1),
                'no está en ese nivel') as patrocinador_esta_de,
       e.creado_en as esperando_desde
from public.lista_espera e
join public.perfiles pe on pe.id = e.user_id
join public.niveles n on n.id = e.nivel_id
left join public.perfiles pat on pat.id = pe.invitado_por
order by n.orden, e.creado_en;
