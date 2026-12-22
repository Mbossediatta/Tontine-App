-- Cotisations payées en ligne par tranches (AFP et autres organisations).
--
-- - L'admin coche, caisse par caisse, « Accepter le paiement par tranches » (cotisations
--   et cotisations exceptionnelles seulement ; les frais d'adhésion se paient toujours en
--   une fois, au montant exact).
-- - Caisse cochée : en plus des mensualités entières, le militant peut payer le montant
--   qu'il veut, à partir de 500 FCFA (ou ce qui reste, s'il reste moins), sans dépasser
--   ce qui reste à payer. Le paiement remplit d'abord l'échéance la plus ancienne ; une
--   échéance entamée reste « partielle » jusqu'à son solde.

alter table public.org_funds add column allow_partial boolean not null default false;

-- Tranche la plus petite acceptée en ligne.
create or replace function private.org_min_partial()
returns integer
language sql
immutable
set search_path = ''
as $$ select 500 $$;

revoke all on function private.org_min_partial() from public, anon, authenticated;

create or replace function private.org_fund_json(f public.org_funds)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', f.id, 'structureId', f.structure_id, 'name', f.name, 'kind', f.kind,
    'amount', f.amount, 'frequency', f.frequency, 'startDate', f.start_date,
    'dueDay', f.due_day, 'endDate', f.end_date, 'isClosed', f.is_closed,
    'createdAt', f.created_at, 'allowPartial', f.allow_partial,
    -- Attendu : échéances arrivées à terme (non exemptées) ; encaissé : paiements valides.
    'expected', coalesce((
      select sum(i.amount_due) from public.org_installments i
      where i.fund_id = f.id and i.exempted_at is null and i.due_date <= current_date), 0),
    'collected', coalesce((
      select sum(p.amount) from public.org_payments p
      where p.fund_id = f.id and p.cancelled_at is null), 0),
    'remaining', coalesce((
      select sum(i.amount_due - i.amount_paid) from public.org_installments i
      where i.fund_id = f.id and i.exempted_at is null and i.due_date < current_date), 0),
    'lateMembers', (
      select count(distinct i.user_id) from public.org_installments i
      where i.fund_id = f.id and i.exempted_at is null and i.due_date < current_date
        and i.amount_paid < i.amount_due)
  )
$$;

drop function public.org_fund_save(uuid, uuid, text, public.org_fund_kind, integer,
  public.org_fund_frequency, date, integer, date);

