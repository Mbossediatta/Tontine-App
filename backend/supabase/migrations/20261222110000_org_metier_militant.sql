-- Métier du militant sur sa fiche d'organisation (AFP).
--
-- - Demande d'adhésion par le lien d'une structure : le métier est obligatoire. L'appli
--   propose une liste, avec « Autre » pour l'écrire soi-même ; la base garde le texte.
-- - Ajout direct par l'administration : facultatif (reprise des anciens membres).
-- - Il figure sur les fiches vues par les responsables et l'administration, dans l'espace
--   du militant, dans ses demandes de correction et dans l'export de ses données.
-- - Il est effacé avec la localisation 5 ans après la sortie du membre.

alter table public.organization_members
  add column profession text check (char_length(profession) <= 80);

-- ---------------------------------------------------------------------------
-- Lectures : le métier s'ajoute à la localisation.
-- ---------------------------------------------------------------------------

create or replace function public.my_organizations()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
begin
  return coalesce((
    select jsonb_agg(private.org_json(o) || jsonb_build_object(
      'memberNumber', m.member_number,
      'memberStatus', m.status,
      'joinedAt', m.joined_at,
      'region', m.region, 'departement', m.departement,
      'commune', m.commune, 'localite', m.localite, 'profession', m.profession,
      'orgRoles', coalesce((
        select jsonb_agg(r.role order by r.role) from public.organization_roles r
        where r.organization_id = o.id and r.user_id = uid
      ), '[]'::jsonb),
      'structures', coalesce((
        select jsonb_agg(jsonb_build_object(
          'membershipId', sm.id, 'structureId', s.id, 'name', s.name,
          'type', s.structure_type, 'status', sm.status,
          'structureStatus', s.status, 'since', coalesce(sm.decided_at, sm.requested_at)
        ) order by s.name)
        from public.structure_members sm join public.org_structures s on s.id = sm.structure_id
        where sm.user_id = uid and s.organization_id = o.id and sm.status in ('pending', 'active')
      ), '[]'::jsonb),
      'managedStructures', coalesce((
        select jsonb_agg(jsonb_build_object(
          'structureId', s.id, 'name', s.name, 'role', r.role
        ) order by s.name)
        from public.structure_roles r join public.org_structures s on s.id = r.structure_id
        where r.user_id = uid and s.organization_id = o.id and s.status <> 'archived'
      ), '[]'::jsonb)
    ) order by o.name)
    from public.organizations o
    left join public.organization_members m on m.organization_id = o.id and m.user_id = uid
    where not o.is_suspended
      and (
        m.id is not null
        or exists (select 1 from public.organization_roles r
                   where r.organization_id = o.id and r.user_id = uid)
        or exists (select 1 from public.structure_roles r
                   join public.org_structures s on s.id = r.structure_id
                   where s.organization_id = o.id and r.user_id = uid)
      )
  ), '[]'::jsonb);
end;
$$;

