-- Quinzaine = 15 jours (et non plus 14) : une tontine « tous les 15 jours » de 6 tours
-- dure 90 jours, 3 mois, comme les membres le comptent.
--
-- - Les tontines créent tous leurs tours au démarrage : celles déjà en cours gardent leurs
--   dates ; seules les tontines démarrées après ce changement suivent les 15 jours.
-- - La date limite d'un tour reste le jour de la semaine choisi, dans la dernière
--   quinzaine du tour (toujours compris dans ses 15 jours).
-- - Le Denthie ouvre chaque période à partir de la dernière ouverte (et non plus de la date
--   de départ) : un Denthie en cours ne saute pas de jours.

create or replace function private.add_periods(
  p_start date, p_frequency public.frequency, p_count integer
)
returns date
language sql
immutable
set search_path = ''
as $$
  select case p_frequency
    when 'daily' then p_start + p_count
    when 'weekly' then p_start + 7 * p_count
    when 'biweekly' then p_start + 15 * p_count
    else (p_start + make_interval(months => p_count))::date
  end
$$;

create or replace function private.denthie_open_period(p_group uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  g public.groups;
  open_d date;
  next_number integer;
begin
  select * into g from public.groups where id = p_group for update;
  if not found or g.kind <> 'denthie' or g.status <> 'active' then
    return false;
  end if;
  if exists (
    select 1 from public.rounds
    where group_id = g.id and cycle = g.current_cycle
      and ((purpose = 'turn' and status <> 'paid_out') or purpose = 'distribution')
  ) then
    return false;
  end if;
  -- Une période après la dernière ouverte (la première : la date de départ). Un Denthie
  -- en cours garde ainsi ses dates quand la longueur d'une période change.
  open_d := coalesce((
    select private.add_periods(max(r.open_date), g.frequency, 1) from public.rounds r
    where r.group_id = g.id and r.cycle = g.current_cycle and r.purpose = 'turn'
  ), g.start_date);
  if g.end_date is not null and open_d >= g.end_date then
    return false;
  end if;
  select coalesce(max(number), 0) + 1 into next_number from public.rounds
  where group_id = g.id and cycle = g.current_cycle;
  insert into public.rounds (group_id, cycle, number, open_date, due_date, recipient_type,
    pot_amount, status, purpose)
  values (g.id, g.current_cycle, next_number, open_d,
    private.round_due_date(open_d, g.frequency, g.payment_due_day, 1),
    'members', g.contribution_amount * private.active_share_count(g.id), 'open', 'turn');
  return true;
end;
$$;
