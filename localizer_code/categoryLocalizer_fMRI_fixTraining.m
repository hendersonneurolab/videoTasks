% DYNAMIC CATEGORY LOCALIZER - fMRI - FIXATION TRAINING VARIANT
% MMH 2026 - for use at CMU

% Fixation-training variant of categoryLocalizer_fMRI.m: same category
% videos, same block/segment design, same one-back vigilance task, but
% now with ONLINE (real-time, not just recorded-to-EDF) gaze monitoring.
% Gaze distance from the fixation dot is tracked continuously; whenever
% fixation is broken for long enough (a slow drift beyond
% p.fix_break_deg sustained for p.fix_break_min_dur_sec, OR an
% EyeLink-parsed saccade of amplitude >= p.saccade_amp_thresh_deg),
% playback of the current clip is paused (Screen('PlayMovie', ..., 0, ...))
% until fixation is regained for p.fix_regain_min_dur_sec, then resumed.
% Blinks (EyeLink STARTBLINK/ENDBLINK events, plus a short guard window
% after ENDBLINK) are excluded from this check entirely, so blinking and
% the brief reacquisition artifact that follows a blink never trigger a
% pause. See update_fixation_monitor() at the end of this file for the
% state machine, and p.fix_break_deg / p.fix_break_min_dur_sec /
% p.fix_regain_min_dur_sec / p.saccade_amp_thresh_deg / p.blink_guard_sec
% (set below, in the "stim params" section) for the tunable thresholds.
% Every fixation-break episode (start/end/duration/trigger) is logged
% into p.fixbreak_all and summarized (count + total duration) on the
% final screen and in the saved data, alongside one-back accuracy.
%
% Null (fixation-only) blocks are kept but shortened from 18s to
% p.null_block_dur_sec (short, tunable, default 1s) rather than removed
% outright -- this keeps the run overwhelmingly continuous video (the
% original ask), while preserving the idle time preload_stim_blocks()
% needs to open the next segment's movies ahead of time (PTB caps
% simultaneously-open movies at ~100, and the full design needs 120
% clip-slots/run, so segment-ahead preloading is still required).
%
% When p.do_eyetracking=0 (e.g. testing on a laptop with no EyeLink
% connected), gaze position for the pause/resume state machine is
% simulated from the mouse cursor (GetMouse) instead -- this exercises
% the distance/duration logic, but NOT the saccade-amplitude or
% blink-guard branches, which depend on real EyeLink-parsed events.
%
% Everything below not called out above (design/timing, stimulus
% sampling, one-back scoring, movie preload strategy, screen/EyeLink
% setup) is unchanged from categoryLocalizer_fMRI.m -- see that file and
% categoryLocalizer_fMRI_design.md in this folder for the full
% writeup/timing diagram and provenance of the base design:
%
% Dynamic category localizer (faces / bodies / scenes / objects /
% scrambled objects), adapted from the paradigm described in the BOLD
% Moments Dataset paper (Nature Communications, 2024,
% https://www.nature.com/articles/s41467-024-50310-3#Sec14), itself based
% on Pitcher, Dilks, Saxe, Triantafyllou & Kanwisher (2011, NeuroImage).
%
% Block/timing/sampling design was worked out from the paper text AND
% cross-checked against real BIDS events.tsv files released with the
% dataset (see from_bmd/sub-01_ses-01_task-localizer_run-*_events.tsv).
% That ground truth showed a few things not fully spelled out in the
% paper text, and different from the older Pitcher et al. 2011 design
% used by the reference PsychoPy implementation
% (https://github.com/mvdoc/pitcher_localizer):
%   - the one-back repeat happens once per STIMULUS BLOCK (20/run), not
%     once per category per whole run
%   - each run's 4 category segments are independently randomized (not a
%     mirrored/reversed repeat of the first segment)
%   - within a run, a category's videos are drawn WITHOUT replacement
%     (4 blocks x 5 unique = 20 distinct clips/category/run), but WITH
%     replacement across runs
%   - the reference data showed the 5 unique clips ordered alphabetically
%     within a block; presentation order here is randomized instead (a
%     deliberate deviation from that ground truth, on request)
%
% Adapted from the structure of maintask_fMRI_videoTask.m
% (fmri_expt_code/, read-only reference -- not modified), reworked for
% block-design category localizer with a one-back vigilance task instead
% of trial-wise 2AFC. Shares that script's drift-corrected block timing
% (time_last_evt/time_from_start) approach and its philosophy of
% preloading movies ahead of when they're needed, but NOT its single
% up-front-for-the-whole-run preload strategy -- this localizer needs 120
% clip-slots/run (vs. 44 trials/run there), which exceeds PTB's hard cap
% on simultaneously-open movies (~100 on this system). Instead, movies are
% preloaded one segment (30 clips) ahead of when they're played, timed to
% land during the preceding null block's idle time (see "movie loading
% strategy" comment below / preload_stim_blocks() at the end of this
% file). Helper functions (deg2pix, check_for_resp, draw_fixation,
% escape_response) are local copies of the ones in fmri_expt_code/, kept
% in sync by hand.

try

    echo off
    clear
    close all hidden
    Screen('CloseAll')

    % p is the structure that will hold everything we want to save
    % set this to 1 once this is running on the actual scanner computer.
    % for now, developing/testing on a regular macOS machine.
    p.scanner_computer = 0;
%     p.scanner_computer = 1;


    % set this to 1 when testing on a Mac with an external monitor plugged
    % in, to open the window fullscreen on that external display instead
    % of the built-in one. leave as 0 for the eventual real setup (single
    % display, e.g. the Linux presentation computer), where screen 0 at a
    % fixed resolution is expected to work correctly as-is.
%     p.mac_use_external_display = 1;
    p.mac_use_external_display = 0;

    % skipping sync tests for debugging (set to 0 when running real)
    Screen('Preference','SyncTestSettings' ,0.01); %maxStddev in sec
