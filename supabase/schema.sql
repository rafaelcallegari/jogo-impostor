-- Jogo do Impostor: rode tudo de uma vez no SQL Editor do Supabase

create schema if not exists impostor_priv;
revoke all on schema impostor_priv from public;

-- Tabelas públicas (só leitura pelo site, sem segredos)
create table if not exists public.salas (
  codigo text primary key,
  fase text not null default 'lobby',  -- lobby | discussao | votacao | resultado | chute | fim
  max_jogadores int not null,
  num_impostores int not null,
  tempo_discussao int not null default 120,
  rodada int not null default 0,
  ordem_fala uuid[] not null default '{}',
  timer_fim timestamptz,
  resultado jsonb,
  vencedor text,
  chutador uuid,
  revelacao jsonb,
  atualizado_em timestamptz not null default now(),
  criado_em timestamptz not null default now()
);

create table if not exists public.jogadores (
  id uuid primary key default gen_random_uuid(),
  sala text not null references public.salas(codigo) on delete cascade,
  nome text not null,
  vivo boolean not null default true,
  votou boolean not null default false,
  pontos int not null default 0,
  entrou_em timestamptz not null default now()
);
create index if not exists jogadores_sala_idx on public.jogadores(sala);

-- Tabelas secretas (fora da API)
create table if not exists impostor_priv.salas (
  codigo text primary key references public.salas(codigo) on delete cascade,
  token_mestre uuid not null default gen_random_uuid(),
  palavra text
);
create table if not exists impostor_priv.jogadores (
  jogador_id uuid primary key references public.jogadores(id) on delete cascade,
  token uuid not null unique default gen_random_uuid(),
  impostor boolean not null default false,
  voto uuid
);

alter table public.salas enable row level security;
alter table public.jogadores enable row level security;
drop policy if exists "ler salas" on public.salas;
drop policy if exists "ler jogadores" on public.jogadores;
create policy "ler salas" on public.salas for select using (true);
create policy "ler jogadores" on public.jogadores for select using (true);
revoke insert, update, delete on public.salas, public.jogadores from anon, authenticated;

-- Realtime
alter table public.salas replica identity full;
alter table public.jogadores replica identity full;
do $$ begin
  alter publication supabase_realtime add table public.salas, public.jogadores;
exception when duplicate_object then null; end $$;

-- ===== Funções internas =====
create or replace function impostor_priv.norm(t text) returns text
language sql immutable as $$
  select regexp_replace(lower(trim(translate(coalesce(t,''),
    'áàâãäéèêëíìîïóòôõöúùûüçñÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑ',
    'aaaaaeeeeiiiiooooouuuucnAAAAAEEEEIIIIOOOOOUUUUCN'))), '\s+', ' ', 'g')
$$;

create or replace function impostor_priv.checa_mestre(p_codigo text, p_token uuid)
returns public.salas language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  select * into s from public.salas where codigo = upper(p_codigo) for update;
  if not found then raise exception 'Sala não encontrada'; end if;
  if not exists (select 1 from impostor_priv.salas where codigo = s.codigo and token_mestre = p_token) then
    raise exception 'Só o mestre pode fazer isso';
  end if;
  return s;
end $$;

