-- SPDX-FileCopyrightText: 2026 ixi-audio.net
-- SPDX-License-Identifier: GPL-2.0-or-later

ardour {
	["type"]    = "dsp",
	name        = "Inverse Gate (Lua)",
	category    = "Dynamics",
	license     = "GPLv2+",
	author      = "ixi-audio.net",
	description = [[The opposite of a noise gate: mutes the words and lets you hear only what is between them, such as breaths, room tone and background noise.]]
}

-- How it works
--
--   1. The sound is loud (a word) when its peak is above the threshold.
--   2. The output is delayed by a fixed 50 ms, so the gate can close shortly
--      before a word starts. Ardour compensates for this latency.
--   3. After a word the gate stays closed for the hold time, then fades in.
--
-- The gate is always fully closed when something above the threshold comes
-- out, so the output can not get louder than threshold + gain. The gain is
-- capped to keep that sum at or below 0 dBFS.

function dsp_ioconfig ()
	return { { audio_in = -1, audio_out = -1 } } -- mono, stereo, etc.
end

-- control indices, in the same order as dsp_params ()
local P_THRESH, P_LOOK, P_HOLD, P_FADE, P_GAIN, P_ENABLE, P_METER = 1, 2, 3, 4, 5, 6, 7

function dsp_params ()
	return
	{
		{ ["type"] = "input", name = "Threshold", min = -80, max = 0, default = -40, unit = "dB",
			doc = "Anything louder than this is muted. Set it above the background noise and below the voice" },
		{ ["type"] = "input", name = "Lookahead (ms)", min = 1, max = 50, default = 20,
			doc = "How long before a word the gate closes. Raise it if you hear the start of words" },
		{ ["type"] = "input", name = "Hold (ms)", min = 0, max = 1000, default = 100,
			doc = "How long to wait after a word before opening. Raise it if you hear the end of words, or to skip short gaps" },
		{ ["type"] = "input", name = "Fade (ms)", min = 1, max = 100, default = 10, logarithmic = true,
			doc = "Fade time when opening and closing. Closing is never slower than the lookahead" },
		{ ["type"] = "input", name = "Output Gain", min = 0, max = 60, default = 20, unit = "dB",
			doc = "Boosts what is left. Capped so that Threshold + Output Gain never exceeds 0 dB" },
		{ ["type"] = "input", name = "Enable", min = 0, max = 1, default = 1, bypass = true, toggled = true },
		{ ["type"] = "output", name = "Input Level (dB)", min = -80, max = 0 },
	}
end

local MAX_BLOCK  = 4096 -- most samples handled in one pass
local FLAGS      = 256  -- size of the ring of loud/quiet flags [chunks]
local HYSTERESIS = 10 ^ (-3 / 20) -- a word ends 3 dB below the threshold

local rate    = 48000
local chunk   = 16      -- samples per detector step (~1/3 ms)
local look_max = 150    -- 50 ms [chunks]
local latency = 2416    -- look_max plus the chunk being measured [samples]
local chn     = 0
local ring    = nil     -- delay line, ring_len samples per channel
local ring_len = 0
local wpos    = 0       -- write position in the delay line

local flags   = {}      -- flags[chunk % FLAGS] = was that chunk loud?
local count   = 0       -- finished chunks
local seen    = 0       -- flags already acted upon
local closed_until = 0  -- last chunk that has to stay muted
local loud    = false
local peak    = 0       -- peak of the unfinished chunk
local phase   = 0       -- samples in the unfinished chunk

local gate    = 0       -- 0 = closed, 1 = open
local dry, wet = 0, 1   -- output = delayed input * (dry + wet * gate)
local wet_goal, wet_step = 1, 0
local factor, slope = 0, 0 -- current gain and its change per sample
local cap, cap_left = -math.huge, 0 -- threshold that limits the gain [dB]
local fresh   = true

function dsp_init (r)
	rate = r
	while chunk * 3000 < rate do chunk = chunk * 2 end
	look_max = math.ceil (0.05 * rate / chunk)
	latency  = (look_max + 1) * chunk
end

function dsp_latency ()
	return latency
end

function dsp_configure (ins, outs)
	assert (ins:n_audio () == outs:n_audio ())
	chn      = ins:n_audio ()
	ring_len = latency + MAX_BLOCK
	ring     = ARDOUR.DSP.DspShm (ring_len * math.max (1, chn))
	ring:clear ()
	for i = 0, FLAGS - 1 do flags[i] = false end
	wpos, count, seen, closed_until = 0, 0, 0, 0
	loud, peak, phase, gate, factor, slope = false, 0, 0, 0, 0, 0
	fresh, cap = true, -math.huge
	collectgarbage ()
end

local function clamp (x, lo, hi)
	return math.max (lo, math.min (hi, x))
end

