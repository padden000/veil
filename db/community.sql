-- VEIL: コミュニティ型の対面攻略 (2026-12-08). Paste into the Supabase SQL Editor and run once, after manage.sql; running it again is safe.
--
-- What players add, kept apart from VEIL's own numbers (実戦データ) and from staff articles:
--   1. 対面評価   mu_votes      自分有利 / 五分 / 相手有利 (overall, and optionally 序盤・中盤・終盤), one vote per person per 評価期間, changeable
--                 mu_resets     a 評価期間 ends only when staff say a balance change touched the matchup; old periods stay as 過去パッチの評価
--   2. 攻略投稿   mu_tips       short tips for one matchup and lane, with the patch they were written in
--   3. 投稿評価   post_votes    参考になった / 現環境では違う on tips and answers, one per person, changeable
--   4. Q&A        qa_questions, qa_answers   ベストアンサー chosen by the asker
--   5. 通報       reports       anyone logged in can report; staff hide or dismiss
--   6. AI         ai_summaries  empty for now: a place for future summaries / translations, always shown labelled as AI
-- Nothing is deleted when a patch comes out. Every vote, tip, question and answer keeps the patch it was made in.
-- A tip, question or answer that is "deleted" is only hidden (deleted_at), so history and votes stay consistent.
-- All writes go through the functions below, which check login, 登録停止 and how much one person may post a day.
-- Votes on a matchup are stored once for the pair, whichever side the voter played, so 「マイヤ vs モスコブ」 and
-- 「モスコブ vs マイヤ」 show the same community view from each side.

-- ---------- helpers ----------
create or replace function public.veil_current_patch() returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select version from public.patch_notes order by released_on desc, id desc limit 1), '')
$$;

create or replace function public.veil_can_post() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'ログインしてください'; end if;
  if exists (select 1 from public.profiles where id = me and banned) then raise exception '登録が停止されているため、投稿や評価はできません'; end if;
  return me;
end $$;

create or replace function public.veil_check_matchup(p_you text, p_enemy text, p_lane text) returns void
language plpgsql stable security definer set search_path = '' as $$
begin
  if p_you is null or p_enemy is null or p_you = p_enemy then raise exception 'ヒーローの組み合わせが正しくありません'; end if;
  if not exists (select 1 from public.heroes where id = p_you) or not exists (select 1 from public.heroes where id = p_enemy) then raise exception 'ヒーローが見つかりません'; end if;
  if p_lane is null or p_lane not in ('EXP', 'GOLD', 'MID', 'JUNGLE', 'ROAM') then raise exception 'レーンが正しくありません'; end if;
end $$;

-- ---------- 1. 対面評価 ----------
create table if not exists public.mu_resets (
  id      bigint generated always as identity primary key,
  hero    text not null references public.heroes (id),
  other   text references public.heroes (id),          -- null = every matchup of hero
  patch   text not null default '',
  reason  text not null default '' check (char_length(reason) <= 200),
  at      timestamptz not null default now(),
  by_user uuid references public.profiles (id) on delete set null
);
create index if not exists mu_resets_hero on public.mu_resets (hero, at desc);
alter table public.mu_resets enable row level security;
revoke all on public.mu_resets from anon, authenticated;

create table if not exists public.mu_votes (
  id           bigint generated always as identity primary key,
  voter        uuid not null references public.profiles (id) on delete cascade,
  hero_lo      text not null references public.heroes (id),
  hero_hi      text not null references public.heroes (id),
  lane         text not null check (lane in ('EXP', 'GOLD', 'MID', 'JUNGLE', 'ROAM')),
  period_start timestamptz not null,
  overall      text not null check (overall in ('lo', 'even', 'hi')),
  early        text check (early in ('lo', 'even', 'hi')),
  mid          text check (mid in ('lo', 'even', 'hi')),
  late         text check (late in ('lo', 'even', 'hi')),
  voter_side   text not null check (voter_side in ('lo', 'hi')),   -- which hero the voter said they play
  patch        text not null default '',
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (hero_lo < hero_hi),
  unique (voter, hero_lo, hero_hi, lane, period_start)
);
create index if not exists mu_votes_pair on public.mu_votes (hero_lo, hero_hi, lane, period_start);
alter table public.mu_votes enable row level security;
revoke all on public.mu_votes from anon, authenticated;

-- the 評価期間 a pair is in now starts at the latest reset that touches either hero for this pair
create or replace function public.veil_mu_period(a text, b text) returns timestamptz
language sql stable security definer set search_path = '' as $$
  select coalesce(max(r.at), '2000-01-01 00:00:00+00'::timestamptz) from public.mu_resets r
  where (r.hero = a and (r.other is null or r.other = b)) or (r.hero = b and (r.other is null or r.other = a))
$$;

