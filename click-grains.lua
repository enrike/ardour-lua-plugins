-- SPDX-FileCopyrightText: 2026 ixi-audio.net
-- SPDX-License-Identifier: GPL-2.0-or-later

ardour {
	["type"]    = "dsp",
	name        = "Click Grains (Lua)",
	category    = "Dynamics",
	license     = "GPLv2+",
	author      = "ixi-audio.net",
	description = [[Chops sound into tiny high-frequency clicks. Everything below the cut-off is removed, and only a few milliseconds are let through each time the sound suddenly jumps up. The rest is silence.]]
}

-- How it works
--
--   1. A 48 dB/oct high-pass removes the body of the voice.
--   2. A detector compares the current peak with the recent level. A sudden
--      jump starts a grain; steady sound (a long "s", a vowel) does not. Peaks
--      are held for 15 ms, longer than one cycle of a deep voice, so the
--      pulses inside a vowel do not count as jumps.
--   3. Each grain is a short burst of the high-passed signal with a fade-out.
--      A new one can only start after the gap, and only once the previous
--      jump is over, so a long "s" becomes a single tick.

function dsp_ioconfig ()
	return { { audio_in = -1, audio_out = -1 } } -- mono, stereo, etc.
end

-- control indices, in the same order as dsp_params ()
local P_FREQ, P_THRESH, P_SENS, P_LENGTH, P_GAP, P_GAIN, P_ENABLE = 1, 2, 3, 4, 5, 6, 7

function dsp_params ()
	return
	{
		{ ["type"] = "input", name = "Frequency", min = 1000, max = 16000, default = 6000, unit = "Hz", logarithmic = true,
			doc = "Everything below this is removed. Higher = less voice, thinner clicks" },
		{ ["type"] = "input", name = "Threshold", min = -80, max = 0, default = -50, unit = "dB",
			doc = "High-frequency sound quieter than this never makes a grain. Raise it to ignore background noise" },
		{ ["type"] = "input", name = "Sensitivity (%)", min = 0, max = 100, default = 50,
			doc = "How small a jump in level is enough to start a grain. Higher = more grains" },
		{ ["type"] = "input", name = "Length (ms)", min = 1, max = 50, default = 8, logarithmic = true,
			doc = "Duration of each grain" },
		{ ["type"] = "input", name = "Min Gap (ms)", min = 0, max = 500, default = 60,
			doc = "Shortest silence between two grains. Longer = fewer grains and less speech rhythm" },
		{ ["type"] = "input", name = "Output Gain", min = -12, max = 36, default = 12, unit = "dB" },
		{ ["type"] = "input", name = "Enable", min = 0, max = 1, default = 1, bypass = true, toggled = true },
	}
end

local MAX_BLOCK = 4096 -- most samples handled in one pass
local FREQ_STEP = 64   -- samples between filter updates while the frequency moves
local BUTTER_Q  = { 0.50980, 0.60134, 0.89998, 2.56292 } -- 8th order Butterworth

local rate  = 48000
local chunk = 16    -- samples per detector step (~1/3 ms)
local chn   = 0
local mem   = nil   -- scratch memory, one block per channel
local hp    = {}    -- hp[channel][stage]

local freq  = 0     -- current (smoothed) frequency, 0 = not initialised
local held  = 0     -- current peak, held for a moment
local hold_left = 0 -- samples until the held peak is released
local level = 0     -- recent level: follows the held peak, but slower
local armed = true  -- false until the jump that started the last grain is over
local age   = math.maxinteger // 2 -- samples since the last grain started
local len   = 1     -- length of the last grain [samples]
local dry, wet = 0, 1 -- output = dry * input + wet * grains
local wet_goal, wet_step = 1, 0

function dsp_init (r)
	rate = r
	while chunk * 3000 < rate do chunk = chunk * 2 end
end

function dsp_configure (ins, outs)
	assert (ins:n_audio () == outs:n_audio ())
	chn = ins:n_audio ()
	mem = ARDOUR.DSP.DspShm (MAX_BLOCK * math.max (1, chn))
	hp = {}
	for c = 1, chn do
		hp[c] = {}
		for k = 1, #BUTTER_Q do
			hp[c][k] = ARDOUR.DSP.Biquad (rate)
		end
	end
	freq, held, hold_left, level, armed, age = 0, 0, 0, 0, true, math.maxinteger // 2
	collectgarbage ()
end

local function clamp (x, lo, hi)
	return math.max (lo, math.min (hi, x))
end

local function set_freq (f)
	freq = f
	for c = 1, chn do
		for k, q in ipairs (BUTTER_Q) do
			hp[c][k]:compute (ARDOUR.DSP.BiquadType.HighPass, f, q, 0)
		end
	end
end

