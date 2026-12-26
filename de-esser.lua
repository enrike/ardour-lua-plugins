-- SPDX-FileCopyrightText: 2026 ixi-audio.net
-- SPDX-License-Identifier: GPL-2.0-or-later

ardour {
	["type"]    = "dsp",
	name        = "De-esser (Lua)",
	category    = "Dynamics",
	license     = "GPLv2+",
	author      = "ixi-audio.net",
	description = [[Split-band de-esser: attenuates sibilance only when it occurs, and only in the high frequencies. Enable "Listen to Removed" to hear only what is being removed.]]
}

-- How it works
--
--   removed = (1 - g) * high-pass + (1 - sqrt (g)) * band-pass
--   output  = input - removed              (normal)
--   output  = removed * Listen Gain        ("Listen to Removed" enabled)
--
-- g is the gain (0..1) chosen by the detector. With both filters at the same
-- frequency and Q = 0.707, "input - removed" is a high shelf without any
-- boost, which dips by g whenever there is sibilance. Since the removed part is
-- computed on its own, normal + removed = original (with Listen Gain at 0 dB).

function dsp_ioconfig ()
	return { { audio_in = -1, audio_out = -1 } } -- mono, stereo, etc.
end

-- control indices, in the same order as dsp_params ()
local P_FREQ, P_THRESH, P_RATIO, P_RANGE, P_ATTACK, P_RELEASE, P_LISTEN, P_LGAIN, P_ENABLE, P_METER = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10

function dsp_params ()
	return
	{
		{ ["type"] = "input", name = "Frequency", min = 2000, max = 12000, default = 5500, unit = "Hz", logarithmic = true,
			doc = "Sibilance is detected and attenuated above this frequency" },
		{ ["type"] = "input", name = "Threshold", min = -60, max = 0, default = -30, unit = "dB",
			doc = "High-frequency level above which reduction starts. Lower = removes more" },
		{ ["type"] = "input", name = "Ratio", min = 1, max = 20, default = 4, logarithmic = true,
			doc = "How strongly anything above the threshold is attenuated" },
		{ ["type"] = "input", name = "Max Reduction", min = 0, max = 24, default = 10, unit = "dB",
			doc = "Attenuation limit, to keep the voice from sounding lispy" },
		{ ["type"] = "input", name = "Attack (ms)", min = 0.2, max = 20, default = 1, logarithmic = true },
		{ ["type"] = "input", name = "Release (ms)", min = 10, max = 300, default = 50, logarithmic = true },
		{ ["type"] = "input", name = "Listen to Removed", min = 0, max = 1, default = 0, toggled = true,
			doc = "Inverts the output: only the removed part is heard" },
		{ ["type"] = "input", name = "Listen Gain", min = 0, max = 36, default = 0, unit = "dB",
			doc = "Boosts the removed part while listening to it. Does not affect the normal output" },
		{ ["type"] = "input", name = "Enable", min = 0, max = 1, default = 1, bypass = true, toggled = true },
		{ ["type"] = "output", name = "Reduction (dB)", min = -24, max = 0 },
	}
end

local MAX_BLOCK = 4096 -- most samples handled in one pass
local FREQ_STEP = 64   -- samples between filter updates while the frequency moves
local KNEE      = 6    -- soft knee [dB]
local Q         = math.sqrt (0.5)

local rate  = 48000
local chunk = 16    -- samples per detector step (~1/3 ms)
local chn   = 0
local mem   = nil   -- scratch memory: hp and bp per channel, plus the detector
local hp, bp, det = {}, {}, {}

local freq = 0      -- current (smoothed) frequency, 0 = not initialised
local gr   = 0      -- current reduction [dB], >= 0
local u, v = 0, 0   -- current weight of high-pass and band-pass in "removed"
local dry, wet = 1, -1 -- output = dry * input + wet * removed
local wet_goal, wet_step = -1, 0 -- target of wet and its change per sample

function dsp_init (r)
	rate = r
	while chunk * 3000 < rate do chunk = chunk * 2 end
end

function dsp_configure (ins, outs)
	assert (ins:n_audio () == outs:n_audio ())
	chn = ins:n_audio ()
	mem = ARDOUR.DSP.DspShm (MAX_BLOCK * (2 * chn + 1))
	hp, bp, det = {}, {}, {}
	for c = 1, chn do
		hp[c]  = ARDOUR.DSP.Biquad (rate)
		bp[c]  = ARDOUR.DSP.Biquad (rate)
		det[c] = ARDOUR.DSP.Biquad (rate)
	end
	freq, gr, u, v = 0, 0, 0, 0
	collectgarbage ()
end

local function clamp (x, lo, hi)
	return math.max (lo, math.min (hi, x))
end

local function set_freq (f)
	freq = f
	for c = 1, chn do
		hp[c]:compute  (ARDOUR.DSP.BiquadType.HighPass,    f, Q, 0)
		bp[c]:compute  (ARDOUR.DSP.BiquadType.BandPass0dB, f, Q, 0)
		det[c]:compute (ARDOUR.DSP.BiquadType.HighPass,    f, Q, 0)
	end
end