-- p_* are from the voter's side: 'you' / 'even' / 'enemy'
create or replace function public.mu_vote(p_you text, p_enemy text, p_lane text, p_overall text,
                                          p_early text default null, p_mid text default null, p_late text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); lo text; hi text; flip boolean; ps timestamptz;
  conv text[];
begin
  perform public.veil_check_matchup(p_you, p_enemy, p_lane);
  if p_overall not in ('you', 'even', 'enemy') then raise exception '総合の評価を選んでください'; end if;
  if (p_early is not null and p_early not in ('you', 'even', 'enemy')) or (p_mid is not null and p_mid not in ('you', 'even', 'enemy'))
     or (p_late is not null and p_late not in ('you', 'even', 'enemy')) then raise exception '評価の値が正しくありません'; end if;
  flip := p_you > p_enemy; lo := least(p_you, p_enemy); hi := greatest(p_you, p_enemy);
  select array_agg(case when v is null then null when v = 'even' then 'even' when (v = 'you') <> flip then 'lo' else 'hi' end order by n)
    into conv from unnest(array[p_overall, p_early, p_mid, p_late]) with ordinality as t(v, n);
  ps := public.veil_mu_period(lo, hi);
  insert into public.mu_votes (voter, hero_lo, hero_hi, lane, period_start, overall, early, mid, late, voter_side, patch)
  values (me, lo, hi, p_lane, ps, conv[1], conv[2], conv[3], conv[4], case when flip then 'hi' else 'lo' end, public.veil_current_patch())
  on conflict (voter, hero_lo, hero_hi, lane, period_start) do update
    set overall = excluded.overall, early = excluded.early, mid = excluded.mid, late = excluded.late,
        voter_side = excluded.voter_side, patch = excluded.patch, updated_at = now();
end $$;

create or replace function public.mu_unvote(p_you text, p_enemy text, p_lane text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); lo text := least(p_you, p_enemy); hi text := greatest(p_you, p_enemy);
begin
  if me is null then raise exception 'ログインしてください'; end if;
  delete from public.mu_votes where voter = me and hero_lo = lo and hero_hi = hi and lane = p_lane and period_start = public.veil_mu_period(lo, hi);
end $$;

