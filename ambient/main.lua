local utils = require("mp.utils")
local shader = utils.join_path(mp.get_script_directory(), "ambient.glsl")
local options = { enabled = true }
require("mp.options").read_options(options, "ambient")
local enabled = options.enabled
local active = false
local lastAspect = -1
local lastMargin = 0

local function update()
    local video = mp.get_property_native("video-out-params")
    local canvas = mp.get_property_native("osd-dimensions")
    if not video or not video.w or not video.h or not canvas or
        canvas.w <= 0 or canvas.h <= 0 then return end

    local aspect = canvas.w / canvas.h
    local source = video.w / video.h
    local decoded = mp.get_property_native("video-dec-params") or video
    local wide = enabled and source > aspect + 0.002
        and math.abs((decoded.par or 1) - 1) < 0.001
        and (video.rotate or 0) % 180 == 0

    if wide ~= active then
        active = wide
        mp.commandv("change-list", "glsl-shaders", wide and "append" or "remove", shader)
    end
    local override = wide and aspect * (decoded.w / decoded.h) / source or -1
    if override ~= lastAspect then
        lastAspect = override
        mp.set_property_number("video-aspect-override", override)
    end

    -- libass uses a 720-unit canvas. Anchor captions 8% inside the original picture.
    local fraction = wide and aspect / source or 1
    local margin = math.floor(720 * ((1 - fraction) / 2 + 0.08 * fraction) + 0.5)
    if margin ~= lastMargin then
        lastMargin = margin
        mp.set_property_number("sub-margin-y", margin)
    end
end

mp.observe_property("video-out-params", "native", update)
mp.observe_property("osd-dimensions", "native", update)
mp.add_key_binding("b", "ambient", function()
    enabled = not enabled
    update()
    mp.osd_message(enabled and "Ambient edges on" or "Ambient edges off")
end)
