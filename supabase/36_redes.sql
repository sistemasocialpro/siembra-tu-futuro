-- =====================================================================
-- Sistema Siembra tu Futuro — 36_redes.sql
-- Ejecutar DESPUÉS de 35_seguridad.sql. Se puede volver a ejecutar sin problema.
-- Si re-ejecutas 15, 25, 26, 30 o 32, vuelve a ejecutar este archivo después.
--
-- VARIAS REDES INDEPENDIENTES (A, B, C...)
--   * Tabla public.redes. La red que ya existe pasa a ser la RED A.
--   * Cada persona pertenece a una red (perfiles.red_id) y tiene un número dentro de ella
--     (perfiles.numero_red). Su NÚMERO DE SOCIO es letra + número: A001, A002...
--     En la red A es el mismo N.º de socio de hoy (socio 026 -> A026).
--     El número de socio SOLO lo ve el administrador.
--   * El CÓDIGO DE INVITACIÓN NO CAMBIA: sigue siendo al azar (ej. 4K8D87UA), para que nadie
--     pueda deducir números. Los links que ya se compartieron siguen igual.
--   * Quien se registra con un link entra a la red de quien lo invitó y recibe el siguiente
--     número de socio de esa red (B002, B003...). Los números nunca se reutilizan.
--   * Cada grupo es de una red (grupos.red_id). Un grupo vacío toma la red de la primera
--     persona que entra. Un TRIGGER impide poner en una casilla a alguien de otra red, venga
--     de donde venga (participar, derrame, ascenso, repetir, reserva, admin): es el seguro final.
--   * El derrame (Participar y Repetir) solo busca lugares libres en grupos de la misma red.
--   * El patrocinador siempre es de la misma red (trigger).
--   * Solo el admin crea redes (admin_nueva_red) y mueve personas de red (admin_mover_de_red).
--     La red y el número de socio solo cambian dentro de esas funciones.
--
-- Antes de cambiar nada guarda una copia de perfiles y grupos en *_respaldo_36.
-- =====================================================================

-- =====================================================================
-- 0. RESPALDO (solo la primera vez)
-- =====================================================================
do $$
declare
  t text;
begin
  foreach t in array array['perfiles', 'grupos'] loop
    if to_regclass('public.' || t || '_respaldo_36') is null then
      execute format('create table public.%I as table public.%I', t || '_respaldo_36', t);
      execute format('alter table public.%I enable row level security', t || '_respaldo_36');
      execute format('revoke all on table public.%I from anon, authenticated', t || '_respaldo_36');
    end if;
  end loop;
end;
$$;

-- =====================================================================
-- 1. TABLA DE REDES
-- =====================================================================
create table if not exists public.redes (
  id             integer generated always as identity primary key,
  numero         integer not null unique check (numero >= 1),            -- 1 = A, 2 = B, ... 27 = AA
  letra          text    not null unique check (letra ~ '^[A-Z]{1,2}$'),
  fundador_id    uuid    references public.perfiles (id) on delete set null,
  ultimo_numero  integer not null default 0 check (ultimo_numero >= 0),  -- último número de socio entregado
  clave_fundador text    unique check (clave_fundador ~ '^[A-Z0-9]{8}$'), -- link de alta del fundador (se borra al usarse)
  creado_en      timestamptz not null default now(),
  creado_por     uuid
);
alter table public.redes enable row level security;
revoke all on table public.redes from anon, authenticated;
-- Se lee con admin_redes(); nadie escribe la tabla directamente.

-- Letra de la red: 1 -> A ... 26 -> Z, 27 -> AA, 28 -> AB ...
create or replace function public.letra_red(p_numero integer)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_n integer := p_numero;
  v   text := '';
begin
  if p_numero is null or p_numero < 1 then
    return null;
  end if;
  while v_n > 0 loop
    v := chr(65 + (v_n - 1) % 26) || v;
    v_n := (v_n - 1) / 26;
  end loop;
  return v;
end;
$$;

-- Número de socio: letra + número con al menos 3 cifras (A001, A999, A1000)
create or replace function public.socio_de_red(p_letra text, p_numero integer)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when p_letra is null or p_numero is null then null
              else p_letra || case when p_numero < 1000 then lpad(p_numero::text, 3, '0') else p_numero::text end
         end;
$$;

insert into public.redes (numero, letra) values (1, 'A') on conflict (letra) do nothing;

-- =====================================================================
-- 2. COLUMNAS NUEVAS Y MIGRACIÓN A LA RED A (el código de invitación no se toca)
-- =====================================================================
do $$
declare
  v_a        integer;
  v_seq      integer;
  v_max      integer;
  v_nuevo_gr boolean;
begin
  select id into v_a from public.redes where letra = 'A';

  alter table public.perfiles add column if not exists red_id integer references public.redes (id);
  alter table public.perfiles add column if not exists numero_red integer;

  v_nuevo_gr := not exists (select 1 from information_schema.columns
                            where table_schema = 'public' and table_name = 'grupos' and column_name = 'red_id');
  alter table public.grupos add column if not exists red_id integer references public.redes (id);

  if exists (select 1 from public.perfiles where red_id is null) then
    -- Red A con el mismo número de socio (026 -> A026)
    update public.perfiles set red_id = v_a, numero_red = numero
     where red_id is null and numero is not null;

    -- Por si alguien no tuviera número de socio (no debería pasar)
    select coalesce(max(numero_red), 0) into v_max from public.perfiles where red_id = v_a;
    update public.perfiles pe
       set red_id = v_a, numero_red = v_max + x.n
      from (select id, row_number() over (order by creado_en, id) as n
            from public.perfiles where red_id is null) x
     where pe.id = x.id;

    -- El contador de la red A sigue después del número de socio más alto que se entregó
    -- (también los de cuentas ya borradas: los números no se reutilizan)
    select case when is_called then last_value else 0 end into v_seq from public.perfiles_numero_seq;
    update public.redes
       set ultimo_numero = greatest(ultimo_numero, coalesce(v_seq, 0),
                                    (select coalesce(max(numero_red), 0) from public.perfiles where red_id = v_a))
     where id = v_a;
  end if;

  -- Fundador de la red A: el fundador más antiguo
  update public.redes r
     set fundador_id = (select id from public.perfiles where red_id = v_a and es_fundador
                        order by numero_red limit 1)
   where r.id = v_a and r.fundador_id is null;

  -- La primera vez, todos los grupos que ya existen son de la red A
  if v_nuevo_gr then
    update public.grupos set red_id = v_a where red_id is null;
  end if;