-- the community board for one matchup, from p_you's side: this period, my vote, past periods, AI summary if any
create or replace function public.mu_board(p_you text, p_enemy text, p_lane text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare lo text := least(p_you, p_enemy); hi text := greatest(p_you, p_enemy); flip boolean := p_you > p_enemy;
  ps timestamptz; res jsonb; me uuid := auth.uid();
begin
  ps := public.veil_mu_period(lo, hi);
  with v as (
    select period_start,
      case when overall = 'even' then 'even' when (overall = 'lo') <> flip then 'you' else 'enemy' end as o,
      case when early is null then null when early = 'even' then 'even' when (early = 'lo') <> flip then 'you' else 'enemy' end as e,
      case when mid   is null then null when mid   = 'even' then 'even' when (mid   = 'lo') <> flip then 'you' else 'enemy' end as m,
      case when late  is null then null when late  = 'even' then 'even' when (late  = 'lo') <> flip then 'you' else 'enemy' end as l
    from public.mu_votes where hero_lo = lo and hero_hi = hi and lane = p_lane
  ), cnt as (
    select period_start,
      jsonb_build_object('total', count(*), 'you', count(*) filter (where o = 'you'), 'even', count(*) filter (where o = 'even'), 'enemy', count(*) filter (where o = 'enemy')) as overall,
      jsonb_build_object('total', count(e), 'you', count(*) filter (where e = 'you'), 'even', count(*) filter (where e = 'even'), 'enemy', count(*) filter (where e = 'enemy')) as early,
      jsonb_build_object('total', count(m), 'you', count(*) filter (where m = 'you'), 'even', count(*) filter (where m = 'even'), 'enemy', count(*) filter (where m = 'enemy')) as mid,
      jsonb_build_object('total', count(l), 'you', count(*) filter (where l = 'you'), 'even', count(*) filter (where l = 'even'), 'enemy', count(*) filter (where l = 'enemy')) as late
    from v group by period_start
  )
  select jsonb_build_object(
    'period_start', ps,
    'period_patch', (select r.patch from public.mu_resets r where r.at = ps and ((r.hero in (lo, hi)) and (r.other is null or r.other in (lo, hi))) order by r.id desc limit 1),
    'period_reason', (select r.reason from public.mu_resets r where r.at = ps and ((r.hero in (lo, hi)) and (r.other is null or r.other in (lo, hi))) order by r.id desc limit 1),
    'current', coalesce((select jsonb_build_object('overall', overall, 'early', early, 'mid', mid, 'late', late) from cnt where period_start = ps),
                        jsonb_build_object('overall', jsonb_build_object('total', 0, 'you', 0, 'even', 0, 'enemy', 0))),
    'past', coalesce((select jsonb_agg(jsonb_build_object('start', c.period_start, 'overall', c.overall,
                         'patch', (select r.patch from public.mu_resets r where r.at = c.period_start and r.hero in (lo, hi) order by r.id desc limit 1))
                       order by c.period_start desc) from cnt c where c.period_start < ps), '[]'::jsonb),
    'mine', (select jsonb_build_object(
               'overall', case when x.overall = 'even' then 'even' when (x.overall = 'lo') <> flip then 'you' else 'enemy' end,
               'early', case when x.early is null then null when x.early = 'even' then 'even' when (x.early = 'lo') <> flip then 'you' else 'enemy' end,
               'mid', case when x.mid is null then null when x.mid = 'even' then 'even' when (x.mid = 'lo') <> flip then 'you' else 'enemy' end,
               'late', case when x.late is null then null when x.late = 'even' then 'even' when (x.late = 'lo') <> flip then 'you' else 'enemy' end,
               'updated_at', x.updated_at)
             from public.mu_votes x where me is not null and x.voter = me and x.hero_lo = lo and x.hero_hi = hi and x.lane = p_lane and x.period_start = ps),
    'ai', (select jsonb_build_object('body', a.body, 'source_count', a.source_count, 'generated_at', a.generated_at, 'patch', a.patch)
           from public.ai_summaries a where a.scope = 'matchup' and a.scope_key = p_you || '|' || p_enemy || '|' || p_lane and a.kind = 'summary' and a.lang = 'ja'
           order by a.generated_at desc limit 1),
    'patch_now', public.veil_current_patch()
  ) into res;
  return res;
end $$;

-- staff: start a new 評価期間 for one pair (p_other given) or for every matchup of p_hero (p_other null)
create or replace function public.mu_reset(p_hero text, p_other text, p_reason text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(public.my_role(), '') not in ('manager', 'admin') then raise exception '運営か管理者だけができます'; end if;
  if not exists (select 1 from public.heroes where id = p_hero) or (p_other is not null and not exists (select 1 from public.heroes where id = p_other)) then raise exception 'ヒーローが見つかりません'; end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception '区切る理由(どの調整か)を書いてください'; end if;
  insert into public.mu_resets (hero, other, patch, reason, by_user) values (p_hero, p_other, public.veil_current_patch(), left(btrim(p_reason), 200), auth.uid());
  perform public.veil_log('mu_reset', null, null, jsonb_build_object('hero', p_hero, 'other', p_other, 'reason', left(btrim(p_reason), 200), 'patch', public.veil_current_patch()));
end $$;

-- ---------- 2. 攻略投稿 ----------
create table if not exists public.mu_tips (
  id              bigint generated always as identity primary key,
  author          uuid references public.profiles (id) on delete set null,
  hero            text not null references public.heroes (id),    -- the side the author played (自分のヒーロー)
  enemy           text not null references public.heroes (id),
  lane            text not null check (lane in ('EXP', 'GOLD', 'MID', 'JUNGLE', 'ROAM')),
  topic           text not null default 'other' check (topic in ('move', 'skill', 'timing', 'item', 'phase', 'other')),
  body            text not null check (char_length(body) between 1 and 500),
  lang            text not null default 'ja',
  patch           text not null default '',
  created_at      timestamptz not null default now(),
  edited_at       timestamptz,
  state           text not null default 'active' check (state in ('active', 'invalid')),   -- invalid = the author says it no longer works
  confirmed_patch text,                                       -- 今も有効 pressed while this patch was current
  confirmed_at    timestamptz,
  hidden          boolean not null default false,             -- hidden by staff
  deleted_at      timestamptz
);
create index if not exists mu_tips_pair on public.mu_tips (hero, enemy, lane, created_at desc);
create index if not exists mu_tips_author on public.mu_tips (author, created_at desc);
alter table public.mu_tips enable row level security;
revoke all on public.mu_tips from anon, authenticated;

create or replace function public.post_tip(p_you text, p_enemy text, p_lane text, p_topic text, p_body text) returns bigint
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); b text := btrim(coalesce(p_body, '')); n int; new_id bigint;
begin
  perform public.veil_check_matchup(p_you, p_enemy, p_lane);
  if coalesce(p_topic, '') not in ('move', 'skill', 'timing', 'item', 'phase', 'other') then raise exception '種類を選んでください'; end if;
  if b = '' then raise exception '内容を書いてください'; end if;
  if char_length(b) > 500 then raise exception '500文字までにしてください'; end if;
  select count(*) into n from public.mu_tips where author = me and created_at > now() - interval '1 day';
  if n >= 10 then raise exception '攻略の投稿は1日10件までです'; end if;
  if exists (select 1 from public.mu_tips where author = me and body = b and created_at > now() - interval '1 day' and deleted_at is null) then raise exception '同じ内容をすでに投稿しています'; end if;
  insert into public.mu_tips (author, hero, enemy, lane, topic, body, patch) values (me, p_you, p_enemy, p_lane, p_topic, b, public.veil_current_patch()) returning id into new_id;
  return new_id;
end $$;

create or replace function public.edit_tip(p_id bigint, p_topic text, p_body text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); b text := btrim(coalesce(p_body, ''));
begin
  if coalesce(p_topic, '') not in ('move', 'skill', 'timing', 'item', 'phase', 'other') then raise exception '種類を選んでください'; end if;
  if b = '' or char_length(b) > 500 then raise exception '内容は1〜500文字で書いてください'; end if;
  -- editing counts as checking it again in the current patch
  update public.mu_tips set topic = p_topic, body = b, edited_at = now(), state = 'active',
         confirmed_patch = public.veil_current_patch(), confirmed_at = now()
  where id = p_id and author = me and deleted_at is null;
  if not found then raise exception '自分の投稿だけ直せます'; end if;
end $$;

-- 今も有効 ('valid') / 現在は無効 ('invalid'); 修正する is edit_tip
create or replace function public.confirm_tip(p_id bigint, p_state text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post();
begin
  if p_state not in ('valid', 'invalid') then raise exception '選択が正しくありません'; end if;
  update public.mu_tips set state = case when p_state = 'valid' then 'active' else 'invalid' end,
         confirmed_patch = public.veil_current_patch(), confirmed_at = now()
  where id = p_id and author = me and deleted_at is null;
  if not found then raise exception '自分の投稿だけ確認できます'; end if;
end $$;

create or replace function public.delete_post(p_kind text, p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); staff boolean := coalesce(public.my_role(), '') in ('manager', 'admin'); who uuid;
begin
  if me is null then raise exception 'ログインしてください'; end if;
  if p_kind = 'tip' then select author into who from public.mu_tips where id = p_id and deleted_at is null;
  elsif p_kind = 'question' then select author into who from public.qa_questions where id = p_id and deleted_at is null;
  elsif p_kind = 'answer' then select author into who from public.qa_answers where id = p_id and deleted_at is null;
  else raise exception '種類が正しくありません'; end if;
  if not found then raise exception '見つかりません'; end if;
  if who is distinct from me and not staff then raise exception '自分の投稿だけ消せます'; end if;
  if p_kind = 'tip' then update public.mu_tips set deleted_at = now() where id = p_id;
  elsif p_kind = 'question' then update public.qa_questions set deleted_at = now() where id = p_id;
  else update public.qa_answers set deleted_at = now() where id = p_id;
       update public.qa_questions set best_answer = null where best_answer = p_id; end if;
  if who is distinct from me then perform public.veil_log('post_delete', null, who, jsonb_build_object('kind', p_kind, 'id', p_id)); end if;
end $$;

-- ---------- 3. 投稿評価 ----------
create table if not exists public.post_votes (
  kind     text not null check (kind in ('tip', 'answer')),
  post_id  bigint not null,
  voter    uuid not null references public.profiles (id) on delete cascade,
  value    text not null check (value in ('helpful', 'outdated')),
  patch    text not null default '',
  at       timestamptz not null default now(),
  primary key (kind, post_id, voter)
);
create index if not exists post_votes_post on public.post_votes (kind, post_id);
alter table public.post_votes enable row level security;
revoke all on public.post_votes from anon, authenticated;

-- p_value null takes my vote back
create or replace function public.vote_post(p_kind text, p_id bigint, p_value text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); who uuid;
begin
  if p_kind = 'tip' then select author into who from public.mu_tips where id = p_id and deleted_at is null and not hidden;
  elsif p_kind = 'answer' then select author into who from public.qa_answers where id = p_id and deleted_at is null and not hidden;
  else raise exception '種類が正しくありません'; end if;
  if not found then raise exception '見つかりません'; end if;
  if who = me then raise exception '自分の投稿は評価できません'; end if;
  if p_value is null then delete from public.post_votes where kind = p_kind and post_id = p_id and voter = me; return; end if;
  if p_value not in ('helpful', 'outdated') then raise exception '評価の値が正しくありません'; end if;
  insert into public.post_votes (kind, post_id, voter, value, patch) values (p_kind, p_id, me, p_value, public.veil_current_patch())
  on conflict (kind, post_id, voter) do update set value = excluded.value, patch = excluded.patch, at = now();
end $$;

-- tips for one matchup and lane (written by people who played p_you against p_enemy), most helpful first
create or replace function public.list_tips(p_you text, p_enemy text, p_lane text)
returns table (id bigint, author_name text, mine boolean, hero text, enemy text, lane text, topic text, body text, patch text,
               created_at timestamptz, edited_at timestamptz, state text, confirmed_patch text, confirmed_at timestamptz,
               helpful bigint, outdated bigint, my_vote text, is_staff_author boolean)
language sql stable security definer set search_path = '' as $$
  select t.id, coalesce(p.name, '(退会した人)'), t.author = auth.uid(), t.hero, t.enemy, t.lane, t.topic, t.body, t.patch,
         t.created_at, t.edited_at, t.state, t.confirmed_patch, t.confirmed_at,
         count(v.*) filter (where v.value = 'helpful'), count(v.*) filter (where v.value = 'outdated'),
         max(v.value) filter (where v.voter = auth.uid()), coalesce(p.role in ('manager', 'admin'), false)
  from public.mu_tips t left join public.profiles p on p.id = t.author
       left join public.post_votes v on v.kind = 'tip' and v.post_id = t.id
  where t.hero = p_you and t.enemy = p_enemy and t.lane = p_lane and t.deleted_at is null and not t.hidden
  group by t.id, p.name, p.role
  order by (t.state = 'invalid'), count(v.*) filter (where v.value = 'helpful') - count(v.*) filter (where v.value = 'outdated') desc, t.created_at desc
  limit 100
$$;

-- my own tips (for 再確認 on My Page)
create or replace function public.my_tips()
returns table (id bigint, hero text, enemy text, lane text, topic text, body text, patch text, created_at timestamptz, edited_at timestamptz,
               state text, confirmed_patch text, confirmed_at timestamptz, helpful bigint, outdated bigint)
language sql stable security definer set search_path = '' as $$
  select t.id, t.hero, t.enemy, t.lane, t.topic, t.body, t.patch, t.created_at, t.edited_at, t.state, t.confirmed_patch, t.confirmed_at,
         count(v.*) filter (where v.value = 'helpful'), count(v.*) filter (where v.value = 'outdated')
  from public.mu_tips t left join public.post_votes v on v.kind = 'tip' and v.post_id = t.id
  where t.author = auth.uid() and t.deleted_at is null
  group by t.id order by t.created_at desc limit 200
$$;

-- ---------- 4. Q&A ----------
create table if not exists public.qa_questions (
  id           bigint generated always as identity primary key,
  author       uuid references public.profiles (id) on delete set null,
  title        text not null check (char_length(title) between 4 and 80),
  body         text not null default '' check (char_length(body) <= 2000),
  hero         text references public.heroes (id),          -- filled when asked from a matchup page (自分のヒーロー)
  enemy        text references public.heroes (id),
  lane         text check (lane in ('EXP', 'GOLD', 'MID', 'JUNGLE', 'ROAM')),
  lang         text not null default 'ja',
  patch        text not null default '',
  created_at   timestamptz not null default now(),
  edited_at    timestamptz,
  best_answer  bigint,
  hidden       boolean not null default false,
  deleted_at   timestamptz
);
create index if not exists qa_questions_at on public.qa_questions (created_at desc);
create index if not exists qa_questions_pair on public.qa_questions (hero, enemy, lane);
alter table public.qa_questions enable row level security;
revoke all on public.qa_questions from anon, authenticated;

create table if not exists public.qa_answers (
  id           bigint generated always as identity primary key,
  question_id  bigint not null references public.qa_questions (id) on delete cascade,
  author       uuid references public.profiles (id) on delete set null,
  body         text not null check (char_length(body) between 1 and 2000),
  lang         text not null default 'ja',
  patch        text not null default '',
  created_at   timestamptz not null default now(),
  edited_at    timestamptz,
  hidden       boolean not null default false,
  deleted_at   timestamptz
);
create index if not exists qa_answers_q on public.qa_answers (question_id, created_at);
alter table public.qa_answers enable row level security;
revoke all on public.qa_answers from anon, authenticated;

create or replace function public.ask_question(p_title text, p_body text, p_you text default null, p_enemy text default null, p_lane text default null) returns bigint
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); t text := btrim(coalesce(p_title, '')); b text := btrim(coalesce(p_body, '')); n int; new_id bigint;
begin
  if char_length(t) < 4 or char_length(t) > 80 then raise exception '質問のタイトルは4〜80文字で書いてください'; end if;
  if char_length(b) > 2000 then raise exception '本文は2000文字までにしてください'; end if;
  if p_you is not null or p_enemy is not null then
    if p_you is null or p_enemy is null or p_lane is null then raise exception 'ヒーローとレーンをそろえて選んでください'; end if;
    perform public.veil_check_matchup(p_you, p_enemy, p_lane);
  elsif p_lane is not null and p_lane not in ('EXP', 'GOLD', 'MID', 'JUNGLE', 'ROAM') then raise exception 'レーンが正しくありません'; end if;
  select count(*) into n from public.qa_questions where author = me and created_at > now() - interval '1 day';
  if n >= 5 then raise exception '質問は1日5件までです'; end if;
  if exists (select 1 from public.qa_questions where author = me and title = t and created_at > now() - interval '1 day' and deleted_at is null) then raise exception '同じ質問をすでに投稿しています'; end if;
  insert into public.qa_questions (author, title, body, hero, enemy, lane, patch) values (me, t, b, p_you, p_enemy, p_lane, public.veil_current_patch()) returning id into new_id;
  return new_id;
end $$;

create or replace function public.edit_question(p_id bigint, p_title text, p_body text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); t text := btrim(coalesce(p_title, '')); b text := btrim(coalesce(p_body, ''));
begin
  if char_length(t) < 4 or char_length(t) > 80 or char_length(b) > 2000 then raise exception 'タイトルは4〜80文字、本文は2000文字までです'; end if;
  update public.qa_questions set title = t, body = b, edited_at = now() where id = p_id and author = me and deleted_at is null;
  if not found then raise exception '自分の質問だけ直せます'; end if;
end $$;

create or replace function public.answer_question(p_qid bigint, p_body text) returns bigint
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); b text := btrim(coalesce(p_body, '')); n int; who uuid; new_id bigint;
begin
  select author into who from public.qa_questions where id = p_qid and deleted_at is null and not hidden;
  if not found then raise exception 'その質問は見つかりません'; end if;
  if who = me then raise exception '自分の質問には回答できません(本文の編集で補足できます)'; end if;
  if b = '' or char_length(b) > 2000 then raise exception '回答は1〜2000文字で書いてください'; end if;
  select count(*) into n from public.qa_answers where author = me and created_at > now() - interval '1 day';
  if n >= 30 then raise exception '回答は1日30件までです'; end if;
  if exists (select 1 from public.qa_answers where author = me and question_id = p_qid and body = b and deleted_at is null) then raise exception '同じ回答をすでに投稿しています'; end if;
  insert into public.qa_answers (question_id, author, body, patch) values (p_qid, me, b, public.veil_current_patch()) returning id into new_id;
  return new_id;