create or replace function public.org_fund_save(
  p_structure uuid,
  p_id uuid,
  p_name text,
  p_kind public.org_fund_kind,
  p_amount integer,
  p_frequency public.org_fund_frequency,
  p_start_date date,
  p_due_day integer,
  p_end_date date,
  p_allow_partial boolean default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.org_structures := private.require_structure(p_structure);
  uid uuid := private.require_money_rights(s.id);
  clean_name text := btrim(coalesce(p_name, ''));
  v_frequency public.org_fund_frequency :=
    case when p_kind in ('adhesion', 'exceptionnelle', 'volontaire') then 'once' else p_frequency end;
  v_amount integer := case when p_kind = 'volontaire' then 0 else coalesce(p_amount, 0) end;
  saved_id uuid := p_id;
  previous public.org_funds;
begin
  perform private.inspect_input('name', clean_name);
  if char_length(clean_name) not between 3 and 80 then
    raise exception 'Le nom doit contenir entre 3 et 80 caractères.' using errcode = '22023';
  end if;
  if p_kind <> 'volontaire' and v_amount < 100 then
    raise exception 'Le montant doit être d’au moins 100 FCFA.' using errcode = '22023';
  end if;
  if v_amount > 10000000 then
    raise exception 'Montant trop élevé.' using errcode = '22023';
  end if;
  if p_kind = 'cotisation' and v_frequency = 'once' then
    raise exception 'Choisissez la périodicité de la cotisation.' using errcode = '22023';
  end if;
  if p_start_date is null then
    raise exception 'Indiquez la date de début.' using errcode = '22023';
  end if;
  if p_end_date is not null and p_end_date < p_start_date then
    raise exception 'La date de fin doit suivre la date de début.' using errcode = '22023';
  end if;
  if coalesce(p_due_day, 5) not between 1 and 28 then
    raise exception 'Le jour d’échéance doit être entre 1 et 28.' using errcode = '22023';
  end if;
  if s.status = 'archived' then
    raise exception 'Cette structure est archivée.' using errcode = '22023';
  end if;

  if p_id is null then
    insert into public.org_funds (structure_id, name, kind, amount, frequency, start_date,
      due_day, end_date, created_by, allow_partial)
    values (s.id, clean_name, p_kind, v_amount, v_frequency, p_start_date, coalesce(p_due_day, 5),
      p_end_date, uid, p_kind in ('cotisation', 'exceptionnelle') and coalesce(p_allow_partial, false))
    returning id into saved_id;
  else
    select * into previous from public.org_funds where id = p_id and structure_id = s.id;
    if not found then
      raise exception 'Cette caisse est introuvable.' using errcode = 'P0002';
    end if;
    if previous.kind <> p_kind then
      raise exception 'Le type d’une caisse ne change pas : créez-en une autre.' using errcode = '22023';
    end if;
    -- Les échéances déjà créées gardent leurs dates ; toutes celles qui ne sont pas
    -- entamées (même en retard) suivent le nouveau montant.
    update public.org_funds
    set name = clean_name, amount = v_amount, end_date = p_end_date,
        allow_partial = p_kind in ('cotisation', 'exceptionnelle')
          and coalesce(p_allow_partial, previous.allow_partial),
        frequency = case when exists (select 1 from public.org_installments i where i.fund_id = p_id)
                         then previous.frequency else v_frequency end,
        start_date = case when exists (select 1 from public.org_installments i where i.fund_id = p_id)
                          then previous.start_date else p_start_date end,
        due_day = case when exists (select 1 from public.org_installments i where i.fund_id = p_id)
                       then previous.due_day else coalesce(p_due_day, 5) end
    where id = p_id;
    update public.org_installments i
    set amount_due = v_amount
    where i.fund_id = p_id and i.amount_paid = 0
      and i.exempted_at is null and v_amount > 0;
    -- Fin avancée : les échéances non entamées après la fin disparaissent.
    if p_end_date is not null then
      delete from public.org_installments i
      where i.fund_id = p_id and i.due_date > p_end_date and i.amount_paid = 0
        and not exists (select 1 from public.org_payment_allocations a where a.installment_id = i.id);
    end if;
  end if;

  perform private.org_generate_installments(saved_id);
  perform private.audit(uid, 'org_fund_saved',
    format(case when p_id is null then 'a créé la caisse « %s » de « %s »'
                else 'a modifié la caisse « %s » de « %s »' end, clean_name, s.name));
  return saved_id;
end;
$$;

revoke all on function public.org_fund_save(uuid, uuid, text, public.org_fund_kind, integer,
  public.org_fund_frequency, date, integer, date, boolean) from public, anon;
grant execute on function public.org_fund_save(uuid, uuid, text, public.org_fund_kind, integer,
  public.org_fund_frequency, date, integer, date, boolean) to authenticated;

create or replace function public.svc_org_payment_prepare(
  p_user uuid, p_fund uuid, p_amount integer, p_method public.org_payment_method
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  f public.org_funds := private.require_fund(p_fund);
  s public.org_structures := private.require_structure(f.structure_id);
  o public.organizations := private.require_organization(s.organization_id);
  fee_percent numeric := coalesce(
    (select (x.payment ->> 'feePercent')::numeric from public.platform_settings x), 0);
  pay_mode text := coalesce((select x.payment ->> 'mode' from public.platform_settings x), 'test');
  v_fee integer;
  v_id uuid;
  v_open integer;
begin
  if o.is_suspended or s.status <> 'active' or f.is_closed then
    raise exception 'Cette caisse n’accepte pas de paiement pour le moment.' using errcode = '22023';
  end if;
  if p_method not in ('wave', 'orange_money') then
    raise exception 'Choisissez Wave ou Orange Money.' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.structure_members sm
    where sm.structure_id = s.id and sm.user_id = p_user and sm.status = 'active'
  ) then
    raise exception 'Vous n’êtes pas membre de cette structure.' using errcode = '42501',
      hint = 'access_denied:organization';
  end if;
  if (select count(*) from public.org_payment_intents x
      where x.user_id = p_user and x.created_at > now() - interval '1 hour') >= 10 then
    raise exception 'Trop de tentatives de paiement. Réessayez dans une heure.' using errcode = 'P0001',
      hint = 'too_many';
  end if;

  if f.kind = 'volontaire' then
    if coalesce(p_amount, 0) < 100 or p_amount > 2000000 then
      raise exception 'Montant invalide (100 FCFA au moins).' using errcode = '22023';
    end if;
  else
    perform private.org_generate_installments(f.id);
    if not exists (select 1 from private.org_exact_amounts(f.id, p_user)) then
      raise exception 'Rien à payer dans cette caisse : vous êtes à jour.' using errcode = '22023';
    end if;
    if f.allow_partial and f.kind in ('cotisation', 'exceptionnelle') then
      -- Tranche libre : au moins 500 FCFA (ou le reste), jamais plus que le reste.
      select a.total_open into v_open from private.org_open_amounts(f.id, p_user) a;
      if coalesce(p_amount, 0) > v_open then
        raise exception 'Le montant dépasse ce qui reste à payer (%).',
          private.format_amount(v_open) using errcode = '22023';
      end if;
      if coalesce(p_amount, 0) < least(private.org_min_partial(), v_open) then
        raise exception 'Une tranche est d’au moins %.',
          private.format_amount(private.org_min_partial()) using errcode = '22023';
      end if;
    elsif not exists (
      select 1 from private.org_exact_amounts(f.id, p_user) a
      where a.amount = p_amount and (f.kind <> 'adhesion' or a.installments = (
        select count(*) from private.org_exact_amounts(f.id, p_user)))
    ) then
      raise exception '%', case when f.kind = 'adhesion'
        then 'Les frais d’adhésion se paient en une fois, au montant exact.'
        else 'Payez une ou plusieurs échéances entières, au montant exact.' end
        using errcode = '22023';
    end if;
  end if;

  v_fee := ceil(p_amount * fee_percent / 100)::integer;
  insert into public.org_payment_intents (organization_id, fund_id, user_id, amount,
    service_fee, method)
  values (o.id, f.id, p_user, p_amount, v_fee, p_method)
  returning id into v_id;

  return jsonb_build_object(
    'intentId', v_id, 'amount', p_amount, 'serviceFee', v_fee, 'total', p_amount + v_fee,
    'fundName', f.name, 'structureName', s.name, 'shortName', o.short_name,
    'slug', o.slug, 'mode', pay_mode);
end;
$$;

create or replace function public.my_org_payables(p_slug text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid uuid := private.require_uid();
  o public.organizations := private.require_org_by_slug(p_slug);
  f record;
begin
  for f in
    select x.id from public.org_funds x
    join public.org_structures s on s.id = x.structure_id
    join public.structure_members sm on sm.structure_id = s.id and sm.user_id = uid
      and sm.status = 'active'
    where s.organization_id = o.id and not x.is_closed and x.kind <> 'volontaire'
  loop
    perform private.org_generate_installments(f.id);
  end loop;
  return jsonb_build_object(
    'minPartial', private.org_min_partial(),
    'feePercent', coalesce((select (x.payment ->> 'feePercent')::numeric
                            from public.platform_settings x), 0),
    'funds', coalesce((
      select jsonb_agg(jsonb_build_object(
        'fundId', x.id, 'fundName', x.name, 'kind', x.kind, 'amount', x.amount,
        'frequency', x.frequency, 'structureId', s.id, 'structureName', s.name,
        'dueNow', a.due_now, 'totalOpen', a.total_open,
        'allowPartial', x.allow_partial and x.kind in ('cotisation', 'exceptionnelle'),
        'choices', case when x.kind = 'volontaire' then '[]'::jsonb else coalesce((
          select jsonb_agg(jsonb_build_object('installments', c.installments,
            'amount', c.amount, 'lastDue', c.last_due) order by c.installments)
          from private.org_exact_amounts(x.id, uid) c
          where x.kind <> 'adhesion'
             or c.installments = (select count(*) from private.org_exact_amounts(x.id, uid))
        ), '[]'::jsonb) end
      ) order by s.name, x.name)
      from public.org_funds x
      join public.org_structures s on s.id = x.structure_id and s.status = 'active'
      join public.structure_members sm on sm.structure_id = s.id and sm.user_id = uid
        and sm.status = 'active'
      cross join lateral private.org_open_amounts(x.id, uid) a
      where s.organization_id = o.id and not x.is_closed
        and (x.kind = 'volontaire' or a.total_open > 0)
    ), '[]'::jsonb)
  );
end;
$$;