function dsp_run (ins, outs, n_samples)
	assert (#ins == chn)
	local ctrl = CtrlPorts:array ()

	local f_target = clamp (ctrl[P_FREQ], 20, 0.45 * rate)
	local thresh   = 10 ^ (0.05 * ctrl[P_THRESH])
	local jump     = 10 ^ (0.05 * (18 - 0.15 * clamp (ctrl[P_SENS], 0, 100))) -- 18 .. 3 dB
	local new_len  = math.max (chunk, math.floor (clamp (ctrl[P_LENGTH], 1, 50) * 0.001 * rate))
	local gap      = math.max (0, ctrl[P_GAP]) * 0.001 * rate
	local enabled  = ctrl[P_ENABLE] > 0

	local dry_t = enabled and 0 or 1
	local wet_t = enabled and 10 ^ (0.05 * clamp (ctrl[P_GAIN], -12, 36)) or 0

	if freq == 0 then -- first run: no transitions
		set_freq (f_target)
		dry, wet, wet_goal = dry_t, wet_t, wet_t
	end

	local fade = 1 / (0.01 * rate) -- 10 ms fade when a control changes
	if wet_t ~= wet_goal then
		wet_goal = wet_t
		wet_step = math.abs (wet_t - wet) * fade
	end

	local hold_time = 0.015 * rate
	local coef_held = math.exp (-chunk / (0.004 * rate)) -- release of the held peak
	local coef_up   = math.exp (-chunk / (0.008 * rate)) -- level follows up in 8 ms
	local coef_down = math.exp (-chunk / (0.030 * rate)) -- and down in 30 ms
	local attack    = chunk // 2 -- fade-in of a grain
	local pos       = 0

	while pos < n_samples do
		local n = math.min (n_samples - pos, MAX_BLOCK)

		if freq ~= f_target then
			n = math.min (n, FREQ_STEP)
			local f = freq + (f_target - freq) * (1 - math.exp (-n / (0.01 * rate)))
			if math.abs (f - f_target) < 1 then f = f_target end
			set_freq (f)
		end

		local only_grains = dry == 0 and dry_t == 0
		local y, h, peak = {}, {}, {}
		for c = 1, chn do
			local src = ins[c]:offset (pos)
			local dst = outs[c]:offset (pos)
			local hm  = mem:to_float (MAX_BLOCK * (c - 1))
			ARDOUR.DSP.copy_vector (hm, src, n)
			for k = 1, #BUTTER_Q do
				hp[c][k]:run (hm, n)
			end

			-- one detector for all channels keeps the stereo image
			local i = 1
			for o = 0, n - 1, chunk do
				peak[i] = ARDOUR.DSP.compute_peak (hm:offset (o), math.min (chunk, n - o), peak[i] or 0)
				i = i + 1
			end

			if only_grains then
				ARDOUR.DSP.memset (dst, 0, n)
			elseif ins[c] ~= outs[c] then
				ARDOUR.DSP.copy_vector (dst, src, n)
			end
			y[c] = dst:array ()
			h[c] = hm:array ()
		end

		local i = 1
		for o = 0, n - 1, chunk do
			local m = math.min (chunk, n - o)
			local p = peak[i]
			i = i + 1

			-- detector
			local part = m / chunk
			if p >= held then
				held, hold_left = p, hold_time
			elseif hold_left > 0 then
				hold_left = hold_left - m
			else
				held = p + (held - p) * coef_held ^ part
			end
			if held > level * jump then
				if armed and p == held and p > thresh and age >= len + gap then
					armed, age, len = false, 0, new_len
				end
			else
				armed = true
			end
			level = held + (level - held) * (held > level and coef_up or coef_down) ^ part
			if level < 1e-9 then level = 0 end

			local dry1 = dry + clamp (dry_t - dry, -fade * m, fade * m)
			local wet1 = wet + clamp (wet_t - wet, -wet_step * m, wet_step * m)

			-- idle chunks are already correct: silence, or the input when disabled
			local grain = age < len and (wet ~= 0 or wet1 ~= 0)
			if grain or not (only_grains or (dry == 1 and dry1 == 1)) then
				local dd, dw = (dry1 - dry) / m, (wet1 - wet) / m
				local hold = len // 2
				for c = 1, chn do
					local yc, hc = y[c], h[c]
					local d, w, a = dry, wet, age
					for s = o + 1, o + m do
						d = d + dd
						w = w + dw
						a = a + 1
						local env = 0
						if a < len then
							env = a > hold and (len - a) / (len - hold) or 1
							if a < attack then env = env * a / attack end
						end
						yc[s] = d * yc[s] + w * env * hc[s]
					end
				end
			end
			age = age + m
			dry, wet = dry1, wet1
		end

		pos = pos + n
	end
end
