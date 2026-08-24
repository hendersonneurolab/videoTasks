"""
Generates mini-block combined-run designs for the video-viewing fMRI task:
each PHYSICAL run alternates between "events" and "setting" mini-blocks
(instead of one run = one fixed task type, as in make_video_task_design.py).

Builds on top of make_video_task_design.py WITHOUT modifying it -- imports
and reuses its counterbalancing functions directly (compute_pool_video_capacity,
split_total_across_runs, compute_run_quotas, assign_pool_grouped,
assign_correct_side_balanced) so there is one source of truth for the
question-quota / position-balance machinery, and the original single-task-run
design stays fully reproducible/available untouched. The one exception is
load_video_list(), which this script does NOT call -- it has its own
load_video_list_miniblock() instead, reading from a SEPARATE, trimmed video
list CSV (pilot_video_list_csv below) with fewer train videos than the
original 456, needed to make the new run/trial counts below divide evenly.
See that function's docstring for exactly why a shared CSV/function
wouldn't work here.

See /Users/margarethenderson/.claude/plans/parallel-cooking-treasure.md for
the full design rationale. Key points, condensed:

- Run duration is TRIALS_PER_RUN trials/run (48; was 44), split evenly
  between events/setting per run, rather than combining a full events run +
  a full setting run into one long run. Run COUNT is N_RUNS_PHYSICAL (72;
  was 84) = RUNS_PER_SESSION (12; was 14) x N_SESSIONS (6), each run drawing
  HALF its trials from each type.
- Naively pairing "half of events-run-N" with "half of setting-run-N" risks
  the same video landing in both halves of one physical run, since events
  and setting are independently randomized draws from the same pool. This
  is fixed by generating at MINI-BLOCK granularity directly (not chopping
  existing full runs after the fact -- that would leave question density
  per mini-block essentially random) and then pairing mini-block
  BUNDLES across types via a min-overlap matching (Hungarian algorithm),
  rather than naive index-to-index pairing.
- Bundling (grouping N_MINI_BLOCKS_PER_RUN/2 consecutive mini-blocks into
  one physical run's worth of one type) must never cross a position-group
  boundary from assign_pool_grouped's own construction -- otherwise the
  SAME video could occupy two occurrence-slots within one physical run's
  same-type content (a new same-type repeat risk, distinct from the cross-
  type one the matching step fixes). See bundle_mini_blocks().
- Each SUBJECT gets their own fully independent randomization, not a design
  shared across all subjects -- N_VARIANTS (100) complete variants are
  generated, each with its OWN random seed (RNDSEED + variant_idx), so
  video-to-mini-block assignment, quota apportionment, and bundle pairing
  are all independently re-randomized per variant, not just a reshuffled
  trial order within an otherwise-shared design. Subject N loads variant
  N (wrapping via ((N-1) mod N_VARIANTS)+1 for subject numbers beyond 100).
- Lead-type ordering (which type's mini-block comes first in a physical
  run) IS baked into the design files as ground truth -- no runtime
  reordering happens in MATLAB. Which type leads is a deterministic
  function of subject number (odd/even), session, and run (see
  required_lead_type()); since each variant is already tied to one specific
  subject index, that index's own parity (odd variant -> session 1 starts
  events, even -> starts setting) is baked directly into that variant at
  generation time -- no separate odd/even axis needed. Every run file is
  fully ground truth: block_num/miniblock_task ordering in the JSON exactly
  matches what gets presented, inspecting the CSV directly shows the real
  sequence, no reversal step to account for. See apply_lead_type_ordering().

Output, written to videoTasks/expt_design/video_task/combined/subj{NNN}/
(NNN = variant index, 001..N_VARIANTS), one self-contained folder per
subject-variant:
  - run{NN}.json (NN = 01..N_RUNS_PHYSICAL)
  - all_runs.csv -- all runs of this variant, for human inspection (ground truth order)
  - events_video_assignment_summary.csv, setting_video_assignment_summary.csv
"""

import os
import json

import numpy as np
import pandas as pd
from scipy.optimize import linear_sum_assignment

import make_video_task_design as base

# ----------------------------------------------------------------------
# config - easy to change later
# ----------------------------------------------------------------------

TRIALS_PER_RUN = 48   # total trials/run (both types combined) -- was 44

N_MINI_BLOCKS_PER_RUN = 4   # B: mini-blocks per physical run, alternating events/setting (try 2 or 4)
assert N_MINI_BLOCKS_PER_RUN % 2 == 0, 'need an even number of mini-blocks (equal parts events/setting)'
assert TRIALS_PER_RUN % N_MINI_BLOCKS_PER_RUN == 0, \
    f'{TRIALS_PER_RUN} trials/run does not divide evenly by {N_MINI_BLOCKS_PER_RUN}'
MINI_BLOCK_TRIALS = TRIALS_PER_RUN // N_MINI_BLOCKS_PER_RUN
BLOCKS_PER_TYPE_PER_RUN = N_MINI_BLOCKS_PER_RUN // 2

N_SESSIONS = 6
RUNS_PER_SESSION = 12   # was 14
N_RUNS_PHYSICAL = N_SESSIONS * RUNS_PER_SESSION   # 72

# total mini-blocks of ONE type across the whole study
N_MINI_BLOCKS_TOTAL = N_RUNS_PHYSICAL * BLOCKS_PER_TYPE_PER_RUN