end $$;

create or replace function public.edit_answer(p_id bigint, p_body text) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); b text := btrim(coalesce(p_body, ''));
begin
  if b = '' or char_length(b) > 2000 then raise exception '回答は1〜2000文字で書いてください'; end if;
  update public.qa_answers set body = b, edited_at = now() where id = p_id and author = me and deleted_at is null;
  if not found then raise exception '自分の回答だけ直せます'; end if;
end $$;

-- the asker picks (or, with p_aid null, takes back) the ベストアンサー
create or replace function public.pick_best(p_qid bigint, p_aid bigint) returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post();
begin
  if not exists (select 1 from public.qa_questions where id = p_qid and author = me and deleted_at is null) then raise exception '質問した人だけが選べます'; end if;
  if p_aid is not null and not exists (select 1 from public.qa_answers where id = p_aid and question_id = p_qid and deleted_at is null and not hidden) then raise exception 'その回答は見つかりません'; end if;
  update public.qa_questions set best_answer = p_aid where id = p_qid;
end $$;

-- the list: p_filter 'open' (回答募集中) / 'solved' (解決済み) / 'popular' (人気) / 'new' (新着); optional matchup filter
create or replace function public.list_questions(p_filter text default 'new', p_you text default null, p_enemy text default null, p_lane text default null,
                                                 lim int default 30, off int default 0)
