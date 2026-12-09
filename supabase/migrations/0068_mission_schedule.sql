-- 0068 — mission scheduling window
--
-- Adds an optional [starts_at, ends_at) window to the admin-managed
-- mission catalog so a mission can be published ahead of time and
-- retire itself without the admin having to delete the row.
--
-- NULL means unbounded in that direction. Every existing row gets
-- NULL for both columns, so every mission that exists today keeps
-- behaving exactly as it does today — the client's `isLiveAt` predicate
-- treats (NULL, NULL) as "always live".
--
-- Note on `type` vs this window: `type` ('daily' | 'weekly') decides
-- which `period_start` the user_mission_progress row is keyed by, i.e.
-- how often the counter RESETS. It has never said anything about when
-- the mission stops existing. These columns are that second thing. A
-- `daily` mission with a 3-day window resets its counter each midnight
-- and disappears after 3 days; both are intentional and independent.
--
-- Half-open interval: a mission is live when
--   (starts_at IS NULL OR now() >= starts_at)
--   AND (ends_at IS NULL OR now() < ends_at)
-- so ends_at is the first instant it is NOT live. Back-to-back windows
-- can therefore share a boundary without a one-second overlap.

alter table public.missions
  add column if not exists starts_at timestamptz,
  add column if not exists ends_at   timestamptz;

comment on column public.missions.starts_at is
  'Optional UTC instant the mission becomes visible/earnable. NULL = live immediately.';
comment on column public.missions.ends_at is
  'Optional UTC instant the mission stops being visible/earnable (exclusive). NULL = never expires.';

-- The client filters client-side (it already holds the whole catalog in
-- a realtime stream), so this index is for the admin panel's ordering
-- and for any future server-side sweep that wants to find live rows
-- without a seq scan. Catalog is tiny, so it is cheap either way.
create index if not exists missions_window_idx
  on public.missions (ends_at, starts_at);

-- Deliberately NOT added: a CHECK (ends_at > starts_at). The admin API
-- validates the ordering and returns a readable 400; a DB-level CHECK
-- would surface as an opaque 500 in the editor and would also block a
-- legitimate two-step edit (widen end, then move start).