%     Screen('Preference', 'SkipSyncTests', 0);

    expdir = pwd;
    filesepinds = find(expdir==filesep);
    root = expdir(1:filesepinds(end)-1);

    %% Collect information about the subject, the date, etc.

    p.n_runs = 5;

    prompt = {'Debug mode?','Subject Initials','Subject Number',...
        'Run Number (1-5)','Eyetracking? (0 or 1)'};
    dlgtitle = 'Enter Run Parameters';
    dims = [1 35];
    definput = {'0','XX','99','1','0'};
    answer = inputdlg(prompt,dlgtitle,dims,definput);
    p.debug = str2double(answer{1});
    p.sub_init = answer{2};
    p.sub_num = str2double(answer{3});
    p.sub_num_str = sprintf('%02d',str2double(answer{3}));
    p.run_num = str2double(answer{4});
    % optional flag -- keep this OFF when testing without access to an
    % actual EyeLink (e.g. on a laptop away from the scanner)
    p.do_eyetracking = str2double(answer{5});

    if ~ismember(p.run_num, 1:p.n_runs);  error('run number must be 1-%d', p.n_runs);  end

    p.exp_name = 'categoryLocalizer_fMRI_fixTraining';

    rng('default')
    p.rndseed = sum(100*clock);
    rng(p.rndseed);

    %% paths

    % where will i look for videos?
    % TODO: once this is running on the scanner computer, point this at a
    % local copy of the stimuli rather than the Dropbox folder.
    % using the trimmed stimulus set (each clip cut to exactly 90 frames /
    % 3.003s at the source 29.97fps -- see localizer_trimmed/ and
    % categoryLocalizer_fMRI_design.md for how/why these differ from the
    % originals in localizer/, which are untouched).
    p.stim_dir = fullfile(expdir, 'localizer_trimmed');

    % category order here matches the paper text ("faces, bodies, scenes,
    % objects, and scrambled objects"); actual block order within a run
    % is randomized regardless of this list order.
    p.category_folders = {'Faces','Bodies','Scenes','Objects','Scrambled15G'};
    p.category_labels  = {'faces','bodies','scenes','objects','scrambled'};
    p.n_categories = length(p.category_folders);

    % set up paths for saving
    datadir_local = fullfile(expdir, 'localizer_behav_data');
    if p.debug
        datadir_local = fullfile(expdir, 'localizer_behav_data', 'DEBUG');
    end

    % this call with "2" suppresses outputs to matlab, so button presses
    % don't get typed as characters into the command window/code.
    ListenChar(2)

    %% initialize my data file

    % save a copy of the currently running script here (in text format) so
    % we can look at it later if issues arise
    p.script_text = fileread([mfilename('fullpath'),'.m']);

    if ~exist(datadir_local,'dir')
        mkdir(datadir_local)
    end

    p.date_str = datestr(now,'yymmdd');
    p.time_str = datestr(now,'HHMMSS');

    fn = sprintf('S%02d_%s_Run%02d_%s_%s.mat', ...
        p.sub_num, p.exp_name, p.run_num, p.date_str, p.time_str);
    p.fnsave_local = fullfile(datadir_local, fn);

    % EyeLink EDF filenames are limited to 8 characters (excluding
    % extension) on many systems -- the EDF gets renamed to match
    % p.fnsave_local's naming convention once the run finishes.
    p.eyedatafile = sprintf('L%02d%02d', p.sub_num, p.run_num);

    %% check whether this run has already been run, based on which data
    %  files already exist for this subject (catches typos in the run
    %  number field). Skipped entirely in debug mode, so the same run can
    %  be re-run repeatedly while testing.

    if ~p.debug

        existing_pattern = fullfile(datadir_local, sprintf('S%02d_%s_Run*_*.mat', ...
            p.sub_num, p.exp_name));
        existing_files = dir(existing_pattern);

        completed_runs = [];
        for ff = 1:length(existing_files)
            tok = regexp(existing_files(ff).name, 'Run(\d+)_', 'tokens');
            if ~isempty(tok)
                completed_runs(end+1) = str2double(tok{1}{1}); 
            end
        end

        if ismember(p.run_num, completed_runs)
            error(['Run %d has already been completed for subject %d. ' ...
                'Check your run number entry.'], p.run_num, p.sub_num);
        end

        if ~isempty(completed_runs) && p.run_num ~= (max(completed_runs)+1)
            error(['Based on already-completed runs for subject %d, the next run ' ...
                'should be run %d, but you entered run %d. Check your run number entry.'], ...
                p.sub_num, max(completed_runs)+1, p.run_num);
        end

    end

    %% discover available stimuli for each category
    %
    % rsync of the stimulus set is complete -- each category folder
    % should always have exactly 48 clips, so that count is hardcoded and
    % checked directly (rather than just checking for "enough") to catch
    % any future problem with the stimulus folder immediately.

    p.n_per_category = 48;
    p.n_blocks_per_cat_per_run = 4;
    p.n_unique_per_block = 5;
    p.n_needed_per_cat = p.n_blocks_per_cat_per_run * p.n_unique_per_block; % 20

    cat_files = cell(p.n_categories,1);
    for cc = 1:p.n_categories
        d = dir(fullfile(p.stim_dir, p.category_folders{cc}, '*.mov'));
        fns = {d.name}';
        if numel(fns) ~= p.n_per_category
            error(['Category "%s" has %d video file(s) in %s, but exactly %d are expected. ' ...
                'Check the stimulus folder.'], p.category_folders{cc}, numel(fns), ...
                fullfile(p.stim_dir, p.category_folders{cc}), p.n_per_category);
        end
        cat_files{cc} = fns;
    end

    %% build the block/trial design for this run
    %
    % 25 blocks total: null (fixation) blocks at positions 1,7,13,19,25,
    % and 4 "segments" of 5 stimulus blocks each (positions 2-6, 8-12,
    % 14-18, 20-24). Each segment is an independently randomized
    % permutation of the 5 categories. Each stimulus block shows 6 clips
    % (18s @ 3s/clip): 5 unique + 1 immediate repeat of one of them
    % (repeat position randomized per block) -- this is the one-back
    % target. See header comment / design doc for how this was verified.
    % (if p.debug: this full real design is built as normal below, then
    % truncated to a short 4-block test sequence -- see the "if p.debug"
    % block at the end of this section.)

    p.n_null_blocks = 5;
    p.n_stim_blocks = 20;
    p.n_blocks = p.n_null_blocks + p.n_stim_blocks; % 25
    % null blocks are kept short (just long enough to preload the next
    % segment's movies during their idle time -- see "movie loading
    % strategy" note above), NOT the original 18s, since this training
    % variant wants video playing almost the entire run.
    p.null_block_dur_sec = 1;
    p.clip_dur_sec = 3;          % nominal; actual duration governed by the movie itself
    p.n_clips_per_block = 6;
%     p.end_gray_sec = 19;         % untracked gray screen at very end of run (not modeled in GLM)
    p.end_gray_sec = 0.5;         % untracked gray screen at very end of run (not modeled in GLM)

    % nominal total run length -- used only as a reference target for the
    % printed sanity check at the end of the run. Actual run length will
    % typically run longer than this by however much total time was spent
    % paused for broken fixation (see p.total_fixbreak_dur_sec).
    p.total_target_sec = p.n_null_blocks*p.null_block_dur_sec + ...
        p.n_stim_blocks*p.n_clips_per_block*p.clip_dur_sec + p.end_gray_sec;

    null_block_positions = 1:6:p.n_blocks; % 1,7,13,19,25
    is_null_block = false(p.n_blocks,1);
    is_null_block(null_block_positions) = true;

    % for each category, build 4 blocks' worth of stimuli: shuffle the
    % category's full pool, take the first 20, split sequentially into 4
    % chunks of 5. chosen is already in random order (from randperm), so
    % each chunk is presented in random order too -- NOT alphabetically
    % sorted (this deviates from the pattern verified against real
    % events.tsv files, which used ascending lexicographic order within a
    % block; changed on request to randomize presentation order instead).
    cat_chunks = cell(p.n_categories, p.n_blocks_per_cat_per_run);
    for cc = 1:p.n_categories
        fns = cat_files{cc};
        shuffle_idx = randperm(numel(fns), p.n_needed_per_cat);
        chosen = fns(shuffle_idx);
        for bb = 1:p.n_blocks_per_cat_per_run
            chunk = chosen((bb-1)*p.n_unique_per_block+1 : bb*p.n_unique_per_block);
            cat_chunks{cc,bb} = chunk;
        end
    end

    p.block_type = cell(p.n_blocks,1);             % 'fix' or a category label
    p.block_category_folder = cell(p.n_blocks,1);  % category folder name (stim blocks only)
    p.block_video_files = cell(p.n_blocks,1);       % 6x1 cellstr of filenames (stim blocks only)
    p.block_is_repeat = cell(p.n_blocks,1);         % 6x1 logical (stim blocks only)

    for bb = 1:p.n_blocks
        if is_null_block(bb)
            p.block_type{bb} = 'fix';
        end
    end

    seg_starts = [2,8,14,20]; % first block index of each 5-block segment
    next_chunk_idx = ones(p.n_categories,1);

    for seg = 1:4
        cat_order = randperm(p.n_categories);
        for kk = 1:p.n_categories
            bb = seg_starts(seg) + kk - 1;
            cc = cat_order(kk);

            p.block_type{bb} = p.category_labels{cc};
            p.block_category_folder{bb} = p.category_folders{cc};

            chunk = cat_chunks{cc, next_chunk_idx(cc)};
            next_chunk_idx(cc) = next_chunk_idx(cc) + 1;

            % insert the one-back repeat immediately after a randomly
            % chosen one of the 5 unique clips
            repeat_after = randi(p.n_unique_per_block);
            seq = cell(p.n_clips_per_block,1);
            is_rep = false(p.n_clips_per_block,1);
            out_idx = 1;
            for uu = 1:p.n_unique_per_block
                seq{out_idx} = chunk{uu};
                out_idx = out_idx + 1;
                if uu == repeat_after
                    seq{out_idx} = chunk{uu};
                    is_rep(out_idx) = true;
                    out_idx = out_idx + 1;
                end
            end
            p.block_video_files{bb} = seq;
            p.block_is_repeat{bb} = is_rep;
        end
    end

    if p.debug
        % debug mode: truncate to a short 4-block test run (null, first 2
        % stimulus blocks, null) instead of the full 25-block run, so the
        % whole script runs end-to-end in under a minute. Reuses the real
        % design already built above -- blocks 1-3 are literally this
        % run's actual first null block and first 2 stimulus blocks; block
        % 7 (also a real null block) is reused as the trailing null block,
        % since null blocks carry no block-specific content.
        debug_block_idx = [1, 2, 3, 7];
        p.block_type = p.block_type(debug_block_idx);
        p.block_category_folder = p.block_category_folder(debug_block_idx);
        p.block_video_files = p.block_video_files(debug_block_idx);
        p.block_is_repeat = p.block_is_repeat(debug_block_idx);
        is_null_block = is_null_block(debug_block_idx);

        p.n_blocks = numel(debug_block_idx);
        p.n_null_blocks = sum(is_null_block);
        p.n_stim_blocks = p.n_blocks - p.n_null_blocks;
        % p.null_block_dur_sec is already short (set above) -- no debug
        % override needed here, unlike the original script's 18s->2s one.

        p.total_target_sec = p.n_null_blocks*p.null_block_dur_sec + ...
            p.n_stim_blocks*p.n_clips_per_block*p.clip_dur_sec + p.end_gray_sec;
    end

    %% set up my screen

    InitializeMatlabOpenGL;
    PsychImaging('PrepareConfiguration');
    if p.scanner_computer
        Screen('Preference', 'SkipSyncTests', 0);
    else
        % this is just for testing, when we skip the sync tests this can
        % mess up the timing. for real expt this should always be 0
        Screen('Preference', 'SkipSyncTests', 1);
    end
    AssertOpenGL;
    PsychJavaTrouble;

    available_screens = Screen('Screens');

    if p.mac_use_external_display
        if numel(available_screens) > 1
            % highest-numbered screen is assumed to be the external monitor
            % (screen 0 is always the primary/built-in display in PTB)
            s = max(available_screens);
        else
            % requested external display but only one screen is currently
            % detected (e.g. external monitor not plugged in / not
            % detected) -- fall back to whatever IS available rather than
            % erroring out, so the same p.mac_use_external_display=1
            % setting works whether or not a second display is connected
            disp('NOTE: p.mac_use_external_display=1 but only one display was detected; using screen 0.')
            s = 0;
        end
        % [] opens a true fullscreen window at the display's native
        % resolution, rather than a fixed size that may not match it
        openwindow_rect = [];
    else
        s = 0;
        screenRect = [0 0 1920 1080];
        openwindow_rect = screenRect;
    end

    p.black = BlackIndex(s);
    p.white = WhiteIndex(s);
    Screen('Preference','VBLTimestampingMode',-1);
    multiSample=0;

    p.back_color = 77;   % round(0.3*255)

    [w, p.srect] = Screen('OpenWindow', s, p.back_color, openwindow_rect, [],[],[],multiSample);
    % cursor stays visible when p.do_eyetracking=0, since that's when the
    % mouse-simulated gaze fallback in update_fixation_monitor() is
    % active -- with the OS cursor hidden there's no way to see where the
    % simulated "gaze" point actually is relative to fixation, which
    % makes it effectively impossible to aim precisely (looks "jerky" and
    % never resumes, even when you think you've moved back to center).
    if p.do_eyetracking
        HideCursor;
    end

    Screen('BlendFunction', w, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);

    p.fps=Screen('FrameRate',w);
    p.ifi=Screen('GetFlipInterval', w);
    if p.fps==0
        p.fps=1/p.ifi;
    end

    if p.scanner_computer
        p.refresh_rate=60;
        p.vdist_cm = 139; % nearer distance measure, from Eduardo (copied from featsynth template)
        p.screen_height_cm = 39.29;
    else
        % macbook for testing
        p.refresh_rate = 60;
%         p.vdist_cm = 40;
        p.vdist_cm = 80;
%         p.screen_height_cm = 29;
        p.screen_height_cm = 40;
    end
    p.vis_angle = (2*atan2(p.screen_height_cm/2, p.vdist_cm))*(180/pi);

    if abs(p.fps-p.refresh_rate)>5
        Screen('CloseAll');
        disp('CHANGE YOUR REFRESH RATE')
        ListenChar(1);
        error('CHANGE YOUR REFRESH RATE')
    end

    if p.do_eyetracking
        HideCursor;
    end
    Priority(MaxPriority(w));

    p.center_pix = [(p.srect(3) - p.srect(1))/2, (p.srect(4) - p.srect(2))/2];

    %% set some general stim params (visual angle units, converted to pixels below)

    p.fix_size_outer_deg = 0.25; % total radius
    p.fix_size_inner_deg = 0.20;
    p.fix_color_outer = [0.2,0.2,0.2]*255;
    p.fix_color_inner = [0.8,0.8,0.8]*255;

    p.stim_height_deg = 10; % video display height

    % fixed display aspect ratio applied to every clip (width/height),
    % rather than deriving it per-clip from Screen('OpenMovie')'s
    % vid_w/vid_h. The stimulus set mixes two source formats: most clips
    % are DV-NTSC (720x480 raw pixels, but non-square: sample aspect
    % ratio 10:11, true display ratio 15:11 ~= 1.364), and a minority (10
    % of 48 Scenes clips) are H.264 (640x480, square pixels, true ratio
    % exactly 4:3 = 1.333). PTB reports raw pixel dimensions uncorrected
    % for pixel aspect ratio, so using vid_w/vid_h directly both (a)
    % stretched the DV majority ~10% too wide (720/480=1.5 vs their true
    % 1.364) and (b) showed two different shapes on screen depending on
    % which source format a given clip happened to be. Fixing this ratio
    % to the DV clips' true 15:11 shows that majority (94% of clips)
    % perfectly undistorted, and the H.264 minority with a small (~2.3%)
    % stretch -- see categoryLocalizer_fMRI_design.md for the full
    % writeup of this tradeoff.
    p.stim_aspect_ratio = 15/11;

    %% online fixation-monitoring / video-pause parameters (all tunable)
    %
    % see update_fixation_monitor() at the end of this file for how these
    % combine into the pause/resume state machine.

    % distance from the fixation dot (deg) that counts as "broken"
    p.fix_break_deg = 2.0;
    % a slow drift must exceed p.fix_break_deg continuously for at least
    % this long (sec) to trigger a pause (catches drift even with no
    % EyeLink-parsed saccade)
    p.fix_break_min_dur_sec = 0.100;
    % once paused, gaze must be back within p.fix_break_deg continuously
    % for at least this long (sec) before playback resumes
    p.fix_regain_min_dur_sec = 0.500;
    % an EyeLink-parsed saccade (ENDSACC) with amplitude >= this many
    % degrees triggers a pause immediately, independent of the sustained-
    % drift check above (catches fast flicks even if brief). Also used as
    % the deflection-magnitude threshold for the windowed "step" detector
    % below, so both mechanisms agree on what counts as a real saccade-
    % sized movement rather than noise.
    p.saccade_amp_thresh_deg = 0.50;
    % gaze samples/saccades within this many seconds after an EyeLink-
    % parsed blink (ENDBLINK) are ignored entirely, so blinking and the
    % brief post-blink reacquisition artifact never trigger a pause
    p.blink_guard_sec = 0.150;
    % width (ms) of the causal sliding window used to independently flag
    % rapid deflections (comparing mean position in the older vs newer
    % half of the window) -- catches fast movements that are too brief to
    % trip the sustained-drift check above, and (for real EyeLink data)
    % that its own velocity/acceleration-based saccade parser might miss.
    % This is the ONLY rapid-movement detector available in the mouse-sim
    % fallback (p.do_eyetracking=0), since there's no EyeLink parser to
    % generate saccade events there. Modeled on detect_step_artifacts() in
    % analyze_behavior/eyetrack_preproc_code/artifacts.py, done causally/
    % online here instead of over a pre-recorded trace.
    p.step_win_ms = 80;

    p.text_color = p.white;
    p.instr_text_height_deg = 1.0;
    p.text_height_deg = 0.50;

    % convert from degrees to pixel units (adds "_pix" fields to p)
    p = deg2pix(p);
    p.fix_size_inner_pix = ceil(p.fix_size_inner_pix);
    p.fix_size_outer_pix = ceil(p.fix_size_outer_pix);
    p.text_height_pix = round(p.text_height_pix);

    % fixed on-screen rect for every clip (same size/shape for all of
    % them, per p.stim_aspect_ratio above -- computed once here since it
    % no longer depends on any individual clip's own dimensions)
    stim_width_pix = p.stim_height_pix * p.stim_aspect_ratio;
    frame_pos = [p.center_pix(1)-stim_width_pix/2, ...
        p.center_pix(2)-p.stim_height_pix/2, ...
        p.center_pix(1)+stim_width_pix/2, ...
        p.center_pix(2)+p.stim_height_pix/2];

    %% keys
    KbName('UnifyKeyNames')

    % single detect-button one-back vigilance task (not 2AFC): any press
    % of this key means "I saw a repeated clip"
    if p.scanner_computer
        % TODO: confirm response box key mapping at the scanner
        p.keys = KbName('b'); % blue button
    else
        p.keys = KbName('b');
    end

    p.escape = KbName('escape');
    p.space = KbName('space');
    p.start = KbName('t'); % TODO: check about triggers at bridge center

    %% gamma correction
    % skipping for this experiment

    OriginalCLUT = [];

    %% Allocate arrays to store block/clip/response info

    p.block_flips = nan(p.n_blocks, 2); % [block_onset, block_offset]

    n_clip_rows = p.n_stim_blocks * p.n_clips_per_block;
    p.clip_block_num = nan(n_clip_rows,1);
    p.clip_category = cell(n_clip_rows,1);
    p.clip_video_file = cell(n_clip_rows,1);
    p.clip_is_repeat = false(n_clip_rows,1);
    p.clip_onset = nan(n_clip_rows,1);
    p.clip_offset = nan(n_clip_rows,1);
    p.dropped_frames = nan(n_clip_rows,1);

    % movie handles/dims, filled in by preload_stim_blocks() one segment
    % (5 blocks = 30 clips) ahead of when each segment is actually played
    % -- see "movie loading strategy" note below.
    p.movie_handles = nan(p.n_blocks, p.n_clips_per_block);
    p.movie_vid_w = nan(p.n_blocks, p.n_clips_per_block);
    p.movie_vid_h = nan(p.n_blocks, p.n_clips_per_block);
    p.movie_preload_time_sec = nan(p.n_blocks, p.n_clips_per_block);

    % one row per one-back repeat event (one per stimulus block, 20/run)
    p.oneback_block_num = nan(p.n_stim_blocks,1);
    p.oneback_hit = nan(p.n_stim_blocks,1);      % 1 = detected, 0 = missed
    p.oneback_rt_sec = nan(p.n_stim_blocks,1);   % time from repeat clip onset to response

    % all raw keypresses, regardless of trial/scoring: [key_code, block_num, t_from_start, t_raw]
    p.resp_raw_all = [];

    % false alarms: presses of the response key (p.keys) that fall
    % outside any open one-back response window -- during a null block,
    % during a stimulus block before that block's repeat has occurred (or
    % after its window already closed via a hit), or during the end gray
    % screen. Same columns as p.resp_raw_all: [key_code, block_num, t_from_start, t_raw]
    % (block_num 0 = end gray screen, matching p.resp_raw_all's convention)
    p.false_alarm_all = [];

    %% eyetracking setup (optional -- controlled by p.do_eyetracking, off by
    %  default so this can be tested without access to an actual EyeLink)
    %
    % Adapted from the calibration/recording pattern in
    % maintask_fMRI_videoTask.m (read-only reference, not modified).

    % el stays [] when do_eyetracking=0 -- update_fixation_monitor() only
    % dereferences el.* inside its own p.do_eyetracking branch, but it
    % always takes el as an argument, so this needs to exist either way.
    el = [];

    if p.do_eyetracking

        el = EyelinkInitDefaults(w);

        el.backgroundcolour = p.back_color;
        el.calibrationtargetcolour = p.fix_color_inner(1);
        el.msgfontcolour = p.fix_color_inner(1);
        el.targetbeep = 0;
        el.feedbackbeep = 0;

        EyelinkUpdateDefaults(el);

        if ~EyelinkInit(0)
            fprintf('Eyelink Init aborted.\n');
            Eyelink('Shutdown');
            error('EyeLink initialization failed.')
        end

        connected = Eyelink('IsConnected');
        disp(connected)

        [~, et_version_str] = Eyelink('GetTrackerVersion');
        fprintf('Running experiment on a ''%s'' tracker.\n', et_version_str);

        et_width = p.srect(3);
        et_height = p.srect(4);

        Eyelink('Command', 'screen_pixel_coords = %ld %ld %ld %ld', 0, 0, et_width-1, et_height-1);
        Eyelink('Message', 'DISPLAY_COORDS %ld %ld %ld %ld', 0, 0, et_width-1, et_height-1);

        % 9-point calibration/validation with custom target locations
        % (same scheme as the vRF localizer template)
        Eyelink('command', 'calibration_type = HV9');
        Eyelink('command', 'generate_default_targets = NO');

        et_caloffset = round(4.5*p.ppd);
        Eyelink('command', 'calibration_samples = 10');
        Eyelink('command', 'calibration_sequence = 0,1,2,3,4,5,6,7,8,9');
        Eyelink('command', 'calibration_targets = %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d', ...
            round(et_width/2), round(et_height/2), ...
            round(et_width/2), round(et_height/2)-et_caloffset, ...
            round(et_width/2), round(et_height/2)+et_caloffset, ...
            round(et_width/2)-et_caloffset, round(et_height/2), ...
            round(et_width/2)+et_caloffset, round(et_height/2), ...
            round(et_width/2)-et_caloffset, round(et_height/2)-et_caloffset, ...
            round(et_width/2)-et_caloffset, round(et_height/2)+et_caloffset, ...
            round(et_width/2)+et_caloffset, round(et_height/2)-et_caloffset, ...
            round(et_width/2)+et_caloffset, round(et_height/2)+et_caloffset);
        Eyelink('command', 'validation_samples = 9');
        Eyelink('command', 'validation_sequence = 0,1,2,3,4,5,6,7,8,9');
        Eyelink('command', 'validation_targets = %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d %d,%d', ...
            round(et_width/2), round(et_height/2), ...
            round(et_width/2), round(et_height/2)-et_caloffset, ...
            round(et_width/2), round(et_height/2)+et_caloffset, ...
            round(et_width/2)-et_caloffset, round(et_height/2), ...
            round(et_width/2)+et_caloffset, round(et_height/2), ...
            round(et_width/2)-et_caloffset, round(et_height/2)-et_caloffset, ...
            round(et_width/2)-et_caloffset, round(et_height/2)+et_caloffset, ...
            round(et_width/2)+et_caloffset, round(et_height/2)-et_caloffset, ...
            round(et_width/2)+et_caloffset, round(et_height/2)+et_caloffset);

        et_status = Eyelink('command', 'link_sample_data = LEFT,RIGHT,GAZE,AREA');
        if et_status ~= 0
            error('link_sample_data error, status: %d', et_status);
        end
        Eyelink('command', 'sample_rate = 500');
        Eyelink('command', 'file_event_filter = LEFT,RIGHT,FIXATION,SACCADE,BLINK,MESSAGE,BUTTON');
        Eyelink('command', 'file_sample_data = LEFT,RIGHT,GAZE,AREA,GAZERES,STATUS');
        % link_event_filter (as opposed to file_event_filter above) is
        % what streams parsed SACCADE/BLINK events over the live link in
        % real time, rather than only writing them to the EDF for offline
        % analysis -- required for update_fixation_monitor()'s online
        % saccade-amplitude and blink-guard checks.
        Eyelink('command', 'link_event_filter = LEFT,RIGHT,FIXATION,SACCADE,BLINK,BUTTON');

        if Eyelink('IsConnected') ~= 1
            fprintf('Eyelink connection lost after setup.');
            Eyelink('Shutdown');
            error('EyeLink initialization failed.')
        end

        % run calibration/validation now (interactive; experimenter
        % accepts/redoes via the EyeLink Host PC)
        EyelinkDoTrackerSetup(el);

        p.eye_used = Eyelink('EyeAvailable');

        fprintf('Writing eyetracking data to: %s\n', p.eyedatafile);

        Eyelink('openfile', p.eyedatafile);

    end

    %% movie loading strategy
    %
    % maintask_fMRI_videoTask.m preloads ALL of a run's movies (44) before
    % p.start_exp_time, to keep OpenMovie's file-load/codec-startup lag out
    % of the timed run entirely. That doesn't work here as a single
    % up-front pass: this localizer needs 120 clip-slots per run (20
    % stimulus blocks x 6 clips), and PTB enforces a hard cap on
    % simultaneously-open movies (~100 on this system) -- attempting to
    % preload all 120 at once hits "Allowed maximum number of
    % simultaneously open movies exceeded!".
    %
    % Instead, movies are preloaded one SEGMENT at a time (5 blocks = 30
    % clips, well under the cap): the upcoming segment is opened during the
    % null (fixation) block that precedes it (plenty of 18s idle time to
    % work with), so every clip is already open and ready the instant its
    % block starts playing -- avoiding both the movie-count cap AND any
    % visible gap/blank flash between clips that true just-in-time loading
    % would cause. The very first segment has no preceding null block
    % inside the timed run, so it's preloaded here, before the trigger-wait
    % (mirroring the template's before-start_exp_time approach for that
    % one case). Segments 2-4 are preloaded inside the null-block branch of
    % the block loop below (see "bb==7/13/19" check). Each clip's handle is
    % closed right after it plays (in the stimulus-block branch below), so
    % at most ~30 handles are ever open concurrently.

    Screen(w,'TextFont','Arial');
    Screen(w,'TextSize', p.text_height_pix);
    DrawFormattedText(w, 'Loading...', 'center', 'center', p.text_color);
    Screen('Flip', w);

    if p.debug
        % debug mode's whole truncated design is only 2 stimulus blocks
        % (12 clips) -- small enough to preload all at once, unlike the
        % real run's segment-ahead strategy below
        p = preload_stim_blocks(w, p, find(~is_null_block)');
    else
        p = preload_stim_blocks(w, p, seg_starts(1):(seg_starts(1)+p.n_categories-1));
    end

    %% START EXPERIMENT

    FlushEvents('keyDown');

    instr_text = sprintf(['\nPress the button whenever a clip repeats.\n\n' ...
        'Maintain fixation on white dot.']);
    DrawFormattedText(w, instr_text, 'center', ...
        p.center_pix(2)-p.instr_text_height_pix, p.text_color, 60);

    draw_fixation(w, p);
    Screen('Flip', w);

    resp_in_set=0;
    while resp_in_set==0
        [resp_raw, resp_in_set, ts] = check_for_resp([p.start,p.space],p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
    end

    p.start_exp_time = GetSecs;

    % this timer marks whenever the most recent scheduled event ended --
    % used to hold each block/phase to its nominal duration regardless of
    % small per-flip timing overhead, so drift doesn't accumulate over the
    % run (same drift-correction approach as maintask_fMRI_videoTask.m).
    time_last_evt = p.start_exp_time;

    % tracking nominal elapsed time since the start of the experiment, for
    % the end-of-run sanity check against p.total_target_sec.
    time_from_start = 0;

    KbReleaseWait();

    if p.do_eyetracking
        Eyelink('Message', 'RUN_START %d', p.run_num);
        Eyelink('StartRecording');
    end

    %% block loop
    % block 1 is a null (fixation) block, so this loop itself provides the
    % run's lead-in fixation period -- no separate pre-loop fixation phase
    % is needed (unlike the trial-wise video task template).

    clip_row = 0;
    oneback_row = 0;

    % texture handle carried over between clips (and across block
    % boundaries, within a segment) so the previous clip's last frame
    % stays on screen during the next clip's brief decode-startup lag,
    % instead of a blank/fixation-only flash -- see "movie loading
    % strategy" note above. Closed out at the start of each null block,
    % since nothing carries a video frame across a fixation block.
    held_tex = 0;

    % tracks whether the response key was already down on the last poll,
    % across the whole run (null blocks, stimulus blocks, end gray screen
    % alike) -- KbCheck (via check_for_resp) reports a key as "pressed" on
    % every single poll while physically held down, with no debounce, so
    % without this a single held press would register as dozens of
    % separate events. Used to gate hit/false-alarm SCORING to the rising
    % edge only (press onset); p.resp_raw_all intentionally still logs
    % every raw poll, unfiltered.
    resp_key_down = false;

    % online fixation-break log: one row per resolved break episode
    % [block_num, clip_in_block (0 for null blocks), trigger_code,
    %  onset_rel_start_sec, offset_rel_start_sec, dur_sec, was_video_paused]
    p.fixbreak_all = [];
    p.fixbreak_trigger_labels = {'drift','saccade','step','lost'}; % trigger_code 1/2/3/4

    % persistent state for update_fixation_monitor(), carried across the
    % whole run (null blocks and stimulus blocks alike) -- see that
    % function (end of file) for what each field means.
    fix_state = struct( ...
        'is_broken', false, ...
        'break_start_time', NaN, ...
        'break_trigger', 0, ...
        'break_since', NaN, ...
        'regain_since', NaN, ...
        'in_blink', false, ...
        'blink_guard_until', -Inf, ...
        'lost_since', NaN, ... % when the tracker first reported no valid gaze outside of a blink (real EyeLink only)
        'last_dist_deg', NaN, ... % most recent computed gaze/mouse distance, deg -- for the debug overlay below only
        'step_hist_t', [], ...   % rolling buffer of recent (t, x, y) samples for the windowed step detector
        'step_hist_x', [], ...
        'step_hist_y', []);

    for bb = 1:p.n_blocks

        if p.do_eyetracking
            Eyelink('Message', 'BLOCK %d %s', bb, p.block_type{bb});
        end

        if is_null_block(bb)

            %% fixation / null block (18s)

            % release any held-over video frame from the previous segment
            % (nothing carries a video texture across a fixation block)
            if held_tex > 0
                Screen('Close', held_tex);
                held_tex = 0;
            end

            draw_fixation(w, p);
            block_onset = Screen('Flip', w);
            p.block_flips(bb,1) = block_onset;

            % preload the upcoming segment's movies during this null
            % block's idle time (segment 1 was already preloaded before
            % the trigger-wait, above, so only segments 2-4 are handled
            % here -- see "movie loading strategy" note)
            if ismember(bb, [7,13,19])
                p = preload_stim_blocks(w, p, (bb+1):(bb+p.n_categories));
            end

            time_in_this_evt = GetSecs - time_last_evt;
            while (time_in_this_evt < p.null_block_dur_sec) || fix_state.is_broken
                % the fix_state.is_broken clause keeps this null block
                % (and the run) from advancing to the next block while a
                % fixation break is still unresolved -- otherwise, since
                % null blocks are short (p.null_block_dur_sec), a break
                % that outlasts the block's nominal duration would carry
                % over into the next block's monitor calls already
                % "broken", without ever having paused anything.
                time_in_this_evt = GetSecs - time_last_evt;
                [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
                if resp_in_set==-1; escape_response(OriginalCLUT); end
                if resp_raw~=0
                    p.resp_raw_all = [p.resp_raw_all; [resp_raw, bb, ts-p.start_exp_time, ts]];
                end
                is_new_press = (resp_in_set==1) && ~resp_key_down;
                resp_key_down = (resp_in_set==1);
                if is_new_press
                    % no one-back window is ever open during a null block
                    p.false_alarm_all = [p.false_alarm_all; [resp_raw, bb, ts-p.start_exp_time, ts]];
                end

                % monitor gaze during null blocks too (logged into
                % p.fixbreak_all), but there's no video here to pause --
                % can_pause_video=false, movie_handle=[]. A resolved break
                % extends this wait loop by however long it lasted (same
                % nominal-clock-pausing mechanism as stimulus blocks).
                [p, fix_state, resolved_break_dur] = update_fixation_monitor( ...
                    w, p, el, fix_state, bb, 0, [], false);
                time_last_evt = time_last_evt + resolved_break_dur;
            end

            time_last_evt = time_last_evt + p.null_block_dur_sec;
            time_from_start = time_from_start + p.null_block_dur_sec;

            p.block_flips(bb,2) = GetSecs;

        else

            %% stimulus block: 6 clips back-to-back, no gap between them

            cat_label = p.block_type{bb};
            cat_folder = p.block_category_folder{bb};
            seq = p.block_video_files{bb};
            is_rep = p.block_is_repeat{bb};

            block_onset_logged = false;
            awaiting_response = false;
            repeat_onset_time = NaN;

            for cl = 1:p.n_clips_per_block

                % already opened by preload_stim_blocks() during the
                % preceding null block (see "movie loading strategy" note
                % above) -- closed right after playback ends, below
                movie = p.movie_handles(bb,cl);

                % nominal (schedule-based) stop time for this clip -- caps
                % playback below regardless of the movie's own content
                % length, anchored to the FIXED nominal schedule
                % (time_last_evt) rather than to this clip's actual onset,
                % so any small per-clip timing variance is absorbed within
                % that same clip and can't compound into segment-level
                % drift (same self-correcting principle as the null-block
                % wait loop, applied per-clip instead of per-block)
                clip_nominal_stop = time_last_evt + p.clip_dur_sec;

                Screen('PlayMovie', movie, 1, 0, 0); % rate=1, no loop, no sound

                % frame_pos is fixed (same size/shape for every clip --
                % see p.stim_aspect_ratio above), computed once before the
                % block loop starts

                clip_onset = NaN;
                first_frame = true;

                while true
                    % while a fixation break is in progress, don't pull
                    % any further frames at all -- Screen('PlayMovie', ...,
                    % 0, ...) (called from update_fixation_monitor below)
                    % stops the movie's own clock, but GetMovieImage can
                    % still hand back already-decoded/buffered frames for
                    % a bit afterward depending on codec/OS, which would
                    % make the display keep advancing even though we
                    % "paused" it. Skipping the call entirely while
                    % fix_state.is_broken makes the freeze immediate and
                    % doesn't depend on that buffering behavior.
                    if ~fix_state.is_broken
                        [new_tex, ~] = Screen('GetMovieImage', w, movie, 0);
                    else
                        new_tex = 0;
                    end
                    if new_tex == -1
                        break; % movie has ended
                    elseif new_tex > 0
                        % new frame ready for THIS clip -- swap it in,
                        % releasing whatever was held over (the previous
                        % clip's last frame, or an earlier frame of this
                        % same clip)
                        if held_tex > 0
                            Screen('Close', held_tex);
                        end
                        held_tex = new_tex;
                    end

                    % held_tex bridges clip-to-clip (and block-to-block)
                    % transitions: it keeps showing the previous frame
                    % until this clip's own first frame is ready, instead
                    % of a blank/fixation-only flash during decode
                    % startup lag
                    if held_tex > 0
                        Screen('DrawTexture', w, held_tex, [], frame_pos);
                    end
                    draw_fixation(w, p);

                    % fixation-monitor debug overlay -- always drawn
                    % (real EyeLink data or mouse-sim alike), upper right
                    % corner, one frame stale (reflects the previous
                    % update_fixation_monitor() call below), so you can
                    % always see what it's computing instead of guessing
                    % from playback behavior alone.
                    if fix_state.is_broken
                        if isnan(fix_state.regain_since)
                            timer_str = sprintf('regain 0.00/%.2fs', p.fix_regain_min_dur_sec);
                        else
                            timer_str = sprintf('regain %.2f/%.2fs', ...
                                GetSecs-fix_state.regain_since, p.fix_regain_min_dur_sec);
                        end
                        dbg_txt = sprintf('dist=%.2f deg (thr %.1f)   PAUSED (%s)   %s', ...
                            fix_state.last_dist_deg, p.fix_break_deg, ...
                            p.fixbreak_trigger_labels{fix_state.break_trigger}, timer_str);
                    else
                        if isnan(fix_state.break_since)
                            timer_str = '';
                        else
                            timer_str = sprintf('   over thresh %.2f/%.2fs', ...
                                GetSecs-fix_state.break_since, p.fix_break_min_dur_sec);
                        end
                        dbg_txt = sprintf('dist=%.2f deg (thr %.1f)   playing%s', ...
                            fix_state.last_dist_deg, p.fix_break_deg, timer_str);
                    end
                    % right-align: DrawFormattedText has no native 'right'
                    % keyword for sx (only 'center'), so measure the text
                    % and position it against the window's right edge
                    dbg_bounds = Screen('TextBounds', w, dbg_txt);
                    dbg_sx = p.srect(3) - (dbg_bounds(3)-dbg_bounds(1)) - 20;
                    DrawFormattedText(w, dbg_txt, dbg_sx, 20, p.text_color);

                    [~, flip_time] = Screen('Flip', w);

                    % online gaze check: pauses/resumes THIS clip's movie
                    % (can_pause_video=true) as fixation is broken/
                    % regained. A resolved break shifts both the run's
                    % nominal-schedule anchor and this clip's own cutoff
                    % forward by however long the pause lasted, so paused
                    % time doesn't count against the clip's nominal 3s.
                    [p, fix_state, resolved_break_dur] = update_fixation_monitor( ...
                        w, p, el, fix_state, bb, cl, movie, true);
                    time_last_evt = time_last_evt + resolved_break_dur;
                    clip_nominal_stop = clip_nominal_stop + resolved_break_dur;

                    if first_frame && new_tex > 0
                        clip_onset = flip_time;
                        first_frame = false;

                        if ~block_onset_logged
                            p.block_flips(bb,1) = clip_onset;
                            block_onset_logged = true;
                        end

                        if is_rep(cl)
                            awaiting_response = true;
                            repeat_onset_time = clip_onset;
                            oneback_row = oneback_row + 1;
                            p.oneback_block_num(oneback_row) = bb;
                        end

                        if p.do_eyetracking
                            Eyelink('Message', 'CLIP_ONSET %d %d', bb, cl);
                        end
                    end

                    [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
                    if resp_in_set==-1; escape_response(OriginalCLUT); end
                    if resp_raw~=0
                        p.resp_raw_all = [p.resp_raw_all; [resp_raw, bb, ts-p.start_exp_time, ts]];
                    end
                    is_new_press = (resp_in_set==1) && ~resp_key_down;
                    resp_key_down = (resp_in_set==1);

                    % one-back response window: from the repeat clip's
                    % onset through the end of the block. only the first
                    % qualifying press counts.
                    if awaiting_response && is_new_press
                        p.oneback_hit(oneback_row) = 1;
                        p.oneback_rt_sec(oneback_row) = ts - repeat_onset_time;
                        awaiting_response = false;
                    elseif is_new_press
                        % pressed the response key, but no one-back window
                        % is currently open (before this block's repeat
                        % has occurred yet, or after its window already
                        % closed via a hit)
                        p.false_alarm_all = [p.false_alarm_all; [resp_raw, bb, ts-p.start_exp_time, ts]];
                    end

                    % hard cutoff at this clip's nominal stop time (see
                    % clip_nominal_stop comment above) -- breaks even if
                    % the movie has frames left. Gated on ~fix_state.is_broken
                    % so this can't fire mid-pause, before a resolved
                    % break has had a chance to push clip_nominal_stop
                    % forward (above) -- otherwise a long fixation break
                    % would get cut short by this cutoff while still paused.
                    if ~fix_state.is_broken && flip_time >= clip_nominal_stop
                        break;
                    end
                end

                % held_tex (this clip's last frame) is deliberately NOT
                % closed here -- it stays on screen to bridge the next
                % clip's decode-startup gap (closed there instead, or at
                % the start of the following null block if this was the
                % last clip of the segment)

                clip_offset = GetSecs;
                dropped = Screen('PlayMovie', movie, 0, 0, 0);
                Screen('CloseMovie', movie);

                clip_row = clip_row + 1;
                p.clip_block_num(clip_row) = bb;
                p.clip_category{clip_row} = cat_label;
                p.clip_video_file{clip_row} = fullfile(cat_folder, seq{cl});
                p.clip_is_repeat(clip_row) = is_rep(cl);
                p.clip_onset(clip_row) = clip_onset;
                p.clip_offset(clip_row) = clip_offset;
                p.dropped_frames(clip_row) = dropped;

                % schedule advances by the NOMINAL clip duration regardless
                % of the clip's actual playback length, same self-correcting
                % approach as the video task template -- any small
                % difference between nominal and actual gets absorbed by
                % later phases rather than accumulating as drift.
                time_last_evt = time_last_evt + p.clip_dur_sec;
                time_from_start = time_from_start + p.clip_dur_sec;

            end

            p.block_flips(bb,2) = GetSecs;

            % response window closes at the end of the block -- if still
            % open here, this one-back event was missed
            if awaiting_response
                p.oneback_hit(oneback_row) = 0;
            end

        end

    end

    %% end-of-run gray screen (0.5s, untracked / not modeled in the GLM)

    Screen('FillRect', w, p.back_color);
    gray_onset = Screen('Flip', w);
    p.end_gray_onset = gray_onset;

    time_in_this_evt = GetSecs - time_last_evt;
    if time_in_this_evt >= p.end_gray_sec
        fprintf(['WARNING: block loop ran %.3f sec behind schedule -- end gray screen has no ' ...
            'slack left to compensate, run will overrun p.total_target_sec.\n'], ...
            time_in_this_evt - p.end_gray_sec);
    end
    while (time_in_this_evt < p.end_gray_sec)
        time_in_this_evt = GetSecs - time_last_evt;
        [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
        if resp_raw~=0
            p.resp_raw_all = [p.resp_raw_all; [resp_raw, 0, ts-p.start_exp_time, ts]];
        end
        is_new_press = (resp_in_set==1) && ~resp_key_down;
        resp_key_down = (resp_in_set==1);
        if is_new_press
            % no one-back window is ever open during the end gray screen
            p.false_alarm_all = [p.false_alarm_all; [resp_raw, 0, ts-p.start_exp_time, ts]];
        end
    end

    time_last_evt = time_last_evt + p.end_gray_sec;
    time_from_start = time_from_start + p.end_gray_sec;

    % how long did the whole experiment take (nominal schedule) vs actual?
    p.time_from_start = time_from_start;
    p.end_exp_time = GetSecs;
    p.total_exp_time = (p.end_exp_time-p.start_exp_time);
    p.total_exp_time_mins = p.total_exp_time/60;

    %% compute one-back accuracy

    p.oneback_hit_rate = mean(p.oneback_hit);
    p.oneback_n_missed = sum(p.oneback_hit==0);
    p.oneback_n_total = numel(p.oneback_hit);
    p.n_false_alarms = size(p.false_alarm_all,1);

    %% compute fixation-break summary (see p.fixbreak_all columns comment,
    %  set near the top of the block loop, and update_fixation_monitor()
    %  at the end of this file)

    p.n_fixbreaks_total = size(p.fixbreak_all,1);
    if p.n_fixbreaks_total > 0
        p.n_fixbreaks_paused = sum(p.fixbreak_all(:,7)==1);
        p.total_fixbreak_dur_sec = sum(p.fixbreak_all(:,6));
        p.total_video_pause_dur_sec = sum(p.fixbreak_all(p.fixbreak_all(:,7)==1,6));
    else
        p.n_fixbreaks_paused = 0;
        p.total_fixbreak_dur_sec = 0;
        p.total_video_pause_dur_sec = 0;
    end

    %----------------------------------------------------------------------
    %SAVE OUT THE DATA-----------------------------------------------------
    %----------------------------------------------------------------------

    save(p.fnsave_local,'p');

    %% show performance on screen

    fprintf('\nCompleted run %d for subject %d!\n', p.run_num, p.sub_num);
    fprintf('One-back hit rate: %.2f percent (%d/%d missed)\n', ...
        p.oneback_hit_rate*100, p.oneback_n_missed, p.oneback_n_total);
    fprintf('False alarms: %d\n', p.n_false_alarms);
    fprintf('Fixation broken %d times (%d during video), total %.2f sec (%.2f sec paused)\n', ...
        p.n_fixbreaks_total, p.n_fixbreaks_paused, p.total_fixbreak_dur_sec, p.total_video_pause_dur_sec);
    fprintf('Total run time: %.3f sec (nominal schedule: %.3f sec, target: %.3f sec, diff %+.3f sec)\n', ...
        p.total_exp_time, p.time_from_start, p.total_target_sec, p.total_exp_time - p.total_target_sec);
    valid_preload_times = p.movie_preload_time_sec(~isnan(p.movie_preload_time_sec));
    fprintf('Movie preload time: %d clips, total %.2f sec, mean %.3f sec/clip, max %.3f sec\n', ...
        numel(valid_preload_times), sum(valid_preload_times), mean(valid_preload_times), max(valid_preload_times));

    InstrText = ['Run finished!' '\n\n'...
                sprintf('One-back hit rate: %.2f percent\n', p.oneback_hit_rate*100) ...
                sprintf('False alarms: %d\n', p.n_false_alarms) ...
                sprintf('Fixation broken %d times (%.1f sec total)', ...
                    p.n_fixbreaks_total, p.total_fixbreak_dur_sec)];

    DrawFormattedText(w, InstrText, 'center', 'center', p.white);
    Screen('DrawingFinished', w);
    Screen('Flip', w);

    %% stop eyetracking and retrieve the data file
    % this step can be slow, want to do it after the previous flip, so
    % that we don't have a delay in the last screen appearing.

    if p.do_eyetracking
        Eyelink('Message', 'RUN_END');
        Eyelink('StopRecording');

        Eyelink('ReceiveFile', [p.eyedatafile '.edf'], [p.eyedatafile '.edf']);
        fprintf('Eyetracking file received at: %s\n',[p.eyedatafile '.edf']);

        [~, fnsave_noext] = fileparts(p.fnsave_local);
        p.eyedatafile_renamed = fullfile(datadir_local, [fnsave_noext '.edf']);
        movefile([p.eyedatafile '.edf'], p.eyedatafile_renamed);
        fprintf('Eyetracking file saved to: %s\n', p.eyedatafile_renamed);

        Eyelink('ShutDown');
    end

    %% Wait for space bar to exit

    resp_in_set=0;
    while resp_in_set==0
        [resp_raw, resp_in_set, ts] = check_for_resp(p.space, p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
    end

    KbReleaseWait();

    %----------------------------------------------------------------------
    %WINDOW CLEANUP--------------------------------------------------------
    %----------------------------------------------------------------------
    Screen('CloseAll');
    if exist('OriginalCLUT','var') && ~isempty(OriginalCLUT)
        Screen('LoadCLUT', 0, OriginalCLUT);
    end
    clear screen
    ListenChar(1);
    ShowCursor;

catch err

    % best-effort eyetracker cleanup so an escape/error never leaves it
    % connected/recording -- wrapped in its own try/catch so a problem
    % here can't mask the original error being handled
    if exist('p','var') && isfield(p,'do_eyetracking') && p.do_eyetracking
        try
            if Eyelink('IsConnected')
                Eyelink('StopRecording');
                Eyelink('ShutDown');
            end
        catch
        end
    end

    if exist('OriginalCLUT','var') && ~isempty(OriginalCLUT)
        Screen('LoadCLUT', 0, OriginalCLUT);
    end
    Screen('CloseAll');
    ShowCursor;
    if IsWin
        ShowHideWinTaskbarMex;
    end
    ListenChar(1)
    rethrow(err)

end

%% local function: preload one segment's worth of movies (see "movie
%  loading strategy" note above, in the main script body)
function p = preload_stim_blocks(w, p, block_indices)
% opens all 6 clips for each block index in block_indices (must be
% stimulus blocks, not null), storing handles/dims/load-times into
% p.movie_handles / p.movie_vid_w / p.movie_vid_h / p.movie_preload_time_sec
% (all sized p.n_blocks x p.n_clips_per_block). Intended to be called with
% one upcoming segment's 5 block indices at a time (30 clips), timed to
% run during the preceding null block's idle time (or before the run
% starts, for the first segment) -- see the call sites in the main script
% body for why this is batched by segment rather than done for the whole
% run at once, or done just-in-time per clip.
for bb = block_indices
    cat_folder = p.block_category_folder{bb};
    seq = p.block_video_files{bb};
    for cl = 1:p.n_clips_per_block
        moviename = fullfile(p.stim_dir, cat_folder, seq{cl});
        load_start = GetSecs;
        [movie, ~, ~, vid_w, vid_h] = Screen('OpenMovie', w, moviename);
        p.movie_preload_time_sec(bb,cl) = GetSecs - load_start;
        p.movie_handles(bb,cl) = movie;
        p.movie_vid_w(bb,cl) = vid_w;
        p.movie_vid_h(bb,cl) = vid_h;
    end
end
end

%% local function: online fixation-break detector + video pause/resume
%  state machine (see header comment at the top of this file, and the
%  call sites in the null-block/stimulus-block branches of the main
%  script body). Four independent triggers combine (OR'd) to start a
%  break: (1) sustained drift beyond p.fix_break_deg for
%  p.fix_break_min_dur_sec, (2) an EyeLink-parsed saccade (ENDSACC) of
%  amplitude >= p.saccade_amp_thresh_deg, (3) a windowed "step" detector
%  (see below) that independently flags rapid deflections over a short
%  sliding window -- this is what actually catches fast mouse flicks in
%  the mouse-sim fallback (which has no saccade events at all), and
%  doubles as a real-time cross-check on EyeLink's own parser for real
%  gaze data, and (4) "lost track" -- the tracker reporting no valid
%  gaze sample (MISSING_DATA) for p.fix_break_min_dur_sec while NOT
%  blinking (real EyeLink data only). Unlike a blink, a lost track is
%  not excused: it usually means the eye moved off-screen/off-camera or
%  the track otherwise failed, so playback pauses until a valid,
%  on-target sample returns, same as any other break.
%
%  *** NOT YET VERIFIED AGAINST REAL EYELINK HARDWARE *** -- the
%  real-time link calls used here (GetNextDataType/GetFloatData for
%  parsed STARTBLINK/ENDBLINK/ENDSACC events, NewestFloatSample for
%  continuous gaze position) have no precedent elsewhere in this repo
%  (every other script here only records to the EDF for offline
%  analysis). In particular, the exact shape/fields of the ENDSACC event
%  struct returned by Eyelink('GetFloatData',...) (here read as
%  evt.ampl, handled as either a scalar or an [x,y] pair via the
%  sqrt(sum(.^2)) below) should be double-checked against a real
%  tracker's output before relying on the saccade-amplitude trigger.
function [p, fix_state, resolved_break_dur] = update_fixation_monitor( ...
    w, p, el, fix_state, bb, cl, movie_handle, can_pause_video)

now = GetSecs;
resolved_break_dur = 0;
saccade_break_now = false;
gaze_lost_now = false; % real EyeLink data only -- see below; never true in mouse-sim mode
cur_x = NaN;
cur_y = NaN;

if p.do_eyetracking

    % drain every queued real-time event this frame (STARTBLINK/ENDBLINK/
    % ENDSACC -- requires 'link_event_filter' set during eyetracking
    % setup above, in addition to the file-only 'file_event_filter')
    evtype = Eyelink('GetNextDataType');
    while evtype ~= 0
        if evtype == el.STARTBLINK
            fix_state.in_blink = true;
            % drop the step-detector's history so a blink's occlusion
            % (gap in valid samples) can never be compared, post-blink,
            % against stale pre-blink position as a spurious "step" --
            % same blink-adjacency concern as flag_blink_adjacent_saccades()
            % in the offline analysis code.
            fix_state.step_hist_t = [];
            fix_state.step_hist_x = [];
            fix_state.step_hist_y = [];
        elseif evtype == el.ENDBLINK
            fix_state.in_blink = false;
            % swallow the eyelid-reopening reacquisition artifact -- see
            % p.blink_guard_sec
            fix_state.blink_guard_until = now + p.blink_guard_sec;
        elseif evtype == el.ENDSACC
            evt = Eyelink('GetFloatData', evtype);
            if ~fix_state.in_blink && now >= fix_state.blink_guard_until && isfield(evt,'ampl')
                ampl_deg = sqrt(sum(double(evt.ampl(:)).^2));
                if ampl_deg >= p.saccade_amp_thresh_deg
                    saccade_break_now = true;
                end
            end
        end
        evtype = Eyelink('GetNextDataType');
    end

    % continuous raw gaze position, skipped (left NaN) during a blink +
    % its guard window, or if this sample is otherwise missing
    if ~fix_state.in_blink && now >= fix_state.blink_guard_until
        sample = Eyelink('NewestFloatSample');
        eye_idx = p.eye_used + 1;
        if eye_idx > numel(sample.gx)
            eye_idx = 1; % binocular (p.eye_used==2): default to the left eye
        end
        gx = sample.gx(eye_idx);
        gy = sample.gy(eye_idx);
        if gx ~= el.MISSING_DATA && gy ~= el.MISSING_DATA
            cur_x = gx;
            cur_y = gy;
        else
            % NOT a blink (already excluded above) -- the tracker simply
            % has no valid gaze position this sample (pupil not found,
            % eye off-screen, track lost, etc.). Unlike a blink this is
            % NOT benign, so it should still be able to trigger a pause
            % -- see the sustained "lost track" check below.
            gaze_lost_now = true;
        end
    end

else
    % mouse-simulated gaze fallback for testing without a connected
    % EyeLink (p.do_eyetracking=0) -- exercises the sustained-drift and
    % windowed-step logic below (the step detector is the only rapid-
    % movement trigger available here), but not the EyeLink-parsed
    % saccade-amplitude or blink-guard branches above.
    [cur_x, cur_y] = GetMouse(w);
end

dist_deg = NaN;
if ~isnan(cur_x)
    dist_deg = hypot(cur_x - p.center_pix(1), cur_y - p.center_pix(2)) / p.ppd;
end
fix_state.last_dist_deg = dist_deg; % for the debug overlay in the main script body only

% windowed "step" detector: independent of both the sustained-drift
% check and the EyeLink-parsed saccade check above. Maintains a short
% rolling buffer of recent (t,x,y) samples spanning the last
% p.step_win_ms, splits it into an older half and a newer half, and
% flags a rapid deflection if the mean position moved by more than
% p.saccade_amp_thresh_deg between the two halves -- catches fast
% movements too brief to hold beyond p.fix_break_deg for the full
% p.fix_break_min_dur_sec (e.g. quick mouse flicks, or real saccades
% EyeLink's own velocity/acceleration-based parser might miss).
step_break_now = false;
if ~isnan(cur_x)
    fix_state.step_hist_t = [fix_state.step_hist_t, now];
    fix_state.step_hist_x = [fix_state.step_hist_x, cur_x];
    fix_state.step_hist_y = [fix_state.step_hist_y, cur_y];
end
step_win_sec = p.step_win_ms / 1000;
keep = (now - fix_state.step_hist_t) <= step_win_sec;
fix_state.step_hist_t = fix_state.step_hist_t(keep);
fix_state.step_hist_x = fix_state.step_hist_x(keep);
fix_state.step_hist_y = fix_state.step_hist_y(keep);

if numel(fix_state.step_hist_t) >= 2 && ...
        (fix_state.step_hist_t(end) - fix_state.step_hist_t(1)) >= step_win_sec*0.5
    mid_t = now - step_win_sec/2;
    older = fix_state.step_hist_t < mid_t;
    newer = ~older;
    if any(older) && any(newer)
        step_deg = hypot(mean(fix_state.step_hist_x(newer)) - mean(fix_state.step_hist_x(older)), ...
                          mean(fix_state.step_hist_y(newer)) - mean(fix_state.step_hist_y(older))) / p.ppd;
        if step_deg >= p.saccade_amp_thresh_deg
            step_break_now = true;
        end
    end
end

% sustained-drift trigger: gaze continuously beyond p.fix_break_deg for
% at least p.fix_break_min_dur_sec -- independent of the saccade trigger
% above, so a slow drift with no EyeLink-parsed saccade still counts.
sustained_break_now = false;
if ~isnan(dist_deg)
    if dist_deg > p.fix_break_deg
        if isnan(fix_state.break_since)
            fix_state.break_since = now;
        elseif (now - fix_state.break_since) >= p.fix_break_min_dur_sec
            sustained_break_now = true;
        end
    else
        fix_state.break_since = NaN;
    end
end

% "lost track" trigger: the tracker reports no valid gaze position for at
% least p.fix_break_min_dur_sec while NOT blinking (gaze_lost_now is only
% ever true outside of a blink + its guard window -- see above) --
% unlike a blink, this is not excused, since it usually means the eye
% moved far enough off-screen/off-camera to lose the pupil, or the track
% otherwise failed, not a normal blink. Real EyeLink data only --
% gaze_lost_now is always false in the mouse-sim fallback.
lost_break_now = false;
if gaze_lost_now
    if isnan(fix_state.lost_since)
        fix_state.lost_since = now;
    elseif (now - fix_state.lost_since) >= p.fix_break_min_dur_sec
        lost_break_now = true;
    end
else
    fix_state.lost_since = NaN;
end

if ~fix_state.is_broken

    if sustained_break_now || saccade_break_now || step_break_now || lost_break_now
        fix_state.is_broken = true;
        fix_state.break_start_time = now;
        % priority when more than one trigger fires on the same frame:
        % lost track (most severe -- we don't know where the eye is) >
        % saccade (most specific/authoritative) > step > drift
        if lost_break_now
            fix_state.break_trigger = 4;
        elseif saccade_break_now
            fix_state.break_trigger = 2;
        elseif step_break_now
            fix_state.break_trigger = 3;
        else
            fix_state.break_trigger = 1;
        end
        fix_state.regain_since = NaN;
        if can_pause_video
            Screen('PlayMovie', movie_handle, 0, 0, 0);
            if p.do_eyetracking
                Eyelink('Message', 'FIXBREAK_PAUSE %d %d %d', bb, cl, fix_state.break_trigger);
            end
        end
        % console log, independent of the on-screen debug overlay and of
        % p.do_eyetracking -- a guaranteed, rendering-independent way to
        % confirm the monitor is actually firing
        fprintf('[FIXBREAK] PAUSE  block=%d clip=%d trigger=%s dist=%.2fdeg pause_video=%d\n', ...
            bb, cl, p.fixbreak_trigger_labels{fix_state.break_trigger}, dist_deg, can_pause_video);
    end

else

    if ~isnan(dist_deg) && dist_deg <= p.fix_break_deg
        if isnan(fix_state.regain_since)
            fix_state.regain_since = now;
        elseif (now - fix_state.regain_since) >= p.fix_regain_min_dur_sec
            % fixation regained for long enough -- resolve the break
            resolved_break_dur = now - fix_state.break_start_time;
            p.fixbreak_all = [p.fixbreak_all; [bb, cl, fix_state.break_trigger, ...
                fix_state.break_start_time - p.start_exp_time, now - p.start_exp_time, ...
                resolved_break_dur, double(can_pause_video)]];
            if can_pause_video
                Screen('PlayMovie', movie_handle, 1, 0, 0);
                if p.do_eyetracking
                    Eyelink('Message', 'FIXBREAK_RESUME %d %d', bb, cl);
                end
            end
            fprintf('[FIXBREAK] RESUME block=%d clip=%d dur=%.2fs\n', bb, cl, resolved_break_dur);
            fix_state.is_broken = false;
            fix_state.break_start_time = NaN;
            fix_state.break_trigger = 0;
            fix_state.break_since = NaN;
            fix_state.regain_since = NaN;
        end
    elseif ~isnan(dist_deg)
        % still outside threshold -- reset the regain candidate timer
        fix_state.regain_since = NaN;
    end
    % if dist_deg is NaN (blink/guard window), leave regain_since as-is --
    % a blink neither advances nor resets the regain timer, so "tiny
    % artifacts that follow a blink" can't itself block a resume that was
    % already legitimately in progress before the blink.

end

end