end;
$$;

-- Grupos sin red con gente adentro toman la red de su gente (re-ejecución segura)
update public.grupos g
   set red_id = (select pe.red_id from public.posiciones p join public.perfiles pe on pe.id = p.user_id
                 where p.grupo_id = g.id order by p.posicion limit 1)
 where g.red_id is null
   and exists (select 1 from public.posiciones p where p.grupo_id = g.id and p.user_id is not null);

alter table public.perfiles alter column red_id set not null;
alter table public.perfiles alter column numero_red set not null;
create unique index if not exists perfiles_red_numero_uk on public.perfiles (red_id, numero_red);
create index if not exists perfiles_red_idx on public.perfiles (red_id);
create index if not exists grupos_red_nivel_idx on public.grupos (red_id, nivel_id, estado);

-- Número de socio de una persona (A026). Va aquí: necesita las columnas nuevas.
create or replace function public.socio_de(p_user_id uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select public.socio_de_red(r.letra, pe.numero_red)
  from public.perfiles pe join public.redes r on r.id = pe.red_id
  where pe.id = p_user_id;
$$;

-- =====================================================================
-- 3. LINK DE ALTA DEL FUNDADOR DE UNA RED NUEVA (mismo formato que un código: 8 caracteres)
-- =====================================================================
-- Nombre de quien invita (pantalla de registro). Con el link de alta de un fundador
-- devuelve "Administración".
create or replace function public.usuario_por_codigo(p_codigo text)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select p.nombre_usuario from public.perfiles p where p.codigo_invitacion = upper(trim(coalesce(p_codigo, '')))),
    (select 'Administración' from public.redes r
     where r.fundador_id is null and r.clave_fundador = upper(trim(coalesce(p_codigo, '')))));
$$;

create or replace function public.referido_disponible(p_codigo text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.perfiles p where p.codigo_invitacion = upper(trim(coalesce(p_codigo, ''))))
      or exists (select 1 from public.redes r
                 where r.fundador_id is null and r.clave_fundador = upper(trim(coalesce(p_codigo, ''))));
$$;

-- =====================================================================
-- 4. ALTA: RED Y NÚMERO DE SOCIO DE CADA PERSONA NUEVA
-- =====================================================================
-- (15) redefinido: acepta también el link de alta de un fundador. Lo demás, igual.
create or replace function public.crear_perfil_nuevo_usuario()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_meta      jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_usuario   text  := lower(trim(coalesce(v_meta ->> 'nombre_usuario', '')));
  v_nombre    text  := regexp_replace(trim(coalesce(v_meta ->> 'nombre_completo', '')), '\s+', ' ', 'g');
  v_pais      text  := nullif(trim(coalesce(v_meta ->> 'pais', '')), '');
  v_wa_texto  text  := trim(coalesce(v_meta ->> 'whatsapp', ''));
  v_whatsapp  text;
  v_acepta    boolean := coalesce(v_meta ->> 'acepta_whatsapp_visible', '') = 'true';
  v_ref       text  := upper(trim(coalesce(v_meta ->> 'codigo_ref', '')));
  v_invitador uuid;
  v_red_alta  integer;   -- link de alta del fundador de una red nueva
begin
  -- (15) Cuenta de administrador: entra a la tabla administradores y NO se le crea perfil
  if exists (select 1 from public.administradores_correos c where c.email = lower(trim(coalesce(new.email, '')))) then
    insert into public.administradores (user_id) values (new.id) on conflict (user_id) do nothing;
    return new;
  end if;

  if v_usuario !~ '^[a-z0-9_]{3,20}$' then
    v_usuario := 'u_' || substr(replace(new.id::text, '-', ''), 1, 12);
  end if;
  if char_length(v_nombre) not between 3 and 80 then
    v_nombre := null;
  end if;
  if v_pais is not null and char_length(v_pais) not between 2 and 60 then
    v_pais := null;
  end if;

  if v_wa_texto <> '' then
    v_whatsapp := public.normalizar_whatsapp(v_wa_texto, coalesce(v_pais, 'Ecuador'));
    if v_whatsapp is null then
      raise exception 'El WhatsApp no es válido. Para Ecuador escribe, por ejemplo, 0999999999. Para otros países usa + y el código de país.'
        using errcode = 'P0001';
    end if;
  end if;

  if v_ref <> '' then
    select p.id into v_invitador from public.perfiles p where p.codigo_invitacion = v_ref;
    if v_invitador is null then
      select r.id into v_red_alta from public.redes r
      where r.fundador_id is null and r.clave_fundador = v_ref
      for update;
    end if;
  end if;

  -- Sin link válido no hay registro mientras el interruptor esté en 1 (12)
  if v_invitador is null and v_red_alta is null and public.registro_exige_link() then
    raise exception 'Para registrarte necesitas el link de invitación de alguien de la comunidad.'
      using errcode = 'P0001';
  end if;

  -- El límite de 2 referidos lo aplica el trigger perfiles_limitar_referidos (10).
  -- La red y el número de socio los pone el trigger perfiles_asignar_red (36).
  insert into public.perfiles
    (id, nombre_usuario, codigo_invitacion, invitado_por, nombre_completo, whatsapp, pais, acepta_whatsapp_visible,
     red_id, es_fundador)
  values
    (new.id, v_usuario, public.generar_codigo_invitacion(), v_invitador, v_nombre, v_whatsapp, v_pais, v_acepta,
     v_red_alta, v_red_alta is not null);

  if v_red_alta is not null then
    update public.redes set fundador_id = new.id, clave_fundador = null where id = v_red_alta;
    perform public.notificar_admins('Fundador registrado',
      format('%s se registró con el link de fundador y es el socio %s.', v_usuario, public.socio_de(new.id)));
  end if;

  return new;
