-- REPORT BUG (03/12/2026) : table commune à tous les logiciels GES (GESMAR, GESTIME, GESTAT, GESCOUNT)
-- À coller UNE SEULE FOIS dans Supabase > SQL Editor > Run.
-- Envoyer un report : tout appareil du logiciel (même pas encore connecté).
-- Voir la liste, marquer « résolu », supprimer : seulement un appareil connecté (identifiant G20 ou compte GESCOUNT).

create table if not exists public.ges_bugs (
  id       uuid primary key default gen_random_uuid(),
  cree     timestamptz not null default now(),
  app      text not null,
  magasin  text,
  auteur   text,
  message  text,
  page     text,
  version  text,
  ecran    text,
  image    text,                 -- capture entourée (JPEG en texte)
  mini     text,                 -- petite image pour la liste
  statut   text not null default 'ouvert' check (statut in ('ouvert','resolu')),
  resolu   timestamptz,
  ouvrir   timestamptz,          -- « aller à la page du problème » demandé depuis un autre logiciel
  constraint ges_bugs_taille check (coalesce(length(image),0) < 4000000 and coalesce(length(mini),0) < 200000 and coalesce(length(message),0) < 5000)
);
create index if not exists ges_bugs_statut on public.ges_bugs (statut, cree desc);

alter table public.ges_bugs enable row level security;

drop policy if exists "ges_bugs envoyer" on public.ges_bugs;
drop policy if exists "ges_bugs lire" on public.ges_bugs;
drop policy if exists "ges_bugs modifier" on public.ges_bugs;
drop policy if exists "ges_bugs supprimer" on public.ges_bugs;

create policy "ges_bugs envoyer"   on public.ges_bugs for insert to anon, authenticated with check (statut = 'ouvert');
create policy "ges_bugs lire"      on public.ges_bugs for select to authenticated using (true);
create policy "ges_bugs modifier"  on public.ges_bugs for update to authenticated using (true) with check (true);
create policy "ges_bugs supprimer" on public.ges_bugs for delete to authenticated using (true);

grant insert on public.ges_bugs to anon;
grant select, insert, update, delete on public.ges_bugs to authenticated;

-- 03/12 : colonne ajoutée après coup (sans effet si elle existe déjà)
alter table public.ges_bugs add column if not exists ouvrir timestamptz;