returns table (id bigint, title text, excerpt text, hero text, enemy text, lane text, patch text, created_at timestamptz,
               author_name text, answers bigint, solved boolean, score bigint)
language sql stable security definer set search_path = '' as $$
  with q as (
    select q.*, coalesce(p.name, '(退会した人)') as author_name,
           (select count(*) from public.qa_answers a where a.question_id = q.id and a.deleted_at is null and not a.hidden) as answers,
           (select count(*) from public.qa_answers a join public.post_votes v on v.kind = 'answer' and v.post_id = a.id and v.value = 'helpful'
             where a.question_id = q.id and a.deleted_at is null and not a.hidden) as helpful
    from public.qa_questions q left join public.profiles p on p.id = q.author
    where q.deleted_at is null and not q.hidden
      and (p_you is null or q.hero = p_you) and (p_enemy is null or q.enemy = p_enemy) and (p_lane is null or q.lane = p_lane)
  )
  select id, title, left(body, 120), hero, enemy, lane, patch, created_at, author_name, answers, best_answer is not null, answers * 2 + helpful
  from q
  where (coalesce(p_filter, 'new') <> 'open' or best_answer is null) and (coalesce(p_filter, 'new') <> 'solved' or best_answer is not null)
  order by case when p_filter = 'popular' then answers * 2 + helpful end desc nulls last, created_at desc
  limit least(greatest(coalesce(lim, 30), 1), 100) offset greatest(coalesce(off, 0), 0)
