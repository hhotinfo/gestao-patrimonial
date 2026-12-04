-- Gestão Patrimonial: aba Tarefas (no estilo do Google Tarefas).
-- Rode no SQL Editor do projeto Supabase, depois do banco.sql e do historico.sql. Pode rodar mais de uma vez.
-- Cria as listas e as tarefas, com subtarefas, data, repetição, estrela, responsável e bem vinculado,
-- liga as duas tabelas ao histórico de alterações e permite listar os usuários do sistema como responsáveis.

-- 1. Tabelas ---------------------------------------------------------------------------
create table if not exists public.gp_tarefa_listas (
  id uuid primary key default gen_random_uuid(),
  nome text not null,
  ordem int not null default 0,
  criado_em timestamptz not null default now()
);

create table if not exists public.gp_tarefas (
  id uuid primary key default gen_random_uuid(),
  lista_id uuid not null references public.gp_tarefa_listas(id) on delete cascade,
  pai_id uuid references public.gp_tarefas(id) on delete cascade,    -- preenchido nas subtarefas
  titulo text not null,
  detalhes text not null default '',
  data date,
  concluida boolean not null default false,
  concluida_em timestamptz,
  estrela boolean not null default false,
  responsavel text not null default '',                              -- e-mail de quem cuida da tarefa
  bem_id uuid references public.gp_bens(id) on delete set null,      -- bem ligado à tarefa (opcional)
  ordem double precision not null default 0,                         -- posição na lista ("minha ordem")
  criado_em timestamptz not null default now(),
  criado_por text not null default coalesce(auth.jwt() ->> 'email', '')
);
-- repetição: '' (não repete), 'dia', 'semana', 'mes' ou 'ano', a cada N
alter table public.gp_tarefas add column if not exists repetir text not null default '';
alter table public.gp_tarefas add column if not exists repetir_cada int not null default 1;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'gp_tarefas_repetir_ck') then
    alter table public.gp_tarefas add constraint gp_tarefas_repetir_ck
      check (repetir in ('', 'dia', 'semana', 'mes', 'ano') and repetir_cada between 1 and 99);
  end if;
end $$;
create index if not exists gp_tarefas_lista_idx on public.gp_tarefas (lista_id);
create index if not exists gp_tarefas_pai_idx on public.gp_tarefas (pai_id);
create index if not exists gp_tarefas_bem_idx on public.gp_tarefas (bem_id);

-- primeira lista
insert into public.gp_tarefa_listas (nome, ordem)
select 'Minhas tarefas', 0 where not exists (select 1 from public.gp_tarefa_listas);

-- 2. Acesso só com login (mesma regra das outras tabelas) e atualização em tempo real ----
do $$
declare t text;
begin
  foreach t in array array['gp_tarefa_listas','gp_tarefas'] loop
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'usuarios logados') then
      execute format('create policy "usuarios logados" on public.%I for all to authenticated using (true) with check (true)', t);
    end if;
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('revoke all on public.%I from anon', t);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- Usuários do sistema (e-mails de quem tem login), para escolher o responsável da tarefa.
-- Só devolve os e-mails, e só para quem está logado.
create or replace function public.gp_usuarios() returns table (email text)
language sql stable security definer set search_path = public as $$
  select u.email::text from auth.users u
   where u.email is not null and u.deleted_at is null and auth.uid() is not null
   order by 1
$$;
revoke execute on function public.gp_usuarios() from public, anon;
grant execute on function public.gp_usuarios() to authenticated;

-- 3. Histórico: a mesma função do historico.sql, agora também com o título das tarefas
--    e sem registrar a simples troca de posição na lista.
create or replace function public.gp_registrar_log() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_old jsonb; v_new jsonb; v_row jsonb; v_desc text; v_email text;
begin
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(n.key, o.value), jsonb_object_agg(n.key, n.value)
      into v_old, v_new
      from jsonb_each(to_jsonb(new)) n
      join jsonb_each(to_jsonb(old)) o on o.key = n.key
     where n.value is distinct from o.value and n.key <> 'ordem';
    if v_new is null then return null; end if;
    v_row := to_jsonb(new);
  elsif tg_op = 'INSERT' then
    v_new := to_jsonb(new); v_row := v_new;
  else
    v_old := to_jsonb(old); v_row := v_old;
  end if;

  v_desc := coalesce(v_row->>'nome', v_row->>'produto', v_row->>'titulo', '');
  if tg_table_name = 'gp_iptu' then
    select b.nome into v_desc from public.gp_bens b where b.id = (v_row->>'bem_id')::uuid;
    v_desc := coalesce(v_desc, 'Bem excluído') || ' · ' || coalesce(v_row->>'ano', '');
  end if;

  v_email := coalesce(nullif(auth.jwt() ->> 'email', ''), 'Supabase (fora do sistema)');

  insert into public.gp_log (usuario_id, usuario, tabela, registro, acao, descricao, antes, depois)
  values (auth.uid(), v_email, tg_table_name, (v_row->>'id')::uuid,
          case tg_op when 'INSERT' then 'Inclusão' when 'UPDATE' then 'Alteração' else 'Exclusão' end,
          v_desc, v_old, v_new);
  return null;
end $$;
revoke execute on function public.gp_registrar_log() from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['gp_tarefa_listas','gp_tarefas'] loop
    execute format('drop trigger if exists gp_log_trg on public.%I', t);
    execute format('create trigger gp_log_trg after insert or update or delete on public.%I for each row execute function public.gp_registrar_log()', t);
  end loop;
end $$;

-- 4. Conferência ---------------------------------------------------------------------------
select (select count(*) from public.gp_tarefa_listas) as listas,
       (select count(*) from public.gp_tarefas) as tarefas,
       (select count(*) from pg_trigger where tgname = 'gp_log_trg') as gatilhos_do_historico,
       (select count(*) from auth.users) as usuarios;