-- wanted reduction [dB] for a given high-frequency peak level
local function wanted_reduction (peak, thresh, slope, range)
	if peak < 1e-6 then return 0 end
	local over = 20 * math.log (peak, 10) - thresh
	if over <= -KNEE / 2 then return 0 end
	if over < KNEE / 2 then
		over = (over + KNEE / 2) ^ 2 / (2 * KNEE)
	end
	return math.min (range, over * slope)
end

function dsp_run (ins, outs, n_samples)
	assert (#ins == chn)
	local ctrl = CtrlPorts:array ()

	local f_target = clamp (ctrl[P_FREQ], 20, 0.45 * rate)
	local thresh   = ctrl[P_THRESH]
	local slope    = 1 - 1 / math.max (1, ctrl[P_RATIO])
	local range    = math.max (0, ctrl[P_RANGE])
	local tau_a    = math.max (0.05, ctrl[P_ATTACK])  * 0.001 * rate
	local tau_r    = math.max (1,    ctrl[P_RELEASE]) * 0.001 * rate
	local enabled  = ctrl[P_ENABLE] > 0
	local listen   = ctrl[P_LISTEN] > 0

	-- wanted output mix
	local dry_t, wet_t = 1, -1
	if not enabled then
		dry_t, wet_t = 1, 0
	elseif listen then
		dry_t, wet_t = 0, 10 ^ (0.05 * clamp (ctrl[P_LGAIN], 0, 36))
	end

	if freq == 0 then -- first run: no transitions
		set_freq (f_target)
		dry, wet, wet_goal = dry_t, wet_t, wet_t
	end

	local coef_a = math.exp (-chunk / tau_a)
	local coef_r = math.exp (-chunk / tau_r)
	local fade   = 1 / (0.01 * rate) -- 10 ms fade when a control changes
	if wet_t ~= wet_goal then -- same duration whatever the gain
		wet_goal = wet_t
		wet_step = math.abs (wet_t - wet) * fade
	end
	local max_gr = 0
	local pos    = 0

	while pos < n_samples do
		local n = math.min (n_samples - pos, MAX_BLOCK)

		if freq ~= f_target then
			n = math.min (n, FREQ_STEP)
			local f = freq + (f_target - freq) * (1 - math.exp (-n / (0.01 * rate)))
			if math.abs (f - f_target) < 1 then f = f_target end
			set_freq (f)
		end

		-- filters (in C++, block-wise)
		local y, h, b, d = {}, {}, {}, {}
		for c = 1, chn do
			local src = ins[c]:offset (pos)
			local dst = outs[c]:offset (pos)
			local hm  = mem:to_float (MAX_BLOCK * (2 * c - 2))
			local bm  = mem:to_float (MAX_BLOCK * (2 * c - 1))
			local dm  = mem:to_float (MAX_BLOCK * 2 * chn)
			ARDOUR.DSP.copy_vector (hm, src, n)
			ARDOUR.DSP.copy_vector (bm, src, n)
			hp[c]:run (hm, n)
			bp[c]:run (bm, n)

			-- detector: a second high-pass (24 dB/oct total), to ignore vowels.
			-- One detector for all channels keeps the stereo image.
			ARDOUR.DSP.copy_vector (dm, hm, n)
			det[c]:run (dm, n)
			local i = 1
			for o = 0, n - 1, chunk do
				d[i] = ARDOUR.DSP.compute_peak (dm:offset (o), math.min (chunk, n - o), d[i] or 0)
				i = i + 1
			end

			if ins[c] ~= outs[c] then
				ARDOUR.DSP.copy_vector (dst, src, n)
			end
			y[c] = dst:array ()
			h[c] = hm:array ()
			b[c] = bm:array ()
		end

		local i = 1
		for o = 0, n - 1, chunk do
			local m = math.min (chunk, n - o)

			-- reduction envelope
			local want = wanted_reduction (d[i], thresh, slope, range)
			i = i + 1
			local k = want > gr and coef_a or coef_r
			if m ~= chunk then k = k ^ (m / chunk) end
			gr = want + (gr - want) * k
			if gr < 0.001 then gr = 0 end
			if gr > max_gr then max_gr = gr end

			local u1  = 1 - 10 ^ (-0.05 * gr)
			local v1  = 1 - 10 ^ (-0.025 * gr)
			local dry1 = dry + clamp (dry_t - dry, -fade * m, fade * m)
			local wet1 = wet + clamp (wet_t - wet, -wet_step * m, wet_step * m)

			-- with nothing to remove, the output already is the input
			if dry ~= 1 or dry1 ~= 1 or ((u ~= 0 or u1 ~= 0) and (wet ~= 0 or wet1 ~= 0)) then
				local du, dv = (u1 - u) / m, (v1 - v) / m
				local dd, dw = (dry1 - dry) / m, (wet1 - wet) / m
				for c = 1, chn do
					local yc, hc, bc = y[c], h[c], b[c]
					local uu, vv, dr, we = u, v, dry, wet
					for s = o + 1, o + m do
						uu = uu + du
						vv = vv + dv
						dr = dr + dd
						we = we + dw
						yc[s] = dr * yc[s] + we * (uu * hc[s] + vv * bc[s])
					end
				end
			end
			u, v, dry, wet = u1, v1, dry1, wet1
		end

		pos = pos + n
	end

	ctrl[P_METER] = enabled and -max_gr or 0
end
