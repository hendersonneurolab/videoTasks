% VIDEO VIEWING TASK (DRAFT) - fMRI
% MMH 2026 - for use at CMU

% Shows short video clips (bmd_videos), one at a time, separated by a
% variable-length blank ITI. On a random subset of trials (15 of 45, 1/3),
% a two-alternative-forced-choice question about the video just seen is
% shown immediately after it, instead of going straight to the ITI.
%
% There are three run types:
%   "events"/"setting" -- use the same set of videos but different
%       question/answer banks (see make_expt_designs/make_video_task_design.py).
%       Both banks are placeholders for now (pulled from bmd_videos/captions_new/).
%   "fixation" -- same set of videos (own independent run/order assignment),
%       but instead of a post-video question, a subset of videos have a
%       brief fixation-dot contrast change (dimming or brightening) at a
%       random time during playback; participant reports the direction
%       (button 1 = dim, button 2 = bright).
%
% The trial sequence for all three run types (which videos/probes go in
% which of the 30 runs, across 5 sessions of 6 runs each) is precomputed by
% make_expt_designs/make_video_task_design.py -- see expt_design/video_task/.
%
% Adapted from the structure of maintask_fMRI_NEW_pilot2.m (featsynth_fmri_code),
% but reworked for movie playback (Screen OpenMovie/PlayMovie/GetMovieImage)
% instead of static images, and for the addition of question/fixation-event trials.