$$;

create or replace function public.question_detail(p_qid bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare q record; me uuid := auth.uid(); res jsonb;
begin
  select x.*, coalesce(p.name, '(退会した人)') as author_name into q from public.qa_questions x left join public.profiles p on p.id = x.author
  where x.id = p_qid and x.deleted_at is null and not x.hidden;
  if not found then return null; end if;
  select jsonb_build_object(
    'question', jsonb_build_object('id', q.id, 'title', q.title, 'body', q.body, 'hero', q.hero, 'enemy', q.enemy, 'lane', q.lane, 'patch', q.patch,
                                   'created_at', q.created_at, 'edited_at', q.edited_at, 'author_name', q.author_name, 'mine', q.author = me, 'best_answer', q.best_answer),
    'answers', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'body', a.body, 'patch', a.patch, 'created_at', a.created_at, 'edited_at', a.edited_at,
                          'author_name', coalesce(p.name, '(退会した人)'), 'mine', a.author = me,
                          'helpful', (select count(*) from public.post_votes v where v.kind = 'answer' and v.post_id = a.id and v.value = 'helpful'),
                          'outdated', (select count(*) from public.post_votes v where v.kind = 'answer' and v.post_id = a.id and v.value = 'outdated'),
                          'my_vote', (select v.value from public.post_votes v where v.kind = 'answer' and v.post_id = a.id and v.voter = me))
                        order by (a.id = q.best_answer) desc,
                                 (select count(*) from public.post_votes v where v.kind = 'answer' and v.post_id = a.id and v.value = 'helpful')
                                 - (select count(*) from public.post_votes v where v.kind = 'answer' and v.post_id = a.id and v.value = 'outdated') desc,
                                 a.created_at)
                        from public.qa_answers a left join public.profiles p on p.id = a.author
                        where a.question_id = q.id and a.deleted_at is null and not a.hidden), '[]'::jsonb),
    'ai', (select jsonb_build_object('body', s.body, 'source_count', s.source_count, 'generated_at', s.generated_at)
           from public.ai_summaries s where s.scope = 'question' and s.scope_key = q.id::text and s.kind = 'summary' and s.lang = 'ja'
           order by s.generated_at desc limit 1)
  ) into res;
  return res;