create or replace function public.structure_join_preview(p_code text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
  s public.org_structures;
  o public.organizations;
  m public.organization_members;
begin
  select * into s from public.org_structures
  where invite_code = upper(btrim(coalesce(p_code, '')));
  if not found then
    return null;
  end if;
  o := private.require_organization(s.organization_id);
  select * into m from public.organization_members
  where organization_id = o.id and user_id = uid;
  return jsonb_build_object(
    'organization', private.org_json(o),
    'structure', jsonb_build_object(
      'id', s.id, 'name', s.name, 'type', s.structure_type, 'description', s.description,
      'logoUrl', s.logo_url, 'status', s.status,
      'parentName', (select p.name from public.org_structures p where p.id = s.parent_id)
    ),
    'open', s.status = 'active' and not o.is_suspended,
    'myStatus', (
      select sm.status from public.structure_members sm
      where sm.structure_id = s.id and sm.user_id = uid and sm.status in ('pending', 'active')
    ),
    'myFile', case when m.id is null then null else jsonb_build_object(
      'memberNumber', m.member_number, 'region', m.region, 'departement', m.departement,
      'commune', m.commune, 'localite', m.localite, 'profession', m.profession
    ) end
  );
end;
$$;

create or replace function public.structure_view(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s public.org_structures := private.require_structure(p_id);
  uid uuid := private.require_uid();
  o public.organizations := private.require_organization(s.organization_id);
begin
  if not private.views_structure_money(s.id) then
    raise exception 'Vous ne gérez pas cette structure.'
      using errcode = '42501', hint = 'access_denied:structure';
  end if;
  return jsonb_build_object(
    'organization', private.org_json(o),
    'isOrgAdmin', private.is_org_admin(o.id),
    'canManage', private.manages_structure(s.id),
    'structure', private.structure_json(s),
    'children', coalesce((
      select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'status', c.status)
                       order by c.name)
      from public.org_structures c where c.parent_id = s.id
    ), '[]'::jsonb),
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', sm.id, 'userId', sm.user_id, 'status', sm.status,
        'requestedAt', sm.requested_at, 'decidedAt', sm.decided_at,
        'firstName', p.first_name, 'lastName', p.last_name, 'phone', p.phone,
        'avatarUrl', p.avatar_url, 'memberNumber', m.member_number,
        'region', m.region, 'departement', m.departement,
        'commune', m.commune, 'localite', m.localite, 'profession', m.profession
      ) order by sm.status desc, p.last_name, p.first_name)
      from public.structure_members sm
      join public.profiles p on p.id = sm.user_id
      left join public.organization_members m
        on m.organization_id = o.id and m.user_id = sm.user_id
      where sm.structure_id = s.id and sm.status in ('pending', 'active')
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.organization_members_page(
  p_org uuid,
  p_query text default null,
  p_structure uuid default null,
  p_departement text default null,
  p_status public.org_member_status default null,
  p_offset integer default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  o public.organizations := private.require_organization(p_org);
  uid uuid := private.require_uid();
  q text := nullif(lower(btrim(coalesce(p_query, ''))), '');
  page_size constant integer := 50;
  result jsonb;
  total bigint;
begin
  if not (private.is_org_admin(o.id) or private.is_super_admin()) then
    raise exception 'Réservé à l’administration de l’organisation.'
      using errcode = '42501', hint = 'access_denied:organization';
  end if;
  select count(*) into total
  from public.organization_members m
  join public.profiles p on p.id = m.user_id
  where m.organization_id = o.id
    and (p_status is null or m.status = p_status)
    and (p_departement is null or m.departement = p_departement)
    and (p_structure is null or exists (
      select 1 from public.structure_members sm
      where sm.user_id = m.user_id and sm.structure_id = p_structure
        and sm.status in ('pending', 'active')))
    and (q is null
      or lower(p.first_name || ' ' || p.last_name) like '%' || q || '%'
      or lower(p.last_name || ' ' || p.first_name) like '%' || q || '%'
      or (q ~ '[0-9]' and p.phone like '%' || regexp_replace(q, '\D', '', 'g') || '%')
      or lower(coalesce(m.member_number, '')) like '%' || q || '%');

  select coalesce(jsonb_agg(x.row_json order by x.sort_name), '[]'::jsonb) into result
  from (
    select jsonb_build_object(
      'id', m.id, 'userId', m.user_id, 'memberNumber', m.member_number, 'status', m.status,
      'firstName', p.first_name, 'lastName', p.last_name, 'phone', p.phone,
      'avatarUrl', p.avatar_url, 'region', m.region, 'departement', m.departement,
      'commune', m.commune, 'localite', m.localite, 'profession', m.profession, 'joinedAt', m.joined_at,
      'structures', coalesce((
        select jsonb_agg(jsonb_build_object(
          'membershipId', sm.id, 'structureId', s.id, 'name', s.name, 'status', sm.status
        ) order by s.name)
        from public.structure_members sm join public.org_structures s on s.id = sm.structure_id
        where sm.user_id = m.user_id and s.organization_id = o.id
          and sm.status in ('pending', 'active')
      ), '[]'::jsonb)
    ) as row_json, lower(p.last_name || ' ' || p.first_name) as sort_name
    from public.organization_members m
    join public.profiles p on p.id = m.user_id
    where m.organization_id = o.id
      and (p_status is null or m.status = p_status)
      and (p_departement is null or m.departement = p_departement)
      and (p_structure is null or exists (
        select 1 from public.structure_members sm
        where sm.user_id = m.user_id and sm.structure_id = p_structure
          and sm.status in ('pending', 'active')))
      and (q is null
        or lower(p.first_name || ' ' || p.last_name) like '%' || q || '%'
        or lower(p.last_name || ' ' || p.first_name) like '%' || q || '%'
        or (q ~ '[0-9]' and p.phone like '%' || regexp_replace(q, '\D', '', 'g') || '%')
        or lower(coalesce(m.member_number, '')) like '%' || q || '%')
    order by lower(p.last_name || ' ' || p.first_name)
    offset greatest(coalesce(p_offset, 0), 0)
    limit page_size
  ) x;

  return jsonb_build_object('rows', result, 'total', total, 'pageSize', page_size);
end;
$$;

create or replace function public.my_org_data(p_slug text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  o public.organizations := private.require_org_by_slug(p_slug);
  uid uuid := private.require_uid();
  m public.organization_members;
  p public.profiles;
begin
  select * into m from public.organization_members where organization_id = o.id and user_id = uid;
  if not found then
    raise exception 'Vous n’êtes pas membre de cette organisation.' using errcode = '42501',
      hint = 'access_denied:organization';
  end if;
  select * into p from public.profiles where id = uid;
  return jsonb_build_object(
    'generatedAt', now(),
    'organization', jsonb_build_object('name', o.name, 'shortName', o.short_name),
    'identity', jsonb_build_object('firstName', p.first_name, 'lastName', p.last_name,
      'phone', p.phone, 'hasPhoto', p.avatar_url is not null, 'language', p.language),
    'membership', jsonb_build_object('memberNumber', m.member_number, 'status', m.status,
      'joinedAt', m.joined_at, 'requestedAt', m.created_at,
      'region', m.region, 'departement', m.departement, 'commune', m.commune,
      'localite', m.localite, 'profession', m.profession,
      'privacyVersionAccepted', m.privacy_version_accepted,
      'privacyAcceptedAt', m.privacy_accepted_at),
    'structures', coalesce((
      select jsonb_agg(jsonb_build_object('structure', s.name, 'status', sm.status,
        'requestedAt', sm.requested_at, 'decidedAt', sm.decided_at, 'leftAt', sm.left_at)
        order by sm.requested_at)
      from public.structure_members sm join public.org_structures s on s.id = sm.structure_id
      where sm.user_id = uid and s.organization_id = o.id), '[]'::jsonb),
    'responsibilities', coalesce((
      select jsonb_agg(x) from (
        select jsonb_build_object('scope', o.short_name, 'role', r.role, 'since', r.created_at) x
        from public.organization_roles r where r.organization_id = o.id and r.user_id = uid
        union all
        select jsonb_build_object('scope', s.name, 'role', sr.role, 'since', sr.created_at)
        from public.structure_roles sr join public.org_structures s on s.id = sr.structure_id
        where sr.user_id = uid and s.organization_id = o.id) t), '[]'::jsonb),
    'payments', coalesce((
      select jsonb_agg(jsonb_build_object('date', pay.created_at, 'amount', pay.amount,
        'fund', f.name, 'structure', s.name, 'method', pay.method,
        'reference', pay.reference, 'receipt', pay.receipt_number,
        'cancelledAt', pay.cancelled_at) order by pay.created_at)
      from public.org_payments pay
      join public.org_funds f on f.id = pay.fund_id
      join public.org_structures s on s.id = f.structure_id
      where pay.user_id = uid and s.organization_id = o.id), '[]'::jsonb),
    'onlinePayments', coalesce((
      select jsonb_agg(jsonb_build_object('date', x.created_at, 'amount', x.amount,
        'serviceFee', x.service_fee, 'method', x.method, 'status', x.status,
        'payerPhone', x.payer_phone) order by x.created_at)
      from public.org_payment_intents x
      where x.user_id = uid and x.organization_id = o.id), '[]'::jsonb),
    'financings', coalesce((
      select jsonb_agg(jsonb_build_object('number', fi.number, 'title', fi.title,
        'nature', fi.nature, 'amountRequested', fi.amount_requested, 'status', fi.status,
        'amountGranted', fi.amount_granted, 'createdAt', fi.created_at) order by fi.created_at)
      from public.org_financings fi
      where fi.user_id = uid and fi.organization_id = o.id), '[]'::jsonb),
    'profileRequests', coalesce((
      select jsonb_agg(jsonb_build_object('date', pr.created_at, 'changes', pr.changes,
        'status', pr.status, 'decidedAt', pr.decided_at) order by pr.created_at)
      from public.org_profile_requests pr
      where pr.user_id = uid and pr.organization_id = o.id), '[]'::jsonb)
  );
end;
$$;

-- Conservation : le métier part avec la localisation.

create or replace function private.org_apply_retention()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  n_rejected integer;
  n_pending integer;
  n_left integer;
  n_intents integer;
  n_notifs integer;
begin
  -- Demandes d'adhésion à une structure refusées depuis plus de 6 mois.
  delete from public.structure_members
  where status = 'rejected' and coalesce(decided_at, requested_at) < now() - interval '6 months';
  get diagnostics n_rejected = row_count;

  -- Adhésions jamais validées depuis 12 mois (sans numéro, sans paiement) : la fiche
  -- d'organisation et les demandes en attente disparaissent.
  with stale as (
    select m.id, m.organization_id, m.user_id from public.organization_members m
    where m.status = 'pending' and m.member_number is null
      and m.created_at < now() - interval '12 months'
      and not exists (
        select 1 from public.org_payments pay
        join public.org_funds f on f.id = pay.fund_id
        join public.org_structures s on s.id = f.structure_id
        where pay.user_id = m.user_id and s.organization_id = m.organization_id)
  ), gone as (
    delete from public.structure_members sm
    using stale, public.org_structures s
    where sm.user_id = stale.user_id and sm.structure_id = s.id
      and s.organization_id = stale.organization_id and sm.status = 'pending'
    returning 1
  )
  delete from public.organization_members m using stale where m.id = stale.id;
  get diagnostics n_pending = row_count;

  -- Membres sortis depuis 5 ans : localisation effacée (le numéro de membre et les
  -- paiements restent pour les obligations comptables ; leur carte affiche déjà « non
  -- valide » sans identité).
  update public.organization_members
  set region = null, departement = null, commune = null, localite = null, profession = null
  where status = 'left' and left_at < now() - interval '5 years'
    and (region is not null or departement is not null or commune is not null
      or localite is not null or profession is not null);
  get diagnostics n_left = row_count;

  -- Paiements en ligne échoués ou de test depuis 12 mois (jamais comptabilisés).
  delete from public.org_payment_intents
  where status in ('failed', 'test') and created_at < now() - interval '12 months';
  get diagnostics n_intents = row_count;

  -- Notifications des organisations de plus de 12 mois.
  delete from public.notifications
  where app = 'org' and created_at < now() - interval '12 months';
  get diagnostics n_notifs = row_count;

  return jsonb_build_object('rejectedRequests', n_rejected, 'stalePending', n_pending,
    'leftMembersCleared', n_left, 'onlineAttempts', n_intents, 'notifications', n_notifs);
end;
$$;

-- ---------------------------------------------------------------------------
-- Demande d'adhésion par le lien d'une structure : le métier est obligatoire.
-- ---------------------------------------------------------------------------

drop function public.structure_join(text, text, text, text, text);

create or replace function public.structure_join(
  p_code text,
  p_region text,
  p_departement text,
  p_commune text,
  p_localite text,
  p_profession text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
  s public.org_structures;
  o public.organizations;
  clean_region text := nullif(btrim(coalesce(p_region, '')), '');
  clean_departement text := nullif(btrim(coalesce(p_departement, '')), '');
  clean_commune text := nullif(btrim(coalesce(p_commune, '')), '');
  clean_localite text := nullif(btrim(coalesce(p_localite, '')), '');
  clean_profession text := nullif(btrim(coalesce(p_profession, '')), '');
begin
  select * into s from public.org_structures
  where invite_code = upper(btrim(coalesce(p_code, '')));
  if not found then
    raise exception 'Code d’invitation inconnu.' using errcode = 'P0002';
  end if;
  o := private.require_organization(s.organization_id);
  if s.status <> 'active' or o.is_suspended then
    raise exception 'Cette structure n’accepte pas de nouveaux membres pour le moment.'
      using errcode = '22023';
  end if;
  perform private.inspect_input('commune', clean_commune);
  perform private.inspect_input('localite', clean_localite);
  perform private.inspect_input('profession', clean_profession);
  if clean_region is null or clean_departement is null then
    raise exception 'Indiquez votre région et votre département.' using errcode = '22023';
  end if;
  if clean_profession is null then
    raise exception 'Indiquez votre métier.' using errcode = '22023';
  end if;
  if char_length(coalesce(clean_commune, '')) > 80 or char_length(coalesce(clean_localite, '')) > 80
     or char_length(clean_region) > 60 or char_length(clean_departement) > 60
     or char_length(clean_profession) > 80 then
    raise exception 'Texte trop long.' using errcode = '22023';
  end if;
  if exists (select 1 from public.structure_members sm
             where sm.structure_id = s.id and sm.user_id = uid
               and sm.status in ('pending', 'active')) then
    raise exception 'Vous avez déjà une demande ou une adhésion dans cette structure.'
      using errcode = '23505';
  end if;

  insert into public.organization_members (organization_id, user_id, region, departement,
    commune, localite, profession)
  values (o.id, uid, clean_region, clean_departement, clean_commune, clean_localite,
    clean_profession)
  on conflict (organization_id, user_id) do update
  set region = excluded.region, departement = excluded.departement,
      commune = coalesce(excluded.commune, public.organization_members.commune),
      localite = coalesce(excluded.localite, public.organization_members.localite),
      profession = excluded.profession;

  insert into public.structure_members (structure_id, user_id) values (s.id, uid);

  -- Ceux qui gèrent la structure (ou une structure dont elle dépend) et l'admin général.
  insert into public.notifications (user_id, type, title, body, link)
  select distinct manager, 'organization', private.structure_label(s.id),
    format('Nouvelle demande d’adhésion de %s.', private.full_name(uid)),
    '/espace/' || o.slug || '/structures/' || s.id
  from (
    select r.user_id as manager from public.structure_roles r
    where r.structure_id in (select a.id from private.structure_ancestors(s.id) a)
    union
    select r.user_id from public.organization_roles r
    where r.organization_id = o.id and r.role = 'org_admin'
  ) managers
  where manager <> uid;
end;
$$;

revoke all on function public.structure_join(text, text, text, text, text, text)
  from public, anon;
grant execute on function public.structure_join(text, text, text, text, text, text)
  to authenticated;

-- ---------------------------------------------------------------------------
-- Fiche d'un militant modifiée par l'administration générale.
-- ---------------------------------------------------------------------------

drop function public.organization_member_update(uuid, text, text, text, text,
  public.org_member_status);

create or replace function public.organization_member_update(
  p_id uuid,
  p_region text,
  p_departement text,
  p_commune text,
  p_localite text,
  p_status public.org_member_status,
  p_profession text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  m public.organization_members;
  uid uuid;
  clean_profession text := nullif(btrim(coalesce(p_profession, '')), '');
begin
  select * into m from public.organization_members where id = p_id;
  if not found then
    raise exception 'Cette fiche est introuvable.' using errcode = 'P0002';
  end if;
  uid := private.require_org_admin(m.organization_id);
  if p_status = 'pending' and m.status <> 'pending' then
    raise exception 'Statut invalide.' using errcode = '22023';
  end if;
  perform private.inspect_input('commune', p_commune);
  perform private.inspect_input('localite', p_localite);
  perform private.inspect_input('profession', clean_profession);
  if char_length(coalesce(clean_profession, '')) > 80 then
    raise exception 'Texte trop long.' using errcode = '22023';
  end if;
  update public.organization_members
  set region = nullif(btrim(coalesce(p_region, '')), ''),
      departement = nullif(btrim(coalesce(p_departement, '')), ''),
      commune = nullif(btrim(coalesce(p_commune, '')), ''),
      localite = nullif(btrim(coalesce(p_localite, '')), ''),
      profession = clean_profession,
      status = p_status
  where id = m.id;
  perform private.audit(uid, 'structure_member_decided',
    'a modifié la fiche d’un membre de l’organisation');
end;
$$;

revoke all on function public.organization_member_update(uuid, text, text, text, text,
  public.org_member_status, text) from public, anon;
grant execute on function public.organization_member_update(uuid, text, text, text, text,
  public.org_member_status, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Ajout direct par l'administration : métier facultatif (reprise des anciens membres).
-- ---------------------------------------------------------------------------

drop function public.svc_org_member_add(uuid, uuid, uuid, boolean, text, text, text,
  text, text, text, text);

create or replace function public.svc_org_member_add(
  p_actor uuid,
  p_structure uuid,
  p_user uuid,
  p_is_new boolean,
  p_phone text,
  p_first_name text,
  p_last_name text,
  p_region text,
  p_departement text,
  p_commune text,
  p_localite text,
  p_profession text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.org_structures := private.require_structure(p_structure);
  o public.organizations := private.require_organization(s.organization_id);
  om public.organization_members;
  existing public.structure_members;
  clean_region text := nullif(btrim(coalesce(p_region, '')), '');
  clean_departement text := nullif(btrim(coalesce(p_departement, '')), '');
  clean_commune text := nullif(btrim(coalesce(p_commune, '')), '');
  clean_localite text := nullif(btrim(coalesce(p_localite, '')), '');
  clean_profession text := nullif(btrim(coalesce(p_profession, '')), '');
begin
  if not private.actor_manages_structure(p_actor, s.id) then
    raise exception 'Vous ne gérez pas cette structure.' using errcode = '42501';
  end if;
  if s.status <> 'active' or o.is_suspended then
    raise exception 'Cette structure n’accepte pas de nouveaux membres pour le moment.'
      using errcode = '22023';
  end if;
  perform private.inspect_input('commune', clean_commune);
  perform private.inspect_input('localite', clean_localite);
  perform private.inspect_input('profession', clean_profession);
  if clean_region is null or clean_departement is null then
    raise exception 'Indiquez la région et le département.' using errcode = '22023';
  end if;
  if char_length(coalesce(clean_profession, '')) > 80 then
    raise exception 'Texte trop long.' using errcode = '22023';
  end if;

  if p_is_new then
    if exists (select 1 from public.profiles
               where phone = regexp_replace(coalesce(p_phone, ''), '\D', '', 'g')
                 and deleted_at is null) then
      raise exception 'Un compte existe déjà avec ce numéro.' using errcode = '23505';
    end if;
    insert into public.profiles (id, first_name, last_name, phone, global_role)
    values (p_user, private.checked_name('Prénom', p_first_name),
      private.checked_name('Nom', p_last_name), private.checked_phone(p_phone), 'user');
  elsif not exists (select 1 from public.profiles
                    where id = p_user and deleted_at is null and not is_suspended) then
    raise exception 'Ce compte est introuvable ou bloqué.' using errcode = 'P0002';
  end if;

  select * into existing from public.structure_members
  where structure_id = s.id and user_id = p_user and status in ('pending', 'active')
  for update;
  if found and existing.status = 'active' then
    raise exception 'Cette personne est déjà membre de cette structure.' using errcode = '23505';
  end if;

  insert into public.organization_members (organization_id, user_id, region, departement,
    commune, localite, profession)
  values (o.id, p_user, clean_region, clean_departement, clean_commune, clean_localite,
    clean_profession)
  on conflict (organization_id, user_id) do update
  set region = excluded.region, departement = excluded.departement,
      commune = coalesce(excluded.commune, public.organization_members.commune),
      localite = coalesce(excluded.localite, public.organization_members.localite),
      profession = coalesce(excluded.profession, public.organization_members.profession);

  select * into om from public.organization_members
  where organization_id = o.id and user_id = p_user for update;
  update public.organization_members
  set member_number = coalesce(member_number, private.next_member_number(o.id)),
      status = 'active', joined_at = coalesce(joined_at, now())
  where id = om.id
  returning * into om;

  if existing.id is not null then
    update public.structure_members
    set status = 'active', decided_at = now(), decided_by = p_actor
    where id = existing.id;
  else
    insert into public.structure_members (structure_id, user_id, status, decided_at, decided_by)
    values (s.id, p_user, 'active', now(), p_actor);
  end if;

  insert into public.notifications (user_id, type, title, body, link)
  values (p_user, 'organization', private.structure_label(s.id),
    format('Vous avez été inscrit comme membre. Votre numéro de membre : %s.', om.member_number),
    '/espace/' || o.slug);
  perform private.audit(p_actor, 'structure_member_decided',
    format('a inscrit directement un membre dans « %s » (%s)', s.name, o.short_name));

  return jsonb_build_object('userId', p_user, 'memberNumber', om.member_number);
end;
$$;

revoke all on function public.svc_org_member_add(uuid, uuid, uuid, boolean, text, text, text,
  text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.svc_org_member_add(uuid, uuid, uuid, boolean, text, text, text,
  text, text, text, text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Demande de correction de la fiche par le militant : le métier en fait partie.
-- Une demande ancienne (sans métier) ne touche pas au métier quand elle est acceptée.
-- ---------------------------------------------------------------------------

drop function public.my_profile_request_submit(text, text, text, text, text, text);

create or replace function public.my_profile_request_submit(
  p_slug text, p_region text, p_departement text, p_commune text, p_localite text, p_note text,
  p_profession text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
  o public.organizations := private.require_org_by_slug(p_slug);
  m public.organization_members;
  v_changes jsonb;
  v_previous jsonb;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_id uuid;
  target uuid;
begin
  select * into m from public.organization_members
  where organization_id = o.id and user_id = uid and status = 'active';
  if not found then
    raise exception 'Seuls les membres actifs peuvent demander une modification.'
      using errcode = '42501', hint = 'access_denied:organization';
  end if;
  perform private.inspect_input('commune', p_commune);
  perform private.inspect_input('localite', p_localite);
  perform private.inspect_input('profession', p_profession);
  perform private.inspect_input('note', v_note);
  if char_length(coalesce(v_note, '')) > 300 then
    raise exception 'Message trop long (300 caractères au plus).' using errcode = '22023';
  end if;
  v_changes := jsonb_build_object(
    'region', nullif(btrim(coalesce(p_region, '')), ''),
    'departement', nullif(btrim(coalesce(p_departement, '')), ''),
    'commune', nullif(btrim(coalesce(p_commune, '')), ''),
    'localite', nullif(btrim(coalesce(p_localite, '')), ''),
    'profession', nullif(btrim(coalesce(p_profession, '')), ''));
  if v_changes ->> 'region' is null or v_changes ->> 'departement' is null then
    raise exception 'Indiquez au moins la région et le département.' using errcode = '22023';
  end if;
  if char_length(coalesce(v_changes ->> 'profession', '')) > 80 then
    raise exception 'Texte trop long.' using errcode = '22023';
  end if;
  v_previous := jsonb_build_object('region', m.region, 'departement', m.departement,
    'commune', m.commune, 'localite', m.localite, 'profession', m.profession);
  if v_changes = v_previous then
    raise exception 'Rien n’a changé.' using errcode = '22023';
  end if;
  if exists (select 1 from public.org_profile_requests r
             where r.organization_id = o.id and r.user_id = uid and r.status = 'pending') then
    raise exception 'Une demande est déjà en attente de validation.' using errcode = '23505';
  end if;

  insert into public.org_profile_requests (organization_id, user_id, changes, previous, note)
  values (o.id, uid, v_changes, v_previous, v_note)
  returning id into v_id;

  -- Prévenir ceux qui gèrent ses structures (sinon l'administration générale).
  for target in
    select distinct r.user_id from public.structure_roles r
    join public.structure_members sm on sm.structure_id = r.structure_id
    where sm.user_id = uid and sm.status = 'active'
      and r.role in ('responsable', 'gestionnaire_membres') and r.user_id <> uid
    union
    select r.user_id from public.organization_roles r
    where r.organization_id = o.id and r.role = 'org_admin' and r.user_id <> uid
  loop
    perform private.notify(target, 'organization', o.short_name || ' – Fiche de membre',
      format('%s demande à corriger sa fiche de membre.', private.full_name(uid)),
      '/espace/' || o.slug || '/admin/demandes-profil');
  end loop;
  return v_id;
end;
$$;

revoke all on function public.my_profile_request_submit(text, text, text, text, text, text, text)
  from public, anon;
grant execute on function public.my_profile_request_submit(text, text, text, text, text, text, text)
  to authenticated;

create or replace function public.org_profile_request_decide(
  p_id uuid, p_approve boolean, p_note text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
  r public.org_profile_requests;
  o public.organizations;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  select * into r from public.org_profile_requests where id = p_id for update;
  if not found then
    raise exception 'Demande introuvable.' using errcode = 'P0002';
  end if;
  o := private.require_organization(r.organization_id);
  if not private.handles_member_profile(o.id, r.user_id) or r.user_id = uid then
    raise exception 'Vous ne pouvez pas traiter cette demande.'
      using errcode = '42501', hint = 'access_denied:organization';
  end if;
  if r.status <> 'pending' then
    raise exception 'Cette demande est déjà traitée.' using errcode = '22023';
  end if;
  perform private.inspect_input('note', v_note);
  if not p_approve and (v_note is null or char_length(v_note) < 3) then
    raise exception 'Indiquez le motif du refus.' using errcode = '22023';
  end if;

  update public.org_profile_requests
  set status = case when p_approve then 'approved' else 'rejected' end,
      decided_by = uid, decided_at = now(), decision_note = v_note
  where id = r.id;
  if p_approve then
    update public.organization_members
    set region = r.changes ->> 'region', departement = r.changes ->> 'departement',
        commune = r.changes ->> 'commune', localite = r.changes ->> 'localite',
        profession = case when r.changes ? 'profession' then r.changes ->> 'profession'
                          else profession end
    where organization_id = o.id and user_id = r.user_id;
  end if;
  perform private.notify(r.user_id, 'organization', o.short_name || ' – Fiche de membre',
    case when p_approve then 'Votre demande de modification est acceptée : votre fiche est à jour.'
      else format('Votre demande de modification est refusée. Motif : %s', v_note) end,
    null);
  perform private.audit(uid, 'structure_member_decided',
    format('a %s la modification de fiche de %s',
      case when p_approve then 'accepté' else 'refusé' end, private.full_name(r.user_id)));
end;
$$;