end;
$$;

-- Antes de guardar un perfil nuevo: red de su patrocinador (o la indicada) y el número de socio
-- siguiente de esa red. Bloquea la fila de la red: dos altas a la vez no reciben el mismo número.
create or replace function public.perfiles_asignar_red()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_red_pat integer;
  v_n       integer;
begin
  if new.invitado_por is not null then
    select red_id into v_red_pat from public.perfiles where id = new.invitado_por;
    if new.red_id is null then
      new.red_id := v_red_pat;
    elsif new.red_id is distinct from v_red_pat then
      raise exception 'La persona y su patrocinador deben ser de la misma red.';
    end if;
  end if;
  if new.red_id is null then
    -- Sin patrocinador (registro sin link permitido por el admin): red A
    select id into new.red_id from public.redes order by numero limit 1;
  end if;

  update public.redes set ultimo_numero = ultimo_numero + 1 where id = new.red_id
  returning ultimo_numero into v_n;
  if v_n is null then
    raise exception 'La red elegida no existe.';
  end if;
  new.numero_red := v_n;
  return new;
end;
$$;

drop trigger if exists perfiles_asignar_red on public.perfiles;
create trigger perfiles_asignar_red
  before insert on public.perfiles
  for each row execute function public.perfiles_asignar_red();

-- Después: la red y el número de socio solo cambian con admin_mover_de_red; el patrocinador
-- siempre es de la misma red (también si el admin lo cambia con admin_cambiar_patrocinador).
create or replace function public.perfiles_controlar_red()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (new.red_id is distinct from old.red_id or new.numero_red is distinct from old.numero_red)
     and coalesce(current_setting('siembra.mover_red', true), '') <> 'si' then
    raise exception 'La red y el número de socio solo los cambia el administrador con "Mover de red".';
  end if;
  if new.invitado_por is not null
     and (new.invitado_por is distinct from old.invitado_por or new.red_id is distinct from old.red_id)
     and (select red_id from public.perfiles where id = new.invitado_por) is distinct from new.red_id then
    raise exception 'El patrocinador debe ser de la misma red. Para pasar a alguien a otra red usa "Mover de red".';
  end if;
  return new;
end;
$$;

drop trigger if exists perfiles_controlar_red on public.perfiles;
create trigger perfiles_controlar_red
  before update of red_id, numero_red, invitado_por on public.perfiles
  for each row execute function public.perfiles_controlar_red();

-- =====================================================================
-- 5. SEGURO FINAL: NUNCA SE MEZCLAN REDES EN UN GRUPO
-- =====================================================================
create or replace function public.posiciones_misma_red()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_red_user  integer;
  v_red_grupo integer;
begin
  if new.user_id is null then
    return new;
  end if;
  if tg_op = 'UPDATE' and new.user_id is not distinct from old.user_id and new.grupo_id is not distinct from old.grupo_id then
    return new;
  end if;

  select red_id into v_red_user from public.perfiles where id = new.user_id;
  select red_id into v_red_grupo from public.grupos where id = new.grupo_id;

  if v_red_grupo is null then
    -- Grupo vacío sin red: toma la red de la primera persona que entra
    update public.grupos set red_id = v_red_user where id = new.grupo_id and red_id is null;
    select red_id into v_red_grupo from public.grupos where id = new.grupo_id;
  end if;

  if v_red_grupo is distinct from v_red_user then
    raise exception 'No se puede: % es de la red % y este grupo es de la red %. Las redes no se mezclan.',
      (select nombre_usuario from public.perfiles where id = new.user_id),
      (select letra from public.redes where id = v_red_user),
      (select letra from public.redes where id = v_red_grupo);
  end if;
  return new;
end;
$$;

drop trigger if exists posiciones_misma_red on public.posiciones;
create trigger posiciones_misma_red
  before insert or update of user_id, grupo_id on public.posiciones
  for each row execute function public.posiciones_misma_red();

-- Un grupo con gente no cambia de red
create or replace function public.grupos_controlar_red()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.red_id is distinct from old.red_id
     and exists (select 1 from public.posiciones p join public.perfiles pe on pe.id = p.user_id
                 where p.grupo_id = new.id and pe.red_id is distinct from new.red_id) then
    raise exception 'Ese grupo tiene personas de la red %: no se le puede cambiar la red.',
      (select letra from public.redes where id = old.red_id);
  end if;
  return new;
end;
$$;

drop trigger if exists grupos_controlar_red on public.grupos;
create trigger grupos_controlar_red
  before update of red_id on public.grupos
  for each row execute function public.grupos_controlar_red();

-- =====================================================================
-- 6. DERRAME SOLO DENTRO DE LA MISMA RED
-- participar_usuario (25) y entrar_repitiendo (26) se copian sin cambios, salvo una línea en
-- la búsqueda del derrame:  and g.red_id = <red de la persona>   (marcada con "-- (36)").
-- =====================================================================