create or replace function impostor_priv.finalizar(p_codigo text, p_vencedor text, p_acertou uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
begin
  if p_vencedor = 'tripulacao' then
    update public.jogadores j set pontos = pontos + 1
      from impostor_priv.jogadores s where s.jogador_id = j.id and j.sala = p_codigo and not s.impostor;
  else
    update public.jogadores j set pontos = pontos + 2 + case when j.id = p_acertou then 1 else 0 end
      from impostor_priv.jogadores s where s.jogador_id = j.id and j.sala = p_codigo and s.impostor;
  end if;
  update public.salas set fase = 'fim', vencedor = p_vencedor, timer_fim = null, atualizado_em = now(),
    revelacao = jsonb_build_object(
      'palavra', (select palavra from impostor_priv.salas where codigo = p_codigo),
      'impostores', (select coalesce(jsonb_agg(s.jogador_id), '[]') from impostor_priv.jogadores s
                     join public.jogadores j on j.id = s.jogador_id where j.sala = p_codigo and s.impostor))
  where codigo = p_codigo;
end $$;

-- Confere se alguém venceu; retorna true se a partida acabou
create or replace function impostor_priv.checa_fim(p_codigo text)
returns boolean language plpgsql security definer set search_path = public, impostor_priv as $$
declare imp int; trip int;
begin
  select count(*) filter (where s.impostor), count(*) filter (where not s.impostor) into imp, trip
  from public.jogadores j join impostor_priv.jogadores s on s.jogador_id = j.id
  where j.sala = p_codigo and j.vivo;
  if imp = 0 then perform impostor_priv.finalizar(p_codigo, 'tripulacao', null); return true; end if;
  if imp >= trip then perform impostor_priv.finalizar(p_codigo, 'impostores', null); return true; end if;
  return false;
end $$;

revoke all on all functions in schema impostor_priv from public, anon, authenticated;

-- ===== Funções públicas (RPC) =====
create or replace function public.agora() returns timestamptz language sql stable as $$ select now() $$;

create or replace function public.criar_sala(p_max int, p_impostores int, p_tempo int)
returns jsonb language plpgsql security definer set search_path = public, impostor_priv as $$
declare c text; tk uuid; letras text := 'ABCDEFGHJKLMNPQRSTUVWXYZ'; i int;
begin
  if p_max < 3 or p_max > 20 then raise exception 'Jogadores: entre 3 e 20'; end if;
  if p_impostores < 1 or p_impostores * 2 >= p_max then
    raise exception 'Impostores precisam ser menos da metade dos jogadores'; end if;
  delete from public.salas where atualizado_em < now() - interval '12 hours';
  loop
    c := '';
    for i in 1..4 loop c := c || substr(letras, 1 + floor(random() * length(letras))::int, 1); end loop;
    exit when not exists (select 1 from public.salas where codigo = c);
  end loop;
  insert into public.salas(codigo, max_jogadores, num_impostores, tempo_discussao)
    values (c, p_max, p_impostores, greatest(15, least(coalesce(p_tempo, 120), 900)));
  insert into impostor_priv.salas(codigo) values (c) returning token_mestre into tk;
  return jsonb_build_object('codigo', c, 'token', tk);
end $$;

create or replace function public.mestre_config(p_codigo text, p_token uuid, p_max int, p_impostores int, p_tempo int)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase not in ('lobby','fim') then raise exception 'Só dá pra mudar entre partidas'; end if;
  if p_max < 3 or p_max > 20 then raise exception 'Jogadores: entre 3 e 20'; end if;
  if p_impostores < 1 or p_impostores * 2 >= p_max then
    raise exception 'Impostores precisam ser menos da metade dos jogadores'; end if;
  update public.salas set max_jogadores = p_max, num_impostores = p_impostores,
    tempo_discussao = greatest(15, least(p_tempo, 900)), atualizado_em = now() where codigo = s.codigo;
end $$;

create or replace function public.entrar_sala(p_codigo text, p_nome text)
returns jsonb language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas; n text := left(trim(p_nome), 20); jid uuid; tk uuid;
begin
  select * into s from public.salas where codigo = upper(trim(p_codigo)) for update;
  if not found then raise exception 'Sala não encontrada'; end if;
  if length(n) = 0 then raise exception 'Digite seu nome'; end if;
  if s.fase not in ('lobby','fim') then raise exception 'A partida já começou, espere acabar'; end if;
  if (select count(*) from public.jogadores where sala = s.codigo) >= s.max_jogadores then
    raise exception 'Sala cheia'; end if;
  if exists (select 1 from public.jogadores where sala = s.codigo and lower(nome) = lower(n)) then
    raise exception 'Já tem alguém com esse nome'; end if;
  insert into public.jogadores(sala, nome) values (s.codigo, n) returning id into jid;
  insert into impostor_priv.jogadores(jogador_id) values (jid) returning token into tk;
  update public.salas set atualizado_em = now() where codigo = s.codigo;
  return jsonb_build_object('codigo', s.codigo, 'jogador_id', jid, 'token', tk);
end $$;

create or replace function public.meu_papel(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public, impostor_priv as $$
declare r record;
begin
  select j.id, j.sala, s.impostor, s.voto, sa.fase into r
  from impostor_priv.jogadores s join public.jogadores j on j.id = s.jogador_id
  join public.salas sa on sa.codigo = j.sala where s.token = p_token;
  if not found then return null; end if;
  return jsonb_build_object('jogador_id', r.id, 'sala', r.sala, 'voto', r.voto,
    'impostor', case when r.fase = 'lobby' then null else r.impostor end,
    'palavra', case when r.fase = 'lobby' or r.impostor then null
                    else (select palavra from impostor_priv.salas where codigo = r.sala) end);
end $$;

create or replace function public.sair(p_token uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare jid uuid; c text;
begin
  select j.id, j.sala into jid, c from impostor_priv.jogadores s join public.jogadores j on j.id = s.jogador_id
  where s.token = p_token;
  if jid is null then return; end if;
  if (select fase from public.salas where codigo = c) not in ('lobby','fim') then
    raise exception 'Não dá pra sair no meio da partida'; end if;
  delete from public.jogadores where id = jid;
  update public.salas set atualizado_em = now() where codigo = c;
end $$;

create or replace function public.mestre_segredos(p_codigo text, p_token uuid)
returns jsonb language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  return jsonb_build_object(
    'palavra', (select palavra from impostor_priv.salas where codigo = s.codigo),
    'impostores', (select coalesce(jsonb_agg(x.jogador_id), '[]') from impostor_priv.jogadores x
                   join public.jogadores j on j.id = x.jogador_id where j.sala = s.codigo and x.impostor),
    'votos', (select coalesce(jsonb_object_agg(j.id, x.voto), '{}') from impostor_priv.jogadores x
              join public.jogadores j on j.id = x.jogador_id where j.sala = s.codigo and j.votou));
end $$;

create or replace function public.mestre_expulsar(p_codigo text, p_token uuid, p_jogador uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase not in ('lobby','fim') then raise exception 'Só dá pra expulsar entre partidas'; end if;
  delete from public.jogadores where id = p_jogador and sala = s.codigo;
  update public.salas set atualizado_em = now() where codigo = s.codigo;
end $$;

create or replace function public.mestre_iniciar(p_codigo text, p_token uuid, p_palavra text)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas; total int;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase not in ('lobby','fim') then raise exception 'Já tem partida rolando'; end if;
  if length(trim(coalesce(p_palavra,''))) = 0 then raise exception 'Escolha a palavra'; end if;
  select count(*) into total from public.jogadores where sala = s.codigo;
  if total < 3 then raise exception 'Precisa de pelo menos 3 jogadores'; end if;
  if s.num_impostores * 2 >= total then
    raise exception 'Com % jogadores dá no máximo % impostor(es)', total, greatest(1, (total - 1) / 2); end if;

  update impostor_priv.salas set palavra = left(trim(p_palavra), 40) where codigo = s.codigo;
  update public.jogadores set vivo = true, votou = false where sala = s.codigo;
  update impostor_priv.jogadores x set impostor = false, voto = null
    from public.jogadores j where j.id = x.jogador_id and j.sala = s.codigo;
  update impostor_priv.jogadores set impostor = true where jogador_id in (
    select id from public.jogadores where sala = s.codigo order by random() limit s.num_impostores);
  update public.salas set fase = 'discussao', rodada = rodada + 1, timer_fim = null, resultado = null,
    vencedor = null, chutador = null, revelacao = null, atualizado_em = now(),
    ordem_fala = (select array_agg(id order by random()) from public.jogadores where sala = s.codigo)
  where codigo = s.codigo;
end $$;

create or replace function public.mestre_timer(p_codigo text, p_token uuid, p_segundos int)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase <> 'discussao' then raise exception 'O timer é da fase de discussão'; end if;
  update public.salas set atualizado_em = now(),
    timer_fim = case when coalesce(p_segundos, 0) > 0 then now() + make_interval(secs => p_segundos) end
  where codigo = s.codigo;
end $$;

create or replace function public.mestre_abrir_votacao(p_codigo text, p_token uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase <> 'discussao' then raise exception 'Só dá pra votar depois da discussão'; end if;
  update public.jogadores set votou = false where sala = s.codigo;
  update impostor_priv.jogadores x set voto = null from public.jogadores j where j.id = x.jogador_id and j.sala = s.codigo;
  update public.salas set fase = 'votacao', timer_fim = null, atualizado_em = now() where codigo = s.codigo;
end $$;

create or replace function public.votar(p_token uuid, p_alvo uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare eu public.jogadores;
begin
  select j.* into eu from impostor_priv.jogadores x join public.jogadores j on j.id = x.jogador_id where x.token = p_token;
  if eu.id is null then raise exception 'Jogador não encontrado'; end if;
  if (select fase from public.salas where codigo = eu.sala) <> 'votacao' then raise exception 'A votação não está aberta'; end if;
  if not eu.vivo then raise exception 'Eliminados não votam'; end if;
  if p_alvo is not null and (p_alvo = eu.id or not exists (
      select 1 from public.jogadores where id = p_alvo and sala = eu.sala and vivo)) then
    raise exception 'Voto inválido'; end if;
  update impostor_priv.jogadores set voto = p_alvo where jogador_id = eu.id;
  update public.jogadores set votou = true where id = eu.id;
end $$;

create or replace function public.mestre_fechar_votacao(p_codigo text, p_token uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas; topo int; qtd_topo int; pulos int; elim uuid; era boolean; cont jsonb;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase <> 'votacao' then raise exception 'A votação não está aberta'; end if;

  select count(*) into pulos from public.jogadores j join impostor_priv.jogadores x on x.jogador_id = j.id
    where j.sala = s.codigo and j.vivo and j.votou and x.voto is null;

  select coalesce(jsonb_agg(jsonb_build_object('id', t.alvo, 'votos', t.n) order by t.n desc), '[]'),
         max(t.n) into cont, topo
  from (select x.voto alvo, count(*) n from public.jogadores j join impostor_priv.jogadores x on x.jogador_id = j.id
        where j.sala = s.codigo and j.vivo and x.voto is not null group by x.voto) t;

  select count(*) into qtd_topo from (select x.voto, count(*) n from public.jogadores j
    join impostor_priv.jogadores x on x.jogador_id = j.id
    where j.sala = s.codigo and j.vivo and x.voto is not null group by x.voto) t where t.n = topo;

  if topo is not null and qtd_topo = 1 and topo > pulos then
    select x.voto into elim from public.jogadores j join impostor_priv.jogadores x on x.jogador_id = j.id
      where j.sala = s.codigo and j.vivo and x.voto is not null group by x.voto order by count(*) desc limit 1;
    select impostor into era from impostor_priv.jogadores where jogador_id = elim;
    update public.jogadores set vivo = false where id = elim;
  end if;

  update public.salas set atualizado_em = now(),
    resultado = jsonb_build_object('eliminado', elim, 'era_impostor', era, 'contagem', cont, 'pulos', pulos)
  where codigo = s.codigo;

  if elim is not null and era then
    update public.salas set fase = 'chute', chutador = elim where codigo = s.codigo;
  elsif not impostor_priv.checa_fim(s.codigo) then
    update public.salas set fase = 'resultado' where codigo = s.codigo;
  end if;
end $$;

create or replace function impostor_priv.resolver_chute(p_codigo text, p_chute text)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas; acertou boolean;
begin
  select * into s from public.salas where codigo = p_codigo for update;
  acertou := p_chute is not null and impostor_priv.norm(p_chute) =
             impostor_priv.norm((select palavra from impostor_priv.salas where codigo = p_codigo));
  update public.salas set atualizado_em = now(),
    resultado = resultado || jsonb_build_object('chute', p_chute, 'acertou', acertou)
  where codigo = p_codigo;
  if acertou then
    perform impostor_priv.finalizar(p_codigo, 'impostores', s.chutador);
  elsif not impostor_priv.checa_fim(p_codigo) then
    update public.salas set fase = 'resultado' where codigo = p_codigo;
  end if;
end $$;
revoke all on function impostor_priv.resolver_chute(text, text) from public, anon, authenticated;

create or replace function public.chutar(p_token uuid, p_chute text)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare eu public.jogadores; s public.salas;
begin
  select j.* into eu from impostor_priv.jogadores x join public.jogadores j on j.id = x.jogador_id where x.token = p_token;
  select * into s from public.salas where codigo = eu.sala;
  if s.fase <> 'chute' or s.chutador is distinct from eu.id then raise exception 'Não é sua vez de chutar'; end if;
  if length(trim(coalesce(p_chute,''))) = 0 then raise exception 'Digite um chute'; end if;
  perform impostor_priv.resolver_chute(s.codigo, left(trim(p_chute), 40));
end $$;

create or replace function public.mestre_pular_chute(p_codigo text, p_token uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase <> 'chute' then raise exception 'Não tem chute pendente'; end if;
  perform impostor_priv.resolver_chute(s.codigo, null);
end $$;

create or replace function public.mestre_proxima(p_codigo text, p_token uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  if s.fase <> 'resultado' then raise exception 'Ainda não dá pra seguir'; end if;
  update public.jogadores set votou = false where sala = s.codigo;
  update public.salas set fase = 'discussao', timer_fim = null, atualizado_em = now(),
    ordem_fala = (select array_agg(id order by random()) from public.jogadores where sala = s.codigo and vivo)
  where codigo = s.codigo;
end $$;

create or replace function public.mestre_cancelar(p_codigo text, p_token uuid)
returns void language plpgsql security definer set search_path = public, impostor_priv as $$
declare s public.salas;
begin
  s := impostor_priv.checa_mestre(p_codigo, p_token);
  update public.jogadores set vivo = true, votou = false where sala = s.codigo;
  update public.salas set fase = 'lobby', timer_fim = null, resultado = null, vencedor = null,
    chutador = null, revelacao = null, atualizado_em = now() where codigo = s.codigo;
end $$;

grant usage on schema public to anon, authenticated;
grant select on public.salas, public.jogadores to anon, authenticated;
