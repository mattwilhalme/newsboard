begin;
set local lock_timeout='10s';

-- The wide suggestion ledger only needs its pair key indexed. Keep the
-- recency ordering in a narrow projection of the pending review queue.
-- Timestamp refreshes on the ledger can then use heap-only tuple updates.
create table newsboard_private.story_pending_order (
  story_a uuid not null,
  story_b uuid not null,
  score numeric not null,
  last_scored_at timestamptz not null,
  primary key(story_a,story_b)
);
create index story_pending_order_score_idx
  on newsboard_private.story_pending_order(score desc,last_scored_at desc);
alter table newsboard_private.story_pending_order enable row level security;
revoke all on newsboard_private.story_pending_order from public,anon,authenticated;
grant select,insert,update,delete on newsboard_private.story_pending_order to service_role;

lock table newsboard_private.story_match_suggestions in share row exclusive mode;
insert into newsboard_private.story_pending_order(story_a,story_b,score,last_scored_at)
select story_a,story_b,score,last_scored_at
from newsboard_private.story_match_suggestions where status='pending';
analyze newsboard_private.story_pending_order;

create function newsboard_private.maintain_story_pending_order()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='TRUNCATE' then
    delete from newsboard_private.story_pending_order;
    return null;
  end if;
  if tg_op<>'INSERT' and old.status='pending' then
    if tg_op='DELETE' or new.status<>'pending'
       or (old.story_a,old.story_b) is distinct from (new.story_a,new.story_b) then
      delete from newsboard_private.story_pending_order
      where story_a=old.story_a and story_b=old.story_b;
    end if;
  end if;
  if tg_op='DELETE' then return old; end if;

  if new.status='pending' then
    insert into newsboard_private.story_pending_order as q(story_a,story_b,score,last_scored_at)
    values(new.story_a,new.story_b,new.score,new.last_scored_at)
    on conflict(story_a,story_b) do update
    set score=excluded.score,last_scored_at=excluded.last_scored_at
    where (q.score,q.last_scored_at) is distinct from (excluded.score,excluded.last_scored_at);
  end if;
  return new;
end;
$$;

create trigger maintain_story_pending_order_insert
after insert on newsboard_private.story_match_suggestions
for each row when (new.status='pending')
execute function newsboard_private.maintain_story_pending_order();
create trigger maintain_story_pending_order_update
after update of story_a,story_b,status,score,last_scored_at on newsboard_private.story_match_suggestions
for each row when (old.status='pending' or new.status='pending')
execute function newsboard_private.maintain_story_pending_order();
create trigger maintain_story_pending_order_delete
after delete on newsboard_private.story_match_suggestions
for each row when (old.status='pending')
execute function newsboard_private.maintain_story_pending_order();
create trigger maintain_story_pending_order_truncate
after truncate on newsboard_private.story_match_suggestions
for each statement execute function newsboard_private.maintain_story_pending_order();
revoke all on function newsboard_private.maintain_story_pending_order() from public,anon,authenticated;
grant execute on function newsboard_private.maintain_story_pending_order() to service_role;

create or replace function public.newsboard_story_store_suggestions(p_rows jsonb)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  item jsonb;
  pair_a uuid;
  pair_b uuid;
  incoming_status text;
  incoming_version text;
  incoming_score numeric;
  incoming_hash text;
  incoming_evidence jsonb;
  processed integer := 0;
begin
  update newsboard_private.story_match_suggestions q
  set status = 'expired', last_scored_at = now()
  from newsboard_private.story_pending_order p
  where q.story_a=p.story_a and q.story_b=p.story_b and q.status = 'pending'
    and (
      not exists (select 1 from public.stories where id = q.story_a)
      or not exists (select 1 from public.stories where id = q.story_b)
      or (select count(distinct source_id) from public.story_members where story_id = q.story_a) <> 1
      or (select count(distinct source_id) from public.story_members where story_id = q.story_b) <> 1
    );

  for item in select value from jsonb_array_elements(coalesce(p_rows, '[]')) loop
    pair_a := least((item->>'story_a')::uuid, (item->>'story_b')::uuid);
    pair_b := greatest((item->>'story_a')::uuid, (item->>'story_b')::uuid);
    incoming_status := case when (item->>'qualifies')::boolean then 'pending' else 'expired' end;
    incoming_version := item->>'matcher_version';
    incoming_score := (item->>'score')::numeric;
    incoming_hash := item->>'evidence_hash';
    incoming_evidence := item->'evidence';
    processed := processed + 1;

    update newsboard_private.story_match_suggestions q
    set last_scored_at = now()
    where q.story_a = pair_a and q.story_b = pair_b
      and q.matcher_version = incoming_version and q.score = incoming_score
      and q.evidence_hash = incoming_hash and q.evidence = incoming_evidence
      and (
        (incoming_status = 'expired' and q.status = 'expired')
        or (incoming_status = 'pending' and q.status = 'skipped')
        or (incoming_status = 'pending' and q.status = 'pending'
            and q.reviewed_at is null and q.reviewer is null)
      );
    if found then
      continue;
    end if;

    insert into newsboard_private.story_match_suggestions as q
      (story_a, story_b, status, matcher_version, score, evidence_hash, evidence)
    values
      (pair_a, pair_b, incoming_status, incoming_version, incoming_score,
       incoming_hash, incoming_evidence)
    on conflict (story_a, story_b) do update
    set status = case
          when excluded.status = 'pending' and q.status = 'skipped'
            and q.evidence_hash = excluded.evidence_hash then 'skipped'
          else excluded.status
        end,
        matcher_version = excluded.matcher_version,
        score = excluded.score,
        evidence_hash = excluded.evidence_hash,
        evidence = excluded.evidence,
        last_scored_at = now(),
        reviewed_at = case
          when excluded.status = 'expired'
            or (q.status = 'skipped' and q.evidence_hash = excluded.evidence_hash)
          then q.reviewed_at
        end,
        reviewer = case
          when excluded.status = 'expired'
            or (q.status = 'skipped' and q.evidence_hash = excluded.evidence_hash)
          then q.reviewer
        end;
  end loop;

  return processed;
