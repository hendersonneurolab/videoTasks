"""
Generates the trial sequence for the video-viewing fMRI task (draft).

Two run types: "events" and "setting". Both draw from the same FIXED pool of
videos specified externally (see PILOT_VIDEO_LIST_CSV below) -- this script
no longer chooses which videos to use, or which of them get a question. It
only decides WHEN (which run/occurrence) each fixed choice actually happens,
and in what order videos appear within a run.

Video pool + train/test split + per-run-type question eligibility all come
from PILOT_VIDEO_LIST_CSV (columns: filename, is_train, is_test,
has_events_question, has_setting_question). "train" videos repeat
N_REPS_TRAIN times each, "test" videos N_REPS_TEST times each (more repeats
since there are fewer of them); load_video_list() validates this file
thoroughly before anything else runs (see that function's docstring).

Question trials: EVERY video flagged eligible (has_events_question /
has_setting_question) gets exactly one question, at exactly one of its
occurrences -- never zero, never more than one, and never a video that
ISN'T flagged eligible. This is a hard, deterministic mapping from the CSV,
not a random subsample of the eligible pool. Because the total eligible
count doesn't generally divide evenly by N_RUNS, the per-run question count
isn't a fixed constant -- it's spread as evenly as possible (see
split_total_across_runs()), and each run's own total is further split
between train/test pools via a CAPACITY-AWARE apportionment (see
compute_run_quotas() / largest_remainder_split_capped()) that guarantees a
pool's per-run quota can never exceed how many of that run's questions are
even available.

Video-to-run assignment AND question-occurrence assignment are done
TOGETHER, per pool, via a GROUP-BASED construction (see
assign_pool_grouped()): the N_RUNS runs are split into n_reps CONTIGUOUS,
equal-sized groups (group 0 = earliest runs, ..., group n_reps-1 = latest),
and every video gets assigned exactly one occurrence from EACH group. Two
things fall out of this "by construction" rather than needing search/
repair: (1) every video automatically gets n_reps distinct runs, since
groups are disjoint; (2) "which group an occurrence falls in" is always
identical to that occurrence's chronological rank among the video's own
occurrences (group 0's runs are all earlier than group 1's, etc.), so
occurrence-POSITION balance is exactly as even as each group's own
question-target count, which is itself defined as the exact sum of
per-run quota within that group -- consistent by definition, not by luck.
An earlier version of this script instead did video-to-run assignment
fully unconstrained, then searched (greedy repair, falling back to
max-flow + local-search polish) for a question assignment that hit the
per-run quotas while ALSO trying to balance position after the fact; that
approach worked but could leave measurable position imbalance in
tightly-constrained pools, and needed a fair amount of fallback machinery.
The group-based construction sidesteps that entirely, at the cost of a
real trade-off worth knowing about: every video's repeats are now spread
one-per-group across the session sequence by construction, which is a
GOOD property if all sessions are collected (guaranteed occurrence-
position balance) but means that if data collection stops partway through
(e.g. only 4 of 6 planned sessions), whichever group(s) fall in the
uncollected sessions will show a clean, complete absence of data for that
occurrence-position -- not a shortfall, an inherent consequence of no
video having reached that occurrence yet for anyone.

Splitting each run's total VIDEOS_PER_RUN capacity between train/test pools
must also respect BOTH pools' own group structure simultaneously (train's
groups being N_RUNS/N_REPS_TRAIN runs each, test's being N_RUNS/N_REPS_TEST)
-- see compute_pool_video_capacity(), which relies on one pool's group size
evenly dividing the other's (asserted at import time; currently true since
N_REPS_TEST is an exact multiple of N_REPS_TRAIN and both divide N_RUNS).

All of this is done once per run_type, independently -- events run N and
setting run N are not paired/matched in any way.

Question/answer TEXT comes from a separate file,
bmd_videos/video_info_prolific/video_questions_checked_prolific_MERGED.csv
(event_*/setting_* columns) -- load_video_list() cross-checks that every
video PILOT_VIDEO_LIST_CSV flags as eligible actually has valid text there,
so a stale/wrong eligibility flag can't silently produce a blank question.

Output, written to videoTasks/expt_design/video_task/:
  - {run_type}/run{NN}.json  -- one file per run (NN = 01..N_RUNS), for matlab
  - {run_type}_all_runs.csv  -- all runs of that type, for human inspection
  - {run_type}_video_assignment_summary.csv -- per-video run/session/question assignment
"""

import os
import json
from collections import Counter
from math import comb

import numpy as np
import pandas as pd

# ----------------------------------------------------------------------
# config - easy to change later
# ----------------------------------------------------------------------

N_REPS_TRAIN = 3
N_REPS_TEST = 6

N_RUNS = 42                   # total runs per run type (across the whole experiment)
VIDEOS_PER_RUN = 44
N_SESSIONS = 6
RUNS_PER_SESSION = 7

RUN_TYPES = ['events', 'setting']
RNDSEED = 87582

# the source CSV uses singular "event_*" column names, but our run_type is
# plural "events" (matching the .m script's dialog/folder naming) -- map here
CSV_COLUMN_PREFIX = {'events': 'event', 'setting': 'setting'}