-- (25) participar_usuario — Participar y derrame del nivel 1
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
        if v_primero then
          -- Solo regaladores: primero debajo del invitador (si es constructor); si no, el primero
          -- libre de su grupo que no guarde otro constructor para sus referidos
          select p.* into v_libre
          from public.posiciones p
          where p.grupo_id = v_pos_inv.grupo_id
            and p.user_id is null
            and p.posicion like 'regalador%'
            and (p.cuelga_de = v_pos_inv.posicion or not public.lugar_guardado(p.grupo_id, p.cuelga_de))
          order by (p.cuelga_de = v_pos_inv.posicion) desc,
                   array_position(array['regalador_1', 'regalador_2', 'regalador_3', 'regalador_4'], p.posicion)
          limit 1
          for update skip locked;
        elsif v_pos_inv.posicion = 'recibidor' then
          select p.* into v_libre
          from public.posiciones p
          where p.grupo_id = v_pos_inv.grupo_id
            and p.user_id is null
            and p.posicion in ('constructor_1', 'constructor_2')
          order by p.posicion
          limit 1
          for update skip locked;
        elsif v_pos_inv.posicion like 'constructor%' then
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
      format('No hay un lugar libre para ti en el nivel %s. El administrador te asignará un lugar.', v_nivel.nombre));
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

-- (26) entrar_repitiendo — derrame al repetir un nivel
create or replace function public.entrar_repitiendo(p_user_id uuid, p_nivel_id integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_nivel   public.niveles;
  v_perfil  public.perfiles;
  v_lider   uuid;
  v_libre   public.posiciones;
  v_cand    record;
  v_derrame boolean := false;
  v_rec     uuid;
begin
  select * into v_nivel from public.niveles where id = p_nivel_id;
  select * into v_perfil from public.perfiles where id = p_user_id for update;
  if exists (select 1 from public.posiciones where user_id = p_user_id and nivel_id = p_nivel_id) then
    raise exception 'Ya tienes una posición activa en el nivel %. Solo puedes tener una por nivel.', v_nivel.nombre;
  end if;
  if exists (select 1 from public.lista_espera where user_id = p_user_id and nivel_id = p_nivel_id) then
    raise exception 'Ya estás en la lista de espera de este nivel.';
  end if;

  -- 1) Debajo de quien sigo en las repeticiones, si es constructor en ese nivel y tiene lugar
  v_lider := public.lider_rep(p_user_id);
  if v_lider is not null and exists (select 1 from public.seguidores_rep(v_lider) s where s.id = p_user_id) then
    select p.* into v_libre
    from public.posiciones c
    join public.grupos g on g.id = c.grupo_id and g.estado = 'activo'
    join public.posiciones p on p.grupo_id = c.grupo_id and p.cuelga_de = c.posicion and p.user_id is null
    where c.user_id = v_lider and c.nivel_id = p_nivel_id and c.posicion like 'constructor%'
      and c.estado is distinct from 'plazo_vencido'
    order by p.posicion
    limit 1
    for update of p skip locked;
  end if;

  -- 2) Derrame en ese nivel
  if v_libre.id is null then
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

  -- 3) Sin lugar: lista de espera del nivel
  if v_libre.id is null then
    insert into public.lista_espera (user_id, nivel_id) values (p_user_id, p_nivel_id);
    perform public.notificar(p_user_id, 'Estás en lista de espera',
      format('Quieres repetir el nivel %s pero no hay un lugar libre de regalador. Entrarás cuando se libere uno (o el administrador te asignará un lugar).', v_nivel.nombre));
    perform public.notificar_admins('Nueva persona en lista de espera',
      format('%s quiere repetir el nivel %s y quedó en lista de espera.', v_perfil.nombre_usuario, v_nivel.nombre));
    return jsonb_build_object('resultado', 'lista_espera', 'nivel_id', p_nivel_id, 'nivel', v_nivel.nombre);
  end if;

  perform public.ocupar_posicion(v_libre.id, p_user_id, true);
  perform public.notificar(p_user_id, 'Repites el nivel ' || v_nivel.nombre,
    format('Entraste como %s en el nivel %s%s. Tienes %s para hacer tu tarea, escribir al recibidor y marcarla como hecha. Cuando subas a constructor, tus referidos que te siguen entran debajo de ti; si no tienes, invita a 2 personas nuevas con tu enlace.',
           public.nombre_posicion(v_libre.posicion), v_nivel.nombre,
           case when v_derrame then ' (primer lugar libre)' else ', debajo de la persona que sigues' end,
           public.texto_duracion(public.intervalo_config('horas_tarea'))));
  v_rec := public.recibidor_de_grupo(v_libre.grupo_id);
  if v_rec is not null and v_rec <> p_user_id then
    perform public.notificar(v_rec, 'Nueva persona en tu grupo',
      format('%s entró a tu grupo del nivel %s como %s.', v_perfil.nombre_usuario, v_nivel.nombre, public.nombre_posicion(v_libre.posicion)));
  end if;
  return jsonb_build_object('resultado', 'colocado', 'nivel_id', p_nivel_id, 'nivel', v_nivel.nombre,
                            'grupo_id', v_libre.grupo_id, 'posicion', v_libre.posicion, 'derrame', v_derrame);
end;
$$;

