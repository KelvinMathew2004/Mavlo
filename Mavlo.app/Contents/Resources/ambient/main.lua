-- Defuse ambient widescreen glow controller for mpv.
-- Computes letterbox/pillarbox padding from the cropped video and window aspect
-- ratios, generates ambient.glsl with live brightness/spread values, and keeps
-- keepaspect safely enabled if the shader cannot load.

local mp = require("mp")
local options = require("mp.options")

-- Configurable via --script-opts=ambient-enabled=yes,ambient-brightness=0.75,ambient-spread=0.95
local opts = {
enabled = true,
brightness = 0.75,
spread = 0.95,
}
options.read_options(opts, "ambient")

local script_dir = mp.get_script_directory() or ""
local template_path = script_dir .. "/ambient.glsl"
local template_source = nil

-- Alternate between two temp shader paths so mpv reloads GLSL updates cleanly.
local tmp_dir = os.getenv("TMPDIR") or "/tmp"
if tmp_dir:sub(-1) == "/" then
tmp_dir = tmp_dir:sub(1, -2)
end
local pid = tostring(mp.get_property_number("pid") or 0)
local shader_slots = {
tmp_dir .. "/defuse-ambient-" .. pid .. "-a.glsl",
tmp_dir .. "/defuse-ambient-" .. pid .. "-b.glsl",
}
local slot_index = 1
local active_shader = nil
local last_key = nil
local pending_timer = nil

local function clamp(value, lo, hi)
if value < lo then return lo end
if value > hi then return hi end
return value
end

local function load_template()
if template_source then
return template_source
end
local f = io.open(template_path, "r")
if not f then
mp.msg.error("ambient: could not open shader template at " .. template_path)
return nil
end
template_source = f:read("*a")
f:close()
return template_source
end

local function video_aspect()
local vp = mp.get_property_native("video-out-params")
if not vp then return nil end
local dw = tonumber(vp.dw)
local dh = tonumber(vp.dh)
if dw and dh and dw > 0 and dh > 0 then
return dw / dh
end
local aspect = tonumber(vp.aspect)
if aspect and aspect > 0.2 then
return aspect
end
local w = tonumber(vp.w)
local h = tonumber(vp.h)
local par = tonumber(vp.par) or 1.0
if par <= 0 then par = 1.0 end
if w and h and w > 0 and h > 0 then
return (w * par) / h
end
return nil
end

local function window_aspect()
local dim = mp.get_property_native("osd-dimensions")
if dim and dim.w and dim.h and dim.w > 0 and dim.h > 0 then
return dim.w / dim.h
end
local w = mp.get_property_number("osd-width")
local h = mp.get_property_number("osd-height")
if w and h and w > 0 and h > 0 then
return w / h
end
return nil
end

local function disable_shader()
if active_shader then
mp.set_property_native("glsl-shaders", {})
active_shader = nil
end
last_key = nil
mp.set_property("keepaspect", "yes")
end

local function update()
pending_timer = nil

if not opts.enabled then
    disable_shader()
    return
end

local va = video_aspect()
local wa = window_aspect()
if not va or not wa or va <= 0 or wa <= 0 then
    return
end

-- Calculate normalized edge padding needed to preserve the video's true
-- aspect ratio while keepaspect=no fills the shader output texture.
local pad_x = 0.0
local pad_y = 0.0
if va > wa * 1.005 then
    pad_y = clamp((1.0 - (wa / va)) * 0.5, 0.0, 0.45)
elseif wa > va * 1.005 then
    pad_x = clamp((1.0 - (va / wa)) * 0.5, 0.0, 0.45)
end

if pad_x < 0.002 and pad_y < 0.002 then
    disable_shader()
    return
end

local brightness = clamp(tonumber(opts.brightness) or 0.75, 0.0, 2.0)
local spread = clamp(tonumber(opts.spread) or 0.95, 0.15, 2.0)
local key = string.format("%.4f:%.4f:%.3f:%.3f", pad_x, pad_y, brightness, spread)
if key == last_key and active_shader then
    return
end

local src = load_template()
if not src then
    disable_shader()
    return
end

local compiled = src
    :gsub("(#define%s+PAD_X%s+)[^\n]+", "%1" .. string.format("%.6f", pad_x))
    :gsub("(#define%s+PAD_Y%s+)[^\n]+", "%1" .. string.format("%.6f", pad_y))
    :gsub("(#define%s+BRIGHTNESS%s+)[^\n]+", "%1" .. string.format("%.4f", brightness))
    :gsub("(#define%s+SPREAD%s+)[^\n]+", "%1" .. string.format("%.4f", spread))
    :gsub("__PAD_X__", string.format("%.6f", pad_x))
    :gsub("__PAD_Y__", string.format("%.6f", pad_y))
    :gsub("__BRIGHTNESS__", string.format("%.4f", brightness))
    :gsub("__SPREAD__", string.format("%.4f", spread))

slot_index = (slot_index == 1) and 2 or 1
local next_shader = shader_slots[slot_index]
local out = io.open(next_shader, "w")
if not out then
    mp.msg.error("ambient: failed to write generated shader to " .. next_shader)
    disable_shader()
    return
end
out:write(compiled)
out:close()

-- Apply the GLSL shader atomically before disabling keepaspect so video can
-- never end up stretched if shader assignment fails.
local ok, err = mp.set_property_native("glsl-shaders", { next_shader })
if not ok then
    mp.msg.error("ambient: failed to set glsl-shaders: " .. tostring(err))
    disable_shader()
    return
end

mp.set_property("keepaspect", "no")
active_shader = next_shader
last_key = key
mp.msg.info(string.format("ambient: va=%.3f wa=%.3f pad=(%.4f,%.4f) b=%.2f s=%.2f",
    va, wa, pad_x, pad_y, brightness, spread))


end

local function schedule_update()
if pending_timer then
pending_timer:kill()
end
pending_timer = mp.add_timeout(0.02, update)
end

-- Script messages invoked by Playback.swift
mp.register_script_message("ambient-set", function(value)
local v = tostring(value or ""):lower()
if v == "yes" or v == "true" or v == "1" then
opts.enabled = true
elseif v == "no" or v == "false" or v == "0" then
opts.enabled = false
else
opts.enabled = not opts.enabled
end
update()
end)

mp.register_script_message("ambient-config", function(brightness, spread)
local b = tonumber(brightness)
local s = tonumber(spread)
if b then opts.brightness = clamp(b, 0.0, 2.0) end
if s then opts.spread = clamp(s, 0.15, 2.0) end
schedule_update()
end)

-- Key binding fallback (script-binding ambient/ambient)
mp.add_key_binding(nil, "ambient", function()
opts.enabled = not opts.enabled
update()
end)

-- Recompute whenever video geometry, filters/crop, or window size changes
mp.observe_property("video-out-params", "native", schedule_update)
mp.observe_property("osd-dimensions", "native", schedule_update)
mp.observe_property("video-crop", "string", schedule_update)
mp.observe_property("vf", "native", schedule_update)
mp.register_event("file-loaded", schedule_update)
mp.register_event("video-reconfig", schedule_update)

mp.register_event("shutdown", function()
if pending_timer then
pending_timer:kill()
pending_timer = nil
end
for _, path in ipairs(shader_slots) do
os.remove(path)
end
end)