# which column in PILOT_VIDEO_LIST_CSV marks a video as eligible for a
# question, per run_type -- separate columns since a future version of that
# file could curate events/setting eligibility differently, even though
# they happen to be identical in the current file
ELIGIBILITY_COLUMN = {'events': 'has_events_question', 'setting': 'has_setting_question'}

assert N_RUNS == N_SESSIONS * RUNS_PER_SESSION, 'N_RUNS must equal N_SESSIONS * RUNS_PER_SESSION'

# the group-based construction (see module docstring) needs N_RUNS to split evenly
# into n_reps contiguous groups for EACH pool, and needs one pool's group size to
# evenly divide the other's, so their groups nest and a per-run train/test video-
# capacity split can satisfy both pools' group sums at once (see
# compute_pool_video_capacity)
assert N_RUNS % N_REPS_TRAIN == 0, 'N_RUNS must divide evenly by N_REPS_TRAIN'
assert N_RUNS % N_REPS_TEST == 0, 'N_RUNS must divide evenly by N_REPS_TEST'
_group_size_train = N_RUNS // N_REPS_TRAIN
_group_size_test = N_RUNS // N_REPS_TEST
assert max(_group_size_train, _group_size_test) % min(_group_size_train, _group_size_test) == 0, \
    'train and test group sizes must nest (one an exact multiple of the other)'

# ----------------------------------------------------------------------
# paths
# ----------------------------------------------------------------------

script_dir = os.path.dirname(os.path.abspath(__file__))
root = os.path.dirname(script_dir)   # videoTasks/

video_dir = os.path.join(root, 'bmd_videos', 'mp4_h264')
source_csv = os.path.join(root, 'bmd_videos', 'video_info_prolific',
                           'video_questions_checked_prolific_MERGED.csv')
pilot_video_list_csv = os.path.join(root, 'bmd_videos', 'video_info_prolific',
                                     'videos_use_in_videoTasks_pilot.csv')
out_dir = os.path.join(root, 'expt_design', 'video_task')


def load_video_list():
    """
    Loads and thoroughly validates the fixed video list from
    pilot_video_list_csv. Checks (each raising a clear, specific
    ValueError on failure, rather than a bare assert):
      - required columns are present
      - no duplicate filenames
      - is_train/is_test are mutually exclusive and jointly exhaustive
        (every video is exactly one or the other)
      - every referenced video file actually exists on disk
      - the resulting train/test counts, at the configured N_REPS_TRAIN/
        N_REPS_TEST/N_RUNS/VIDEOS_PER_RUN, exactly fill all run slots
        (the same "counts work out" check this script has always done,
        now validating externally-supplied counts instead of ones this
        script picked itself)
      - every video flagged eligible for a question (has_events_question /
        has_setting_question) actually has valid, non-empty question text
        in source_csv -- catches a stale eligibility flag before it can
        silently produce a blank question at runtime

    Returns (df, n_videos_train, n_videos_test).
    """
    if not os.path.exists(pilot_video_list_csv):
        raise ValueError(f'video list file not found: {pilot_video_list_csv}')

    df = pd.read_csv(pilot_video_list_csv)

    required_cols = ['filename', 'is_train', 'is_test'] + list(ELIGIBILITY_COLUMN.values())
    missing_cols = [c for c in required_cols if c not in df.columns]
    if missing_cols:
        raise ValueError(f'{pilot_video_list_csv} is missing required column(s): {missing_cols}')

    if df['filename'].duplicated().any():
        dupes = df.loc[df['filename'].duplicated(), 'filename'].tolist()
        raise ValueError(f'{pilot_video_list_csv} has duplicate filename(s): {dupes}')

    df['is_train'] = df['is_train'].astype(bool)
    df['is_test'] = df['is_test'].astype(bool)

    both = df['is_train'] & df['is_test']
    neither = ~df['is_train'] & ~df['is_test']
    if both.any():
        raise ValueError(f'{int(both.sum())} video(s) in {pilot_video_list_csv} are marked BOTH is_train '
                          f'and is_test: {df.loc[both, "filename"].tolist()}')
    if neither.any():
        raise ValueError(f'{int(neither.sum())} video(s) in {pilot_video_list_csv} are marked NEITHER '
                          f'is_train nor is_test: {df.loc[neither, "filename"].tolist()}')

    missing_files = [fn for fn in df['filename'] if not os.path.exists(os.path.join(video_dir, fn))]
    if missing_files:
        raise ValueError(f'{len(missing_files)} video file(s) referenced in {pilot_video_list_csv} not found '
                          f'in {video_dir}: {missing_files[:10]}{"..." if len(missing_files) > 10 else ""}')

    n_videos_train = int(df['is_train'].sum())
    n_videos_test = int(df['is_test'].sum())

    expected_slots = n_videos_train * N_REPS_TRAIN + n_videos_test * N_REPS_TEST
    needed_slots = N_RUNS * VIDEOS_PER_RUN
    if expected_slots != needed_slots:
        raise ValueError(
            f'{pilot_video_list_csv} has {n_videos_train} train videos and {n_videos_test} test videos, which at '
            f'N_REPS_TRAIN={N_REPS_TRAIN}/N_REPS_TEST={N_REPS_TEST} gives {expected_slots} total occurrence-slots, '
            f'but N_RUNS={N_RUNS} x VIDEOS_PER_RUN={VIDEOS_PER_RUN} = {needed_slots} slots are needed. These must '
            f'match exactly -- adjust N_REPS_TRAIN/N_REPS_TEST/N_RUNS/VIDEOS_PER_RUN, or the video list, so that '
            f'n_train*{N_REPS_TRAIN} + n_test*{N_REPS_TEST} == {needed_slots}.')

    # cross-check eligibility flags against the actual question-text CSV
    qdf = pd.read_csv(source_csv).set_index('filename')
    for run_type, col in ELIGIBILITY_COLUMN.items():
        prefix = CSV_COLUMN_PREFIX[run_type]
        bad = []
        for _, row in df.iterrows():
            if not bool(row[col]):
                continue
            fn = row['filename']
            if fn not in qdf.index:
                bad.append(fn)
                continue
            qrow = qdf.loc[fn]
            for c in [f'{prefix}_question_text', f'{prefix}_option_correct', f'{prefix}_option_incorrect']:
                v = qrow[c]
                if pd.isna(v) or not str(v).strip():
                    bad.append(fn)
                    break
        if bad:
            raise ValueError(
                f'{len(bad)} video(s) are flagged {col}=True in {pilot_video_list_csv} but do not have valid '
                f'{prefix}_question_text/{prefix}_option_correct/{prefix}_option_incorrect in {source_csv}: '
                f'{bad[:10]}{"..." if len(bad) > 10 else ""}')

    print(f'loaded {len(df)} videos from {pilot_video_list_csv}: {n_videos_train} train, {n_videos_test} test')
    for run_type, col in ELIGIBILITY_COLUMN.items():
        print(f'  {run_type}: {int(df[col].sum())} videos eligible for a question ({col})')

    return df, n_videos_train, n_videos_test


