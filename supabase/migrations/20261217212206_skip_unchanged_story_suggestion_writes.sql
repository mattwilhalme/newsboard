-- Only pending suggestions participate in review, auto-merge and expiration.
-- Keep their score and recency ordering without indexing historical rows.
create index story_match_suggestions_pending_order_idx
  on newsboard_private.story_match_suggestions (status, score desc, last_scored_at desc)
  where status = 'pending';
drop index newsboard_private.story_match_suggestions_status_score_idx;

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
  where q.status = 'pending'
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
