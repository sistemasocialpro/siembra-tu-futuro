-- =====================================================================
-- Sistema Siembra tu Futuro — 37_fundador_sube_solo.sql
-- Ejecutar DESPUÉS de 36_redes.sql. Se puede volver a ejecutar sin problema.
--
-- EL FUNDADOR DE CADA RED Y SUS 2 REFERIDOS DIRECTOS SUBEN SOLOS AL NIVEL SIGUIENTE
--   Fundador de una red = marcado como fundador y, además, es el que figura en la tarjeta Redes
--   (redes.fundador_id) o el socio 001 de su red. Hoy: uno en la red A y uno en la red B.
--
--   * FUNDADOR: cuando recibe sus 4 tareas y completa un nivel, el sistema lo coloca solo en el
--     CENTRO (recibidor) de un grupo nuevo del nivel siguiente, en su misma red.
--   * SUS 2 REFERIDOS DIRECTOS (referidos activos del fundador): cuando ellos también reciben sus
--     4 tareas y completan el nivel, el sistema los coloca solos como CONSTRUCTOR debajo del
--     fundador en el nivel siguiente (Constructor 1 o 2, el que esté libre). Entran con su reloj
--     de días para invitar, igual que si hubieran tocado Participar. Si el fundador todavía no
--     está en ese nivel o sus 2 lugares de constructor ya están ocupados, no se hace nada y la
--     persona toca Participar como siempre.
--   * Solo la primera vez que completan ese nivel (al repetir un nivel no se mueven).
--   * Si ya tienen posición o están en lista de espera en el nivel siguiente, no se hace nada.
--   * Si algo falla, NO frena la aprobación de la tarea ni el ascenso: la persona puede tocar
--     "Participar" como antes y se avisa al administrador.
--   * Corre al final de la aprobación (trigger diferido), después de que el grupo se divide.
--   Todos los demás siguen igual: tocan Participar.
-- =====================================================================

-- ¿Es el fundador de su red?
create or replace function public.es_fundador_de_red(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.perfiles pe
    where pe.id = p_user_id and pe.es_fundador
      and (pe.numero_red = 1 or exists (select 1 from public.redes r where r.fundador_id = pe.id)));
$$;

create or replace function public.fundador_sube_solo()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pe       public.perfiles;
  v_fundador boolean;
  v_sig      integer;
  v_nombre   text;
  v_res      jsonb;
begin
  select * into v_pe from public.perfiles where id = new.user_id;
  if not found then
    return null;
  end if;

  v_fundador := public.es_fundador_de_red(new.user_id);
  -- Solo el fundador de la red o uno de sus referidos directos activos
  if not v_fundador
     and not (v_pe.invitado_por is not null and v_pe.referido_estado = 'activo'
              and public.es_fundador_de_red(v_pe.invitado_por)) then
    return null;
  end if;

  -- Solo la primera vez que completa este nivel (no en repeticiones)
  if (select count(*) from public.ciclos_completados where user_id = new.user_id and nivel_id = new.nivel_id) > 1 then
    return null;
  end if;

  v_sig := public.nivel_siguiente(new.nivel_id);
  if v_sig is null then
    return null;   -- era el último nivel
  end if;
  if exists (select 1 from public.posiciones where user_id = new.user_id and nivel_id = v_sig)
     or exists (select 1 from public.lista_espera where user_id = new.user_id and nivel_id = v_sig)
     or exists (select 1 from public.ciclos_completados where user_id = new.user_id and nivel_id = v_sig) then
    return null;
  end if;

  -- Referido directo: solo si el fundador ya es recibidor en ese nivel y tiene un constructor libre
  -- (así nunca queda en lista de espera por esta vía)
  if not v_fundador and not exists (
      select 1
      from public.posiciones r
      join public.grupos g on g.id = r.grupo_id and g.estado = 'activo'
      join public.posiciones c on c.grupo_id = r.grupo_id and c.posicion in ('constructor_1', 'constructor_2') and c.user_id is null
      where r.user_id = v_pe.invitado_por and r.nivel_id = v_sig and r.posicion = 'recibidor') then
    return null;
  end if;

  select nombre into v_nombre from public.niveles where id = v_sig;
  begin
    v_res := public.participar_usuario(new.user_id, v_sig);
    if v_res ->> 'resultado' = 'colocado' then
      if v_fundador then
        perform public.notificar(new.user_id, 'Subiste al nivel ' || v_nombre,
          format('Como fundador pasaste directo al nivel %s: ya eres el recibidor (centro) de tu grupo nuevo. No tienes que tocar Participar.', v_nombre));
      else
        perform public.notificar(new.user_id, 'Subiste al nivel ' || v_nombre,
          format('Pasaste directo al nivel %s como %s debajo de %s. No tienes que tocar Participar. Ya corre tu plazo para invitar a 2 personas.',
                 v_nombre, public.nombre_posicion(v_res ->> 'posicion'),
                 (select nombre_usuario from public.perfiles where id = v_pe.invitado_por)));
      end if;
    elsif v_res ->> 'resultado' = 'lista_espera' then
      -- No debería pasar (se revisó antes); por si acaso se avisa al admin
      perform public.notificar_admins('Subida automática en lista de espera',
        format('%s completó un nivel y quedó en lista de espera del nivel %s.', v_pe.nombre_usuario, v_nombre));
    end if;
  exception when others then
    perform public.notificar_admins('No se pudo subir solo',
      format('%s completó un nivel pero no se pudo colocar solo en el nivel %s (%s). Puede tocar Participar en Niveles.',
             v_pe.nombre_usuario, v_nombre, sqlerrm));
  end;
  return null;
end;
$$;

-- Diferido: corre al final de la aprobación, cuando el grupo ya se dividió
drop trigger if exists ciclos_fundador_sube_solo on public.ciclos_completados;
create constraint trigger ciclos_fundador_sube_solo
  after insert on public.ciclos_completados
  deferrable initially deferred
  for each row execute function public.fundador_sube_solo();

revoke execute on function public.es_fundador_de_red(uuid) from public, anon, authenticated;
revoke execute on function public.fundador_sube_solo()     from public, anon, authenticated;

notify pgrst, 'reload schema';