end $$;

-- ---------- 5. 通報 ----------
create table if not exists public.reports (
  id        bigint generated always as identity primary key,
  kind      text not null check (kind in ('tip', 'question', 'answer')),
  target    bigint not null,
  reporter  uuid references public.profiles (id) on delete set null,
  reason    text not null check (reason in ('spam', 'abuse', 'wrong', 'other')),
  note      text not null default '' check (char_length(note) <= 300),
  at        timestamptz not null default now(),
  status    text not null default 'open' check (status in ('open', 'dismissed', 'hidden')),
  handled_by uuid references public.profiles (id) on delete set null,
  handled_at timestamptz,
  unique (kind, target, reporter)
);
create index if not exists reports_status on public.reports (status, at desc);
alter table public.reports enable row level security;
revoke all on public.reports from anon, authenticated;

create or replace function public.report_post(p_kind text, p_id bigint, p_reason text, p_note text default '') returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := public.veil_can_post(); n int;
begin
  if p_kind not in ('tip', 'question', 'answer') or p_reason not in ('spam', 'abuse', 'wrong', 'other') then raise exception '通報の内容が正しくありません'; end if;
  select count(*) into n from public.reports where reporter = me and at > now() - interval '1 day';
  if n >= 20 then raise exception '通報は1日20件までです'; end if;
  insert into public.reports (kind, target, reporter, reason, note) values (p_kind, p_id, me, p_reason, left(btrim(coalesce(p_note, '')), 300))
  on conflict (kind, target, reporter) do nothing;
end $$;

