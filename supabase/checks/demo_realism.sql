-- Check for migration 20261206000000_demo_realism.sql (wait spread, leaves, no-shows, surveys).
-- Run the whole file at once in the Supabase SQL Editor. It saves nothing: everything happens
-- inside "begin ... rollback". Run it when nobody is testing the app (the trigger is paused for a
-- few seconds, as in demo_tick.sql).
-- Before you run it: "Clear demo data" is not needed; the numbers below count only rows that
-- this check makes or changes.
--
-- What it does: adds 1 real waiting test visit at each site, turns the simulator on and runs
-- 72 ticks (6 hours). After each tick every demo time moves back 5 minutes (pattern from
-- demo_tick.sql step 2). The load stays at this hour's value for the whole check, because the
-- simulator reads the real clock.
--
-- Expected result, one row per site and number (the ids are random, so these are ranges):
--   load                        the site's load this hour (see demo_site_profiles.sql)
--   recalls                     about 360 / (15 / load) at load 1, so 20 to 30
--   average gap (min)           about 15 / load (12 to 20 at load near 1)
--   min gap (min)               5 or 10 (a tick is 5 minutes, so every gap is a multiple of 5)
--   max gap (min)               25 or more at load near 1; 20 or more at load 1.3 or higher
--                               (spread: one run can be 1.5 times the normal gap)
--   left                        0 to 5 (0.15% per waiting visit per run; 0 is possible)
--   no_show                     0 to 3 (1 visit in 25; 0 is possible)
--   arrived                     more than 0
--   surveys                     more than 0, about 3 in 10 of arrived visits older than 2 hours
--   average score               7 to 9
--   real visits changed         0 (both sites together)

begin;

select setseed(0.42);

create temp table realism_rows (site text, check_case text, value numeric);

update public.site_settings set offsite_paused = false;
update public.demo_settings set
  seen_chance = 0.70, on_my_way_chance = 0.70, still_here_chance = 0.70, arrive_chance = 0.50,
  quick_recall_chance = 0.50, home_start_chance = 0.10, desk_offer_chance = 0.80, english_share = 0.70
where id = 1;

-- Demo visits that already exist are left out of every count below.
create temp table demo_before as select id from public.visits where is_demo = true;

-- One real waiting test visit per site. The simulator must never touch it.
insert into public.visits
  (code, access_token, site, source, ctas_level, language, status, triaged_at, offered_at, is_demo)
values
  (public.demo_new_code(), public.demo_new_token(), 'A', 'desk', 4, 'en', 'waiting', now(), now(), false),
  (public.demo_new_code(), public.demo_new_token(), 'B', 'desk', 5, 'en', 'waiting', now(), now(), false);

create temp table real_before as
select id, version, status from public.visits where is_demo = false;

update public.demo_settings set running = true;

do $$
begin
  for i in 1..72 loop
    perform public.simulate_demo_tick();
    alter table public.visits disable trigger visits_before_write;
    update public.visits set
      created_at = created_at - interval '5 minutes',
      triaged_at = triaged_at - interval '5 minutes',
      offered_at = offered_at - interval '5 minutes',
      last_still_here_at = last_still_here_at - interval '5 minutes',
      called_at = called_at - interval '5 minutes',
      seen_at = seen_at - interval '5 minutes',
      confirmed_at = confirmed_at - interval '5 minutes',
      review_flagged_at = review_flagged_at - interval '5 minutes',
      arrived_at = arrived_at - interval '5 minutes',
      closed_at = closed_at - interval '5 minutes',
      followup_paused_until = followup_paused_until - interval '5 minutes'
    where is_demo = true;
    alter table public.visits enable trigger visits_before_write;
  end loop;
end $$;

-- The demo visits this check made.
create temp table made as
select v.* from public.visits v
where v.is_demo = true and v.id not in (select id from demo_before);

-- This hour's load per site, the same sum as in the simulator.
insert into realism_rows
select s.site, 'load',
  round((case when s.site = 'A'
     then array[0.7, 0.4, 0.8, 1.4, 1.5, 1.3, 1.0, 0.9]
     else array[0.6, 0.4, 0.6, 0.9, 1.1, 1.4, 1.6, 1.4] end
  )[1 + floor(extract(hour from now() at time zone 'America/Toronto') / 3)::integer]
  * (0.8 + 0.4 * (abs(hashtext((now() at time zone 'America/Toronto')::date::text || s.site)::bigint) % 1001) / 1000.0), 2)
from unnest(array['A', 'B']) as s(site);

-- Recall gaps: minutes between one call-back and the next at the same site.
create temp table gaps as
select site, extract(epoch from called_at - lag(called_at) over (partition by site order by called_at)) / 60 as gap
from (select distinct site, called_at from made where called_at is not null) c;

insert into realism_rows select site, 'recalls', count(*) from made where called_at is not null group by site;
insert into realism_rows select site, 'average gap (min)', round(avg(gap), 1) from gaps group by site;
insert into realism_rows select site, 'min gap (min)', round(min(gap), 1) from gaps group by site;
insert into realism_rows select site, 'max gap (min)', round(max(gap), 1) from gaps group by site;
insert into realism_rows
select s.site, 'left', (select count(*) from made m where m.site = s.site and m.status = 'removed' and m.removed_reason = 'left')
from unnest(array['A', 'B']) as s(site);
insert into realism_rows
select s.site, 'no_show', (select count(*) from made m where m.site = s.site and m.status = 'removed' and m.removed_reason = 'no_show')
from unnest(array['A', 'B']) as s(site);
insert into realism_rows
select s.site, 'arrived', (select count(*) from made m where m.site = s.site and m.status = 'arrived')
from unnest(array['A', 'B']) as s(site);
insert into realism_rows
select s.site, 'surveys', (select count(*) from made m where m.site = s.site and m.survey_score is not null)
from unnest(array['A', 'B']) as s(site);
insert into realism_rows
select site, 'average score', round(avg(survey_score), 1) from made where survey_score is not null group by site;

insert into realism_rows
select 'A+B', 'real visits changed', count(*)
from real_before b
left join public.visits v on v.id = b.id
where v.id is null or v.version <> b.version or v.status <> b.status;

select site, check_case, value from realism_rows order by site, check_case;

rollback;
