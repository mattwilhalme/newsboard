begin;

-- Preserve the most recent completed source attempt and failure for each
-- crawler origin. The source-run ledger remains authoritative.
create table newsboard_private.crawler_latest_attempts (
  source_id text not null references public.sources(id),
  kind text not null check (kind in ('primary','browser')),
  failed_only boolean not null,
  run_id uuid not null,
  completed_at timestamptz not null,
  success boolean not null,
  error text,
  primary key (source_id, kind, failed_only)
);
alter table newsboard_private.crawler_latest_attempts enable row level security;
revoke all on newsboard_private.crawler_latest_attempts from public,anon,authenticated;
grant select on newsboard_private.crawler_latest_attempts to anon,authenticated;
grant select,insert,update,delete on newsboard_private.crawler_latest_attempts to service_role;
create policy read_latest_crawler_attempts on newsboard_private.crawler_latest_attempts
  for select to anon,authenticated using (true);

-- Serialize this one-time backfill with source-run changes.
-- Acquire the ledgers in crawler write order so backfilling cannot deadlock
-- with the transaction that saves a hero and its corresponding attempt.
set local lock_timeout = '10s';
lock table public.crawler_runs,public.hero_runs,public.crawler_source_runs in share row exclusive mode;
insert into newsboard_private.crawler_latest_attempts
  (source_id,kind,failed_only,run_id,completed_at,success,error)
select distinct on (sr.source_id,kind,flags.failed_only)
  sr.source_id,
  case when r.trigger in ('github_backup','github_browser_gap_fill') then 'browser' else 'primary' end kind,
  flags.failed_only,sr.run_id,sr.completed_at,sr.success,sr.error
from public.crawler_source_runs sr
join public.crawler_runs r on r.id=sr.run_id
cross join (values (false),(true)) flags(failed_only)
where not flags.failed_only or not sr.success
order by sr.source_id,kind,flags.failed_only,sr.completed_at desc,sr.run_id desc;

-- Rebuild only when a previously cached attempt is corrected or removed.
create function newsboard_private.refresh_latest_crawler_attempts(p_source text)
returns void language plpgsql security invoker set search_path='' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('newsboard-latest-attempt:'||p_source,0));
  delete from newsboard_private.crawler_latest_attempts where source_id=p_source;
  insert into newsboard_private.crawler_latest_attempts
    (source_id,kind,failed_only,run_id,completed_at,success,error)
  select distinct on (kind,flags.failed_only)
    sr.source_id,
    case when r.trigger in ('github_backup','github_browser_gap_fill') then 'browser' else 'primary' end kind,
    flags.failed_only,sr.run_id,sr.completed_at,sr.success,sr.error
  from public.crawler_source_runs sr
  join public.crawler_runs r on r.id=sr.run_id
  cross join (values (false),(true)) flags(failed_only)
  where sr.source_id=p_source and (not flags.failed_only or not sr.success)
  order by kind,flags.failed_only,sr.completed_at desc,sr.run_id desc;
end;
$$;

create function newsboard_private.maintain_latest_crawler_attempts()
returns trigger language plpgsql security invoker set search_path='' as $$
declare
  origin text;
