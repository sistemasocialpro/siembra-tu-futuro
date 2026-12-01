-- =====================================================================
-- Sistema Siembra tu Futuro — 38_todos_regaladores.sql
-- Ejecutar DESPUÉS de 37_fundador_sube_solo.sql. Se puede volver a ejecutar sin problema.
-- Si re-ejecutas 36, vuelve a ejecutar este archivo después (redefine participar_usuario).
--
-- EN TODOS LOS NIVELES SE ENTRA COMO REGALADOR
--   NIVEL 1: igual que antes (debajo del patrocinador si es constructor; si no, otro regalador
--   libre de su grupo; si no, derrame en su red; si no, lista de espera).
--   NIVEL 2 EN ADELANTE: la persona entra SOLO como regalador DEBAJO DE SU PATROCINADOR, si su
--   patrocinador es constructor en ese nivel y tiene un lugar libre. Si no, queda en LISTA DE
--   ESPERA (sin derrame). Ya no se entra directo como constructor porque el patrocinador sea
--   recibidor: los constructores salen solo de los regaladores que suben dentro del grupo.
--   ENTRADA AUTOMÁTICA DESDE LA ESPERA: apenas su patrocinador queda de constructor en ese nivel
--   (o se libera un lugar de regalador debajo de él), la persona en espera entra sola ahí, por
--   orden de llegada (trigger diferido posiciones_llenar_desde_espera).
--   El administrador puede ubicar a cualquiera de la lista de espera donde quiera (Administración
--   → Lista de espera → Asignar), dentro de su red.
--   Un regalador solo se pone debajo de un constructor que ya está ocupado.
--
-- EXCEPCIONES (no cambian)
--   * El fundador (marcado como fundador): desde el nivel 2 crea su grupo nuevo y queda en el centro.
--   * Los 2 referidos directos activos del fundador de la red (hoy 002 y 003): si su fundador es
--     recibidor en ese nivel, entran como constructores debajo de él (lo usa el 37 para que
--     suban solos).
-- =====================================================================