create or replace function public.staff_reports(p_status text default 'open', lim int default 100)
returns table (id bigint, kind text, target bigint, reason text, note text, at timestamptz, status text, reporter_name text,
               body text, author_name text, link text, reports bigint, open_count bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(public.my_role(), '') not in ('manager', 'admin') then raise exception '運営か管理者だけが見られます'; end if;
  return query
    select r.id, r.kind, r.target, r.reason, r.note, r.at, r.status, coalesce(rp.name, ''),
           coalesce(t.body, q.title || ' — ' || q.body, a.body, '(消えた投稿)'),
           coalesce(tp.name, qp.name, ap.name, ''),
           case r.kind when 'tip' then '#matchup-' || t.hero || '-' || t.enemy || '-' || lower(t.lane)
                       when 'question' then '#qa-' || r.target else '#qa-' || a.question_id end,
           (select count(*) from public.reports o where o.kind = r.kind and o.target = r.target),
           (select count(*) from public.reports o where o.status = 'open')
    from public.reports r
      left join public.profiles rp on rp.id = r.reporter
      left join public.mu_tips t on r.kind = 'tip' and t.id = r.target left join public.profiles tp on tp.id = t.author
      left join public.qa_questions q on r.kind = 'question' and q.id = r.target left join public.profiles qp on qp.id = q.author
      left join public.qa_answers a on r.kind = 'answer' and a.id = r.target left join public.profiles ap on ap.id = a.author
    where p_status = 'all' or r.status = p_status
    order by r.at desc limit least(greatest(coalesce(lim, 100), 1), 300);
end $$;

-- 'hide' hides the post (and closes every report on it), 'dismiss' closes this report, 'open' puts it back
create or replace function public.resolve_report(p_id bigint, p_action text) returns void
language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  if coalesce(public.my_role(), '') not in ('manager', 'admin') then raise exception '運営か管理者だけができます'; end if;
  select * into r from public.reports where id = p_id; if not found then raise exception '通報が見つかりません'; end if;
  if p_action = 'hide' then
    if r.kind = 'tip' then update public.mu_tips set hidden = true where id = r.target;
    elsif r.kind = 'question' then update public.qa_questions set hidden = true where id = r.target;
    else update public.qa_answers set hidden = true where id = r.target; end if;
    update public.reports set status = 'hidden', handled_by = auth.uid(), handled_at = now() where kind = r.kind and target = r.target and status = 'open';
  elsif p_action = 'dismiss' then update public.reports set status = 'dismissed', handled_by = auth.uid(), handled_at = now() where id = p_id;
  elsif p_action = 'open' then
    if r.status = 'hidden' then
      if r.kind = 'tip' then update public.mu_tips set hidden = false where id = r.target;
      elsif r.kind = 'question' then update public.qa_questions set hidden = false where id = r.target;
      else update public.qa_answers set hidden = false where id = r.target; end if;
    end if;
    update public.reports set status = 'open', handled_by = null, handled_at = null where kind = r.kind and target = r.target;
  else raise exception '操作が正しくありません'; end if;
  perform public.veil_log('report_' || p_action, null, null, jsonb_build_object('kind', r.kind, 'id', r.target, 'reason', r.reason));
end $$;

-- ---------- 6. AI (later) ----------
-- Filled only by a future job with the service key; the site reads it through mu_board / question_detail and always labels it
-- 「AIによるコミュニティ投稿の要約」. It summarises what people wrote and never says which side is right.
create table if not exists public.ai_summaries (
  id            bigint generated always as identity primary key,
  scope         text not null check (scope in ('matchup', 'question', 'tip', 'answer')),
  scope_key     text not null,                 -- 'you|enemy|LANE' for a matchup, the id for the others
  kind          text not null check (kind in ('summary', 'translation', 'points', 'disagreements')),
  lang          text not null default 'ja',
  body          text not null check (char_length(body) <= 4000),
  source_count  int not null default 0,
  model         text not null default '',
  patch         text not null default '',
  generated_at  timestamptz not null default now()
);
create index if not exists ai_summaries_key on public.ai_summaries (scope, scope_key, kind, lang, generated_at desc);
alter table public.ai_summaries enable row level security;
revoke all on public.ai_summaries from anon, authenticated;

-- ---------- rights ----------
revoke execute on function public.veil_current_patch(), public.veil_can_post(), public.veil_check_matchup(text, text, text), public.veil_mu_period(text, text),
  public.mu_vote(text, text, text, text, text, text, text), public.mu_unvote(text, text, text), public.mu_board(text, text, text), public.mu_reset(text, text, text),
  public.post_tip(text, text, text, text, text), public.edit_tip(bigint, text, text), public.confirm_tip(bigint, text), public.delete_post(text, bigint),
  public.vote_post(text, bigint, text), public.list_tips(text, text, text), public.my_tips(),
  public.ask_question(text, text, text, text, text), public.edit_question(bigint, text, text), public.answer_question(bigint, text), public.edit_answer(bigint, text),
  public.pick_best(bigint, bigint), public.list_questions(text, text, text, text, int, int), public.question_detail(bigint),
  public.report_post(text, bigint, text, text), public.staff_reports(text, int), public.resolve_report(bigint, text)
  from public, anon, authenticated;
-- reading is open to everyone
grant execute on function public.mu_board(text, text, text), public.list_tips(text, text, text), public.list_questions(text, text, text, text, int, int),
  public.question_detail(bigint), public.veil_current_patch() to anon, authenticated;
-- writing needs a login (each function checks it again)
grant execute on function public.mu_vote(text, text, text, text, text, text, text), public.mu_unvote(text, text, text), public.mu_reset(text, text, text),
  public.post_tip(text, text, text, text, text), public.edit_tip(bigint, text, text), public.confirm_tip(bigint, text), public.delete_post(text, bigint),
  public.vote_post(text, bigint, text), public.my_tips(),
  public.ask_question(text, text, text, text, text), public.edit_question(bigint, text, text), public.answer_question(bigint, text), public.edit_answer(bigint, text),
  public.pick_best(bigint, bigint), public.report_post(text, bigint, text, text), public.staff_reports(text, int), public.resolve_report(bigint, text)
  to authenticated;
