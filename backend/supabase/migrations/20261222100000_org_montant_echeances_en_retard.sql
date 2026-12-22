-- Un nouveau montant de caisse (frais d'adhésion, cotisation…) s'applique à toutes les
-- échéances encore non payées, même en retard : avant, seules les échéances à venir
-- suivaient, et un militant en retard voyait toujours l'ancien montant. Une échéance
-- entamée (même en partie) ou dispensée garde son montant ; les paiements ne bougent pas.

create or replace function public.org_fund_save(
  p_structure uuid,
  p_id uuid,
  p_name text,
  p_kind public.org_fund_kind,
  p_amount integer,
  p_frequency public.org_fund_frequency,
  p_start_date date,
  p_due_day integer,
  p_end_date date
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
      due_day, end_date, created_by)
    values (s.id, clean_name, p_kind, v_amount, v_frequency, p_start_date, coalesce(p_due_day, 5),
      p_end_date, uid)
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

-- Rattrapage : les échéances non entamées restées à l'ancien montant d'une caisse modifiée.
update public.org_installments i
set amount_due = f.amount
from public.org_funds f
where f.id = i.fund_id
  and f.kind <> 'volontaire' and f.amount > 0
  and i.amount_paid = 0 and i.exempted_at is null
  and i.amount_due <> f.amount;