end;
$$;

-- Order the narrow queue before doing per-pair eligibility lookups. The
-- lateral lookup prevents the planner from scanning and validating every
-- pending suggestion before applying the limit.
create or replace function public.newsboard_story_pending_suggestions(p_limit int default 30) returns jsonb
language sql stable security invoker set search_path='' as $$
 select coalesce(jsonb_agg(evidence order by score desc,last_scored_at desc),'[]'::jsonb)
 from (
   select q.evidence,p.score,p.last_scored_at
   from (
     select * from newsboard_private.story_pending_order
     order by score desc,last_scored_at desc offset 0
   ) p cross join lateral (
     select q.evidence from newsboard_private.story_match_suggestions q
     where q.story_a=p.story_a and q.story_b=p.story_b and q.status='pending'
       and exists(select 1 from public.stories where id=q.story_a)
       and exists(select 1 from public.stories where id=q.story_b)
       and (select count(distinct source_id) from public.story_members where story_id=q.story_a)=1
       and (select count(distinct source_id) from public.story_members where story_id=q.story_b)=1
     offset 0
   ) q
   order by p.score desc,p.last_scored_at desc limit least(100,greatest(1,p_limit))
 ) x;
$$;

create or replace function public.newsboard_story_auto_merge_suggestions(p_limit integer default 8,p_min_score numeric default 0.84) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare candidate record;merge_source_id uuid;merge_target_id uuid;used_ids uuid[]:=array[]::uuid[];merged_count integer:=0;failed_count integer:=0;failures jsonb:='[]'::jsonb;
begin
 if p_min_score<0.75 or p_min_score>1 then raise exception 'Auto-merge score must be between 0.75 and 1';end if;
 for candidate in
  select q.*
  from (
    select * from newsboard_private.story_pending_order where score>=p_min_score
    order by score desc,last_scored_at desc offset 0
  ) p cross join lateral (
    select q.* from newsboard_private.story_match_suggestions q
    where q.story_a=p.story_a and q.story_b=p.story_b and q.status='pending' and q.score>=p_min_score
      and exists(select 1 from public.story_members m where m.story_id=q.story_a group by m.story_id having count(distinct m.source_id)=1)
      and exists(select 1 from public.story_members m where m.story_id=q.story_b group by m.story_id having count(distinct m.source_id)=1)
    for update of q skip locked
  ) q
  order by p.score desc,p.last_scored_at desc limit least(25,greatest(1,p_limit))
 loop
  if candidate.story_a=any(used_ids) or candidate.story_b=any(used_ids) then continue;end if;
  merge_source_id:=nullif(candidate.evidence->>'source_story_id','')::uuid;merge_target_id:=nullif(candidate.evidence->>'target_story_id','')::uuid;
  if merge_source_id is null or merge_target_id is null or not(merge_source_id in(candidate.story_a,candidate.story_b)) or not(merge_target_id in(candidate.story_a,candidate.story_b)) or merge_source_id=merge_target_id then continue;end if;
  begin
   perform public.newsboard_story_merge(merge_source_id,merge_target_id,'Automatic high-confidence matcher suggestion','story-intelligence-auto');
   update public.story_assignments set metadata=metadata-'manual_correction'-'manual_merge_source_story_id'-'manual_target_story_id'-'manual_reviewer'-'manual_corrected_at'||jsonb_build_object('automatic_suggestion_merge',true,'automatic_merge_source_story_id',merge_source_id,'automatic_target_story_id',merge_target_id,'automatic_matcher_version',candidate.matcher_version,'automatic_match_score',candidate.score,'automatic_merged_at',now()) where story_id=merge_target_id and metadata->>'manual_merge_source_story_id'=merge_source_id::text;
   insert into newsboard_private.story_match_decisions(story_a,story_b,decision,matcher_version,score,evidence,reviewer) values(merge_source_id,merge_target_id,'merge',candidate.matcher_version,candidate.score,candidate.evidence,'story-intelligence-auto');
   update newsboard_private.story_match_suggestions set status='merged',reviewed_at=now(),reviewer='story-intelligence-auto' where story_a=candidate.story_a and story_b=candidate.story_b;
   used_ids:=array_append(array_append(used_ids,merge_source_id),merge_target_id);merged_count:=merged_count+1;
  exception when others then failed_count:=failed_count+1;failures:=failures||jsonb_build_array(jsonb_build_object('story_a',candidate.story_a,'story_b',candidate.story_b,'error',left(sqlerrm,300)));end;
 end loop;
 return jsonb_build_object('merged',merged_count,'failed',failed_count,'minimum_score',p_min_score,'failures',failures);
end $$;


-- The projection is populated using the existing pending index. Drop the old
-- timestamp index only after all three queue consumers have been replaced.
drop index newsboard_private.story_match_suggestions_pending_order_idx;
alter table newsboard_private.story_match_suggestions set (fillfactor=80);
notify pgrst,'reload schema';
commit;