begin
  if tg_op='UPDATE' and (old.source_id,old.run_id,old.completed_at,old.success,old.error)
      is not distinct from (new.source_id,new.run_id,new.completed_at,new.success,new.error) then
    return new;
  end if;
  if tg_op<>'INSERT' then
    perform pg_advisory_xact_lock(hashtextextended('newsboard-latest-attempt:'||old.source_id,0));
    if exists (select 1 from newsboard_private.crawler_latest_attempts
               where source_id=old.source_id and run_id=old.run_id) then
      perform newsboard_private.refresh_latest_crawler_attempts(old.source_id);
    end if;
  end if;
  if tg_op='DELETE' then return old; end if;

  perform pg_advisory_xact_lock(hashtextextended('newsboard-latest-attempt:'||new.source_id,0));
  select case when trigger in ('github_backup','github_browser_gap_fill') then 'browser' else 'primary' end
  into strict origin from public.crawler_runs where id=new.run_id;

  insert into newsboard_private.crawler_latest_attempts as latest
    (source_id,kind,failed_only,run_id,completed_at,success,error)
  select new.source_id,origin,flags.failed_only,new.run_id,new.completed_at,new.success,new.error
  from (values (false),(true)) flags(failed_only)
  where not flags.failed_only or not new.success
  on conflict (source_id,kind,failed_only) do update set
    run_id=excluded.run_id,completed_at=excluded.completed_at,success=excluded.success,error=excluded.error
  where (excluded.completed_at,excluded.run_id) >= (latest.completed_at,latest.run_id)
    and (excluded.run_id,excluded.completed_at,excluded.success,excluded.error)
      is distinct from (latest.run_id,latest.completed_at,latest.success,latest.error);
  return new;
end;
$$;

create trigger maintain_latest_crawler_attempts
after insert or update of source_id,run_id,completed_at,success,error or delete on public.crawler_source_runs
for each row execute function newsboard_private.maintain_latest_crawler_attempts();

-- Changing the parent origin changes how its attempts are classified.
create function newsboard_private.maintain_crawler_run_origin()
returns trigger language plpgsql security invoker set search_path='' as $$
declare source text;
begin
  for source in select source_id from public.crawler_source_runs
    where run_id=new.id order by source_id
  loop
    perform newsboard_private.refresh_latest_crawler_attempts(source);
  end loop;
  return new;
end;
$$;
create trigger maintain_crawler_run_origin after update of trigger on public.crawler_runs
for each row when (old.trigger is distinct from new.trigger)
execute function newsboard_private.maintain_crawler_run_origin();

revoke all on function newsboard_private.refresh_latest_crawler_attempts(text),
  newsboard_private.maintain_latest_crawler_attempts(),newsboard_private.maintain_crawler_run_origin()
  from public,anon,authenticated;
grant execute on function newsboard_private.refresh_latest_crawler_attempts(text),
  newsboard_private.maintain_latest_crawler_attempts(),newsboard_private.maintain_crawler_run_origin()
  to service_role;

create or replace view public.v_crawler_attempt_status with(security_invoker=true) as
select p.source_id,
 case
  when j.status in('pending','running') and j.deadline_at>now() then j.status
  when j.status in('pending','running','failed') then 'failed'
  when j.status='succeeded' then 'success'
  when a.success then 'success'
  when a.success=false and p.browser_fallback_enabled and (b.completed_at is null or b.completed_at<a.completed_at) then 'pending'
  when a.success=false and b.success and b.completed_at>=a.completed_at then 'success'
  when a.success=false then 'failed'
  when b.success then 'success'
  when b.success=false then 'failed'
  else 'pending' end as crawl_status,
 greatest(a.completed_at,b.completed_at) as completed_at,
 coalesce(j.error,case when not b.success then b.error end,case when not a.success then a.error end) as error,
 a.completed_at as primary_attempt_at,a.success as primary_success,a.error as primary_error,
 case when p.method='browser' then 'delegated' when a.success then 'succeeded' when a.success=false then 'failed' else 'unattempted' end as primary_status,
 case when j.status in('pending','running') and j.deadline_at<=now() then 'failed' else coalesce(j.status,case when b.success then 'succeeded' when b.success=false then 'failed' else 'not_requested' end) end as browser_status,
 j.requested_at as browser_requested_at,j.started_at as browser_started_at,j.completed_at as browser_completed_at,
 p.browser_fallback_enabled,
 greatest(a.completed_at,b.completed_at,j.started_at,j.requested_at) as last_attempt_at,
 greatest(f.completed_at,case when j.status='failed' then j.completed_at when j.status in('pending','running') and j.deadline_at<=now() then j.deadline_at end) as last_failure_at