-- =====================================================================
-- 7. MOVER DE RED (interna) — la persona y TODO su equipo (su descendencia)
-- Reglas:
--   * Nadie del equipo puede estar en una casilla ni en una lista de espera de nivel
--     (el admin primero los quita). Así ningún grupo queda con dos redes.
--   * El equipo recibe los siguientes números de socio de la red destino. Sus códigos de
--     invitación NO cambian: sus links siguen iguales y ahora registran gente en la red nueva.
--   * La persona queda con el patrocinador elegido (de la red destino) o sin patrocinador.
--     Si era referido activo de su patrocinador anterior, a ese patrocinador se le libera el lugar.
--   * Se borran los enlaces de repetición y avisos entre el equipo y gente que se queda.
-- =====================================================================
create or replace function public.mover_a_red(p_user_id uuid, p_red_id integer, p_patrocinador uuid, p_fundador boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_red      public.redes;
  v_pe       public.perfiles;
  v_soc_ant  text;
  v_equipo   uuid[];
  v_ocupados text;
  v_viejo    uuid;
  v_activo   boolean;
  v_n        integer;
  v_socio    text;
  r          record;
begin
  select * into v_red from public.redes where id = p_red_id for update;
  if not found then
    raise exception 'Esa red no existe.';
  end if;
  select * into v_pe from public.perfiles where id = p_user_id for update;
  if not found then
    raise exception 'No se encontró ese usuario.';
  end if;
  if v_pe.red_id = p_red_id then
    raise exception 'Esa persona ya está en la red %.', v_red.letra;
  end if;
  if p_patrocinador is not null then
    if p_patrocinador = p_user_id then
      raise exception 'Una persona no puede ser su propio patrocinador.';
    end if;
    if (select red_id from public.perfiles where id = p_patrocinador) is distinct from p_red_id then
      raise exception 'El nuevo patrocinador debe ser de la red %.', v_red.letra;
    end if;
  end if;

  v_soc_ant := public.socio_de(p_user_id);

  with recursive eq(id) as (
    select p_user_id
    union
    select pe.id from public.perfiles pe join eq on pe.invitado_por = eq.id
  )
  select array_agg(id) into v_equipo from eq;

  select string_agg(pe.nombre_usuario, ', ' order by pe.numero_red) into v_ocupados
  from public.perfiles pe
  where pe.id = any (v_equipo)
    and (exists (select 1 from public.posiciones x where x.user_id = pe.id)
         or exists (select 1 from public.lista_espera e where e.user_id = pe.id));
  if v_ocupados is not null then
    raise exception 'Primero quita de sus casillas y de la lista de espera a: %. Nadie puede cambiar de red mientras está en un grupo.', v_ocupados;
  end if;

  v_viejo := v_pe.invitado_por;
  v_activo := v_pe.referido_estado = 'activo';

  -- Permiso para cambiar red y número de socio (solo dura esta transacción)
  perform set_config('siembra.mover_red', 'si', true);

  -- Por niveles del árbol: cada patrocinador ya está en la red nueva cuando se mueve su referido
  for r in
    with recursive eq(id, prof) as (
      select p_user_id, 0
      union
      select pe.id, eq.prof + 1 from public.perfiles pe join eq on pe.invitado_por = eq.id
    )
    select eq.id, eq.prof from eq join public.perfiles pe on pe.id = eq.id
    order by eq.prof, pe.numero_red
  loop
    update public.redes set ultimo_numero = ultimo_numero + 1 where id = p_red_id
    returning ultimo_numero into v_n;

    update public.perfiles
       set red_id = p_red_id,
           numero_red = v_n,
           invitado_por = case when r.id = p_user_id then p_patrocinador else invitado_por end
     where id = r.id;

    if r.id <> p_user_id then
      perform public.notificar(r.id, 'Tu equipo cambió de red',
        'El administrador pasó tu equipo a otra red. Tu link de invitación sigue siendo el mismo.');
    end if;
  end loop;

  perform set_config('siembra.mover_red', '', true);

  -- Enlaces entre el equipo y gente que se queda en la otra red
  delete from public.repeticion_sigue     where (user_id = any (v_equipo)) <> (sigue_a = any (v_equipo));
  delete from public.repeticion_excluidos where (patrocinador_id = any (v_equipo)) <> (user_id = any (v_equipo));
  delete from public.avisos_seguir        where (user_id = any (v_equipo)) <> (patrocinador_id = any (v_equipo));
  delete from public.casillas_liberadas   where patrocinador_id = any (v_equipo);
  update public.lugares_libres set casilla_id = null
   where patrocinador_id = any (v_equipo) and casilla_id is not null;
  update public.redes set fundador_id = null
   where fundador_id = any (v_equipo) and id <> p_red_id;

  if p_fundador then
    update public.perfiles set es_fundador = true where id = p_user_id;
    update public.redes set fundador_id = p_user_id, clave_fundador = null where id = p_red_id;
  end if;

  -- Si era referido activo, su patrocinador anterior recupera el lugar
  if v_activo and v_viejo is not null then
    perform public.abrir_lugar_libre(v_viejo, null);
  end if;
  if v_viejo is not null then
    perform public.notificar(v_viejo, 'Un referido cambió de red',
      format('El administrador pasó a %s a otra red. Ya no cuenta entre tus referidos.', v_pe.nombre_usuario));
  end if;
  if p_patrocinador is not null then
    perform public.notificar(p_patrocinador, 'Tienes un nuevo referido',
      format('El administrador puso a %s como tu referido.', v_pe.nombre_usuario));
  end if;

  v_socio := public.socio_de(p_user_id);
  perform public.notificar(p_user_id, 'Cambiaste de red',
    format('El administrador te pasó a otra red%s. Tu link de invitación sigue siendo el mismo.',
           case when p_fundador then ' como su fundador' else '' end));
  perform public.registrar_admin(case when p_fundador then 'Fundador de red nueva' else 'Cambio de red' end,
    p_user_id, format('Socio (%s persona(s) con su equipo)', cardinality(v_equipo)), v_soc_ant, v_socio);

  return jsonb_build_object('red', v_red.letra, 'socio', v_socio, 'movidos', cardinality(v_equipo));
end;
$$;

-- =====================================================================
-- 8. FUNCIONES DEL ADMINISTRADOR
-- =====================================================================
-- Mover a alguien (con su equipo) a otra red. p_patrocinador: de la red destino, o null.
create or replace function public.admin_mover_de_red(p_user_id uuid, p_red_id integer, p_patrocinador uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede mover personas de red.';
  end if;
  return public.mover_a_red(p_user_id, p_red_id, p_patrocinador, false);
end;
$$;

-- Crea la red siguiente (B, C...). Con p_user_id: esa persona (y su equipo) pasa a ser el 001
-- de la red nueva y queda marcada como fundador. Sin p_user_id: devuelve la clave del link de
-- alta (index.html?ref=CLAVE); quien se registre con ese link será el 001 y fundador.
create or replace function public.admin_nueva_red(p_user_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_numero integer;
  v_letra  text;
  v_clave  text;
  v_red    integer;
  v_mov    jsonb;
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede crear redes.';
  end if;
  -- Una red a la vez
  perform pg_advisory_xact_lock(hashtext('siembra_nueva_red'));

  if exists (select 1 from public.redes where fundador_id is null and clave_fundador is not null) then
    raise exception 'La red % todavía espera a su fundador. Usa su link de alta o asígnale un usuario antes de crear otra.',
      (select letra from public.redes where fundador_id is null and clave_fundador is not null order by numero limit 1);
  end if;

  select coalesce(max(numero), 0) + 1 into v_numero from public.redes;
  v_letra := public.letra_red(v_numero);
  if v_letra is null or char_length(v_letra) > 2 then
    raise exception 'No se pueden crear más redes.';
  end if;

  if p_user_id is null then
    -- Mismo formato que un código de invitación (8 caracteres al azar), sin repetir ninguno
    loop
      v_clave := public.generar_codigo_invitacion();
      exit when not exists (select 1 from public.redes where clave_fundador = v_clave);
    end loop;
  end if;

  insert into public.redes (numero, letra, clave_fundador, creado_por)
  values (v_numero, v_letra, v_clave, (select auth.uid()))
  returning id into v_red;

  if p_user_id is not null then
    v_mov := public.mover_a_red(p_user_id, v_red, null, true);
    return jsonb_build_object('red_id', v_red, 'letra', v_letra, 'socio_fundador', v_mov ->> 'socio',
                              'movidos', (v_mov ->> 'movidos')::int);
  end if;

  perform public.registrar_admin('Red nueva', null, 'Red ' || v_letra, null, 'Esperando fundador (link de alta)');
  return jsonb_build_object('red_id', v_red, 'letra', v_letra, 'socio_fundador', public.socio_de_red(v_letra, 1),
                            'clave_fundador', v_clave);
end;
$$;

-- Asigna un usuario como fundador de una red que todavía espera el suyo (anula el link de alta)
create or replace function public.admin_asignar_fundador_red(p_red_id integer, p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede asignar fundadores.';
  end if;
  if not exists (select 1 from public.redes where id = p_red_id and fundador_id is null) then
    raise exception 'Esa red ya tiene fundador.';
  end if;
  if exists (select 1 from public.perfiles where red_id = p_red_id) then
    raise exception 'Esa red ya tiene personas: usa "Mover de red".';
  end if;
  return public.mover_a_red(p_user_id, p_red_id, null, true);
end;
$$;

-- Redes con sus totales (tarjeta de Administración)
create or replace function public.admin_redes()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver las redes.';
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', r.id, 'letra', r.letra, 'numero', r.numero, 'creado_en', r.creado_en,
             'fundador_id', r.fundador_id,
             'fundador', f.nombre_usuario, 'fundador_socio', public.socio_de_red(r.letra, f.numero_red),
             'clave_fundador', case when r.fundador_id is null then r.clave_fundador end,
             'usuarios', (select count(*) from public.perfiles pe where pe.red_id = r.id),
             'fundadores', (select count(*) from public.perfiles pe where pe.red_id = r.id and pe.es_fundador),
             'grupos_activos', (select count(*) from public.grupos g where g.red_id = r.id and g.estado = 'activo'),
             'grupos_completados', (select count(*) from public.grupos g where g.red_id = r.id and g.estado = 'completado'),
             'en_lista_espera', (select count(distinct e.user_id) from public.lista_espera e
                                 join public.perfiles pe on pe.id = e.user_id where pe.red_id = r.id),
             'en_reserva', (select count(*) from public.perfiles pe where pe.red_id = r.id and pe.referido_estado = 'reserva'),
             'tableros', (select count(*) from public.ciclos_completados c
                          join public.perfiles pe on pe.id = c.user_id where pe.red_id = r.id),
             'tareas', (select count(*) from public.tareas_historial t
                        join public.perfiles pe on pe.id = t.regalador_id where pe.red_id = r.id))
           order by r.numero), '[]'::jsonb)
    from public.redes r
    left join public.perfiles f on f.id = r.fundador_id
  );