def largest_remainder_split_capped(total, weights, caps, rng):
    """
    Split integer 'total' into len(weights) integer parts, each part
    proportional to weights[i] and capped at caps[i], guaranteed to sum
    EXACTLY to 'total' (via the largest-remainder / Hamilton apportionment
    method, rather than plain rounding which can be off by 1). The cap
    guarantees (not just "very likely") that a complementary pool's quota,
    computed as the exact remainder elsewhere, comes out non-negative.

    Ties in fractional part (e.g. when weights are uniform, which happens
    whenever the per-run total already divides evenly) are broken
    RANDOMLY via `rng`, not by run-index -- np.argsort's stable sort would
    otherwise always favor the lowest indices, silently clustering every
    "+1" bump into the first few runs. That's invisible for a single flat
    split, but breaks the group-based construction (see module docstring),
    which needs each pool's own CONTIGUOUS groups of runs to end up with
    close to equal summed quota -- systematically favoring low indices
    would give the first group noticeably more than the last.
    """
    weights = np.array(weights, dtype=float)
    caps = np.array(caps, dtype=int)
    assert caps.sum() >= total, 'total exceeds the sum of all caps -- infeasible'

    raw = total * weights / weights.sum()
    floors = np.minimum(np.floor(raw).astype(int), caps)
    remainder = total - floors.sum()
    fractional = raw - floors + rng.random(len(weights)) * 1e-6  # jitter breaks ties randomly

    # a single pass might not be able to place all of `remainder` if the
    # highest-fractional candidates are already at their cap, so loop
    while remainder > 0:
        available = np.where(floors < caps)[0]
        assert len(available) > 0, 'ran out of capacity while distributing remainder -- should not happen if caps.sum() >= total'
        order = available[np.argsort(-fractional[available])]
        n_give = min(remainder, len(order))
        floors[order[:n_give]] += 1
        remainder -= n_give

    assert floors.sum() == total
    assert np.all(floors <= caps)
    return floors


def split_total_across_runs(total, n_runs, rng):
    """
    Splits integer 'total' as evenly as possible across n_runs runs (each
    run gets floor(total/n_runs) or that plus one), with WHICH runs get the
    extra +1 chosen randomly. Used when a pool's total eligible-video count
    doesn't divide evenly by n_runs, so the per-run question count can't be
    a single constant.
    """
    base = total // n_runs
    remainder = total - base * n_runs
    counts = np.full(n_runs, base, dtype=int)
    bump_runs = rng.choice(n_runs, size=remainder, replace=False)
    counts[bump_runs] += 1
    assert counts.sum() == total
    return counts


