function vals = my_logspace_new(start, stop, b, n)
%MY_LOGSPACE_NEW Create n values between start and stop whose spacing is controlled by b.
%   b close to 1  -> nearly linear spacing
%   b > 1         -> points bunch up near 'start' (classic log-like feel)
%   0 < b < 1     -> points bunch up near 'stop'
%   Endpoints are always exactly start and stop, for any b.

    t = linspace(0, 1, n);

    if abs(b - 1) < 1e-8
        warped = t;  % avoid divide-by-zero; linear fallback
    else
        warped = (b.^t - 1) / (b - 1);
    end

    vals = start + (stop - start) * warped;

end