from public.crawler_publishers p
left join public.crawler_browser_jobs j using(source_id)
left join newsboard_private.crawler_latest_attempts a
  on a.source_id=p.source_id and a.kind='primary' and not a.failed_only and p.method='http'
left join newsboard_private.crawler_latest_attempts b
  on b.source_id=p.source_id and b.kind='browser' and not b.failed_only
left join lateral (
  select max(completed_at) completed_at from newsboard_private.crawler_latest_attempts
  where source_id=p.source_id and failed_only and (kind='browser' or p.method='http')
) f on true;

-- Maintain the same all-time counts and observation bounds for each headline
-- pair. The recent-history request can then read only the relevant groups.
create table newsboard_private.hero_headline_summary (
  source_id text not null,
  url text not null,
  title text not null,
  first_seen timestamptz not null,
  last_seen timestamptz not null,
  seen_count bigint not null check (seen_count>0),
  primary key (source_id,url,title)
);
create index hero_headline_summary_recent_idx
  on newsboard_private.hero_headline_summary (source_id,last_seen desc);
alter table newsboard_private.hero_headline_summary enable row level security;
revoke all on newsboard_private.hero_headline_summary from public,anon,authenticated;
grant select on newsboard_private.hero_headline_summary to anon,authenticated;
grant select,insert,update,delete on newsboard_private.hero_headline_summary to service_role;
create policy read_hero_headline_summary on newsboard_private.hero_headline_summary
  for select to anon using (true);

insert into newsboard_private.hero_headline_summary
  (source_id,url,title,first_seen,last_seen,seen_count)
select source_id,url,title,min(observed_at),max(observed_at),count(*)
from public.hero_runs
where ok and url is not null and title is not null
group by source_id,url,title;

create function newsboard_private.refresh_hero_headline_summary(p_source text,p_url text,p_title text)
returns void language plpgsql security invoker set search_path='' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('newsboard-headline:'||p_source,0));
  delete from newsboard_private.hero_headline_summary
    where source_id=p_source and url=p_url and title=p_title;
  insert into newsboard_private.hero_headline_summary
    (source_id,url,title,first_seen,last_seen,seen_count)
  select p_source,p_url,p_title,min(observed_at),max(observed_at),count(*)
  from public.hero_runs
  where source_id=p_source and url=p_url and title=p_title and ok
  having count(*)>0;
end;
$$;

create function newsboard_private.maintain_hero_headline_summary()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='UPDATE' and (old.source_id,old.url,old.title,old.observed_at,old.ok)
      is not distinct from (new.source_id,new.url,new.title,new.observed_at,new.ok) then
    return new;
  end if;

  -- Ordinary crawls only add one observation. Corrections and removals
  -- recompute the affected old key so the bounds and count stay exact.
  if tg_op<>'INSERT' and old.ok and old.url is not null and old.title is not null then
    perform newsboard_private.refresh_hero_headline_summary(old.source_id,old.url,old.title);
    if tg_op='DELETE' then return old; end if;
    if (new.source_id,new.url,new.title) is not distinct from (old.source_id,old.url,old.title) then
      return new;
    end if;
  end if;
  if tg_op='DELETE' then return old; end if;

  if new.ok and new.url is not null and new.title is not null then
    if tg_op='UPDATE' then
      perform newsboard_private.refresh_hero_headline_summary(new.source_id,new.url,new.title);
      return new;
    end if;
    perform pg_advisory_xact_lock(hashtextextended('newsboard-headline:'||new.source_id,0));
    insert into newsboard_private.hero_headline_summary as summary
      (source_id,url,title,first_seen,last_seen,seen_count)
    values (new.source_id,new.url,new.title,new.observed_at,new.observed_at,1)
    on conflict (source_id,url,title) do update set
      first_seen=least(summary.first_seen,excluded.first_seen),
      last_seen=greatest(summary.last_seen,excluded.last_seen),
      seen_count=summary.seen_count+1;
  end if;
  return new;
