% VIDEO VIEWING TASK (PILOT) - fMRI
% MMH 2026 - for use at CMU

% Shows short video clips (bmd_videos), one at a time, separated by a
% variable-length blank ITI. On a subset of trials (11 of 44, 25%), a
% two-alternative-forced-choice question about the video just seen is
% shown after it, instead of going straight to the ITI. On those trials,
% the video is followed by: a blank delay, then the question text alone,
% then the two answer options alone (question text removed); response is
% collected once the answer options appear, and can carry over into the ITI
% if not yet given.
%
% There are two run types, "events" and "setting", which use the same pool
% of videos but different question/answer banks (event_*/setting_* columns
% of the source CSV -- see make_expt_designs/make_video_task_design.py).
%
% The trial sequence (which videos/questions go in which of the 42 runs,
% across 6 sessions of 7 runs each) is precomputed by
% make_expt_designs/make_video_task_design.py -- see expt_design/video_task/.
%
% Adapted from the structure of maintask_fMRI_NEW_pilot2.m (featsynth_fmri_code),
% but reworked for movie playback (Screen OpenMovie/PlayMovie/GetMovieImage)
% instead of static images, and for the addition of question trials.

try

    echo off
    clear
    close all hidden
    Screen('CloseAll')

    % p is the structure that will hold everything we want to save
    % set this to 1 once this is running on the actual scanner laptop.
    % for now, developing/testing on a regular macOS machine.
    p.scanner_computer = 1;

    % set this to 1 when testing on a Mac with an external monitor plugged
    % in, to open the window fullscreen on that external display instead
    % of the built-in one. leave as 0 for the eventual real setup (single
    % display, e.g. the Linux presentation computer), where screen 0 at a
    % fixed resolution is expected to work correctly as-is.
    p.mac_use_external_display = 0;

    % skipping sync tests for debugging (set to 0 when running real)
    Screen('Preference','SyncTestSettings' ,0.01); %maxStddev in sec
    Screen('Preference', 'SkipSyncTests', 0);

    expdir = pwd;
    filesepinds = find(expdir==filesep);
    root = expdir(1:filesepinds(end)-1);

    %% Collect information about the subject, the date, etc.

    p.run_type_names = {'events','setting'};
    p.n_sessions = 6;
    p.runs_per_session = 7;

    prompt = {'Debug mode?','Subject Initials','Subject Number',...
        'Session (1-6)','Run Number in session (1-7)','Run Type (1=events, 2=setting)',...
        'Eyetracking? (0 or 1)'};
    dlgtitle = 'Enter Run Parameters';
    dims = [1 35];
    definput = {'0','XX','99','1','1','1','0'};
    answer = inputdlg(prompt,dlgtitle,dims,definput);
    p.debug = str2double(answer{1});
    p.sub_init = answer{2};
    p.sub_num = str2double(answer{3});
    p.sub_num_str = sprintf('%02d',str2double(answer{3}));
    p.session = str2double(answer{4});
    p.run_num = str2double(answer{5});
    p.run_type_num = str2double(answer{6});
    % optional flag -- keep this OFF when testing without access to an
    % actual EyeLink (e.g. on a laptop away from the scanner)
    p.do_eyetracking = str2double(answer{7});

    % check values of these entries
    if ~ismember(p.session, 1:p.n_sessions);  error('session must be 1-%d', p.n_sessions);  end
    if ~ismember(p.run_num, 1:p.runs_per_session)
        error('run number (within session) must be 1-%d', p.runs_per_session);
    end
    if ~ismember(p.run_type_num, 1:numel(p.run_type_names))
        error('run type must be 1 (events) or 2 (setting)');
    end
    p.run_type = p.run_type_names{p.run_type_num};

    % index into runs for the whole experiment (1-42), used to pick the
    % matching design file and to check completed-run bookkeeping below
    p.run_num_overall = (p.session-1)*p.runs_per_session + p.run_num;

    rng('default')
    p.rndseed = sum(100*clock);
    rng(p.rndseed);

    % where will i look for videos?
    % TODO: once this is running on the scanner laptop, point this at a
    % local copy of the stimuli rather than the Dropbox folder.
    p.video_dir = fullfile(root, 'bmd_videos', 'mp4_h264');

    % set up paths for saving
    datadir_local = fullfile(root, 'fmri_behav_data');
    if p.debug
        datadir_local = fullfile(root, 'fmri_behav_data', 'DEBUG');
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

    p.exp_name = 'video_task_fMRI_PILOT';

    fn = sprintf('S%02d_%s_%s_Sess%02d_Run%02d_%s_%s.mat', ...
        p.sub_num, p.exp_name, p.run_type, p.session, p.run_num, p.date_str, p.time_str);
    p.fnsave_local = fullfile(datadir_local, fn);

    % EyeLink EDF filenames are limited to 8 characters (excluding
    % extension) on many systems, so this uses a compact code instead of
    % the full descriptive name above -- the EDF gets renamed to match
    % p.fnsave_local's naming convention once the run finishes (see the
    % eyetracking-teardown section near the end of the script).
    p.eyedatafile = sprintf('S%02d%s%d%02d', p.sub_num, p.run_type(1), p.session, p.run_num);

    %% check whether this session/run/run-type combo has already been run,
    %  based on which data files already exist for this subject+run-type
    %  (catches typos in the session/run-number dialog fields). Skipped
    %  entirely in debug mode, so the same session/run can be re-run
    %  repeatedly while testing.

    if ~p.debug

        existing_pattern = fullfile(datadir_local, sprintf('S%02d_%s_%s_Sess*_Run*_*.mat', ...
            p.sub_num, p.exp_name, p.run_type));
        existing_files = dir(existing_pattern);

        completed_runs_overall = [];
        for ff = 1:length(existing_files)
            tok = regexp(existing_files(ff).name, 'Sess(\d+)_Run(\d+)_', 'tokens');
            if ~isempty(tok)
                sess_done = str2double(tok{1}{1});
                run_done = str2double(tok{1}{2});
                completed_runs_overall(end+1) = (sess_done-1)*p.runs_per_session + run_done; 
            end
        end

        if ismember(p.run_num_overall, completed_runs_overall)
            error(['A run has already been completed for subject %d, run type "%s", ' ...
                'session %d, run %d (overall run %d/%d). Check your session/run number entries.'], ...
                p.sub_num, p.run_type, p.session, p.run_num, p.run_num_overall, ...
                p.n_sessions*p.runs_per_session);
        end

        if ~isempty(completed_runs_overall) && p.run_num_overall ~= (max(completed_runs_overall)+1)
            next_overall = max(completed_runs_overall)+1;
            next_sess = floor((next_overall-1)/p.runs_per_session)+1;
            next_run = mod(next_overall-1, p.runs_per_session)+1;
            error(['Based on already-completed runs for subject %d, run type "%s", the next run ' ...
                'should be overall run %d (session %d, run %d), but you entered overall run %d ' ...
                '(session %d, run %d). Check your session/run number entries.'], ...
                p.sub_num, p.run_type, next_overall, next_sess, next_run, ...
                p.run_num_overall, p.session, p.run_num);
        end

    end

    %% figure out what to do during this run

    % trial sequence was generated in python -- see
    % make_expt_designs/make_video_task_design.py
    expt_design_path = fullfile(root,'expt_design','video_task', p.run_type);
    p.expt_design_file = fullfile(expt_design_path, sprintf('run%02d.json', p.run_num_overall));
    ti = jsondecode(fileread(p.expt_design_file));

    if p.debug
        p.num_trials = 5;
    else
        p.num_trials = 44;
    end

    if p.debug
        % make sure a short debug run still includes at least one question
        % trial, by swapping the last kept trial for the first question
        % trial in the full sequence (if it isn't already included)
        keep_inds = 1:p.num_trials;
        first_q_ind = find([ti.is_question], 1, 'first');
        if ~isempty(first_q_ind) && ~ismember(first_q_ind, keep_inds)
            keep_inds(end) = first_q_ind;
        end
        ti = ti(sort(keep_inds));
    else
        ti = ti(1:p.num_trials);
    end

    p.video_filename = {ti.video_filename}';
    p.correct_resp = [ti.correct_resp]';
    p.is_question = [ti.is_question]';
    p.question_text = {ti.question_text}';
    p.answer_left_text = {ti.answer_left_text}';
    p.answer_right_text = {ti.answer_right_text}';

    % quick check that all the video files we need actually exist
    for tt=1:p.num_trials
        vidfn = fullfile(p.video_dir, p.video_filename{tt});
        if ~exist(vidfn,'file')
            error('video file %s not found!',vidfn)
        end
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
    HideCursor;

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
%         return;
    end

    HideCursor;
    Priority(MaxPriority(w));

    p.center_pix = [(p.srect(3) - p.srect(1))/2, (p.srect(4) - p.srect(2))/2];

    %% set some general stim params (visual angle units, converted to pixels below)

    p.fix_size_outer_deg = 0.25; % total radius
    p.fix_size_inner_deg = 0.20;
    p.fix_color_outer = [0.2,0.2,0.2]*255;
    p.fix_color_inner = [0.8,0.8,0.8]*255;

%     p.stim_height_deg = 10; % video display height (clips are square, so width==height)
    p.stim_height_deg = 5; % video display height (clips are square, so width==height)

    p.text_color = p.white;
    p.instr_text_height_deg = 1.0;

    % question text box (appears above center, close to fixation). width
    % is capped at the video's width so wrapped lines never extend past
    % the image region. y_offset is set to the minimum that keeps even the
    % single longest question in the caption files (measured at this font
    % size) from overlapping fixation/the answer boxes below.
    % dead-centered on the fixation point (both axes), matching the
    % online task's "split" question format (video-tasks-behav3/
    % experiment.js + experiment-styles.css .centered-question) -- the
    % fixation dot is drawn first, then the question text on top of it.