end;
$$;

-- Red y número de socio de una persona (ficha del usuario)
create or replace function public.admin_red_de(p_user_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver la red de una persona.';
  end if;
  return (
    select jsonb_build_object('red_id', pe.red_id, 'red', r.letra, 'socio', public.socio_de_red(r.letra, pe.numero_red),
                              'es_fundador_red', r.fundador_id = pe.id)
    from public.perfiles pe join public.redes r on r.id = pe.red_id
    where pe.id = p_user_id
  );
end;
$$;

-- Árbol (30) con filtro por red
drop function if exists public.admin_arbol();
create or replace function public.admin_arbol(p_red_id integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver el árbol.';
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', pe.id,
             'numero', public.numero_socio(pe.numero),
             'socio', public.socio_de_red(rd.letra, pe.numero_red),
             'codigo', pe.codigo_invitacion,
             'red_id', pe.red_id,
             'nombre_usuario', pe.nombre_usuario,
             'nombre_completo', pe.nombre_completo,
             'patrocinador_id', pe.invitado_por,
             'referido_estado', pe.referido_estado,
             'es_fundador', pe.es_fundador,
             'nivel', (select n.nombre from public.posiciones p join public.niveles n on n.id = p.nivel_id
                       where p.user_id = pe.id order by n.orden desc limit 1))
           order by pe.red_id, pe.numero_red), '[]'::jsonb)
    from public.perfiles pe
    join public.redes rd on rd.id = pe.red_id
    where p_red_id is null or pe.red_id = p_red_id
  );