assert N_MINI_BLOCKS_TOTAL % base.N_REPS_TRAIN == 0, 'N_MINI_BLOCKS_TOTAL must divide evenly by N_REPS_TRAIN'
assert N_MINI_BLOCKS_TOTAL % base.N_REPS_TEST == 0, 'N_MINI_BLOCKS_TOTAL must divide evenly by N_REPS_TEST'
_group_size_train = N_MINI_BLOCKS_TOTAL // base.N_REPS_TRAIN
_group_size_test = N_MINI_BLOCKS_TOTAL // base.N_REPS_TEST
assert max(_group_size_train, _group_size_test) % min(_group_size_train, _group_size_test) == 0, \
    'train and test position-group sizes must nest (one an exact multiple of the other)'
# bundles (BLOCKS_PER_TYPE_PER_RUN consecutive mini-blocks, forming one physical
# run's worth of one type) must never straddle a position-group boundary for
# EITHER pool -- bundling according to the FINER (smaller) group size is
# sufficient for both, since the coarser pool's boundaries are a subset of the
# finer pool's (shown by the nesting assert above)
_finer_group_size = min(_group_size_train, _group_size_test)
assert _finer_group_size % BLOCKS_PER_TYPE_PER_RUN == 0, \
    'a physical run worth of mini-blocks must fit evenly within one position-group'

RUN_TYPES = base.RUN_TYPES
CSV_COLUMN_PREFIX = base.CSV_COLUMN_PREFIX
ELIGIBILITY_COLUMN = base.ELIGIBILITY_COLUMN

RNDSEED = base.RNDSEED + 1000

N_VARIANTS = 100   # one fully independent randomization per subject index (wraps beyond 100)

# kept SEPARATE from base.pilot_video_list_csv (the original 456/80 file) on
# purpose, so make_video_task_design.py's own generation still validates and
# runs correctly/unchanged (see load_video_list_miniblock() below for why a
# shared file wouldn't work here).
pilot_video_list_csv = os.path.join(base.root, 'bmd_videos', 'video_info_prolific',
                                     'videos_use_in_videoTasks_pilotVersion2.csv')

out_dir = base.out_dir
combined_dir = os.path.join(out_dir, 'combined')