%     p.question_text_width_deg = p.stim_height_deg;
    p.question_text_width_deg = p.stim_height_deg * 1.2;
    p.question_text_height_deg = 5.0;   % just needs to comfortably contain the wrapped text; no overlap constraint
    p.question_text_y_offset_deg = 0;

    % answer text boxes (left/right of fixation, TEXT vertically centered
    % level with fixation -- not offset above/below it -- matching
    % .split-answer-text-row). the two boxes are sized/positioned to
    % exactly split the video's width (with a small central gap), so
    % together they never extend past the image region either.
    p.answer_gap_deg = 0.5;
%     p.answer_text_width_deg = (p.stim_height_deg - p.answer_gap_deg)/2;
    p.answer_text_width_deg = (p.question_text_width_deg - p.answer_gap_deg)/2;
    p.answer_text_height_deg = 5.0;   % just needs to comfortably contain the wrapped text
    p.answer_text_x_offset_deg = (p.answer_gap_deg + p.answer_text_width_deg)/2;
    p.answer_text_y_offset_deg = 0;

    % separate "1"/"2" key-number row, below the answer text (matching
    % .split-answer-key-row) -- plain text, not a styled badge.
    % TODO: this y-offset is a placeholder pending a live geometry check
    % (couldn't verify against actual rendered text bounds on this pass --
    % display was locked/unavailable). Re-verify this clears the longest
    % actual answer text at this font size before running for real: with
    % font_height_deg=0.50 and answer_text_width_deg as above, the single
    % longest answer measured ~2.58deg tall when wrapped -- centered at
    % y=0 that spans about +-1.3deg, so this offset should be at least
    % ~1.3 + a bit of margin (~1.6-1.8deg) to clear it.
    p.answer_key_y_offset_deg = 1.7;

    % approx size of text (used to set font size)