end;
$$;

-- Lista de Usuarios (32) con filtro por red (p_red) y columna "red"
drop function if exists public.admin_usuarios_lista(text, integer, text, integer, integer);
create or replace function public.admin_usuarios_lista(p_buscar text default null, p_nivel integer default null,
                                                      p_orden text default 'registro', p_desde integer default 0,
                                                      p_cuantos integer default 25, p_red integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_q      text := nullif(lower(trim(coalesce(p_buscar, ''))), '');
  -- Solo dígitos y sin el 0 inicial: 0987654321 encuentra +593987654321
  v_dig    text := nullif(regexp_replace(regexp_replace(coalesce(p_buscar, ''), '\D', '', 'g'), '^0+', ''), '');
  v_desde  integer := greatest(coalesce(p_desde, 0), 0);
  v_cuant  integer := least(greatest(coalesce(p_cuantos, 25), 1), 100);
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver los usuarios.';
  end if;
  return (
    with base as (
      select pe.id, pe.numero, pe.codigo_invitacion, pe.nombre_usuario, pe.nombre_completo, pe.whatsapp,
             pe.creado_en, pe.es_fundador, u.email::text as correo,
             pe.red_id, pe.numero_red, rd.letra as red_letra,
             na.id as nivel_id, na.orden as nivel_orden, na.nombre as nivel_nombre,
             coalesce(cc.n, 0)::int as tableros,
             coalesce(tr.n, 0)::int as tareas_recibidas,
             coalesce(th.n, 0)::int as tareas_hechas,
             case
               when exists (select 1 from public.posiciones p where p.user_id = pe.id and p.estado = 'plazo_vencido') then 'plazo_vencido'
               when pe.referido_estado = 'reserva' or exists (select 1 from public.lista_espera e where e.user_id = pe.id) then 'espera'
               else 'activo'
             end as estado
      from public.perfiles pe
      join public.redes rd on rd.id = pe.red_id
      left join auth.users u on u.id = pe.id
      left join lateral (
        select n.id, n.orden, n.nombre from public.posiciones p join public.niveles n on n.id = p.nivel_id
        where p.user_id = pe.id order by n.orden desc limit 1
      ) na on true
      left join (select user_id, count(*) n from public.ciclos_completados group by user_id) cc on cc.user_id = pe.id
      left join (select recibidor_id, count(*) n from public.tareas_historial group by recibidor_id) tr on tr.recibidor_id = pe.id
      left join (select regalador_id, count(*) n from public.tareas_historial group by regalador_id) th on th.regalador_id = pe.id
      where p_red is null or pe.red_id = p_red
    ), filtrados as (
      select b.* from base b
      where (v_q is null
             or lower(concat_ws(' ', public.numero_socio(b.numero), public.socio_de_red(b.red_letra, b.numero_red), b.codigo_invitacion, b.nombre_usuario, b.nombre_completo, b.correo, b.whatsapp)) like '%' || v_q || '%'
             or (v_dig is not null and char_length(v_dig) >= 6 and regexp_replace(coalesce(b.whatsapp, ''), '\D', '', 'g') like '%' || v_dig || '%'))
        and (p_nivel is null or b.nivel_id = p_nivel)
    ), ordenados as (
      select f.*, row_number() over (order by
               case when p_orden = 'recibidas' then f.tareas_recibidas end desc nulls last,
               case when p_orden = 'hechas' then f.tareas_hechas end desc nulls last,
               case when p_orden = 'nivel' then f.nivel_orden end desc nulls last,
               case when p_orden = 'numero' then f.red_id end asc nulls last,
               case when p_orden = 'numero' then f.numero_red end asc nulls last,
               f.creado_en desc, f.numero desc) as rn
      from filtrados f
    )
    select jsonb_build_object(
      'total', (select count(*) from filtrados),
      'filas', coalesce((
        select jsonb_agg(jsonb_build_object(
                 'id', o.id, 'numero', public.numero_socio(o.numero), 'codigo', o.codigo_invitacion,
                 'red_id', o.red_id, 'red', o.red_letra, 'socio', public.socio_de_red(o.red_letra, o.numero_red),
                 'nombre_usuario', o.nombre_usuario, 'nombre_completo', o.nombre_completo, 'correo', o.correo,
                 'whatsapp', o.whatsapp, 'creado_en', o.creado_en, 'es_fundador', o.es_fundador,
                 'nivel_id', o.nivel_id, 'nivel_orden', o.nivel_orden, 'nivel_nombre', o.nivel_nombre,
                 'tableros', o.tableros, 'tareas_recibidas', o.tareas_recibidas, 'tareas_hechas', o.tareas_hechas,
                 'estado', o.estado) order by o.rn)
        from ordenados o where o.rn > v_desde and o.rn <= v_desde + v_cuant), '[]'::jsonb)
    )
  );
end;
$$;

-- Casillas libres (30) con filtro por red: al asignar a alguien se le muestran solo las de su red
drop function if exists public.admin_casillas_libres(integer);
create or replace function public.admin_casillas_libres(p_nivel_id integer, p_red_id integer default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede ver las casillas.';
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'posicion_id', p.id, 'posicion', p.posicion, 'grupo_id', p.grupo_id,
             'red_id', g.red_id, 'red', (select letra from public.redes where id = g.red_id),
             'recibidor', (select pe.nombre_usuario from public.posiciones r join public.perfiles pe on pe.id = r.user_id
                           where r.grupo_id = p.grupo_id and r.posicion = 'recibidor'),
             'debajo_de', (select pe.nombre_usuario from public.posiciones c join public.perfiles pe on pe.id = c.user_id
                           where c.grupo_id = p.grupo_id and c.posicion = p.cuelga_de))
           order by g.creado_en, array_position(array['recibidor', 'constructor_1', 'constructor_2',
             'regalador_1', 'regalador_2', 'regalador_3', 'regalador_4'], p.posicion)), '[]'::jsonb)
    from public.posiciones p
    join public.grupos g on g.id = p.grupo_id and g.estado = 'activo'
    where p.nivel_id = p_nivel_id and p.user_id is null
      and (p_red_id is null or g.red_id = p_red_id or g.red_id is null)
      and (p.posicion = 'recibidor'
           or exists (select 1 from public.posiciones c where c.grupo_id = p.grupo_id and c.posicion = p.cuelga_de and c.user_id is not null))
  );