def load_video_list_miniblock():
    """
    Mini-block equivalent of base.load_video_list(). Needed as a SEPARATE
    function (not just a call to base.load_video_list()) because that
    function's slot-count validation is hardcoded against the ORIGINAL
    script's OWN totals:

        needed_slots = N_RUNS * VIDEOS_PER_RUN   # 42 * 44 = 1848

    which has nothing to do with what THIS script actually needs (72 runs
    x 24 trials/type = 1728) -- calling it directly would either wrongly
    reject a video list that's actually fine for this script, or (worse)
    wrongly accept one that isn't. Reusing base.load_video_list() while
    also editing it to take n_runs/videos_per_run as parameters was ruled
    out to keep make_video_task_design.py completely untouched, so this is
    a full standalone copy with ONLY the slot-count target changed --
    every other check (columns present, no duplicate filenames, is_train/
    is_test exclusive & exhaustive, video files exist, eligible-video
    question-text cross-check) is identical to the original.

    Reads from THIS script's own pilot_video_list_csv (a separate,
    trimmed-down file -- see the comment above that path) rather than
    base.pilot_video_list_csv, so the original 456/80-video file (and
    therefore make_video_task_design.py's own generation) is completely
    unaffected by whatever video list this script uses.

    Returns (df, n_videos_train, n_videos_test), same as the original.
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

    missing_files = [fn for fn in df['filename'] if not os.path.exists(os.path.join(base.video_dir, fn))]
    if missing_files:
        raise ValueError(f'{len(missing_files)} video file(s) referenced in {pilot_video_list_csv} not found '
                          f'in {base.video_dir}: {missing_files[:10]}{"..." if len(missing_files) > 10 else ""}')

    n_videos_train = int(df['is_train'].sum())
    n_videos_test = int(df['is_test'].sum())

    # THE ONE REAL DIFFERENCE from base.load_video_list(): needed_slots uses
    # THIS script's own totals (72 physical runs x 24 trials/type, i.e. HALF
    # of TRIALS_PER_RUN, since each physical run splits 50/50 between
    # events/setting) instead of base's N_RUNS * VIDEOS_PER_RUN.
    trials_per_type_per_run = TRIALS_PER_RUN // 2
    expected_slots = n_videos_train * base.N_REPS_TRAIN + n_videos_test * base.N_REPS_TEST
    needed_slots = N_RUNS_PHYSICAL * trials_per_type_per_run
    if expected_slots != needed_slots:
        raise ValueError(
            f'{pilot_video_list_csv} has {n_videos_train} train videos and {n_videos_test} test videos, which at '
            f'N_REPS_TRAIN={base.N_REPS_TRAIN}/N_REPS_TEST={base.N_REPS_TEST} gives {expected_slots} total '
            f'occurrence-slots, but N_RUNS_PHYSICAL={N_RUNS_PHYSICAL} x {trials_per_type_per_run} trials/type/run '
            f'= {needed_slots} slots are needed. These must match exactly -- adjust the video list (or '
            f'N_REPS_TRAIN/N_REPS_TEST/TRIALS_PER_RUN/RUNS_PER_SESSION here) so that '
            f'n_train*{base.N_REPS_TRAIN} + n_test*{base.N_REPS_TEST} == {needed_slots}.')

    # cross-check eligibility flags against the actual question-text CSV -- unchanged
    # from base.load_video_list(), reusing the SAME source_csv (question text isn't
    # changing, only which videos are included)
    qdf = pd.read_csv(base.source_csv).set_index('filename')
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
                f'{prefix}_question_text/{prefix}_option_correct/{prefix}_option_incorrect in {base.source_csv}: '
                f'{bad[:10]}{"..." if len(bad) > 10 else ""}')

    print(f'loaded {len(df)} videos from {pilot_video_list_csv}: {n_videos_train} train, {n_videos_test} test')
    for run_type, col in ELIGIBILITY_COLUMN.items():
        print(f'  {run_type}: {int(df[col].sum())} videos eligible for a question ({col})')

    return df, n_videos_train, n_videos_test


def generate_pool_mini_blocks(video_list_df, n_videos_train, n_videos_test, df_questions,
                               all_names_ordered, pool_label, run_type, rng):
    """
    Generates ALL of one run_type's mini-blocks (N_MINI_BLOCKS_TOTAL of
    them, MINI_BLOCK_TRIALS trials each) using the exact same group-based
    counterbalancing machinery as make_video_task_design.py's per-run
    generation (compute_pool_video_capacity / split_total_across_runs /
    compute_run_quotas / assign_pool_grouped), just called at mini-block
    granularity instead of full-run granularity -- this is what keeps each
    mini-block's question count properly apportioned by construction,
    rather than leaving it to chance the way chopping an already-built
    44-trial run into pieces would.

    Returns a list of length N_MINI_BLOCKS_TOTAL, each entry a list of
    MINI_BLOCK_TRIALS trial dicts. run_num/session_num/block_num are NOT
    set yet (placeholders) -- those are decided once mini-blocks are
    bundled, paired across types, and assembled into physical runs.
    """
    elig_col = ELIGIBILITY_COLUMN[run_type]
    train_eligible = video_list_df.loc[video_list_df['is_train'], elig_col].to_numpy(dtype=bool)
    test_eligible = video_list_df.loc[video_list_df['is_test'], elig_col].to_numpy(dtype=bool)

    train_video_capacity, test_video_capacity = base.compute_pool_video_capacity(
        n_videos_train, n_videos_test, N_MINI_BLOCKS_TOTAL, base.N_REPS_TRAIN, base.N_REPS_TEST,
        MINI_BLOCK_TRIALS, rng)

    train_target = int(train_eligible.sum())
    test_target = int(test_eligible.sum())
    n_question_total = train_target + test_target
    print(f'  [{run_type}] question targets: train={train_target}/{n_videos_train}, '
          f'test={test_target}/{n_videos_test} (total={n_question_total})')

    n_question_per_block_array = base.split_total_across_runs(n_question_total, N_MINI_BLOCKS_TOTAL, rng)

    train_quota_per_block, test_quota_per_block = base.compute_run_quotas(
        n_question_per_block_array, train_target, test_target, N_MINI_BLOCKS_TOTAL,
        base.N_REPS_TRAIN, base.N_REPS_TEST, rng)

    video_to_blocks_train, train_selected, train_positions, train_designated_block = base.assign_pool_grouped(
        n_videos_train, base.N_REPS_TRAIN, N_MINI_BLOCKS_TOTAL, train_video_capacity, train_quota_per_block,
        train_eligible, rng)
    video_to_blocks_test, test_selected, test_positions, test_designated_block = base.assign_pool_grouped(
        n_videos_test, base.N_REPS_TEST, N_MINI_BLOCKS_TOTAL, test_video_capacity, test_quota_per_block,
        test_eligible, rng)

    assert np.array_equal(train_selected, train_eligible), \
        'every eligible train video must get a question -- selection should exactly equal eligibility'
    assert np.array_equal(test_selected, test_eligible), \
        'every eligible test video must get a question -- selection should exactly equal eligibility'

    _diagnose_pool('train', run_type, video_to_blocks_train, base.N_REPS_TRAIN,
                    train_selected, train_positions, train_designated_block, train_quota_per_block)
    _diagnose_pool('test', run_type, video_to_blocks_test, base.N_REPS_TEST,
                    test_selected, test_positions, test_designated_block, test_quota_per_block)

    n_videos_total = n_videos_train + n_videos_test
    video_to_blocks = video_to_blocks_train + video_to_blocks_test
    selected = np.concatenate([train_selected, test_selected])
    positions = np.concatenate([train_positions, test_positions])
    designated_block = np.concatenate([train_designated_block, test_designated_block])

    combined_counts = (np.bincount(train_designated_block[train_selected], minlength=N_MINI_BLOCKS_TOTAL) +
                        np.bincount(test_designated_block[test_selected], minlength=N_MINI_BLOCKS_TOTAL))
    assert np.array_equal(combined_counts, n_question_per_block_array), \
        'combined per-mini-block question count does not match the target everywhere'

    # Left/right side is NOT decided here -- which mini-blocks land in which
    # physical run isn't known yet at this stage (that's decided later by
    # bundling/pairing/assembly), and left/right balance needs to be exact
    # PER PHYSICAL RUN per condition (see assign_correct_side_per_run(),
    # called after assembly), not per mini-block -- 3 questions/mini-block
    # is odd and can't split evenly, but two mini-blocks together (one
    # run's worth of one condition) always give 6, which can. Question
    # trials store the correct/incorrect answer text UNASSIGNED to a side
    # for now (correct_answer_text/incorrect_answer_text, temporary fields
    # removed once assign_correct_side_per_run finalizes answer_left_text/
    # answer_right_text/correct_resp).
    block_trials = []
    for block_idx in range(N_MINI_BLOCKS_TOTAL):
        videos_this_block = [v for v in range(n_videos_total) if block_idx in video_to_blocks[v]]
        rng.shuffle(videos_this_block)

        trial_list = []
        for v in videos_this_block:
            fn = all_names_ordered[v]
            is_q = bool(selected[v] and designated_block[v] == block_idx)

            trial = {
                'miniblock_task': run_type,
                'video_filename': fn,
                'pool': pool_label[v],
                'is_question': int(is_q),
                'question_text': '',
                'answer_left_text': '',
                'answer_right_text': '',
                'correct_resp': 0,
            }

            if is_q:
                row = df_questions.loc[fn]
                csv_prefix = CSV_COLUMN_PREFIX[run_type]
                trial['question_text'] = row[f'{csv_prefix}_question_text']
                trial['correct_answer_text'] = row[f'{csv_prefix}_option_correct']
                trial['incorrect_answer_text'] = row[f'{csv_prefix}_option_incorrect']

            trial_list.append(trial)

        assert len(trial_list) == MINI_BLOCK_TRIALS, \
            f'{run_type} mini-block {block_idx} has {len(trial_list)} trials, expected {MINI_BLOCK_TRIALS}'
        assert sum(t['is_question'] for t in trial_list) == n_question_per_block_array[block_idx]
        block_trials.append(trial_list)

    return block_trials


def _diagnose_pool(pool_name, run_type, video_to_blocks, n_reps, selected, positions, designated_block,
                    target_counts_per_block):
    """Lightweight correctness check, reusing the same invariants as the
    original script's run_diagnostics() but parameterized for N_MINI_BLOCKS_TOTAL
    instead of the module-global N_RUNS (which doesn't apply here)."""
    n_videos = len(video_to_blocks)
    k_select = int(selected.sum())

    distinct_ok = all(len(set(blocks)) == n_reps for blocks in video_to_blocks)
    pos_counts = np.bincount(positions[selected], minlength=n_reps)
    ideal = k_select / n_reps
    q_counts = np.bincount(designated_block[selected], minlength=N_MINI_BLOCKS_TOTAL)
    quota_ok = np.array_equal(q_counts, target_counts_per_block)

    pos_spread = int(max(pos_counts) - min(pos_counts))
    print(f'    [{run_type}/{pool_name}] {"OK" if distinct_ok else "FAIL"}: every video in {n_reps} distinct '
          f'mini-blocks; {k_select}/{n_videos} selected; position balance '
          f'{"OK" if pos_spread <= 1 else "CHECK"} {pos_counts.tolist()} (ideal ~{ideal:.1f} each, spread={pos_spread}); '
          f'quota match: {"OK" if quota_ok else "FAIL"}')

    assert distinct_ok, f'{run_type}/{pool_name}: some video does not have {n_reps} distinct mini-blocks'
    assert quota_ok, f'{run_type}/{pool_name}: per-mini-block question count does not match target'
    # NOTE: position-balance spread is a soft target, not a hard guarantee -- it's exactly
    # as even as each group's own question-TARGET count, which is itself subject to normal
    # remainder-splitting variance (same as the original script's run_diagnostics(), which
    # also only warns here rather than asserting)


def bundle_mini_blocks(n_mini_blocks_total, blocks_per_bundle, finer_group_size):
    """
    Groups consecutive mini-block indices into bundles of `blocks_per_bundle`
    each (one physical run's worth of one type), WITHOUT ever crossing a
    position-group boundary (using the finer pool's group size is
    sufficient for both pools -- see the module-level assert explaining
    why). Returns a chronologically-ordered list of bundles, each a list of
    `blocks_per_bundle` mini-block indices.
    """
    assert finer_group_size % blocks_per_bundle == 0
    bundles = []
    for g in range(n_mini_blocks_total // finer_group_size):
        group_start = g * finer_group_size
        for b in range(finer_group_size // blocks_per_bundle):
            bundle_start = group_start + b * blocks_per_bundle
            bundles.append(list(range(bundle_start, bundle_start + blocks_per_bundle)))
    return bundles


def match_bundles_min_overlap_within_sessions(events_bundle_videos, setting_bundle_videos, runs_per_session):
    """
    Pairs each events-bundle with a setting-bundle, minimizing shared-video
    count, via the Hungarian algorithm (scipy.optimize.linear_sum_assignment)
    -- but run as a SEPARATE matching independently within each session's
    own bundles, rather than one global matching across all bundles.

    This is what prevents the same video from landing in both halves of one
    physical run (which naive index-to-index pairing would risk, since
    events/setting bundles are independently randomized draws from the same
    pool) WITHOUT scrambling either type's own position-group alignment to
    sessions -- a global (unconstrained) matching can freely reassign a
    setting-bundle to ANY physical run, which breaks the property that
    summing trials across a train-position-group's worth of sessions gives
    every train video exactly once (and similarly for test); restricting
    the matching to never cross a session boundary preserves that for BOTH
    types, since runs_per_session (12) exactly equals both test's own
    position-group size in bundles AND half of train's (see module
    docstring / bundle_mini_blocks).

    The cost of this constraint: a session-scoped matching only has
    runs_per_session candidates to route around collisions with (vs. all
    N_RUNS_PHYSICAL globally), so it does NOT always reach zero overlap the
    way the unconstrained version reliably did -- empirically, around a
    third of random seeds reach total zero on a single attempt, needing a
    handful of NaN more for the rest. Rather than accept nonzero overlap,
    the caller (generate_one_subject_variant) retries the ENTIRE variant
    generation with a different seed until one reaches true zero -- see
    there for why that's preferable to a partial fix here.

    Returns (pairing, total_overlap) -- pairing[i] = the setting-bundle
    index paired with events-bundle i; total_overlap = summed residual
    shared-video count across all pairs (0 means fully successful).
    """
    n = len(events_bundle_videos)
    assert n == len(setting_bundle_videos)
    assert n % runs_per_session == 0
    n_sessions = n // runs_per_session

    pairing = np.zeros(n, dtype=int)
    total_overlap = 0

    for s in range(n_sessions):
        idx = list(range(s * runs_per_session, (s + 1) * runs_per_session))
        m = len(idx)
        cost = np.zeros((m, m), dtype=int)
        for ii, i in enumerate(idx):
            for jj, j in enumerate(idx):
                cost[ii, jj] = len(events_bundle_videos[i] & setting_bundle_videos[j])
        row_ind, col_ind = linear_sum_assignment(cost)
        for ii, jj in zip(row_ind, col_ind):
            pairing[idx[ii]] = idx[jj]
        total_overlap += int(cost[row_ind, col_ind].sum())

    return pairing, total_overlap


def assemble_physical_runs(events_bundles, events_block_trials, setting_bundles, setting_block_trials, pairing):
    """
    Builds all N_RUNS_PHYSICAL combined-run trial lists, each alternating
    BLOCKS_PER_TYPE_PER_RUN mini-blocks of events with BLOCKS_PER_TYPE_PER_RUN
    of setting, in ONE FIXED CANONICAL ORDER (events leads: block_num 1,3,5..
    are events; 2,4,6.. are setting). Deciding whether to actually present a
    given physical run in this order or reversed is a deterministic runtime
    decision made by the MATLAB script (based on subject number / session /
    run), NOT baked in here -- see module docstring.
    """
    n_runs_physical = len(events_bundles)
    assert n_runs_physical == len(setting_bundles) == N_RUNS_PHYSICAL

    combined_runs = []
    for run_idx in range(n_runs_physical):
        events_block_ids = events_bundles[run_idx]
        setting_block_ids = setting_bundles[pairing[run_idx]]
        assert len(events_block_ids) == len(setting_block_ids) == BLOCKS_PER_TYPE_PER_RUN

        block_num = 0
        trial_num = 0
        run_trials = []
        seen_videos = set()
        for i in range(BLOCKS_PER_TYPE_PER_RUN):
            for block_ids, block_trials_source in [(events_block_ids, events_block_trials),
                                                     (setting_block_ids, setting_block_trials)]:
                block_num += 1
                trials_this_block = block_trials_source[block_ids[i]]
                for j, t in enumerate(trials_this_block):
                    trial_num += 1
                    trial = dict(t)
                    trial['trial_num'] = trial_num
                    trial['block_num'] = block_num
                    trial['trial_num_in_block'] = j + 1
                    trial['run_num'] = run_idx + 1
                    trial['session_num'] = run_idx // RUNS_PER_SESSION + 1
                    trial['run_num_in_session'] = run_idx % RUNS_PER_SESSION + 1
                    run_trials.append(trial)
                    seen_videos.add(trial['video_filename'])

        assert len(run_trials) == TRIALS_PER_RUN, \
            f'physical run {run_idx+1} has {len(run_trials)} trials, expected {TRIALS_PER_RUN}'
        assert len(seen_videos) == TRIALS_PER_RUN, \
            f'physical run {run_idx+1} has a duplicate video within the run ' \
            f'({len(run_trials)} trials but only {len(seen_videos)} distinct videos)'
        combined_runs.append(run_trials)

    return combined_runs


def assign_correct_side_per_run(combined_runs, rng):
    """
    Finalizes answer_left_text/answer_right_text/correct_resp for every
    question trial, balanced EXACTLY 50/50 independently within each
    (physical run, run_type) pair -- e.g. a run's 6 events questions get
    exactly 3 left/3 right, and separately its 6 setting questions get
    exactly 3 left/3 right. This is only possible because that count (6)
    is even; a single mini-block's own 3 questions can't split evenly,
    which is exactly why this is done here, after assembly, rather than
    per mini-block during generate_pool_mini_blocks (see its docstring).

    Because 6 is exactly half of 12 (questions/session) and evenly
    divides 432 (total questions), getting every run exactly 3/3
    automatically makes every session exactly 36/36 and the overall
    total exactly 216/216 too -- no separate hierarchical apportionment
    needed at any coarser level; it falls out for free.

    Mutates combined_runs in place: for every question trial, replaces
    the temporary correct_answer_text/incorrect_answer_text fields (set
    by generate_pool_mini_blocks) with the final answer_left_text/
    answer_right_text/correct_resp (1=correct on left, 2=correct on
    right), and removes the temporary fields from every trial so they
    don't leak into the written-out JSON.
    """
    for run_trials in combined_runs:
        for run_type in RUN_TYPES:
            q_trials = [t for t in run_trials if t['miniblock_task'] == run_type and t['is_question']]
            n_q = len(q_trials)
            assert n_q % 2 == 0, \
                f'run has {n_q} {run_type} questions (odd) -- cannot split exactly 50/50; ' \
                f'this requires questions-per-run-per-condition to be even (currently guaranteed ' \
                f'by construction for the current config, see module docstring)'

            n_left = n_q // 2
            left_flags = [True] * n_left + [False] * (n_q - n_left)
            rng.shuffle(left_flags)

            for t, is_left in zip(q_trials, left_flags):
                correct_text = t['correct_answer_text']
                incorrect_text = t['incorrect_answer_text']
                if is_left:
                    t['answer_left_text'], t['answer_right_text'], t['correct_resp'] = correct_text, incorrect_text, 1
                else:
                    t['answer_left_text'], t['answer_right_text'], t['correct_resp'] = incorrect_text, correct_text, 2

        for t in run_trials:
            t.pop('correct_answer_text', None)
            t.pop('incorrect_answer_text', None)


def required_lead_type(subject_start_type, session, run_num_in_session):
    """
    Deterministic lead-type rule (same logic the MATLAB script used to
    apply at runtime -- ported here so it can be baked into the design
    files instead, per the module docstring): sessions alternate which
    type starts them relative to subject_start_type, and within a session
    the leading type strictly alternates run-to-run.

    NOTE: since RUNS_PER_SESSION=12 is even, a session always ENDS on the
    opposite type from how it started (6 runs each), so the very last run
    of one session and the very first run of the next may occasionally
    lead with the SAME type -- the alternation resets fresh at each
    session's assigned starting type rather than carrying through the
    session boundary unbroken. This only affects the boundary between
    sessions (separate scan days), not any within-session transition.
    """
    if session % 2 == 1:
        session_start_type = subject_start_type
    else:
        session_start_type = 'setting' if subject_start_type == 'events' else 'events'

    if run_num_in_session % 2 == 1:
        return session_start_type
    else:
        return 'setting' if session_start_type == 'events' else 'events'


def apply_lead_type_ordering(run_trials, n_mini_blocks, subject_start_type):
    """
    Given ONE physical run's trials in the generator's fixed canonical
    order (block_num=1 is always 'events'), returns a NEW trial list
    reordered to match the ACTUAL presentation order required for a
    subject whose session-1 starts with subject_start_type -- i.e. this
    is where the ground-truth reordering actually happens, once, at
    generation time (see required_lead_type() and the module docstring).

    Reversal mechanics: block_num -> n_mini_blocks+1-block_num, re-sort,
    renumber trial_num -- identical to what the MATLAB script used to do
    in-memory, just applied here instead so the written-out file already
    reflects it.
    """
    session = run_trials[0]['session_num']
    run_num_in_session = run_trials[0]['run_num_in_session']
    canonical_lead_type = next(t['miniblock_task'] for t in run_trials if t['block_num'] == 1)
    needed_lead_type = required_lead_type(subject_start_type, session, run_num_in_session)

    if needed_lead_type == canonical_lead_type:
        return [dict(t) for t in run_trials]

    reordered = []
    for t in run_trials:
        t2 = dict(t)
        t2['block_num'] = n_mini_blocks + 1 - t['block_num']
        reordered.append(t2)
    reordered.sort(key=lambda t: (t['block_num'], t['trial_num_in_block']))
    for i, t in enumerate(reordered):
        t['trial_num'] = i + 1
    return reordered


def build_video_assignment_summary(all_runs_flat, run_type, all_names_ordered, pool_label, n_reps_of):
    """
    Per-video summary of where each video's occurrences ended up, for ONE
    run_type -- the mini-block equivalent of the original script's
    {run_type}_video_assignment_summary.csv. Built directly from the FINAL
    assembled trial list (all_runs_flat) rather than from intermediate
    mini-block arrays, so it reflects exactly what's actually in the
    written-out run files, not an intermediate representation.

    Unlike the original (where "occurrence" meant a whole run), an
    occurrence here is mini-block-sized, so each one is reported as BOTH
    which physical run AND which block within that run it falls in.
    """
    trials_this_type = [t for t in all_runs_flat if t['miniblock_task'] == run_type]
    by_video = {}
    for t in trials_this_type:
        by_video.setdefault(t['video_filename'], []).append(t)

    summary_rows = []
    for v, fn in enumerate(all_names_ordered):
        trials_v = sorted(by_video.get(fn, []), key=lambda t: (t['run_num'], t['block_num']))
        assert len(trials_v) == n_reps_of[v], \
            f'{fn} ({run_type}): found {len(trials_v)} occurrences, expected {n_reps_of[v]}'
        q_trial = next((t for t in trials_v if t['is_question']), None)

        row = {
            'video_filename': fn,
            'pool': pool_label[v],
            'n_reps': int(n_reps_of[v]),
            'has_question': q_trial is not None,
            'question_occurrence_position': None,
            'question_run': q_trial['run_num'] if q_trial else None,
            'question_block_num': q_trial['block_num'] if q_trial else None,
            'question_session': q_trial['session_num'] if q_trial else None,
        }
        for occ, t in enumerate(trials_v):
            row[f'occurrence_{occ+1}_run'] = t['run_num']
            row[f'occurrence_{occ+1}_block_num'] = t['block_num']
            row[f'occurrence_{occ+1}_session'] = t['session_num']
            if t is q_trial:
                row['question_occurrence_position'] = occ + 1
        summary_rows.append(row)

    return pd.DataFrame(summary_rows)


def generate_one_subject_variant(variant_idx, video_list_df, n_videos_train, n_videos_test, df_questions,
                                  all_names_ordered, pool_label, n_reps_of, max_attempts=50):
    """
    Generates ONE complete, independently-randomized design for subject-
    index variant_idx (1..N_VARIANTS) and writes it to its own folder,
    combined/subj{NNN}/ -- see module docstring for the full rationale.
    Everything from video-to-mini-block assignment through bundle pairing
    is redone from scratch with this variant's OWN seed, not reused/
    reshuffled from another variant. This variant's target subject parity
    (odd -> session 1 starts events, even -> starts setting) is fixed and
    known (it belongs to subject variant_idx specifically), so
    apply_lead_type_ordering bakes it in directly -- no separate odd/even
    axis needed.

    Generation is retried with a fresh, deterministic seed (up to
    max_attempts times) until match_bundles_min_overlap_within_sessions
    achieves TRUE zero video overlap -- the session-constrained matching
    isn't guaranteed to reach zero on every attempt the way an
    unconstrained global matching was (only ~1/3 of random seeds do,
    empirically), so rather than accept a nonzero residual, the whole
    variant is regenerated from scratch with a different seed until one
    succeeds. This is what guarantees BOTH "zero same-video-in-one-run"
    AND "both events and setting stay aligned to their own position-groups
    across sessions" simultaneously, at the cost of a bit more compute per
    variant (typically 1-3 attempts).

    Returns (n_total_trials, n_distinct_videos) for the caller's summary
    print.
    """
    subject_start_type = 'events' if variant_idx % 2 == 1 else 'setting'

    for attempt in range(max_attempts):
        rndseed = RNDSEED + variant_idx * 10000 + attempt
        rng = np.random.default_rng(rndseed)

        pool_block_trials = {}
        for run_type in RUN_TYPES:
            pool_block_trials[run_type] = generate_pool_mini_blocks(
                video_list_df, n_videos_train, n_videos_test, df_questions,
                all_names_ordered, pool_label, run_type, rng)

        bundles = bundle_mini_blocks(N_MINI_BLOCKS_TOTAL, BLOCKS_PER_TYPE_PER_RUN, _finer_group_size)
        assert len(bundles) == N_RUNS_PHYSICAL, f'{len(bundles)} bundles, expected {N_RUNS_PHYSICAL} physical runs'

        events_bundle_videos = [set(t['video_filename'] for bi in b for t in pool_block_trials['events'][bi])
                                 for b in bundles]
        setting_bundle_videos = [set(t['video_filename'] for bi in b for t in pool_block_trials['setting'][bi])
                                  for b in bundles]
        pairing, total_overlap = match_bundles_min_overlap_within_sessions(
            events_bundle_videos, setting_bundle_videos, RUNS_PER_SESSION)

        if total_overlap == 0:
            break
    else:
        raise RuntimeError(
            f'variant {variant_idx}: could not find a zero-overlap within-session pairing in {max_attempts} '
            f'attempts -- this pool/config combination may be too tightly constrained; consider a larger '
            f'max_attempts or revisiting RUNS_PER_SESSION/video counts')

    if attempt > 0:
        print(f'  subj{variant_idx:03d}: needed {attempt + 1} attempts to find a zero-overlap seed')

    combined_runs = assemble_physical_runs(
        bundles, pool_block_trials['events'], bundles, pool_block_trials['setting'], pairing)

    assign_correct_side_per_run(combined_runs, rng)

    variant_runs = [apply_lead_type_ordering(run_trials, N_MINI_BLOCKS_PER_RUN, subject_start_type)
                    for run_trials in combined_runs]

    variant_dir = os.path.join(combined_dir, f'subj{variant_idx:03d}')
    if not os.path.exists(variant_dir):
        os.makedirs(variant_dir)

    # trial_num_overall = this trial's position across the WHOLE experiment
    # (1..N_RUNS_PHYSICAL*TRIALS_PER_RUN), not just within its own run -- set
    # on the final, lead-type-ordered trial order so it reflects actual
    # presentation order, and included in the JSON (not just the CSV) so the
    # two stay in exact correspondence like every other field.
    # design_rndseed = the actual seed that produced this subject's design
    # (RNDSEED + variant_idx*10000 + attempt, after retries) -- saved on
    # every trial so it survives into the JSON, all_runs.csv, and (via the
    # .m script's field extraction) the .mat file, without needing to
    # rerun this generator to know exactly what produced a given file.
    # Named design_rndseed (not rndseed) to avoid colliding with the
    # unrelated p.rndseed the task script saves for its own ITI shuffle.
    trial_num_overall = 0
    all_runs_flat = []
    for run_idx, run_trials in enumerate(variant_runs):
        for t in run_trials:
            trial_num_overall += 1
            t['trial_num_overall'] = trial_num_overall
            t['design_rndseed'] = rndseed
        json_fn = os.path.join(variant_dir, f'run{run_idx+1:02d}.json')
        with open(json_fn, 'w') as f:
            json.dump(run_trials, f, indent=2)
        all_runs_flat.extend(run_trials)

    pd.DataFrame(all_runs_flat).to_csv(os.path.join(variant_dir, 'all_runs.csv'), index=False)

    for run_type in RUN_TYPES:
        summary_df = build_video_assignment_summary(all_runs_flat, run_type, all_names_ordered, pool_label, n_reps_of)
        summary_df.to_csv(os.path.join(variant_dir, f'{run_type}_video_assignment_summary.csv'), index=False)

    # sanity checks
    n_videos_total = n_videos_train + n_videos_test
    n_total_trials = len(all_runs_flat)
    assert n_total_trials == N_RUNS_PHYSICAL * TRIALS_PER_RUN, \
        f'variant {variant_idx}: total trials = {n_total_trials}, expected {N_RUNS_PHYSICAL * TRIALS_PER_RUN}'

    per_video_total_appearances = {}
    for t in all_runs_flat:
        per_video_total_appearances[t['video_filename']] = per_video_total_appearances.get(t['video_filename'], 0) + 1
    assert len(per_video_total_appearances) == n_videos_total, \
        f'variant {variant_idx}: {len(per_video_total_appearances)} distinct videos, expected {n_videos_total}'

    # ground-truth check: for every run, the FIRST block's run_type must actually
    # match required_lead_type for that (session, run_num_in_session) -- i.e.
    # confirm the reordering was applied correctly, not just that it ran
    for run_trials in variant_runs:
        session = run_trials[0]['session_num']
        run_num_in_session = run_trials[0]['run_num_in_session']
        actual_lead = next(t['miniblock_task'] for t in run_trials if t['block_num'] == 1)
        expected_lead = required_lead_type(subject_start_type, session, run_num_in_session)
        assert actual_lead == expected_lead, \
            f'variant {variant_idx} session {session} run {run_num_in_session}: ' \
            f'block 1 is {actual_lead}, expected {expected_lead}'

    # session-group-alignment check, for BOTH run types (this is the property that
    # used to hold only for events under the old unconstrained global matching --
    # see module docstring): test's position-group size in bundles exactly equals
    # RUNS_PER_SESSION, so EVERY individual session should contain every test video
    # exactly once; train's position-group is exactly 2 sessions, so every PAIR of
    # sessions (1+2, 3+4, 5+6) should contain every train video exactly once.
    for run_type in RUN_TYPES:
        trials_rt = [t for t in all_runs_flat if t['miniblock_task'] == run_type]

        for s in range(1, N_SESSIONS + 1):
            counts = {}
            for t in trials_rt:
                if t['session_num'] == s and t['pool'] == 'test':
                    counts[t['video_filename']] = counts.get(t['video_filename'], 0) + 1
            assert len(counts) == n_videos_test and all(c == 1 for c in counts.values()), \
                f'variant {variant_idx} {run_type} session {s}: test videos not perfectly balanced ' \
                f'({len(counts)}/{n_videos_test} distinct, counts seen: {sorted(set(counts.values()))})'

        for pair_start in range(1, N_SESSIONS + 1, 2):
            sessions_pair = (pair_start, pair_start + 1)
            counts = {}
            for t in trials_rt:
                if t['session_num'] in sessions_pair and t['pool'] == 'train':
                    counts[t['video_filename']] = counts.get(t['video_filename'], 0) + 1
            assert len(counts) == n_videos_train and all(c == 1 for c in counts.values()), \
                f'variant {variant_idx} {run_type} sessions {sessions_pair}: train videos not perfectly ' \
                f'balanced ({len(counts)}/{n_videos_train} distinct, counts seen: {sorted(set(counts.values()))})'

    return n_total_trials, len(per_video_total_appearances)


def make_trial_info_miniblock(n_variants=N_VARIANTS):

    if not os.path.exists(combined_dir):
        os.makedirs(combined_dir)

    video_list_df, n_videos_train, n_videos_test = load_video_list_miniblock()
    df_questions = pd.read_csv(base.source_csv).set_index('filename')

    train_names = video_list_df.loc[video_list_df['is_train'], 'filename'].to_numpy()
    test_names = video_list_df.loc[video_list_df['is_test'], 'filename'].to_numpy()
    all_names_ordered = np.concatenate([train_names, test_names])
    pool_label = np.array(['train'] * n_videos_train + ['test'] * n_videos_test)
    n_reps_of = np.array([base.N_REPS_TRAIN] * n_videos_train + [base.N_REPS_TEST] * n_videos_test)

    print('\n' + '#' * 70)
    print(f'# mini-block design: B={N_MINI_BLOCKS_PER_RUN} mini-blocks/run, {MINI_BLOCK_TRIALS} trials/mini-block, '
          f'{N_RUNS_PHYSICAL} physical runs ({RUNS_PER_SESSION}/session x {N_SESSIONS} sessions), '
          f'{n_variants} independently-randomized subject variants')
    print('#' * 70)

    for variant_idx in range(1, n_variants + 1):
        n_trials, n_vids = generate_one_subject_variant(
            variant_idx, video_list_df, n_videos_train, n_videos_test, df_questions,
            all_names_ordered, pool_label, n_reps_of)
        print(f'[OK] subj{variant_idx:03d} (seed={RNDSEED + variant_idx}): '
              f'{n_trials} trials, {n_vids} distinct videos, lead-type ordering verified')

    print(f'\nall {n_variants} subject variants generated, each in its own folder under {combined_dir}/subj{{NNN}}/')


if __name__ == '__main__':

    make_trial_info_miniblock()