%     p.text_height_deg = 0.50;
    p.text_height_deg = 0.45;

    % convert from degrees to pixel units (adds "_pix" fields to p)
    p = deg2pix(p);
    p.fix_size_inner_pix = ceil(p.fix_size_inner_pix);
    p.fix_size_outer_pix = ceil(p.fix_size_outer_pix);
    p.text_height_pix = round(p.text_height_pix);

    % rect for the question text (dead-centered on fixation)
    q_center = [p.center_pix(1), p.center_pix(2) - p.question_text_y_offset_pix];
    p.question_text_rect = [q_center(1)-p.question_text_width_pix/2, ...
        q_center(2)-p.question_text_height_pix/2, ...
        q_center(1)+p.question_text_width_pix/2, ...
        q_center(2)+p.question_text_height_pix/2];

    % rects for the answer text (left/right, level with fixation)
    a_center_l = [p.center_pix(1) - p.answer_text_x_offset_pix, ...
        p.center_pix(2) + p.answer_text_y_offset_pix];
    a_center_r = [p.center_pix(1) + p.answer_text_x_offset_pix, ...
        p.center_pix(2) + p.answer_text_y_offset_pix];

    p.answer_text_rect_l = [a_center_l(1)-p.answer_text_width_pix/2, ...
        a_center_l(2)-p.answer_text_height_pix/2, ...
        a_center_l(1)+p.answer_text_width_pix/2, ...
        a_center_l(2)+p.answer_text_height_pix/2];

    p.answer_text_rect_r = [a_center_r(1)-p.answer_text_width_pix/2, ...
        a_center_r(2)-p.answer_text_height_pix/2, ...
        a_center_r(1)+p.answer_text_width_pix/2, ...
        a_center_r(2)+p.answer_text_height_pix/2];

    % rects for the "1"/"2" key-number row, below the answer text
    k_center_l = [p.center_pix(1) - p.answer_text_x_offset_pix, ...
        p.center_pix(2) + p.answer_key_y_offset_pix];
    k_center_r = [p.center_pix(1) + p.answer_text_x_offset_pix, ...
        p.center_pix(2) + p.answer_key_y_offset_pix];

    p.answer_key_rect_l = [k_center_l(1)-p.answer_text_width_pix/2, ...
        k_center_l(2)-p.text_height_pix, ...
        k_center_l(1)+p.answer_text_width_pix/2, ...
        k_center_l(2)+p.text_height_pix];

    p.answer_key_rect_r = [k_center_r(1)-p.answer_text_width_pix/2, ...
        k_center_r(2)-p.text_height_pix, ...
        k_center_r(1)+p.answer_text_width_pix/2, ...
        k_center_r(2)+p.text_height_pix];

    %% keys
    KbName('UnifyKeyNames')

    if p.scanner_computer
        % TODO: confirm response box key mapping at the scanner
        p.keys=[KbName('y'),KbName('b')];
        % blue is right hand, yellow is left
    else
        p.keys=[KbName('u'),KbName('i')];
    end

    p.escape = KbName('escape');
    p.space = KbName('space');
    p.start = KbName('t'); % TODO: check about triggers at bridge center

    %% gamma correction
    % skipping for this experiment

    OriginalCLUT = [];

    %% Allocate arrays to store trial info

    % response each trial (NaN = not a question trial, 0 = missed response)
    p.response = nan(p.num_trials,1);
    p.resp_time_from_onset = nan(p.num_trials,1);
    p.resp_raw_all = [];

    % [video_onset, video_offset, delay_onset, question_onset, answers_onset,
    %  answers_offset, iti_onset, iti_offset]. delay/question/answers columns
    % are NaN on non-question trials (those trials go straight from video to ITI).
    p.stim_flips = nan(p.num_trials,8);

    % number of movie frames dropped to keep playback in sync with
    % realtime, per trial (see Screen('PlayMovie', movie, 0, ...) below)
    p.dropped_frames = nan(p.num_trials,1);

    %% timing information

    p.video_time_sec = 3.0;     % nominal duration; actual is governed by the movie itself

    % question-trial phases (all EASY TO CHANGE): after the video, a blank
    % delay, then the question text alone, then the answer options alone
    % (question text removed). Response is collected once the answers
    % appear (and may carry over into the ITI if not yet given).
    p.delay_dur_sec = 2.0;
    p.question_dur_sec = 2.0;
    p.answers_dur_sec = 2.0;

    % max total time allowed to respond, measured from when the answer
    % options first appear (answers_onset). Response checking carries over
    % into the ITI (see ITI loop below) up to this many seconds after
    % answers_onset, then stops even if that trial's ITI is still running.
    % p.answers_dur_sec + p.iti_range_sec(1) (the shortest possible ITI) ==
    % 3.0 sec already, so this caps the response window at exactly that
    % minimum for every trial, rather than letting trials with a longer
    % ITI draw allow a longer response window.
    p.max_resp_window_sec = 3.0;

    if ~p.debug
        % actual timing for scanner expt - long delay at start,
        % longer/jittered ITIs. (values copied from featsynth template, placeholder)
        p.start_fix_sec = 8;
        p.end_fix_sec = 10;
        p.iti_range_sec = [1, 5];
    else
        % for testing - whole thing can be shorter.
        p.start_fix_sec = 1;
        p.end_fix_sec = 1;
        p.iti_range_sec = [1.5, 2];
    end

    % pseudorandom (not fully random) ITIs: this is a FIXED set of
    % log-spaced values, one per trial, that just gets shuffled into a
    % different order each run. Since shuffling a set doesn't change its
    % sum, p.iti_total (and therefore total run length) is identical on
    % every run, regardless of shuffle order or random seed.
    itis = my_logspace(p.iti_range_sec(1),p.iti_range_sec(2),10.01,p.num_trials);
    p.iti_sec = itis(randperm(length(itis)))';
    p.iti_total = sum(itis);

    % nominal total run length -- used only as a reference target for the
    % printed sanity check at the end of the run (see time_last_evt /
    % time_from_start below for how the actual run duration is enforced).
    q_phase_total_sec = p.delay_dur_sec + p.question_dur_sec + p.answers_dur_sec;
    p.total_target_sec = p.start_fix_sec + p.num_trials*p.video_time_sec + ...
        sum(p.is_question)*q_phase_total_sec + p.iti_total + p.end_fix_sec;

    %% eyetracking setup (optional -- controlled by p.do_eyetracking, off by
    %  default so this can be tested without access to an actual EyeLink)
    %
    % Adapted from the calibration/recording pattern in
    % localizer_code/vRF_stim/bar_multSize_sameSeq_PTB.m (read-only
    % reference, not modified). Placed here, after all screen geometry
    % (p.srect/p.ppd/p.center_pix) is finalized, so calibration target
    % positions are computed correctly, and before the "prepare for task"
    % screen so calibration happens before the participant sees any
    % stimuli for this run.

    if p.do_eyetracking

        el = EyelinkInitDefaults(w);

        % Setting some eyelink parameter settings here.
        el.backgroundcolour = p.back_color;
        el.calibrationtargetcolour = p.fix_color_inner(1);
        el.msgfontcolour = p.fix_color_inner(1);
        el.targetbeep=0;
        el.feedbackbeep=0;

        EyelinkUpdateDefaults(el);

        % Check it came up.
        if ~EyelinkInit(0)
            fprintf('Eyelink Init aborted.\n');
            Eyelink('Shutdown');
            error('EyeLink initialization failed.')
