begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000e1', 'tr-super@users.calebasse.invalid'),
  ('00000000-0000-0000-0000-0000000000e2', 'tr-admin@users.calebasse.invalid'),
  ('00000000-0000-0000-0000-0000000000e3', 'tr-treasurer@users.calebasse.invalid'),
  ('00000000-0000-0000-0000-0000000000e4', 'tr-member@users.calebasse.invalid');
insert into public.profiles (id, first_name, last_name, phone, global_role) values
  ('00000000-0000-0000-0000-0000000000e1', 'Super', 'Admin', '770000601', 'super_admin'),
  ('00000000-0000-0000-0000-0000000000e2', 'Awa', 'Générale', '770000602', 'user'),
  ('00000000-0000-0000-0000-0000000000e3', 'Modou', 'Trésorier', '770000603', 'user'),
  ('00000000-0000-0000-0000-0000000000e4', 'Fatou', 'Militante', '770000604', 'user');

create temp table ids (k text primary key, id uuid) on commit drop;
grant all on ids to authenticated;

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e1"}', true);
insert into ids select 'org', public.organization_save(null, 'Organisation tranches', 'OTR', 'otr',
  '#1A5BA8', null);
select public.organization_set_role((select id from ids where k = 'org'), '770000602', 'org_admin', true);

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e2"}', true);
insert into ids select 'jeunes', public.structure_save((select id from ids where k = 'org'), null,
  'Mouvement des jeunes', 'mouvement', null, null, null, null);
select public.structure_set_role((select id from ids where k = 'jeunes'), '770000603', 'tresorier', true);

reset role;
insert into public.structure_members (structure_id, user_id, status, decided_at)
values ((select id from ids where k = 'jeunes'), '00000000-0000-0000-0000-0000000000e4', 'active', now());

-- Cotisation mensuelle de 5 000 F, sans tranches au départ.
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e3"}', true);
insert into ids select 'cotis', public.org_fund_save((select id from ids where k = 'jeunes'), null,
  'Cotisation mensuelle', 'cotisation', 5000, 'monthly', current_date, 5, null);

reset role;
select throws_ok(
  format($$ select public.svc_org_payment_prepare('00000000-0000-0000-0000-0000000000e4', %L, 2000, 'wave') $$,
    (select id from ids where k = 'cotis')),
  '22023', 'Payez une ou plusieurs échéances entières, au montant exact.',
  'without tranches, only whole installments are accepted');

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e4"}', true);
select is((public.my_org_payables('otr') -> 'funds' -> 0 ->> 'allowPartial')::boolean, false,
  'the member is not offered tranches by default');

-- Le trésorier accepte les tranches sur la caisse.
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e3"}', true);
select lives_ok(format($$ select public.org_fund_save(%L, %L, 'Cotisation mensuelle', 'cotisation',
  5000, 'monthly', current_date, 5, null, true) $$,
  (select id from ids where k = 'jeunes'), (select id from ids where k = 'cotis')),
  'the treasurer turns tranches on');
select lives_ok(format($$ select public.org_fund_save(%L, %L, 'Cotisation du mois', 'cotisation',
  5000, 'monthly', current_date, 5, null) $$,
  (select id from ids where k = 'jeunes'), (select id from ids where k = 'cotis')),
  'saving without the setting keeps it');
reset role;
select is((select allow_partial from public.org_funds where id = (select id from ids where k = 'cotis')),
  true, 'tranches stay on');

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e4"}', true);
select is(
  (public.my_org_payables('otr') -> 'funds' -> 0 ->> 'allowPartial')::boolean
    and (public.my_org_payables('otr') ->> 'minPartial')::int = 500,
  true, 'the member is offered tranches of at least 500 F');

reset role;
select throws_ok(
  format($$ select public.svc_org_payment_prepare('00000000-0000-0000-0000-0000000000e4', %L, 300, 'wave') $$,
    (select id from ids where k = 'cotis')),
  '22023', null, 'a tranche is at least 500 F');
select throws_ok(
  format($$ select public.svc_org_payment_prepare('00000000-0000-0000-0000-0000000000e4', %L, %s, 'wave') $$,
    (select id from ids where k = 'cotis'),
    (select sum(amount_due - amount_paid) + 1 from public.org_installments
     where fund_id = (select id from ids where k = 'cotis')
       and user_id = '00000000-0000-0000-0000-0000000000e4')),
  '22023', null, 'a tranche never goes beyond what is left');

-- Tranche de 2 000 F payée en ligne : la première échéance devient partielle.
insert into ids select 'intent', (public.svc_org_payment_prepare('00000000-0000-0000-0000-0000000000e4',
  (select id from ids where k = 'cotis'), 2000, 'wave') ->> 'intentId')::uuid;
select public.svc_org_payment_set_token((select id from ids where k = 'intent'), 'TOK-TR');
select is(
  public.svc_org_payment_confirm((select id from ids where k = 'intent'),
    (select amount + service_fee from public.org_payment_intents where id = (select id from ids where k = 'intent')),
    'TOK-TR', '770000604'),
  'ok', 'the tranche is confirmed');
select is(
  (select amount_paid from public.org_installments
   where fund_id = (select id from ids where k = 'cotis')
     and user_id = '00000000-0000-0000-0000-0000000000e4'
   order by due_date limit 1),
  2000, 'the oldest installment is partly paid');
select is(
  (select paid_at from public.org_installments
   where fund_id = (select id from ids where k = 'cotis')
     and user_id = '00000000-0000-0000-0000-0000000000e4'
   order by due_date limit 1),
  null, 'it is not marked as paid yet');

-- Les frais d'adhésion n'acceptent jamais les tranches.
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000e3"}', true);
insert into ids select 'adhesion', public.org_fund_save((select id from ids where k = 'jeunes'), null,
  'Frais d''adhésion', 'adhesion', 5000, 'monthly', current_date, 5, null, true);
reset role;
select is((select allow_partial from public.org_funds where id = (select id from ids where k = 'adhesion')),
  false, 'the membership fee never takes tranches');
select throws_ok(
  format($$ select public.svc_org_payment_prepare('00000000-0000-0000-0000-0000000000e4', %L, 2000, 'wave') $$,
    (select id from ids where k = 'adhesion')),
  '22023', 'Les frais d’adhésion se paient en une fois, au montant exact.',
  'the membership fee is still paid in one go');

select * from finish();
rollback;
