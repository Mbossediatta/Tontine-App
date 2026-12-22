begin;
create extension if not exists pgtap with schema extensions;
select plan(3);

select is(private.add_periods('2026-01-01', 'biweekly', 1), '2026-01-16'::date,
  'a quinzaine lasts 15 days');
select is(private.add_periods('2026-01-01', 'biweekly', 6), '2026-04-01'::date,
  '6 tours of 15 days last 90 days (3 months)');
select is(private.round_due_date('2026-01-01', 'biweekly', 1, 1), '2026-01-05'::date,
  'the due date stays the chosen weekday, inside the quinzaine');

select * from finish();
rollback;