%             return;
        end

        % Sanity check connection
        connected = Eyelink('IsConnected');
        disp(connected)
    
        [~, et_version_str] = Eyelink('GetTrackerVersion');
        fprintf('Running experiment on a ''%s'' tracker.\n', et_version_str);

        et_width = p.srect(3);
        et_height = p.srect(4);

        % Set display coordinates for EyeLink data by entering left, top, right and bottom coordinates in screen pixels
        Eyelink('Command', 'screen_pixel_coords = %ld %ld %ld %ld', 0, 0, et_width-1, et_height-1);
        % Write DISPLAY_COORDS message to EDF file: sets display coordinates in DataViewer
        % See DataViewer manual section: Protocol for EyeLink Data to Viewer Integration > Pre-trial Message Commands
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

        % make sure we get gaze data available online (for potential
        % real-time use) as well as saved to the EDF file
        et_status = Eyelink('command', 'link_sample_data = LEFT,RIGHT,GAZE,AREA');
        if et_status ~= 0
            error('link_sample_data error, status: %d', et_status);
        end
        Eyelink('command', 'sample_rate = 500');

        % "file" is stuff that we save to file
        Eyelink('command', 'file_event_filter = LEFT,RIGHT,FIXATION,SACCADE,BLINK,MESSAGE,BUTTON');
        Eyelink('command', 'file_sample_data = LEFT,RIGHT,GAZE,AREA,GAZERES,STATUS');

        % make sure we're still connected.
        if Eyelink('IsConnected') ~= 1
            fprintf('Eyelink connection lost after setup.');
            Eyelink('Shutdown');
            error('EyeLink initialization failed.')
        end

        %------ calibrate the eye tracker --------
        % run calibration/validation now (interactive; experimenter
        % accepts/redoes via the EyeLink Host PC)
        EyelinkDoTrackerSetup(el);

        p.eye_used = Eyelink('EyeAvailable');

        fprintf('Writing eyetracking data to: %s\n', p.eyedatafile);

        Eyelink('openfile', p.eyedatafile);

    end

    %% preload all movies
    %
    % Screen('OpenMovie',...) incurs real file-load / codec-startup lag.
    % Doing this per-trial (the original approach) puts that lag in the
    % middle of the timed run, between the end of one trial's ITI and the
    % next trial's first video frame -- time that isn't accounted for in
    % any of the trial-duration fields, so it silently inflates total run
    % length beyond the sum of nominal phase durations. Loading all clips
    % once here, before p.start_exp_time is ever set, moves that lag
    % entirely outside the timed portion of the run.
    %
    % p.movie_load_time_sec records how long each individual OpenMovie
    % call took, so the size of this effect can be checked directly (was
    % previously only inferred indirectly from stopwatch timing).

    Screen(w,'TextFont','Arial');
    Screen(w,'TextSize', p.text_height_pix);
    DrawFormattedText(w, 'Loading videos...', 'center', 'center', p.text_color);
    Screen('Flip', w);

    p.movie_handles = nan(p.num_trials,1);
    p.movie_load_time_sec = nan(p.num_trials,1);
    movie_vid_w = nan(p.num_trials,1);
    movie_vid_h = nan(p.num_trials,1);

    for tt = 1:p.num_trials
        moviename = fullfile(p.video_dir, p.video_filename{tt});
        load_start = GetSecs;
        [movie, ~, ~, vid_w, vid_h] = Screen('OpenMovie', w, moviename);
        p.movie_load_time_sec(tt) = GetSecs - load_start;
        p.movie_handles(tt) = movie;
        movie_vid_w(tt) = vid_w;
        movie_vid_h(tt) = vid_h;
    end

    fprintf('Preloaded %d movies: total %.2f sec, mean %.3f sec/movie, max %.3f sec\n', ...
        p.num_trials, sum(p.movie_load_time_sec), mean(p.movie_load_time_sec), max(p.movie_load_time_sec));

    %% START EXPERIMENT

    FlushEvents('keyDown');

    % NOTE: DrawFormattedText's winRect argument only controls
    % positioning/centering -- it does NOT wrap text to that width.
    % Wrapping only happens if 'wrapat' (a character count) is given, so
    % we estimate an average per-character pixel width at the current
    % font/size and use it to convert our target pixel widths into wrapat
    % counts, to keep question/answer text within the image region.
    sample_str = ['abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,?', char(39)];
    sample_bounds = Screen('TextBounds', w, sample_str);
    avg_char_width_pix = RectWidth(sample_bounds) / length(sample_str);
    p.question_wrapat = floor(p.question_text_width_pix / avg_char_width_pix);
    p.answer_wrapat = floor(p.answer_text_width_pix / avg_char_width_pix);

    instr_text = sprintf('Prepare for task:\nAttend %s', p.run_type);
    DrawFormattedText(w, instr_text, 'center', ...
        p.center_pix(2)-p.instr_text_height_pix, p.text_color);

    Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, p.fix_color_outer, p.center_pix, 1);
    Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, p.fix_color_inner, p.center_pix, 1);
    Screen('DrawingFinished', w);
    Screen('Flip', w);

    resp_in_set=0;
    while resp_in_set==0
        [resp_raw, resp_in_set, ts] = check_for_resp([p.start,p.space],p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
    end

    p.start_exp_time = GetSecs;

    % this timer will mark whenever the most recent event happened.
    % use this to make sure events last as long as they are supposed to.
    time_last_evt = p.start_exp_time;

    % tracking time since the start of the experiment.
    % this is mostly just for a sanity check, at the end make sure this
    % number is what we expect.
    time_from_start = 0;

    KbReleaseWait();

    if p.do_eyetracking
        Eyelink('Message', 'RUN_START %d', p.run_num_overall);
        Eyelink('StartRecording');
    end

    %% Fixation period before starting the stimuli

    FlushEvents('keyDown');
    draw_fixation(w, p);
    fix_start = Screen('Flip', w);

    % Update timing - track duration since the last event ended
    time_in_this_evt = GetSecs - time_last_evt;
    while (time_in_this_evt < p.start_fix_sec) % loop until duration passes
        time_in_this_evt = (GetSecs - time_last_evt);
        [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
        if resp_raw~=0
            p.resp_raw_all = [p.resp_raw_all; [resp_raw, 0, ts-p.start_exp_time, ts]];
        end
    end

    % updating my timers here
    time_last_evt = time_last_evt + p.start_fix_sec;
    time_from_start = time_from_start + p.start_fix_sec;

    %% start trial loop

    for tt=1:p.num_trials

        if p.do_eyetracking
            Eyelink('Message', 'TRIAL %d', tt);
        end

        %% Play the video (already opened for us in the preload step above)

        movie = p.movie_handles(tt);
        vid_w = movie_vid_w(tt);
        vid_h = movie_vid_h(tt);
        Screen('PlayMovie', movie, 1, 0, 0); % rate=1, no loop, no sound

        % set up the frame this video will be drawn into (assumes square
        % clips, but computed from the actual movie dims just in case)
        stim_width_pix = p.stim_height_pix * vid_w/vid_h;
        frame_pos = [p.center_pix(1)-stim_width_pix/2, ...
            p.center_pix(2)-p.stim_height_pix/2, ...
            p.center_pix(1)+stim_width_pix/2, ...
            p.center_pix(2)+p.stim_height_pix/2];

        video_onset = NaN;
        first_frame = true;
        current_tex = 0;   % texture currently on screen (0 = none yet)

        while true
            % non-blocking poll (waitForImage=0): returns 0 if no new movie
            % frame is ready yet, -1 once the movie has ended, or a texture
            % handle if a new frame arrived. Polling non-blocking (rather
            % than waitForImage=1, which blocks until the movie's own next
            % frame) means this loop flips at the display's full refresh
            % rate regardless of the movie's frame rate (our clips are a
            % mix of 25/30fps, well below typical 60Hz) -- redrawing the
            % same texture is harmless and lets response-polling run every
            % refresh instead of only every movie frame.
            [new_tex, ~] = Screen('GetMovieImage', w, movie, 0);
            if new_tex == -1
                break; % movie has ended
            elseif new_tex > 0
                if current_tex > 0
                    Screen('Close', current_tex);
                end
                current_tex = new_tex;
            end

            if current_tex > 0
                Screen('DrawTexture', w, current_tex, [], frame_pos);
            end

            Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, p.fix_color_outer, p.center_pix, 1);
            Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, p.fix_color_inner, p.center_pix, 1);
            Screen('DrawingFinished', w);
            [~, flip_time] = Screen('Flip', w);
            if first_frame && current_tex > 0
                video_onset = flip_time;
                first_frame = false;
                if p.do_eyetracking
                    Eyelink('Message', 'VIDEO_ONSET %d', tt);
                end
            end

            % no task response expected during the video itself, but keep
            % checking so escape works and so we log any stray presses
            [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
            if resp_in_set==-1; escape_response(OriginalCLUT); end
            if resp_raw~=0
                p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
            end
        end

        if current_tex > 0
            Screen('Close', current_tex);
        end

        video_offset = GetSecs;
        % stopping playback (rate=0) returns the number of frames that had
        % to be dropped to keep playback in sync with realtime -- logged
        % per trial so playback problems can be spotted after the run
        p.dropped_frames(tt) = Screen('PlayMovie', movie, 0, 0, 0);
        Screen('CloseMovie', movie);

        p.stim_flips(tt,1) = video_onset;
        p.stim_flips(tt,2) = video_offset;

        % updating my timers here -- video length is governed by the movie
        % itself (not waited-for in a loop like the other phases), but the
        % schedule still advances by the nominal duration, same as every
        % other phase, so later phases self-correct for any difference
        % between the nominal and actual video length.
        time_last_evt = time_last_evt + p.video_time_sec;
        time_from_start = time_from_start + p.video_time_sec;

        %% Question trial: delay -> question alone -> answers alone

        keep_checking = 0;

        if p.is_question(tt)

            % --- delay (blank fixation) ---
            draw_fixation(w, p);
            delay_onset = Screen('Flip', w);
            p.stim_flips(tt,3) = delay_onset;
            if p.do_eyetracking
                Eyelink('Message', 'DELAY_ONSET %d', tt);
            end

            % Update timing - track duration since the last event ended
            time_in_this_evt = GetSecs - time_last_evt;
            while (time_in_this_evt < p.delay_dur_sec) % loop until duration passes
                time_in_this_evt = (GetSecs - time_last_evt);
                [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
                if resp_in_set==-1; escape_response(OriginalCLUT); end
                if resp_raw~=0
                    p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
                end
            end

            % updating my timers here
            time_last_evt = time_last_evt + p.delay_dur_sec;
            time_from_start = time_from_start + p.delay_dur_sec;

            % --- question text alone (no answer options yet) ---
            % dead-centered on fixation; fixation dot is drawn FIRST so the
            % question text renders in front of it wherever they overlap
            % (matching the online task's z-index-above-fixation approach).
            Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, p.fix_color_outer, p.center_pix, 1);
            Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, p.fix_color_inner, p.center_pix, 1);
            DrawFormattedText(w, p.question_text{tt}, 'center', 'center', ...
                p.text_color, p.question_wrapat, [], [], [], [], p.question_text_rect);
            Screen('DrawingFinished', w);
            question_onset = Screen('Flip', w);
            p.stim_flips(tt,4) = question_onset;
            if p.do_eyetracking
                Eyelink('Message', 'QUESTION_ONSET %d', tt);
            end

            % Update timing - track duration since the last event ended
            time_in_this_evt = GetSecs - time_last_evt;
            while (time_in_this_evt < p.question_dur_sec) % loop until duration passes
                time_in_this_evt = (GetSecs - time_last_evt);
                [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
                if resp_in_set==-1; escape_response(OriginalCLUT); end
                if resp_raw~=0
                    p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
                end
            end

            % updating my timers here
            time_last_evt = time_last_evt + p.question_dur_sec;
            time_from_start = time_from_start + p.question_dur_sec;

            % --- answer options alone (question text removed); response
            % collected here. Answer text is level with fixation (drawn
            % after it, so it renders in front); the "1"/"2" key numbers
            % are a separate row below the answer text (plain text, not a
            % styled badge), matching the online task's split-answer
            % layout. ---
            keep_checking = 1;

            Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, p.fix_color_outer, p.center_pix, 1);
            Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, p.fix_color_inner, p.center_pix, 1);

            DrawFormattedText(w, p.answer_left_text{tt}, 'center', 'center', ...
                p.text_color, p.answer_wrapat, [], [], [], [], p.answer_text_rect_l);
            DrawFormattedText(w, p.answer_right_text{tt}, 'center', 'center', ...
                p.text_color, p.answer_wrapat, [], [], [], [], p.answer_text_rect_r);