function dsp_run (ins, outs, n_samples)
	assert (#ins == chn)
	local ctrl = CtrlPorts:array ()

	local thresh_db = clamp (ctrl[P_THRESH], -80, 0)
	local thresh    = 10 ^ (0.05 * thresh_db)
	local look      = clamp (math.floor (ctrl[P_LOOK] * 0.001 * rate / chunk + 0.5), 1, look_max)
	local hold      = math.ceil (math.max (0, ctrl[P_HOLD]) * 0.001 * rate / chunk)
	local fade      = math.max (1, ctrl[P_FADE] * 0.001 * rate / chunk)
	local step_up   = 1 / fade
	local step_down = 1 / math.min (fade, look)
	local enabled   = ctrl[P_ENABLE] > 0

	-- what is still in the delay line was let through by the old threshold
	if thresh_db >= cap or cap_left <= 0 then
		cap, cap_left = thresh_db, latency
	else
		cap_left = cap_left - n_samples
	end

	local dry_t = enabled and 0 or 1
	local wet_t = enabled and 10 ^ (0.05 * clamp (ctrl[P_GAIN], 0, -cap)) or 0
	local smooth = chunk / (0.01 * rate) -- 10 ms when a control changes
	if fresh then
		dry, wet, wet_goal, factor, fresh = dry_t, wet_t, wet_t, dry_t, false
	end
	if wet_t ~= wet_goal then
		wet_goal = wet_t
		wet_step = math.abs (wet_t - wet) * smooth
	end

	local level = 0
	local pos   = 0

	while pos < n_samples do
		local n  = math.min (n_samples - pos, MAX_BLOCK)
		local n1 = math.min (n, ring_len - wpos) -- part before the write wraps
		local rpos = (wpos - latency) % ring_len
		local r1 = math.min (n, ring_len - rpos) -- part before the read wraps
		local src, dst, y = {}, {}, {}

		-- store all channels first, then replace the output with the delayed input
		for c = 1, chn do
			local base = ring_len * (c - 1)
			src[c] = ring:to_float (base) -- channel's delay line
			ARDOUR.DSP.copy_vector (ring:to_float (base + wpos), ins[c]:offset (pos), n1)
			if n > n1 then
				ARDOUR.DSP.copy_vector (src[c], ins[c]:offset (pos + n1), n - n1)
			end
		end
		for c = 1, chn do
			local base = ring_len * (c - 1)
			dst[c] = outs[c]:offset (pos)
			ARDOUR.DSP.copy_vector (dst[c], ring:to_float (base + rpos), r1)
			if n > r1 then
				ARDOUR.DSP.copy_vector (dst[c]:offset (r1), src[c], n - r1)
			end
			y[c] = dst[c]:array ()
		end

		local o = 0
		while o < n do
			if phase == 0 then
				-- act on every flag that has come within the lookahead
				while seen < count - (look_max - look) do
					seen = seen + 1
					if flags[seen % FLAGS] then
						closed_until = math.max (closed_until, seen + look_max + 1 + hold)
					end
				end
				if count + 1 <= closed_until then
					gate = gate - step_down
					if gate < 1e-6 then gate = 0 end
				else
					gate = math.min (1, gate + step_up)
				end
				dry = dry + clamp (dry_t - dry, -smooth, smooth)
				wet = wet + clamp (wet_t - wet, -wet_step, wet_step)
				local goal = dry + wet * gate
				slope = (goal - factor) / chunk
			end

			local m = math.min (chunk - phase, n - o)

			-- measure the input; it comes out later
			local w = (wpos + o) % ring_len
			local m1 = math.min (m, ring_len - w)
			for c = 1, chn do
				peak = ARDOUR.DSP.compute_peak (src[c]:offset (w), m1, peak)
				if m > m1 then
					peak = ARDOUR.DSP.compute_peak (src[c], m - m1, peak)
				end
			end

			-- apply the gain
			if slope ~= 0 then
				for c = 1, chn do
					local yc, f = y[c], factor
					for s = o + 1, o + m do
						f = f + slope
						yc[s] = yc[s] * f
					end
				end
				factor = factor + slope * m
			elseif factor == 0 then
				for c = 1, chn do ARDOUR.DSP.memset (dst[c]:offset (o), 0, m) end
			elseif factor ~= 1 then
				for c = 1, chn do ARDOUR.DSP.apply_gain_to_buffer (dst[c]:offset (o), m, factor) end
			end

			phase = phase + m
			o = o + m
			if phase == chunk then
				phase = 0
				factor = dry + wet * gate -- no rounding drift
				count = count + 1
				loud = peak > (loud and thresh * HYSTERESIS or thresh)
				flags[count % FLAGS] = loud
				if peak > level then level = peak end
				peak = 0
			end
		end

		wpos = (wpos + n) % ring_len
		pos = pos + n
	end

	ctrl[P_METER] = level > 1e-4 and 20 * math.log (level, 10) or -80
end
