-- Gestão Patrimonial: documentos dos bens (escrituras, matrículas, carnês, apólices, notas, fotos).
-- Rode no SQL Editor do projeto Supabase, depois do banco.sql e do historico.sql. Pode rodar mais de uma vez.
-- Os arquivos ficam no Storage do Supabase, na pasta privada "gp-documentos"; a tabela guarda a ficha de cada arquivo.

-- 1. Tabela ---------------------------------------------------------------------------------
create table if not exists public.gp_documentos (
  id uuid primary key default gen_random_uuid(),
  bem_id uuid not null references public.gp_bens(id) on delete cascade,
  nome text not null,                         -- nome original do arquivo
  categoria text not null default '',
  descricao text not null default '',
  caminho text not null unique,               -- onde o arquivo está no Storage
  tamanho bigint not null default 0,          -- em bytes
  tipo text not null default '',              -- tipo do arquivo (application/pdf, image/jpeg...)
  criado_em timestamptz not null default now(),
  criado_por text not null default coalesce(auth.jwt() ->> 'email', '')
);
create index if not exists gp_documentos_bem_idx on public.gp_documentos (bem_id);

-- 2. Acesso só com login e atualização em tempo real ---------------------------------------
alter table public.gp_documentos enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'gp_documentos' and policyname = 'usuarios logados') then
    create policy "usuarios logados" on public.gp_documentos for all to authenticated using (true) with check (true);
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'gp_documentos') then
    alter publication supabase_realtime add table public.gp_documentos;
  end if;
end $$;
grant select, insert, update, delete on public.gp_documentos to authenticated;
revoke all on public.gp_documentos from anon;

-- 3. Pasta privada no Storage (até 25 MB por arquivo) e acesso só com login ------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('gp-documentos', 'gp-documentos', false, 26214400)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists "gp-documentos ler" on storage.objects;
drop policy if exists "gp-documentos enviar" on storage.objects;
drop policy if exists "gp-documentos alterar" on storage.objects;
drop policy if exists "gp-documentos excluir" on storage.objects;
create policy "gp-documentos ler" on storage.objects for select to authenticated using (bucket_id = 'gp-documentos');
create policy "gp-documentos enviar" on storage.objects for insert to authenticated with check (bucket_id = 'gp-documentos');
create policy "gp-documentos alterar" on storage.objects for update to authenticated using (bucket_id = 'gp-documentos') with check (bucket_id = 'gp-documentos');
create policy "gp-documentos excluir" on storage.objects for delete to authenticated using (bucket_id = 'gp-documentos');

-- 4. Histórico: registra envio, alteração e exclusão de documentos ---------------------------
drop trigger if exists gp_log_trg on public.gp_documentos;
create trigger gp_log_trg after insert or update or delete on public.gp_documentos
  for each row execute function public.gp_registrar_log();

-- 5. Conferência ---------------------------------------------------------------------------
select (select count(*) from public.gp_documentos) as documentos,
       (select count(*) from storage.buckets where id = 'gp-documentos' and not public) as pasta_privada,
       (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'gp-documentos%') as regras_da_pasta,
       (select count(*) from pg_trigger where tgname = 'gp_log_trg') as gatilhos_do_historico;
