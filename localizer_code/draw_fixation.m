function draw_fixation(w, p)
% draws the two-tone fixation dot at screen center. does not flip.

Screen('DrawDots', w, [0,0], p.fix_size_outer_pix, p.fix_color_outer, p.center_pix, 1);
Screen('DrawDots', w, [0,0], p.fix_size_inner_pix, p.fix_color_inner, p.center_pix, 1);
Screen('DrawingFinished', w);

end