end;
$$;
create trigger maintain_hero_headline_summary
after insert or update of source_id,url,title,observed_at,ok or delete on public.hero_runs
for each row execute function newsboard_private.maintain_hero_headline_summary();
revoke all on function newsboard_private.maintain_hero_headline_summary(),
  newsboard_private.refresh_hero_headline_summary(text,text,text) from public,anon,authenticated;
grant execute on function newsboard_private.maintain_hero_headline_summary(),
  newsboard_private.refresh_hero_headline_summary(text,text,text) to service_role;

create function public.newsboard_headline_history() returns jsonb
language sql stable security invoker set search_path='' as $$
select jsonb_build_object('generatedAt',now(),'sources',coalesce(
  jsonb_object_agg(s.id,jsonb_build_object('entries',coalesce(h.entries,'[]'::jsonb))),
  '{}'::jsonb))
from public.sources s
left join public.crawler_current c on c.source_id=s.id
left join lateral (
  select jsonb_agg(jsonb_build_object('title',title,'url',url,
    'firstSeenAt',first_seen,'lastSeenAt',last_seen,'seenCount',seen_count)
    order by last_seen) entries
  from newsboard_private.hero_headline_summary
  where source_id=s.id
    and (last_seen>now()-interval '7 days' or url=c.item->>'url')
) h on true;
$$;

-- Clients can paint the current observations independently of history.
create function public.newsboard_snapshot(p_include_history boolean) returns jsonb
language sql stable security invoker set search_path='' as $$
with current_payload as (
  select jsonb_object_agg(p.source_id,jsonb_build_object(
    'ok',c.source_id is not null,'updatedAt',c.observed_at,'updated_at',c.observed_at,
    'firstSeenAt',c.first_seen_at,'lastChangeAt',c.last_change_at,'sourceName',s.name,
    'kind',s.kind,'homeUrl',s.home_url,'item',c.item,
    'items',case when s.kind='discovery' then c.items else null end,
    'health',jsonb_build_object(
      'crawlStatus',cs.crawl_status,'definitiveFailure',cs.crawl_status='failed',
      'lastAttemptSuccess',case when cs.crawl_status='success' then true when cs.crawl_status='failed' then false else null end,
      'lastSuccessfulCrawlAt',c.observed_at,'lastAttemptAt',cs.last_attempt_at,
      'lastFailureAt',cs.last_failure_at,'lastHeadlineChangeAt',c.last_change_at,
      'latestError',cs.error,'method',p.method,'browserFallbackAvailable',p.browser_fallback_enabled,
      'primaryAttempt',jsonb_build_object('status',cs.primary_status,'completedAt',cs.primary_attempt_at,'success',cs.primary_success,'error',cs.primary_error),
      'browserAttempt',jsonb_build_object('status',cs.browser_status,'requestedAt',cs.browser_requested_at,'startedAt',cs.browser_started_at,'completedAt',cs.browser_completed_at)))) payload
  from public.crawler_publishers p
  join public.sources s on s.id=p.source_id
  left join public.crawler_current c on c.source_id=p.source_id
  left join public.v_crawler_attempt_status cs on cs.source_id=p.source_id
)
select jsonb_build_object(
  'cacheLike',jsonb_build_object('generatedAt',now(),'sources',coalesce((select payload from current_payload),'{}'::jsonb)),
  'history',case when p_include_history then public.newsboard_headline_history() else null end
);
$$;


create or replace function public.newsboard_snapshot() returns jsonb
language sql stable security invoker set search_path='' as $$
  select public.newsboard_snapshot(true);
$$;

revoke all on function public.newsboard_snapshot(boolean),public.newsboard_headline_history() from public;
grant execute on function public.newsboard_snapshot(boolean),public.newsboard_headline_history() to anon,authenticated,service_role;
notify pgrst,'reload schema';
commit;