def compute_run_quotas(n_question_per_run_array, train_target, test_target, n_runs, n_reps_train, n_reps_test, rng):
    """
    Splits each run's question-count target (n_question_per_run_array[r])
    into train/test quotas summing to train_target/test_target overall.

    Done HIERARCHICALLY (coarser pool's own groups -> nested finer pool's
    groups -> individual runs) rather than as one flat largest-remainder
    pass across all n_runs. A flat pass, even with randomized tie-
    breaking, still leaves real sampling variance in exactly how many "+1"
    remainder bumps land in each pool's own contiguous group -- e.g. 15
    bumps scattered at random among 3 groups won't reliably come out
    5/5/5 -- and that variance directly becomes occurrence-position
    imbalance under the group-based construction (see assign_pool_grouped),
    since each group's question-target IS its occurrence-position's
    target. Resolving the remainder one group-level at a time removes
    that residual imbalance. This mirrors compute_pool_video_capacity's
    nested-group approach, but applied recursively -- unlike video
    capacity (where the finer pool's own group-total is exactly known in
    advance), neither pool's group-total is fixed in advance here, so both
    need balancing, not just matching.

    Relies on one pool's group size evenly dividing the other's (asserted
    at import time). Returns (train_quota_per_run, test_quota_per_run).
    """
    n_question_per_run_array = np.asarray(n_question_per_run_array)
    assert n_question_per_run_array.sum() == train_target + test_target

    group_size_train = n_runs // n_reps_train
    group_size_test = n_runs // n_reps_test
    if group_size_train >= group_size_test:
        coarse_pool, coarse_target, coarse_group_size, coarse_n_reps = 'train', train_target, group_size_train, n_reps_train
        fine_pool, fine_group_size = 'test', group_size_test
    else:
        coarse_pool, coarse_target, coarse_group_size, coarse_n_reps = 'test', test_target, group_size_test, n_reps_test
        fine_pool, fine_group_size = 'train', group_size_train
    assert coarse_group_size % fine_group_size == 0
    nest_ratio = coarse_group_size // fine_group_size

    quota = {'train': np.zeros(n_runs, dtype=int), 'test': np.zeros(n_runs, dtype=int)}

    # level 1: split the coarser pool's total across its OWN contiguous groups
    coarse_group_caps = np.array([n_question_per_run_array[g * coarse_group_size:(g + 1) * coarse_group_size].sum()
                                   for g in range(coarse_n_reps)])
    coarse_group_totals = largest_remainder_split_capped(coarse_target, coarse_group_caps, coarse_group_caps, rng)

    for g in range(coarse_n_reps):
        this_coarse_total = int(coarse_group_totals[g])

        # level 2: split this coarse group's total across its NESTED fine sub-groups
        fine_ids_in_this_group = list(range(g * nest_ratio, (g + 1) * nest_ratio))
        fine_caps = np.array([n_question_per_run_array[fg * fine_group_size:(fg + 1) * fine_group_size].sum()
                               for fg in fine_ids_in_this_group])
        fine_totals = largest_remainder_split_capped(this_coarse_total, fine_caps, fine_caps, rng)

        for i, fg in enumerate(fine_ids_in_this_group):
            fine_group_runs = list(range(fg * fine_group_size, (fg + 1) * fine_group_size))
            this_fine_coarse_total = int(fine_totals[i])

            # level 3: split within this fine group's own individual runs
            run_caps = n_question_per_run_array[fine_group_runs]
            coarse_per_run = largest_remainder_split_capped(this_fine_coarse_total, run_caps, run_caps, rng)
            quota[coarse_pool][fine_group_runs] = coarse_per_run
            quota[fine_pool][fine_group_runs] = n_question_per_run_array[fine_group_runs] - coarse_per_run

    train_quota, test_quota = quota['train'], quota['test']
    assert np.all(train_quota >= 0) and np.all(test_quota >= 0)
    assert np.all(train_quota + test_quota == n_question_per_run_array)
    assert train_quota.sum() == train_target, f'train_quota sums to {train_quota.sum()}, expected {train_target}'
    assert test_quota.sum() == test_target, f'test_quota sums to {test_quota.sum()}, expected {test_target}'
    return train_quota, test_quota