create or replace function public.participar_usuario(p_user_id uuid, p_nivel_id integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_yo        uuid := p_user_id;
  v_nivel     public.niveles;
  v_perfil    public.perfiles;
  v_pos_inv   public.posiciones;
  v_libre     public.posiciones;
  v_grupo     uuid;
  v_recibidor uuid;
  v_primero   boolean;
  v_derrame   boolean := false;
  v_cand      record;
  v_sin_pat   boolean;
  v_ref_fund  boolean;   -- (38) referido directo activo del fundador de la red
begin
  if v_yo is null then
    raise exception 'Debes iniciar sesión.';
  end if;

  select * into v_nivel from public.niveles where id = p_nivel_id;
  if not found then
    raise exception 'El nivel elegido no existe.';
  end if;

  -- Bloquea mi perfil: evita que un doble toque me coloque dos veces
  select * into v_perfil from public.perfiles where id = v_yo for update;
  if not found then
    raise exception 'No se encontró tu perfil.';
  end if;

  -- En espera o eliminado: no sigue a su patrocinador; entra por derrame
  v_sin_pat := v_perfil.invitado_por is not null and v_perfil.referido_estado in ('reserva', 'eliminado');
  v_primero := public.nivel_anterior(p_nivel_id) is null;
  -- (38) Solo los referidos directos activos del fundador de la red pueden entrar como constructores
  v_ref_fund := not v_primero and not v_sin_pat and v_perfil.invitado_por is not null
                and v_perfil.referido_estado = 'activo'
                and public.es_fundador_de_red(v_perfil.invitado_por);

  if exists (select 1 from public.posiciones where user_id = v_yo and nivel_id = p_nivel_id) then
    raise exception 'Ya tienes una posición en este nivel.';
  end if;
  if exists (select 1 from public.lista_espera where user_id = v_yo and nivel_id = p_nivel_id) then
    raise exception 'Ya estás en la lista de espera de este nivel.';
  end if;
  if exists (select 1 from public.ciclos_completados where user_id = v_yo and nivel_id = p_nivel_id) then
    raise exception 'Ya completaste este nivel. Para volver a entrar usa "Repetir con mi equipo" en Niveles.';
  end if;
  if not public.nivel_habilitado(v_yo, p_nivel_id) then
    raise exception 'Este nivel todavía no está habilitado para ti. Primero completa el nivel anterior.';
  end if;

  if not v_primero and v_perfil.es_fundador then
    -- Fundador: crea su propio grupo como recibidor
    v_grupo := public.crear_grupo_vacio(p_nivel_id);
    select * into v_libre from public.posiciones where grupo_id = v_grupo and posicion = 'recibidor';
  else
    if not v_sin_pat and v_perfil.invitado_por is not null then
      select po.* into v_pos_inv
      from public.posiciones po
      join public.grupos g on g.id = po.grupo_id and g.estado = 'activo'
      where po.user_id = v_perfil.invitado_por and po.nivel_id = p_nivel_id
      limit 1;

      if v_pos_inv.id is not null then
        if v_ref_fund and v_pos_inv.posicion = 'recibidor' then
          -- (38) Referido directo del fundador: constructor debajo de él
          select p.* into v_libre
          from public.posiciones p
          where p.grupo_id = v_pos_inv.grupo_id
            and p.user_id is null
            and p.posicion in ('constructor_1', 'constructor_2')
          order by p.posicion
          limit 1
          for update skip locked;
        end if;

        if v_libre.id is null and v_primero then
          -- Nivel 1 (igual que antes): primero debajo del patrocinador (si es constructor); si no,
          -- el primero libre de su grupo que no guarde otro constructor para sus referidos.
          -- (38) Siempre debajo de un constructor ocupado.
          select p.* into v_libre
          from public.posiciones p
          where p.grupo_id = v_pos_inv.grupo_id
            and p.user_id is null
            and p.posicion like 'regalador%'
            and exists (select 1 from public.posiciones c
                        where c.grupo_id = p.grupo_id and c.posicion = p.cuelga_de and c.user_id is not null)
            and (p.cuelga_de = v_pos_inv.posicion or not public.lugar_guardado(p.grupo_id, p.cuelga_de))
          order by (p.cuelga_de = v_pos_inv.posicion) desc,
                   array_position(array['regalador_1', 'regalador_2', 'regalador_3', 'regalador_4'], p.posicion)
          limit 1
          for update skip locked;
        elsif v_libre.id is null and v_pos_inv.posicion like 'constructor%' then
          -- (38) Nivel 2 en adelante: SOLO regalador debajo de su patrocinador constructor
          select p.* into v_libre
          from public.posiciones p
          where p.grupo_id = v_pos_inv.grupo_id
            and p.user_id is null
            and p.cuelga_de = v_pos_inv.posicion
          order by p.posicion
          limit 1
          for update skip locked;
        end if;
      end if;
    end if;

    -- Derrame en el nivel 1 (21): 0 = constructor con plazo vencido; 1 = constructor que no
    -- espera referidos; 2 = al final, los lugares que un constructor guarda para sus referidos.
    -- Lista sin bloquear y después bloqueo de UNA casilla con FOR UPDATE SKIP LOCKED.
    -- (38) Del nivel 2 en adelante NO hay derrame: se queda en lista de espera.
    if v_libre.id is null and v_primero then
      for v_cand in
        select lib.id
        from public.grupos g
        cross join lateral (
          select p.id, p.posicion,
                 c.user_id as c_user, c.estado as c_estado, c.ascendido_en as c_ascendido, c.nivel_id as c_nivel
          from public.posiciones p
          join public.posiciones c
            on c.grupo_id = p.grupo_id and c.posicion = p.cuelga_de and c.user_id is not null
          where p.grupo_id = g.id and p.user_id is null and p.posicion like 'regalador%'
          offset 0
        ) lib
        where g.nivel_id = p_nivel_id and g.estado = 'activo'
          and g.red_id = v_perfil.red_id   -- (36) solo grupos de mi red
        order by case
                   when lib.c_estado = 'plazo_vencido' then 0
                   when lib.c_ascendido is null
                     or public.contar_invitados(lib.c_user, lib.c_nivel) >= 2 then 1
                   else 2
                 end,
                 g.creado_en, g.id, lib.posicion
      loop
        select p.* into v_libre
        from public.posiciones p
        where p.id = v_cand.id and p.user_id is null
        for update skip locked;
        exit when v_libre.id is not null;
      end loop;
      v_derrame := v_libre.id is not null;
    end if;
  end if;

  if v_libre.id is null then
    insert into public.lista_espera (user_id, nivel_id) values (v_yo, p_nivel_id);
    perform public.notificar(v_yo, 'Estás en lista de espera',
      case when v_primero
           then format('No hay un lugar libre para ti en el nivel %s. El administrador te asignará un lugar.', v_nivel.nombre)
           else format('Todavía no hay un lugar de regalador para ti debajo de tu patrocinador en el nivel %s. Entrarás solo apenas se libere ese lugar, o el administrador te ubicará.', v_nivel.nombre)
      end);
    perform public.notificar_admins('Nueva persona en lista de espera',
      format('%s tocó Participar en el nivel %s y quedó en lista de espera.', v_perfil.nombre_usuario, v_nivel.nombre));
    return jsonb_build_object('resultado', 'lista_espera', 'nivel_id', p_nivel_id, 'nivel', v_nivel.nombre);
  end if;

  perform public.ocupar_posicion(v_libre.id, v_yo, true);

  if v_sin_pat then
    update public.perfiles set referido_estado = 'derrame', reserva_desde = null where id = v_yo;
    if v_perfil.referido_estado = 'reserva' then
      perform public.notificar(v_perfil.invitado_por, 'Una persona dejó tu lista de espera',
        format('%s entró por derrame y ya no está en tu lista de espera.', v_perfil.nombre_usuario));
    end if;
  end if;

  perform public.notificar_lugar(v_yo, v_libre.posicion, v_nivel.nombre,
    case when v_libre.posicion = 'recibidor'
         then format('Como fundador creaste un grupo nuevo en el nivel %s y eres su recibidor.', v_nivel.nombre)
         else format('Ocupas la posición %s en el nivel %s.', public.nombre_posicion(v_libre.posicion), v_nivel.nombre)
    end);

  v_recibidor := public.recibidor_de_grupo(v_libre.grupo_id);
  if v_recibidor is not null and v_recibidor <> v_yo then
    perform public.notificar(v_recibidor, 'Nueva persona en tu grupo',
      format('%s entró a tu grupo del nivel %s como %s.',
             v_perfil.nombre_usuario, v_nivel.nombre, public.nombre_posicion(v_libre.posicion)));
  end if;

  return jsonb_build_object('resultado', 'colocado', 'nivel_id', p_nivel_id, 'nivel', v_nivel.nombre,
                            'grupo_id', v_libre.grupo_id, 'posicion', v_libre.posicion, 'derrame', v_derrame);
end;
$$;

-- =====================================================================
-- ENTRADA AUTOMÁTICA DESDE LA LISTA DE ESPERA (nivel 2 en adelante)
-- Cuando alguien queda de constructor en un grupo activo (sube, entra o lo pone el admin), o se
-- libera un lugar de regalador debajo de un constructor, sus referidos que esperan en ese nivel
-- entran solos como regaladores debajo de él, por orden de llegada.
-- Diferido: corre al final de la acción (después de que el grupo se divide o se reacomoda).
-- Si algo falla, no frena la acción: se avisa al administrador.
-- =====================================================================
create or replace function public.llenar_desde_espera()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cons   record;
  v_esp    record;
  v_slot   uuid;
  v_pos    text;
  v_nivel  text;
  v_rec    uuid;
begin
  if public.nivel_anterior(new.nivel_id) is null then
    return null;   -- el nivel 1 sigue con su derrame
  end if;
  if not exists (select 1 from public.grupos where id = new.grupo_id and estado = 'activo') then
    return null;
  end if;
  select nombre into v_nivel from public.niveles where id = new.nivel_id;

  begin
    -- El constructor de esta casilla (si es constructor) o el que está arriba (si es regalador)
    for v_cons in
      select c.posicion, c.user_id
      from public.posiciones c
      where c.grupo_id = new.grupo_id and c.posicion like 'constructor%' and c.user_id is not null
        and (c.posicion = new.posicion or c.posicion = new.cuelga_de)
    loop
      for v_esp in
        select e.user_id, pe.nombre_usuario
        from public.lista_espera e
        join public.perfiles pe on pe.id = e.user_id
        where e.nivel_id = new.nivel_id
          and pe.invitado_por = v_cons.user_id
          and pe.referido_estado not in ('reserva', 'eliminado')
          and not exists (select 1 from public.posiciones x where x.user_id = e.user_id and x.nivel_id = new.nivel_id)
        order by e.creado_en
      loop
        v_slot := null;
        select p.id, p.posicion into v_slot, v_pos
        from public.posiciones p
        where p.grupo_id = new.grupo_id and p.cuelga_de = v_cons.posicion and p.user_id is null
        order by p.posicion
        limit 1
        for update skip locked;
        exit when v_slot is null;

        perform public.ocupar_posicion(v_slot, v_esp.user_id, true);   -- también lo saca de la lista de espera
        perform public.notificar_lugar(v_esp.user_id, v_pos, v_nivel,
          format('Se liberó tu lugar: ya ocupas la posición %s en el nivel %s, debajo de tu patrocinador. Ya corre tu plazo para hacer la tarea.',
                 public.nombre_posicion(v_pos), v_nivel));
        v_rec := public.recibidor_de_grupo(new.grupo_id);
        if v_rec is not null then
          perform public.notificar(v_rec, 'Nueva persona en tu grupo',
            format('%s entró a tu grupo del nivel %s como %s.', v_esp.nombre_usuario, v_nivel, public.nombre_posicion(v_pos)));
        end if;
      end loop;
    end loop;
  exception when others then
    perform public.notificar_admins('No se pudo sacar a alguien de la lista de espera',
      format('Se liberó un lugar en el nivel %s pero no se pudo ubicar solo a quien esperaba (%s). Asígnalo en Administración → Lista de espera.',
             v_nivel, sqlerrm));
  end;
  return null;
end;
$$;

drop trigger if exists posiciones_llenar_desde_espera on public.posiciones;
create constraint trigger posiciones_llenar_desde_espera
  after insert or update of user_id on public.posiciones
  deferrable initially deferred
  for each row
  when ((new.posicion like 'constructor%' and new.user_id is not null)
        or (new.posicion like 'regalador%' and new.user_id is null))
  execute function public.llenar_desde_espera();

revoke execute on function public.llenar_desde_espera()             from public, anon, authenticated;
revoke execute on function public.participar_usuario(uuid, integer) from public, anon, authenticated;

notify pgrst, 'reload schema';