try

    echo off
    clear
    close all hidden
    Screen('CloseAll')

    % p is the structure that will hold everything we want to save
    % set this to 1 once this is running on the actual scanner laptop.
    % for now, developing/testing on a regular macOS machine.
    p.scanner_laptop = 0;

    % set this to 1 when testing on a Mac with an external monitor plugged
    % in, to open the window fullscreen on that external display inst2
    %  ead
    % of the built-in one. leave as 0 for the eventual real setup (single
    % display, e.g. the Linux presentation computer), where screen 0 at a
    % fixed resolution is expected to work correctly as-is.
    p.mac_use_external_display = 1;

    % skipping sync tests for debugging (set to 0 when running real)
    Screen('Preference','SyncTestSettings' ,0.01); %maxStddev in sec
    Screen('Preference', 'SkipSyncTests', 0);

    expdir = pwd;
    filesepinds = find(expdir==filesep);
    root = expdir(1:filesepinds(end)-1);

    %% Collect information about the subject, the date, etc.

    p.run_type_names = {'events','setting','fixation'};
    p.n_sessions = 5;
    p.runs_per_session = 6;

    prompt = {'Debug mode?','Subject Initials','Subject Number',...
        'Session (1-5)','Run Number in session (1-6)','Run Type (1=events, 2=setting, 3=fixation)'};
    dlgtitle = 'Enter Run Parameters';
    dims = [1 35];
    definput = {'0','XX','99','1','1','1'};
    answer = inputdlg(prompt,dlgtitle,dims,definput);
    p.debug = str2double(answer{1});
    p.sub_init = answer{2};
    p.sub_num = str2double(answer{3});
    p.sub_num_str = sprintf('%02d',str2double(answer{3}));
    p.session = str2double(answer{4});
    p.run_num = str2double(answer{5});
    p.run_type_num = str2double(answer{6});

    % check values of these entries
    if ~ismember(p.session, 1:p.n_sessions);  error('session must be 1-%d', p.n_sessions);  end
    if ~ismember(p.run_num, 1:p.runs_per_session)
        error('run number (within session) must be 1-%d', p.runs_per_session);
    end
    if ~ismember(p.run_type_num, 1:numel(p.run_type_names))
        error('run type must be 1 (events), 2 (setting), or 3 (fixation)');
    end
    p.run_type = p.run_type_names{p.run_type_num};

    % index into runs for the whole experiment (1-30), used to pick the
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

    p.exp_name = 'video_task_fMRI_draft';

    fn = sprintf('S%02d_%s_%s_Sess%02d_Run%02d_%s_%s.mat', ...
        p.sub_num, p.exp_name, p.run_type, p.session, p.run_num, p.date_str, p.time_str);
    p.fnsave_local = fullfile(datadir_local, fn);

    %% check whether this session/run/run-type combo has already been run,
    %  based on which data files already exist for this subject+run-type
    %  (catches typos in the session/run-number dialog fields)

    existing_pattern = fullfile(datadir_local, sprintf('S%02d_%s_%s_Sess*_Run*_*.mat', ...
        p.sub_num, p.exp_name, p.run_type));
    existing_files = dir(existing_pattern);

    completed_runs_overall = [];
    for ff = 1:length(existing_files)
        tok = regexp(existing_files(ff).name, 'Sess(\d+)_Run(\d+)_', 'tokens');
        if ~isempty(tok)
            sess_done = str2double(tok{1}{1});
            run_done = str2double(tok{1}{2});
            completed_runs_overall(end+1) = (sess_done-1)*p.runs_per_session + run_done; %#ok<AGROW>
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

    %% figure out what to do during this run

    % trial sequence was generated in python -- see
    % make_expt_designs/make_video_task_design.py
    expt_design_path = fullfile(root,'expt_design','video_task', p.run_type);
    p.expt_design_file = fullfile(expt_design_path, sprintf('run%02d.json', p.run_num_overall));
    ti = jsondecode(fileread(p.expt_design_file));

    if p.debug
        p.num_trials = 5;
    else
        p.num_trials = 45;
    end

    p.is_fixation = strcmp(p.run_type, 'fixation');

    if p.is_fixation
        probe_field = 'is_event';
    else
        probe_field = 'is_question';
    end

    if p.debug
        % make sure a short debug run still includes at least one probe
        % (question or fixation-event) trial, by swapping the last kept
        % trial for the first probe trial in the full sequence (if it
        % isn't already included)
        keep_inds = 1:p.num_trials;
        first_probe_ind = find([ti.(probe_field)], 1, 'first');
        if ~isempty(first_probe_ind) && ~ismember(first_probe_ind, keep_inds)
            keep_inds(end) = first_probe_ind;
        end
        ti = ti(sort(keep_inds));
    else
        ti = ti(1:p.num_trials);
    end

    p.video_filename = {ti.video_filename}';
    p.correct_resp = [ti.correct_resp]';

    if p.is_fixation
        p.is_event = [ti.is_event]';
        p.event_onset_sec = [ti.event_onset_sec]';
        p.event_direction = {ti.event_direction}';
    else
        p.is_question = [ti.is_question]';
        p.question_text = {ti.question_text}';
        p.answer_left_text = {ti.answer_left_text}';
        p.answer_right_text = {ti.answer_right_text}';
        p.qa_source = {ti.qa_source}';
    end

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
    if p.scanner_laptop
        Screen('Preference', 'SkipSyncTests', 0);
    else
        % this is just for testing, when we skip the sync tests this can
        % mess up the timing. for real expt this should always be 0
        Screen('Preference', 'SkipSyncTests', 1);
    end
    AssertOpenGL;
    PsychJavaTrouble;

    if p.mac_use_external_display
        % highest-numbered screen is assumed to be the external monitor
        % (screen 0 is always the primary/built-in display in PTB)
        s = max(Screen('Screens'));
    else
        s = 0;
    end
    p.black = BlackIndex(s);
    p.white = WhiteIndex(s);
    Screen('Preference','VBLTimestampingMode',-1);
    multiSample=0;

    p.back_color = 77;   % round(0.3*255)

    if p.mac_use_external_display
        % [] opens a true fullscreen window at the display's native
        % resolution, rather than a fixed size that may not match it
        [w, p.srect] = Screen('OpenWindow', s, p.back_color, [], [],[],[],multiSample);
    else
        screenRect = [0 0 1920 1080];
        [w, p.srect] = Screen('OpenWindow', s, p.back_color, screenRect, [],[],[],multiSample);
    end
    HideCursor;

    Screen('BlendFunction', w, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);

    p.fps=Screen('FrameRate',w);
    p.ifi=Screen('GetFlipInterval', w);
    if p.fps==0
        p.fps=1/p.ifi;
    end

    if p.scanner_laptop
        p.refresh_rate=60;
        p.vdist_cm = 139; % nearer distance measure, from Eduardo (copied from featsynth template)
        p.screen_height_cm = 39.29;
    else
        % macbook for testing
        p.refresh_rate = 60;
        p.vdist_cm = 40;
        p.screen_height_cm = 29;
    end
    p.vis_angle = (2*atan2(p.screen_height_cm/2, p.vdist_cm))*(180/pi);

    if abs(p.fps-p.refresh_rate)>5
        Screen('CloseAll');
        disp('CHANGE YOUR REFRESH RATE')
        ListenChar(1);
        return;
    end

    HideCursor;
    Priority(MaxPriority(w));

    p.center_pix = [(p.srect(3) - p.srect(1))/2, (p.srect(4) - p.srect(2))/2];

    %% set some general stim params (visual angle units, converted to pixels below)

    p.fix_size_outer_deg = 0.25; % total radius
    p.fix_size_inner_deg = 0.20;
    p.fix_color_outer = [0.2,0.2,0.2]*255;
    p.fix_color_inner = [0.8,0.8,0.8]*255;

    p.stim_height_deg = 10; % video display height (clips are square, so width==height)

    p.text_color = p.white;
    p.instr_text_height_deg = 1.0;

    % question text box (appears above center, close to fixation). width
    % is capped at the video's width so wrapped lines never extend past
    % the image region. y_offset is set to the minimum that keeps even the
    % single longest question in the caption files (measured at this font
    % size) from overlapping fixation/the answer boxes below.
    p.question_text_width_deg = p.stim_height_deg;
    p.question_text_height_deg = 1.0;
    p.question_text_y_offset_deg = 1.35;

    % answer text boxes (appear below center, left/right, close to
    % fixation). the two boxes are sized/positioned to exactly split the
    % video's width (with a small central gap), so together they never
    % extend past the image region either. y_offset likewise set to the
    % measured minimum for the single longest answer.
    p.answer_gap_deg = 0.5;
    p.answer_text_width_deg = (p.stim_height_deg - p.answer_gap_deg)/2;
    p.answer_text_height_deg = 2.0;
    p.answer_text_x_offset_deg = (p.answer_gap_deg + p.answer_text_width_deg)/2;
    p.answer_text_y_offset_deg = 1.6;

    % approx size of text (used to set font size)
    p.text_height_deg = 0.50;

    % convert from degrees to pixel units (adds "_pix" fields to p)
    p = deg2pix(p);
    p.fix_size_inner_pix = ceil(p.fix_size_inner_pix);
    p.fix_size_outer_pix = ceil(p.fix_size_outer_pix);
    p.text_height_pix = round(p.text_height_pix);

    % rect for the question text (top-center)
    q_center = [p.center_pix(1), p.center_pix(2) - p.question_text_y_offset_pix];
    p.question_text_rect = [q_center(1)-p.question_text_width_pix/2, ...
        q_center(2)-p.question_text_height_pix/2, ...
        q_center(1)+p.question_text_width_pix/2, ...
        q_center(2)+p.question_text_height_pix/2];

    % rects for the answer text (bottom-left / bottom-right)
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

    %% keys
    KbName('UnifyKeyNames')

    if p.scanner_laptop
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

    % response each trial (NaN = no probe on this trial, 0 = missed response)
    p.response = nan(p.num_trials,1);
    p.resp_time_from_onset = nan(p.num_trials,1);
    p.resp_raw_all = [];

    % [video onset, video offset, probe onset, probe offset, iti onset, iti offset]
    % "probe" = question (events/setting) or fixation-contrast event (fixation)
    p.stim_flips = nan(p.num_trials,6);

    % number of movie frames dropped to keep playback in sync with
    % realtime, per trial (see Screen('PlayMovie', movie, 0, ...) below)
    p.dropped_frames = nan(p.num_trials,1);

    %% timing information

    p.video_time_sec = 3.0;     % nominal duration; actual is governed by the movie itself
    p.question_time_sec = 3.5;  % EASY TO CHANGE: fixed duration question+answers are shown

    % fixation-condition params (only used when p.run_type=='fixation')
    p.fix_contrast_change_amount = 0.30;  % EASY TO CHANGE: fraction to dim/brighten the fixation dot by
    p.fix_event_duration_sec = 0.4;       % EASY TO CHANGE: how long the contrast change stays visible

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

    %% START EXPERIMENT

    FlushEvents('keyDown');
    Screen(w,'TextFont','Arial');
    Screen(w,'TextSize', p.text_height_pix);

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

    instr_text = sprintf('Prepare for task.\n(%s)', p.run_type);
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
    KbReleaseWait();

    %% Fixation period before starting the stimuli

    FlushEvents('keyDown');
    draw_fixation(w, p);
    fix_start = Screen('Flip', w);

    while (GetSecs - fix_start) < p.start_fix_sec
        [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
        if resp_raw~=0
            p.resp_raw_all = [p.resp_raw_all; [resp_raw, 0, ts-p.start_exp_time, ts]];
        end
    end

    %% start trial loop

    for tt=1:p.num_trials

        %% Play the video

        moviename = fullfile(p.video_dir, p.video_filename{tt});
        [movie, ~, ~, vid_w, vid_h] = Screen('OpenMovie', w, moviename);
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
        current_pts = 0;   % presentation timestamp (sec into the movie) of current_tex

        % fixation-condition bookkeeping: does this trial have a contrast
        % change event, and when does it become visible/stop being
        % visible. "keep_checking" tracks whether we're still waiting for
        % the one response that matters this trial (a question answer, or
        % a fixation dim/bright report); probe_onset_time is the timestamp
        % RTs are measured from, set once the question/event actually
        % appears (isnan(probe_onset_time) itself serves as the "have we
        % triggered yet" latch, so no separate flag is needed).
        is_event_trial = p.is_fixation && p.is_event(tt);
        keep_checking = is_event_trial;
        probe_onset_time = NaN;

        while true
            % non-blocking poll (waitForImage=0): returns 0 if no new movie
            % frame is ready yet, -1 once the movie has ended, or a texture
            % handle if a new frame arrived. Polling non-blocking (rather
            % than waitForImage=1, which blocks until the movie's own next
            % frame) means this loop flips at the display's full refresh
            % rate regardless of the movie's frame rate (our clips are a
            % mix of 25/30fps, well below typical 60Hz), which matters for
            % both fixation-event onset timing and response-polling
            % resolution below -- redrawing the same texture is harmless
            % and lets the color-update/response-check logic run every
            % refresh instead of only every movie frame. 'pts' is the
            % presentation timestamp (sec into the movie) that frame
            % should be shown at, per the movie's own internal clock --
            % used below for event timing instead of our own elapsed-time
            % arithmetic, per Psychtoolbox's DetectionRTInVideoDemo.m.
            [new_tex, pts] = Screen('GetMovieImage', w, movie, 0);
            if new_tex == -1
                break; % movie has ended
            elseif new_tex > 0
                if current_tex > 0
                    Screen('Close', current_tex);
                end
                current_tex = new_tex;
                current_pts = pts;
            end

            if current_tex > 0
                Screen('DrawTexture', w, current_tex, [], frame_pos);
            end

            % default fixation colors; overridden below during a contrast-change event
            fix_color_outer_now = p.fix_color_outer;
            fix_color_inner_now = p.fix_color_inner;

            if is_event_trial && current_pts >= p.event_onset_sec(tt) && ...
                    (current_pts - p.event_onset_sec(tt)) < p.fix_event_duration_sec
                if strcmp(p.event_direction{tt}, 'dim')
                    fix_color_outer_now = p.fix_color_outer * (1 - p.fix_contrast_change_amount);
                    fix_color_inner_now = p.fix_color_inner * (1 - p.fix_contrast_change_amount);
                else % 'bright'
                    fix_color_outer_now = min(p.fix_color_outer * (1 + p.fix_contrast_change_amount), 255);
                    fix_color_inner_now = min(p.fix_color_inner * (1 + p.fix_contrast_change_amount), 255);
                end
            end

            Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, fix_color_outer_now, p.center_pix, 1);
            Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, fix_color_inner_now, p.center_pix, 1);
            Screen('DrawingFinished', w);
            [~, flip_time] = Screen('Flip', w);
            if first_frame && current_tex > 0
                video_onset = flip_time;
                first_frame = false;
            end
            if is_event_trial && isnan(probe_onset_time) && current_pts >= p.event_onset_sec(tt)
                probe_onset_time = flip_time;
                p.stim_flips(tt,3) = probe_onset_time;
            end

            [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
            if resp_in_set==-1; escape_response(OriginalCLUT); end

            if keep_checking && resp_in_set && ~isnan(probe_onset_time)
                p.response(tt) = resp_in_set;
                p.resp_time_from_onset(tt) = ts - probe_onset_time;
                keep_checking = 0;
            end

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
        if is_event_trial
            % contrast change reverts to normal at probe_onset_time + fix_event_duration_sec;
            % approximating the offset flip as video_offset here rather than tracking the
            % exact reversion frame
            p.stim_flips(tt,4) = video_offset;
        end

        %% Question trial (events/setting only; fixation has no separate post-video phase)

        if ~p.is_fixation && p.is_question(tt)

            keep_checking = 1;

            DrawFormattedText(w, p.question_text{tt}, 'center', 'center', ...
                p.text_color, p.question_wrapat, [], [], [], [], p.question_text_rect);

            left_text = sprintf('(1)\n%s', p.answer_left_text{tt});
            DrawFormattedText(w, left_text, 'center', 'center', ...
                p.text_color, p.answer_wrapat, [], [], [], [], p.answer_text_rect_l);

            right_text = sprintf('(2)\n%s', p.answer_right_text{tt});
            DrawFormattedText(w, right_text, 'center', 'center', ...
                p.text_color, p.answer_wrapat, [], [], [], [], p.answer_text_rect_r);

            Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, p.fix_color_outer, p.center_pix, 1);
            Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, p.fix_color_inner, p.center_pix, 1);
            Screen('DrawingFinished', w);
            probe_onset_time = Screen('Flip', w);
            p.stim_flips(tt,3) = probe_onset_time;

            while (GetSecs - probe_onset_time) < p.question_time_sec
                [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
                if resp_in_set==-1; escape_response(OriginalCLUT); end

                if keep_checking && resp_in_set
                    p.response(tt) = resp_in_set;
                    p.resp_time_from_onset(tt) = ts - probe_onset_time;
                    keep_checking = 0;
                end

                if resp_raw~=0
                    p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
                end
            end

            p.stim_flips(tt,4) = GetSecs;
        end

        %% ITI (blank, keep checking in case a probe response is still pending)

        draw_fixation(w, p);
        iti_onset = Screen('Flip', w);
        p.stim_flips(tt,5) = iti_onset;

        while (GetSecs - iti_onset) < p.iti_sec(tt)
            [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
            if resp_in_set==-1; escape_response(OriginalCLUT); end

            if keep_checking && resp_in_set && ~isnan(probe_onset_time)
                p.response(tt) = resp_in_set;
                p.resp_time_from_onset(tt) = ts - probe_onset_time;
                keep_checking = 0;
            end

            if resp_raw~=0
                p.resp_raw_all = [p.resp_raw_all; [resp_raw, tt, ts-p.start_exp_time, ts]];
            end
        end

        p.stim_flips(tt,6) = GetSecs;

        % if this trial had a probe (question or fixation event) and they
        % still haven't responded, mark it as a missed response.
        if keep_checking
            keep_checking = 0;
            p.response(tt) = 0;
        end

    end

    %% finish experiment

    % accuracy, computed only over the probe trials (questions, or
    % fixation-contrast events, depending on run type)
    if p.is_fixation
        ptrials = find(p.is_event==1);
    else
        ptrials = find(p.is_question==1);
    end
    p.accuracy = mean(p.response(ptrials)==p.correct_resp(ptrials));

    draw_fixation(w, p);
    end_fix_start = Screen('Flip', w);

    while (GetSecs - end_fix_start) < p.end_fix_sec
        [resp_raw, resp_in_set, ts] = check_for_resp(p.keys,p.escape);
        if resp_in_set==-1; escape_response(OriginalCLUT); end
        if resp_raw~=0
            p.resp_raw_all = [p.resp_raw_all; [resp_raw, 0, ts-p.start_exp_time, ts]];
        end
    end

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
    fprintf('Accuracy on probe trials is %.2f percent\n', p.accuracy * 100);
    fprintf('Number of probe trials missed: %d/%d\n', ...
        sum(p.response(ptrials)==0), length(ptrials));

    InstrText = ['Run finished!' '\n\n'...
                sprintf('Accuracy is %.2f percent', p.accuracy*100)];

    DrawFormattedText(w, InstrText, 'center', 'center', p.white);
    Screen('DrawingFinished', w);
    Screen('Flip', w);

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