def compute_pool_video_capacity(n_videos_train, n_videos_test, n_runs, n_reps_train, n_reps_test,
                                 videos_per_run, rng):
    """
    Decides, per run, how many of that run's videos_per_run slots go to
    train vs test, such that:
      - train_capacity[r] + test_capacity[r] == videos_per_run for every run
      - train_capacity summed within EACH of train's own contiguous groups
        (n_runs/n_reps_train runs) == n_videos_train exactly (every train
        video needs exactly one occurrence per group -- see
        assign_pool_grouped)
      - test_capacity summed within EACH of test's own contiguous groups
        (n_runs/n_reps_test runs) == n_videos_test exactly, likewise

    Relies on one pool's group size evenly dividing the other's (asserted
    at import time), so the finer pool's groups nest exactly inside the
    coarser pool's -- e.g. with N_REPS_TEST=6/N_REPS_TRAIN=3, every train
    group is exactly 2 test groups. Deciding the finer pool's capacity
    group-by-group (evenly split within just that group's own runs) and
    deriving the coarser pool's as the complement then automatically
    satisfies BOTH pools' group-sum requirements at once.
    """
    group_size_train = n_runs // n_reps_train
    group_size_test = n_runs // n_reps_test
    if group_size_test <= group_size_train:
        finer_size, finer_n, other_n = group_size_test, n_videos_test, n_videos_train
    else:
        finer_size, finer_n, other_n = group_size_train, n_videos_train, n_videos_test
    assert max(group_size_train, group_size_test) % finer_size == 0

    finer_capacity = np.zeros(n_runs, dtype=int)
    for g in range(n_runs // finer_size):
        run_ids = list(range(g * finer_size, (g + 1) * finer_size))
        finer_capacity[run_ids] = split_total_across_runs(finer_n, finer_size, rng)

    other_capacity = videos_per_run - finer_capacity
    assert np.all(other_capacity >= 0), 'per-run video capacity split went negative for the coarser pool'

    if group_size_test <= group_size_train:
        test_capacity, train_capacity = finer_capacity, other_capacity
    else:
        train_capacity, test_capacity = finer_capacity, other_capacity

    for n_reps, n_videos, capacity in [(n_reps_train, n_videos_train, train_capacity),
                                        (n_reps_test, n_videos_test, test_capacity)]:
        gs = n_runs // n_reps
        for g in range(n_reps):
            chunk_sum = capacity[g * gs:(g + 1) * gs].sum()
            assert chunk_sum == n_videos, f'group {g} capacity sums to {chunk_sum}, expected {n_videos}'
    assert np.all(train_capacity + test_capacity == videos_per_run)

    return train_capacity, test_capacity


def assign_one_run_per_video(n_videos, run_ids, slots_per_run, rng):
    """
    Assigns each of n_videos videos EXACTLY ONE run, drawn from run_ids,
    such that run_ids[i] receives exactly slots_per_run[i] videos. Since
    each video only takes a single slot, no video can ever collide with
    itself -- this is a plain shuffle-and-pair, always feasible as long as
    the totals match, unlike the multi-rep case (each video needing
    SEVERAL distinct runs at once) which needs swap-based repair to avoid
    duplicates.
    """
    assert n_videos == int(np.sum(slots_per_run))
    run_stubs = np.repeat(np.array(run_ids), slots_per_run)
    rng.shuffle(run_stubs)
    video_order = rng.permutation(n_videos)
    assignment = np.zeros(n_videos, dtype=int)
    assignment[video_order] = run_stubs
    return assignment


def assign_pool_grouped(n_videos, n_reps, n_runs, video_capacity_per_run, quota_per_run, eligible_mask, rng):
    """
    Combined video-to-run assignment AND question-occurrence assignment
    for ONE pool (see module docstring for the full rationale). Runs are
    split into n_reps CONTIGUOUS, equal-sized groups (group 0 = earliest
    runs, ..., group n_reps-1 = latest), and every video gets exactly one
    occurrence from EACH group -- automatically giving every video n_reps
    distinct runs (groups are disjoint), and making "which group an
    occurrence falls in" identical to that occurrence's chronological rank
    (position) among the video's own occurrences.

    Each group's question-target is defined as the exact sum of
    quota_per_run within that group's own runs, so position-balance and
    run-quota are consistent by construction:
      1. eligible videos are assigned a target group, exactly matching
         each group's question-target count
      2. within a group, a targeting video's occurrence-run is chosen
         directly to match that group's per-run quota exactly (always
         trivially feasible: matching totals, no conflicts possible since
         each such video only takes one slot in this group)
      3. the group's remaining run-capacity (video_capacity_per_run minus
         quota_per_run) is filled by every other pool video that still
         needs an occurrence here (again a one-slot-per-video assignment)

    Requires eligible_mask.sum() == quota_per_run.sum() (every eligible
    video gets exactly one question -- no further subsampling in this
    design). Returns (video_to_runs, selected, positions, designated_run).
    """
    group_size = n_runs // n_reps
    assert group_size * n_reps == n_runs
    groups = [list(range(g * group_size, (g + 1) * group_size)) for g in range(n_reps)]

    k_select = int(eligible_mask.sum())
    assert k_select == int(quota_per_run.sum()), \
        f'{k_select} eligible videos but quota_per_run sums to {quota_per_run.sum()}'

    position_target = np.array([quota_per_run[group_runs].sum() for group_runs in groups])
    assert int(position_target.sum()) == k_select

    eligible_idx = np.where(eligible_mask)[0]
    target_group_pool = np.repeat(np.arange(n_reps), position_target)
    rng.shuffle(target_group_pool)
    eligible_shuffled = rng.permutation(eligible_idx)
    target_group = dict(zip(eligible_shuffled, target_group_pool))

    selected = np.zeros(n_videos, dtype=bool)
    positions = np.full(n_videos, -1)
    designated_run = np.full(n_videos, -1)
    video_to_runs = [[] for _ in range(n_videos)]

    for g, group_runs in enumerate(groups):
        videos_targeting_g = [v for v in eligible_idx if target_group[v] == g]
        quota_this_group = quota_per_run[group_runs]
        assert len(videos_targeting_g) == quota_this_group.sum()

        run_slots_for_quota = np.repeat(group_runs, quota_this_group)
        rng.shuffle(run_slots_for_quota)
        v_targeting_shuffled = rng.permutation(videos_targeting_g)
        for v, r in zip(v_targeting_shuffled, run_slots_for_quota):
            v = int(v)
            selected[v] = True
            designated_run[v] = int(r)
            video_to_runs[v].append(int(r))

        capacity_this_group = video_capacity_per_run[group_runs]
        remaining_capacity = capacity_this_group - quota_this_group
        assert np.all(remaining_capacity >= 0)
        targeting_set = set(int(v) for v in videos_targeting_g)
        other_videos = [v for v in range(n_videos) if v not in targeting_set]
        assert len(other_videos) == remaining_capacity.sum(), \
            f'group {g}: {len(other_videos)} other videos but {remaining_capacity.sum()} remaining slots'
        fill_assignment = assign_one_run_per_video(len(other_videos), group_runs, remaining_capacity, rng)
        for v, r in zip(other_videos, fill_assignment):
            video_to_runs[v].append(int(r))

    for v in range(n_videos):
        video_to_runs[v] = sorted(video_to_runs[v])
        assert len(set(video_to_runs[v])) == n_reps, f'video {v} has duplicate runs: {video_to_runs[v]}'
        if selected[v]:
            positions[v] = video_to_runs[v].index(int(designated_run[v]))

    return video_to_runs, selected, positions, designated_run


def assign_correct_side_balanced(selected, designated_run, n_runs, runs_per_session, n_sessions, rng):
    """
    Decides which side (left/right) the correct answer goes on for every
    question trial, balanced HIERARCHICALLY -- overall total -> each
    session's own share -> each run's own share within that session ->
    individual trials -- reusing largest_remainder_split_capped exactly
    the way compute_run_quotas does, rather than a single flat shuffle
    across the whole experiment.

    A flat shuffle only guarantees the OVERALL split; individual sessions
    are left free to drift purely by chance (observed empirically: one
    session landing 46/31, another 31/46, before this fix). This instead
    guarantees, at every level:
      - the OVERALL split is as close to even as the grand total allows
        (exact 50/50 when even, as it currently is)
      - EVERY session's own split is as close to even as THAT session's
        own question count allows (38/39 for the current 77-per-session
        count, since 77 doesn't divide evenly)
      - EVERY run's own split is as close to even as ITS OWN question
        count allows (5/6 for the current 11-per-run count)
    """
    videos_by_run = {}
    for v in np.where(selected)[0]:
        videos_by_run.setdefault(int(designated_run[v]), []).append(int(v))

    correct_on_left = np.zeros(len(selected), dtype=bool)

    session_totals = np.array([
        sum(len(videos_by_run.get(r, [])) for r in range(s * runs_per_session, (s + 1) * runs_per_session))
        for s in range(n_sessions)
    ])
    total_questions = int(session_totals.sum())
    overall_left_target = total_questions // 2

    session_left_targets = largest_remainder_split_capped(overall_left_target, session_totals, session_totals, rng)

    for s in range(n_sessions):
        session_runs = list(range(s * runs_per_session, (s + 1) * runs_per_session))
        run_caps = np.array([len(videos_by_run.get(r, [])) for r in session_runs])
        this_session_left_target = int(session_left_targets[s])

        run_left_targets = largest_remainder_split_capped(this_session_left_target, run_caps, run_caps, rng)

        for i, r in enumerate(session_runs):
            videos_this_run_q = videos_by_run.get(r, [])
            n_left_this_run = int(run_left_targets[i])
            left_pool = np.array([True] * n_left_this_run + [False] * (len(videos_this_run_q) - n_left_this_run))
            rng.shuffle(left_pool)
            for v, is_left in zip(videos_this_run_q, left_pool):
                correct_on_left[v] = is_left

    return correct_on_left


def run_diagnostics(pool_name, video_to_runs, n_reps, selected, positions, designated_run, target_counts_per_run):
    """Verify the per-pool assignment is correct and looks like genuine unstructured randomness."""
    n_videos = len(video_to_runs)
    k_select = int(selected.sum())

    print('\n' + '=' * 70)
    print(f'DIAGNOSTICS: {pool_name} pool (n_videos={n_videos}, n_reps={n_reps})')
    print('=' * 70)

    ok = all(len(set(runs)) == n_reps for runs in video_to_runs)
    print(f'[{"OK" if ok else "FAIL"}] every video assigned to {n_reps} distinct runs')

    run_video_counts = np.bincount([r for runs in video_to_runs for r in runs], minlength=N_RUNS)
    print(f'[INFO] videos per run from this pool: min={run_video_counts.min()}, max={run_video_counts.max()}, '
          f'mean={run_video_counts.mean():.2f}')

    print(f'[INFO] {k_select}/{n_videos} videos selected to get a question '
          f'({100*k_select/n_videos:.1f}%)')

    pos_counts = np.bincount(positions[selected], minlength=n_reps)
    ideal = k_select / n_reps
    print(f'[{"OK" if max(pos_counts)-min(pos_counts)<=1 else "CHECK"}] occurrence-position balance '
          f'(selected only): {pos_counts.tolist()} (ideal ~{ideal:.1f} each)')

    q_run_counts = np.bincount(designated_run[selected], minlength=N_RUNS)
    ok = np.array_equal(q_run_counts, target_counts_per_run)
    print(f'[{"OK" if ok else "FAIL"}] questions-from-this-pool per run matches target exactly: {ok}')

    # cross-video co-occurrence check vs combinatorial baseline (same style as before)
    pair_counts = Counter()
    for run_idx in range(N_RUNS):
        vids_in_run = np.where([run_idx in runs for runs in video_to_runs])[0]
        for i in range(len(vids_in_run)):
            for j in range(i + 1, len(vids_in_run)):
                pair_counts[(vids_in_run[i], vids_in_run[j])] += 1

    n_pairs_total = comb(n_videos, 2)
    observed_by_k = np.bincount(list(pair_counts.values()), minlength=n_reps + 1)
    observed_by_k[0] = n_pairs_total - observed_by_k[1:].sum()
    total_combos = comb(N_RUNS, n_reps)
    print(f'\nCross-video co-occurrence ({pool_name}), observed vs. expected under independent random choice:')
    for k in range(n_reps + 1):
        p_k = comb(n_reps, k) * comb(N_RUNS - n_reps, n_reps - k) / total_combos
        expected_k = n_pairs_total * p_k
        print(f'  shares {k} runs: observed={observed_by_k[k]:.0f}, expected~={expected_k:.1f}')

    print('=' * 70 + '\n')


def make_trial_info(rndseed=RNDSEED):

    if not os.path.exists(out_dir):
        os.makedirs(out_dir)
    for run_type in RUN_TYPES:
        rt_dir = os.path.join(out_dir, run_type)
        if not os.path.exists(rt_dir):
            os.makedirs(rt_dir)

    rng = np.random.default_rng(rndseed)

    video_list_df, n_videos_train, n_videos_test = load_video_list()
    n_videos_total = n_videos_train + n_videos_test

    df = pd.read_csv(source_csv).set_index('filename')

    train_names = video_list_df.loc[video_list_df['is_train'], 'filename'].to_numpy()
    test_names = video_list_df.loc[video_list_df['is_test'], 'filename'].to_numpy()
    all_names_ordered = np.concatenate([train_names, test_names])

    pool_label = np.array(['train'] * n_videos_train + ['test'] * n_videos_test)
    n_reps_of = np.array([N_REPS_TRAIN] * n_videos_train + [N_REPS_TEST] * n_videos_test)

    # everything below (video-to-run assignment, question-occurrence assignment,
    # trial building) is done ONCE PER RUN TYPE, independently -- events run N and
    # setting run N are not paired/matched in any way, each gets its own random draw
    for run_type in RUN_TYPES:

        print('\n' + '#' * 70)
        print(f'# run_type = {run_type}')
        print('#' * 70)

        elig_col = ELIGIBILITY_COLUMN[run_type]
        train_eligible = video_list_df.loc[video_list_df['is_train'], elig_col].to_numpy(dtype=bool)
        test_eligible = video_list_df.loc[video_list_df['is_test'], elig_col].to_numpy(dtype=bool)

        # step 1: decide, per run, how many of that run's VIDEOS_PER_RUN slots go to
        # train vs test, respecting BOTH pools' own group structure at once (see
        # compute_pool_video_capacity)
        train_video_capacity, test_video_capacity = compute_pool_video_capacity(
            n_videos_train, n_videos_test, N_RUNS, N_REPS_TRAIN, N_REPS_TEST, VIDEOS_PER_RUN, rng)

        # step 2: EVERY eligible video gets exactly one question -- the target counts are
        # just the fixed eligible counts from the CSV, no PROP_QUESTION-driven subsampling
        train_target = int(train_eligible.sum())
        test_target = int(test_eligible.sum())
        n_question_total = train_target + test_target
        print(f'question targets (= fixed eligible counts): train={train_target}/{n_videos_train} videos, '
              f'test={test_target}/{n_videos_test} videos (total={n_question_total})')

        # doesn't necessarily divide evenly by N_RUNS, so the per-run total varies
        # (differs by at most 1 across runs) rather than being one fixed constant
        n_question_per_run_array = split_total_across_runs(n_question_total, N_RUNS, rng)
        print(f'questions per run: {sorted(set(n_question_per_run_array.tolist()))} '
              f'(mean={n_question_per_run_array.mean():.2f})')

        train_quota_per_run, test_quota_per_run = compute_run_quotas(
            n_question_per_run_array, train_target, test_target, N_RUNS, N_REPS_TRAIN, N_REPS_TEST, rng)

        # step 3: group-based construction -- video-to-run assignment AND question-
        # occurrence assignment together, with position-balance guaranteed by
        # construction rather than searched for (see assign_pool_grouped / module docstring)
        video_to_runs_train, train_selected, train_positions, train_designated_run = assign_pool_grouped(
            n_videos_train, N_REPS_TRAIN, N_RUNS, train_video_capacity, train_quota_per_run, train_eligible, rng)
        video_to_runs_test, test_selected, test_positions, test_designated_run = assign_pool_grouped(
            n_videos_test, N_REPS_TEST, N_RUNS, test_video_capacity, test_quota_per_run, test_eligible, rng)

        assert np.array_equal(train_selected, train_eligible), \
            'every eligible train video must get a question -- selection should exactly equal eligibility'
        assert np.array_equal(test_selected, test_eligible), \
            'every eligible test video must get a question -- selection should exactly equal eligibility'

        run_diagnostics('train', video_to_runs_train, N_REPS_TRAIN,
                         train_selected, train_positions, train_designated_run, train_quota_per_run)
        run_diagnostics('test', video_to_runs_test, N_REPS_TEST,
                         test_selected, test_positions, test_designated_run, test_quota_per_run)

        # sanity check: every run's combined (train+test) question count hits its target exactly
        combined_counts = (np.bincount(train_designated_run[train_selected], minlength=N_RUNS) +
                           np.bincount(test_designated_run[test_selected], minlength=N_RUNS))
        assert np.array_equal(combined_counts, n_question_per_run_array), \
            'combined per-run question count does not match the per-run target everywhere'
        print(f'[OK] combined (train+test) questions per run matches target for all {N_RUNS} runs\n')

        # combine train+test into single arrays indexed 0..n_videos_total-1, matching all_names_ordered
        video_to_runs = video_to_runs_train + video_to_runs_test
        selected = np.concatenate([train_selected, test_selected])
        positions = np.concatenate([train_positions, test_positions])
        designated_run = np.concatenate([train_designated_run, test_designated_run])

        # which side (left/right) the correct answer goes on: balanced HIERARCHICALLY
        # (overall -> each session -> each run -> individual trials), so every session
        # is as close to even as its own (odd) question count allows, not just the
        # experiment as a whole -- a single flat shuffle over the whole experiment only
        # guarantees the overall total, leaving individual sessions free to drift by
        # chance (observed empirically: one session landing 46/31, another 31/46)
        correct_on_left_by_video = assign_correct_side_balanced(
            selected, designated_run, N_RUNS, RUNS_PER_SESSION, N_SESSIONS, rng)

        # save a per-video summary for reference/debugging (one per run_type now,
        # since the assignment is independent per run_type)
        summary_rows = []
        for v in range(n_videos_total):
            runs_sorted = video_to_runs[v]
            row = {
                'video_filename': all_names_ordered[v],
                'pool': pool_label[v],
                'n_reps': n_reps_of[v],
                'has_question': bool(selected[v]),
                'question_occurrence_position': int(positions[v]) + 1 if selected[v] else None,
                'question_run': int(designated_run[v]) + 1 if selected[v] else None,
            }
            for occ, r in enumerate(runs_sorted):
                row[f'occurrence_{occ+1}_run'] = r + 1
                row[f'occurrence_{occ+1}_session'] = r // RUNS_PER_SESSION + 1
            summary_rows.append(row)
        summary_fn = os.path.join(out_dir, f'{run_type}_video_assignment_summary.csv')
        pd.DataFrame(summary_rows).to_csv(summary_fn, index=False)
        print(f'saving to {summary_fn}')

        # build the per-run trial lists for this run_type
        all_runs_trials = []

        for run_idx in range(N_RUNS):

            videos_this_run = [v for v in range(n_videos_total) if run_idx in video_to_runs[v]]
            rng.shuffle(videos_this_run)

            trial_list = []
            for tt, v in enumerate(videos_this_run):

                fn = all_names_ordered[v]
                is_q = bool(selected[v] and designated_run[v] == run_idx)

                trial = {
                    'trial_num': tt + 1,
                    'run_type': run_type,
                    'run_num': run_idx + 1,
                    'session_num': run_idx // RUNS_PER_SESSION + 1,
                    'run_num_in_session': run_idx % RUNS_PER_SESSION + 1,
                    'video_filename': fn,
                    'pool': pool_label[v],
                    'is_question': int(is_q),
                    'question_text': '',
                    'answer_left_text': '',
                    'answer_right_text': '',
                    'correct_resp': 0,
                }

                if is_q:
                    row = df.loc[fn]
                    csv_prefix = CSV_COLUMN_PREFIX[run_type]
                    question_text = row[f'{csv_prefix}_question_text']
                    correct_answer = row[f'{csv_prefix}_option_correct']
                    incorrect_answer = row[f'{csv_prefix}_option_incorrect']

                    correct_on_left = correct_on_left_by_video[v]
                    if correct_on_left:
                        left_text, right_text, correct_resp = correct_answer, incorrect_answer, 1
                    else:
                        left_text, right_text, correct_resp = incorrect_answer, correct_answer, 2

                    trial['question_text'] = question_text
                    trial['answer_left_text'] = left_text
                    trial['answer_right_text'] = right_text
                    trial['correct_resp'] = correct_resp

                trial_list.append(trial)

            assert len(trial_list) == VIDEOS_PER_RUN
            assert sum(t['is_question'] for t in trial_list) == n_question_per_run_array[run_idx]

            json_fn = os.path.join(out_dir, run_type, f'run{run_idx+1:02d}.json')
            with open(json_fn, 'w') as f:
                json.dump(trial_list, f, indent=2)

            all_runs_trials.extend(trial_list)

        print(f'saved {N_RUNS} run files to {os.path.join(out_dir, run_type)}/')

        csv_fn = os.path.join(out_dir, f'{run_type}_all_runs.csv')
        pd.DataFrame(all_runs_trials).to_csv(csv_fn, index=False)
        print(f'saving to {csv_fn}')

    return


if __name__ == '__main__':

    make_trial_info()