%             DrawFormattedText(w, '1', 'center', 'center', ...
%                 p.text_color, [], [], [], [], [], p.answer_key_rect_l);
%             DrawFormattedText(w, '2', 'center', 'center', ...
%                 p.text_color, [], [], [], [], [], p.answer_key_rect_r);

            Screen('DrawingFinished', w);
            answers_onset = Screen('Flip', w);
            p.stim_flips(tt,5) = answers_onset;
            if p.do_eyetracking
                Eyelink('Message', 'ANSWERS_ONSET %d', tt);
            end

            % Update timing - track duration since the last event ended
            time_in_this_evt = GetSecs - time_last_evt;
            while (time_in_this_evt < p.answers_dur_sec) % loop until duration passes
                time_in_this_evt = (GetSecs - time_last_evt);
                [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
                if resp_in_set==-1; escape_response(OriginalCLUT); end

                if keep_checking && resp_in_set
                    p.response(tt) = resp_in_set;
                    p.resp_time_from_onset(tt) = ts - answers_onset;
                    keep_checking = 0;
                end

                if resp_raw~=0
                    p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
                end
            end

            % updating my timers here
            time_last_evt = time_last_evt + p.answers_dur_sec;
            time_from_start = time_from_start + p.answers_dur_sec;

            p.stim_flips(tt,6) = GetSecs;
        end

        %% ITI (blank, keep checking in case an answer response is still pending)

        draw_fixation(w, p);
        iti_onset = Screen('Flip', w);
        p.stim_flips(tt,7) = iti_onset;
        if p.do_eyetracking
            Eyelink('Message', 'ITI_ONSET %d', tt);
        end

        % Update timing - track duration since the last event ended
        time_in_this_evt = GetSecs - time_last_evt;
        while (time_in_this_evt < p.iti_sec(tt)) % loop until duration passes
            time_in_this_evt = (GetSecs - time_last_evt);
            [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
            if resp_in_set==-1; escape_response(OriginalCLUT); end

            if keep_checking && resp_in_set
                p.response(tt) = resp_in_set;
                p.resp_time_from_onset(tt) = ts - answers_onset;
                keep_checking = 0;
            end

            % stop accepting responses once the max response window has
            % elapsed (measured from answers_onset), even if this trial's
            % ITI is still running -- mark as a missed response right away
            % rather than waiting for the ITI to finish.
            if keep_checking && (GetSecs - answers_onset) >= p.max_resp_window_sec
                keep_checking = 0;
                p.response(tt) = 0;
            end

            if resp_raw~=0
                p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
            end
        end

        % updating my timers here
        time_last_evt = time_last_evt + p.iti_sec(tt);
        time_from_start = time_from_start + p.iti_sec(tt);

        p.stim_flips(tt,8) = GetSecs;

        % if this was a question trial and they still haven't responded,
        % mark it as a missed response.
        if keep_checking
            keep_checking = 0;
            p.response(tt) = 0;
        end

    end

    %% finish experiment

    % accuracy, computed only over the question trials
    qtrials = find(p.is_question==1);
    p.accuracy = mean(p.response(qtrials)==p.correct_resp(qtrials));

    draw_fixation(w, p);
    end_fix_start = Screen('Flip', w);

    % Update timing - track duration since the last event ended
    time_in_this_evt = GetSecs - time_last_evt;
    if time_in_this_evt >= p.end_fix_sec
        fprintf(['WARNING: trial loop ran %.3f sec behind schedule -- end fixation has no ' ...
            'slack left to compensate, run will overrun p.total_target_sec.\n'], ...
            time_in_this_evt - p.end_fix_sec);
    end
    while (time_in_this_evt < p.end_fix_sec) % loop until duration passes
        time_in_this_evt = (GetSecs - time_last_evt);
        [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
        if resp_raw~=0
            p.resp_raw_all = [p.resp_raw_all; [resp_raw, 0, ts-p.start_exp_time, ts]];
        end
    end

    % updating my timers here
    time_last_evt = time_last_evt + p.end_fix_sec;
    time_from_start = time_from_start + p.end_fix_sec;

    % how long did the whole experiment take to run?
    p.time_from_start = time_from_start;

    % difference between end time and start time
    % this should approx match the above value (time_from_start)
    p.end_exp_time = GetSecs;
    p.total_exp_time = (p.end_exp_time-p.start_exp_time);
    p.total_exp_time_mins = p.total_exp_time/60;

    
    %----------------------------------------------------------------------
    %SAVE OUT THE DATA-----------------------------------------------------
    %----------------------------------------------------------------------

    save(p.fnsave_local,'p');

    %% show performance on screen

    fprintf('\nCompleted overall run %d, session %d run %d (%s)!\n', ...
        p.run_num_overall, p.session, p.run_num, p.run_type);
    fprintf('Accuracy on question trials is %.2f percent\n', p.accuracy * 100);
    fprintf('Number of question trials missed: %d/%d\n', ...
        sum(p.response(qtrials)==0), length(qtrials));
    fprintf('Total run time: %.3f sec (nominal schedule: %.3f sec, target: %.3f sec, diff %+.3f sec)\n', ...
        p.total_exp_time, p.time_from_start, p.total_target_sec, p.total_exp_time - p.total_target_sec);

    InstrText = ['Run finished!' '\n\n'...
                sprintf('Accuracy is %.2f percent', p.accuracy*100)];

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
        fprintf('Eyetracking file recieved at: %s\n',[p.eyedatafile '.edf']);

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