end;
$$;

-- Crear grupo (03) en una red. Sin red: queda sin red hasta que entra la primera persona.
drop function if exists public.admin_crear_grupo(integer);
create or replace function public.admin_crear_grupo(p_nivel_id integer, p_red_id integer default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_grupo uuid;
begin
  if not public.es_admin() then
    raise exception 'Solo un administrador puede crear grupos.';
  end if;
  if not exists (select 1 from public.niveles n where n.id = p_nivel_id) then
    raise exception 'El nivel elegido no existe.';
  end if;
  if p_red_id is not null and not exists (select 1 from public.redes where id = p_red_id) then
    raise exception 'Esa red no existe.';
  end if;

  insert into public.grupos (nivel_id, red_id) values (p_nivel_id, p_red_id) returning id into v_grupo;

  insert into public.posiciones (grupo_id, nivel_id, posicion)
  select v_grupo, p_nivel_id, p
  from unnest(array['recibidor', 'constructor_1', 'constructor_2',
                    'regalador_1', 'regalador_2', 'regalador_3', 'regalador_4']) as p;

  return v_grupo;
end;
$$;

-- =====================================================================
-- 9. PERMISOS
-- =====================================================================
-- Internas
revoke execute on function public.socio_de(uuid)                                   from public, anon, authenticated;
revoke execute on function public.perfiles_asignar_red()                           from public, anon, authenticated;
revoke execute on function public.perfiles_controlar_red()                         from public, anon, authenticated;
revoke execute on function public.posiciones_misma_red()                           from public, anon, authenticated;
revoke execute on function public.grupos_controlar_red()                           from public, anon, authenticated;
revoke execute on function public.mover_a_red(uuid, integer, uuid, boolean)       from public, anon, authenticated;
revoke execute on function public.crear_perfil_nuevo_usuario()                     from public, anon, authenticated;
revoke execute on function public.participar_usuario(uuid, integer)               from public, anon, authenticated;
revoke execute on function public.entrar_repitiendo(uuid, integer)                from public, anon, authenticated;
-- Puras (sin datos): se pueden usar en la web
grant  execute on function public.letra_red(integer)                               to anon, authenticated;
grant  execute on function public.socio_de_red(text, integer)                      to anon, authenticated;
-- Registro (sin sesión)
revoke execute on function public.usuario_por_codigo(text)                         from public;
revoke execute on function public.referido_disponible(text)                        from public;
grant  execute on function public.usuario_por_codigo(text)                         to anon, authenticated;
grant  execute on function public.referido_disponible(text)                        to anon, authenticated;
-- Administración (cada una comprueba es_admin())
revoke execute on function public.admin_redes()                                    from public, anon;
revoke execute on function public.admin_nueva_red(uuid)                            from public, anon;
revoke execute on function public.admin_asignar_fundador_red(integer, uuid)        from public, anon;
revoke execute on function public.admin_mover_de_red(uuid, integer, uuid)          from public, anon;
revoke execute on function public.admin_arbol(integer)                             from public, anon;
revoke execute on function public.admin_usuarios_lista(text, integer, text, integer, integer, integer) from public, anon;
revoke execute on function public.admin_casillas_libres(integer, integer)          from public, anon;
revoke execute on function public.admin_crear_grupo(integer, integer)              from public, anon;
grant  execute on function public.admin_redes()                                    to authenticated;
revoke execute on function public.admin_red_de(uuid)                               from public, anon;
grant  execute on function public.admin_red_de(uuid)                               to authenticated;
grant  execute on function public.admin_nueva_red(uuid)                            to authenticated;
grant  execute on function public.admin_asignar_fundador_red(integer, uuid)        to authenticated;
grant  execute on function public.admin_mover_de_red(uuid, integer, uuid)          to authenticated;
grant  execute on function public.admin_arbol(integer)                             to authenticated;
grant  execute on function public.admin_usuarios_lista(text, integer, text, integer, integer, integer) to authenticated;
grant  execute on function public.admin_casillas_libres(integer, integer)          to authenticated;
grant  execute on function public.admin_crear_grupo(integer, integer)              to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
-- 10. INFORME (solo lectura): cómo quedó cada red
-- =====================================================================
select r.letra as red,
       (select count(*) from public.perfiles pe where pe.red_id = r.id) as personas,
       (select public.socio_de_red(r.letra, pe.numero_red) || ' ' || pe.codigo_invitacion
          from public.perfiles pe where pe.red_id = r.id order by pe.numero_red limit 1) as primer_socio_y_codigo,
       public.socio_de_red(r.letra, r.ultimo_numero) as ultimo_socio_entregado,
       (select count(*) from public.grupos g where g.red_id = r.id) as grupos,
       (select count(*) from public.grupos g where g.red_id is null) as grupos_sin_red,
       (select count(*) from public.posiciones p join public.grupos g on g.id = p.grupo_id
          join public.perfiles pe on pe.id = p.user_id where pe.red_id is distinct from g.red_id) as casillas_mezcladas_debe_ser_0
from public.redes r
order by r.numero;
