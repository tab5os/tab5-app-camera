-- Camera (v2.1): live preview via compositor video plane, JPEG stills with
-- optional self-timer, H.264 MP4 recording with selectable bitrate, H/V flip,
-- shot details, view / show in Files, and the full M6 camera self-check.
-- Wide windows keep the shots in a sidebar beside the preview; narrow panes
-- show the preview with one row of controls under it.
local ui     = require "tb.ui"
local camera = require "tb.camera"
local timer  = require "tb.timer"
local fs     = require "tb.fs"
local kv     = require "tb.kv"
local media  = require "tb.media"
local power  = require "tb.power"
local apps   = require "tb.apps"

local ID = "com.tab5os.camera"
local PREVIEW = { x = 340, y = 0 }      -- set by the layout (content px)
local PAD = 12                          -- the window's content inset

local s = ui.state{ shots = {}, status = "Opening the camera…", detail = "", rec = "", opts = "", line = "" }
local cam
local shots = {}
local folder
local vfolder
local busy = false
local rec
local rec_btn, rec_btn2, shot_list, win
local mode

local TIMERS    = { 0, 3, 10 }
local BITRATES  = { 3000000, 6000000, 10000000 }
local STILL_RES = { "720p", "1600x900", "1600x1200" }
local self_timer_s = kv.get("timer", 0)
local bitrate      = kv.get("bitrate", 6000000)
local still_res    = kv.get("still_res", "720p")
local rec_audio    = kv.get("rec_audio", false)
local hflip        = kv.get("hflip", false)
local vflip        = kv.get("vflip", false)

local function update_opts()
  s.opts = string.format("%s · %.0f Mbit/s%s · timer %s%s%s",
    still_res, bitrate / 1e6, rec_audio and " + mic" or "",
    self_timer_s > 0 and (self_timer_s .. " s") or "off",
    hflip and " · mirrored" or "", vflip and " · flipped" or "")
end

-- The one line under the preview in a narrow pane: recording, timer, or status.
local function update_line()
  s.line = s.rec ~= "" and s.rec or s.status
end

local function set_status(t) s.status = t; update_line() end
local function set_rec(t) s.rec = t; update_line(); if win then win:find("rectext"):hide(t == "") end end

local function kb(n)
  n = n or 0
  if n >= 1000 * 1024 then return string.format("%.1f MB", n / 1048576) end
  if n < 1024 then return string.format("%d B", n) end
  return string.format("%d KB", (n + 512) // 1024)
end

local MON = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

-- "Photo 22:08:22" today, "Video 28 Nov 09:00" before; other names as they are.
local function shot_label(name, bare)
  local kind, y, mo, d, hh, mi, ss = name:match("^(%u%u%u)_(%d%d%d%d)(%d%d)(%d%d)_(%d%d)(%d%d)(%d%d)%.")
  if not kind then return name end
  local what = bare and "" or (kind == "IMG" and "Photo " or "Video ")
  if y .. mo .. d == os.date("%Y%m%d") then return string.format("%s%s:%s:%s", what, hh, mi, ss) end
  return string.format("%s%d %s %s:%s", what, tonumber(d), MON[tonumber(mo)] or mo, hh, mi)
end

local function is_photo(sh) return sh.name:lower():match("%.jpe?g$") ~= nil end

local function refresh_list()
  local items = {}
  for i, sh in ipairs(shots) do
    local ext = (sh.name:match("%.(%w+)$") or ""):upper()
    items[i] = shot_label(sh.name, true) .. "\t" .. ext .. " " .. kb(sh.size)
    if i >= 50 then break end
  end
  s.shots = items
  if win then win:find("empty"):hide(#shots > 0) end
end

local function load_shots(dir)
  local ok, list = pcall(fs.list, dir)
  if not ok or not list then return end
  local seen = {}
  for _, sh in ipairs(shots) do seen[sh.path] = true end
  for _, e in ipairs(list) do
    if not e.dir and (e.name:match("%.jpg$") or e.name:match("%.mp4$") or e.name:match("%.h264$"))
       and not e.name:match("^selfcheck") then
      local p = dir .. "/" .. e.name
      if not seen[p] then
        seen[p] = true
        table.insert(shots, { name = e.name, path = p, size = e.size })
      end
    end
  end
  table.sort(shots, function(a, b) return a.name:sub(5) > b.name:sub(5) end)
end

local function pick_vfolder()
  if vfolder then return vfolder end
  local ok = pcall(fs.mkdir, "home:/videos")
  vfolder = ok and "home:/videos" or "data:/videos"
  if ok then kv.set("home_videos", true) end
  if not ok then fs.mkdir(vfolder) end
  return vfolder
end

local function pick_folder()
  if folder then return folder end
  local ok = pcall(fs.mkdir, "home:/pictures")
  folder = ok and "home:/pictures" or "data:/pictures"
  if ok then kv.set("home_pictures", true) end
  if not ok then fs.mkdir(folder) end
  return folder
end

local function rec_done()
  if rec then
    if rec.lock then power.unlock(rec.lock) end
    rec = nil
  end
  set_rec("")
  if rec_btn then rec_btn:set_text("Record video"); rec_btn2:set_text("Record") end
end

local function show_rec()
  if not rec or not cam then set_rec(""); return end
  local ok, r = pcall(cam.record_status, cam)
  if not ok then return end
  if r.state ~= "recording" then
    local name, vpath = rec.name, rec.path
    rec_done()
    if r.frames > 0 then
      table.insert(shots, 1, { name = name, path = vpath, size = r.bytes })
      refresh_list()
    end
    ui.toast("Recording stopped" .. (r.err and (": " .. r.err) or ""))
    return
  end
  local t = math.floor(r.secs)
  set_rec(string.format("REC%s %d:%02d · %s", rec.audio and " + mic" or "", t // 60, t % 60, kb(r.bytes)))
  s.detail = string.format("%.1f Mbit/s · %.0f fps", r.bitrate / 1e6, r.fps)
end

local function show_status()
  if not cam then return end
  local ok, f = pcall(cam.frame, cam)
  if not ok then return end
  set_status(string.format("Live · %.0f fps", f.plane_fps > 0 and f.plane_fps or f.fps))
  show_rec()
end

local starting = false

local function place_preview()
  if not cam then return end
  local ok, x, y = pcall(cam.preview, cam, PREVIEW)
  if not ok or not x then s.detail = "Preview: " .. tostring(ok and y or x) end
end

local function start()
  if cam or starting then return true end
  starting = true
  local ok, c, err = pcall(camera.open, { res = "720p", hflip = hflip, vflip = vflip })
  starting = false
  if not ok then err, c = c, nil end
  if not c then
    set_status(err == "busy" and "Another app is using the camera" or ("Camera: " .. tostring(err)))
    return false
  end
  cam = c
  place_preview()
  show_status()
  return true
end

local function stop()
  while starting do timer.sleep(20) end
  if cam then cam:close(); cam = nil end
  rec_done()
end

local function reopen()
  if rec then ui.toast("Stop recording first"); return end
  stop()
  start()
end

local function record_toggle()
  if not cam or busy then return end
  busy = true
  if rec then
    local r, err = cam:stop_record()
    local name, vpath = rec.name, rec.path
    rec_done()
    busy = false
    if not r then
      ui.toast("Recording failed: " .. tostring(err))
      return
    end
    table.insert(shots, 1, { name = name, path = vpath, size = r.bytes })
    refresh_list()
    if shot_list then shot_list:select(1) end
    s.detail = string.format("Saved %s · %s", shot_label(name):lower(), kb(r.bytes))
    ui.toast("Saved video · F shows it in Files", 2500)
    return
  end
  local dir = pick_vfolder()
  local name = os.date("VID_%Y%m%d_%H%M%S") .. ".mp4"
  local path = dir .. "/" .. name
  local ok, err = cam:record(path, { bitrate = bitrate, audio = rec_audio })
  busy = false
  if not ok then
    ui.toast("Can't record: " .. tostring(err))
    return
  end
  rec = { path = path, name = name, audio = rec_audio, lock = power.lock("screen") }
  if rec_btn then rec_btn:set_text("Stop recording"); rec_btn2:set_text("Stop") end
  show_rec()
end

local function shoot_now()
  if rec then ui.toast("Stop the recording to take a photo"); return end
  if not cam or busy then return end
  busy = true
  local dir = pick_folder()
  local name = os.date("IMG_%Y%m%d_%H%M%S") .. ".jpg"
  local path = dir .. "/" .. name
  local t0 = timer.now()
  local n, err = cam:still(path, still_res ~= "720p" and { res = still_res } or nil)
  busy = false
  if not n then
    ui.toast("Photo failed: " .. tostring(err))
    return
  end
  table.insert(shots, 1, { name = name, path = path, size = n })
  refresh_list()
  if shot_list then shot_list:select(1) end
  s.detail = string.format("Saved %s · %s", shot_label(name):lower(), kb(n))
  ui.toast("Saved photo · O views it, F shows it in Files", 2500)
end

local function shoot()
  if rec then ui.toast("Stop the recording to take a photo"); return end
  if not cam or busy then return end
  if self_timer_s > 0 then
    for k = self_timer_s, 1, -1 do
      set_rec(string.format("Photo in %d…", k))
      timer.sleep(1000)
      if not cam or rec then set_rec(""); return end
    end
    set_rec("")
  end
  shoot_now()
end

-- ---- handing shots to other apps (tb.apps.open) ------------------------------------------

local function open_failed(err, sh)
  if err == "cancelled" then return end
  if tostring(err):match("^no app opens") then
    ui.toast(is_photo(sh) and "No photo viewer is installed yet" or "No video player is installed yet", 2500)
  else
    ui.toast("Can't open " .. sh.name .. ": " .. tostring(err), 2500)
  end
end

local function view_shot(sh)
  if not sh then ui.toast("No photos yet. Press Space to take one.", 2000); return end
  local ok, err = apps.open(sh.path)
  if not ok then open_failed(err, sh) end
end

local function show_in_files(sh)
  if not sh then ui.toast("No photos or videos yet", 2000); return end
  local ok, err = apps.open(sh.path, "com.tab5os.files")
  -- A Files without file handlers still opens the folder.
  if not ok and err ~= "cancelled" then ok, err = apps.open(sh.path:match("^(.*)/[^/]+$"), "com.tab5os.files") end
  if not ok and err ~= "cancelled" then ui.toast("Can't show it in Files: " .. tostring(err), 2500) end
end

local function last_photo()
  for _, sh in ipairs(shots) do if is_photo(sh) then return sh end end
end

-- The highlighted shot in the sidebar, or the newest one.
local function current_shot()
  local i = mode == "wide" and shot_list and shot_list:selected()
  return (i and shots[i]) or shots[1]
end

local function delete_shot(i)
  local sh = shots[i]
  if not sh then return end
  pcall(fs.remove, sh.path)
  table.remove(shots, i)
  refresh_list()
  s.detail = "Deleted " .. shot_label(sh.name)
end

local function inspect_shot(i)
  local sh = shots[i]
  if not sh then return end
  local body = string.format("%s\n%s (%d bytes)", sh.path, kb(sh.size), sh.size)
  if sh.name:match("%.mp4$") or sh.name:match("%.h264$") then
    local ok, p = pcall(camera.probe, sh.path)
    if ok and p and p.ok then
      body = body .. string.format("\nVideo: %dx%d · %.1f s · %d frames (%d IDR)%s",
        p.width, p.height, p.secs, p.frames, p.sync,
        p.has_audio and (" · Audio " .. kb(p.audio_bytes or 0)) or "")
    end
  end
  local c = ui.dialog(shot_label(sh.name), body,
                      { is_photo(sh) and "View" or "Play", "Show in Files", "Delete", "Close" })
  if c == 1 then view_shot(sh)
  elseif c == 2 then show_in_files(sh)
  elseif c == 3 then
    if ui.confirm("Delete " .. shot_label(sh.name) .. "?", sh.path .. " is deleted for good.") then delete_shot(i) end
  end
end

local function delete_selected()
  local i = mode == "wide" and shot_list and shot_list:selected() or 1
  local sh = shots[i]
  if not sh then return end
  if ui.confirm("Delete " .. shot_label(sh.name) .. "?", sh.path .. " is deleted for good.") then delete_shot(i) end
end

-- Wide (>= 1000 px): shots and controls in a sidebar, the preview beside it.
-- Compact (a split pane, an overlay): the preview fills the window above one
-- row of controls.
local CTRL_H = 92
local function layout(w_, w, h)
  local cw, ch = w - 2 * PAD, h - 2 * PAD
  local m = w >= 1000 and "wide" or "compact"
  if m == "wide" then
    PREVIEW = { x = math.floor(w * 0.28) + 8, y = 0 }
  else
    PREVIEW = { x = 0, y = 0, w = cw, h = math.max(90, ch - CTRL_H) }
  end
  if m ~= mode then
    mode = m
    win:find("split").left:hide(m ~= "wide")
    win:find("bottom"):hide(m == "wide")
  end
  place_preview()
end

win = ui.window{
  title = "Camera",
  on_resize = layout,
  ui.split{ id = "split", ratio = 0.28,
    ui.column{ grow = 1,
      ui.text{ id = "empty", "No photos yet. Press Space to take one.", style = "dim", wrap = true },
      ui.list{ id = "shots", items = s.bind.shots, grow = 1, focus = true,
        on_select = function(_, i) local sh = shots[i]; if sh then s.detail = sh.path .. " · " .. kb(sh.size) end end,
        on_activate = function(_, i) inspect_shot(i) end },
      ui.button{ "Take photo", hint = "Space", width = 100, on_press = shoot },
      ui.button{ id = "recbtn", "Record video", hint = "R", width = 100, on_press = function() record_toggle() end },
      ui.text{ id = "rectext", s.bind.rec, style = "title", hidden = true },
      ui.text{ s.bind.opts, style = "small", wrap = true },
      ui.text{ s.bind.status, style = "small" },
      ui.text{ s.bind.detail, style = "small", wrap = true },
    },
    ui.column{ grow = 1,
      ui.column{ grow = 1 },            -- the preview sits here
      ui.column{ id = "bottom", hidden = true,
        ui.row{
          ui.button{ "Photo", on_press = shoot },          -- Space (no hint: fits a 33% pane)
          ui.button{ id = "recbtn2", "Record", hint = "R", on_press = function() record_toggle() end },
        },
        ui.text{ s.bind.line, style = "small" },
      },
    },
  },
}
rec_btn = win:find("recbtn")
rec_btn2 = win:find("recbtn2")
shot_list = win:find("shots")

win:command{ id = "photo", title = "Take photo", keys = "Space", fn = shoot }
win:command{ id = "rec", title = "Start / stop recording", keys = "r", fn = record_toggle }
win:command{ id = "view", title = "View last photo", keys = "o", fn = function() view_shot(last_photo()) end }
win:command{ id = "files", title = "Show in Files", keys = "f", fn = function() show_in_files(current_shot()) end }
win:command{ id = "timer", title = "Self-timer: off / 3 s / 10 s", keys = "t", fn = function()
  for i, v in ipairs(TIMERS) do if v == self_timer_s then self_timer_s = TIMERS[i % #TIMERS + 1]; break end end
  kv.set("timer", self_timer_s); update_opts()
  ui.toast(self_timer_s > 0 and ("Self-timer: " .. self_timer_s .. " s") or "Self-timer off", 1200)
end }
win:command{ id = "bitrate", title = "Video bitrate: 3 / 6 / 10 Mbit/s", keys = "b", fn = function()
  for i, v in ipairs(BITRATES) do if v == bitrate then bitrate = BITRATES[i % #BITRATES + 1]; break end end
  kv.set("bitrate", bitrate); update_opts()
  ui.toast(string.format("Video bitrate: %.0f Mbit/s", bitrate / 1e6), 1200)
end }
win:command{ id = "res", title = "Photo size: 720p / 1600x900 / 1600x1200", keys = "s", fn = function()
  for i, v in ipairs(STILL_RES) do if v == still_res then still_res = STILL_RES[i % #STILL_RES + 1]; break end end
  kv.set("still_res", still_res); update_opts(); ui.toast("Photo size: " .. still_res, 1200)
end }
win:command{ id = "mic", title = "Record sound with video on / off", keys = "a", fn = function()
  rec_audio = not rec_audio; kv.set("rec_audio", rec_audio); update_opts()
  ui.toast(rec_audio and "Video sound on (16 kHz)" or "Video sound off", 1200)
end }
win:command{ id = "hflip", title = "Mirror the picture", keys = "h", fn = function()
  hflip = not hflip; kv.set("hflip", hflip); update_opts(); reopen()
end }
win:command{ id = "vflip", title = "Flip the picture upside down", keys = "v", fn = function()
  vflip = not vflip; kv.set("vflip", vflip); update_opts(); reopen()
end }
win:command{ id = "del", title = "Delete selected shot", keys = "d", fn = delete_selected }

-- ---- self-check (M6 exit test for the camera row) -----------------------------------------

local failed
local function sc(step, verdict, detail)
  if verdict == "FAIL" then failed = true end
  print(string.format("SELFCHECK %s %s %s %s", ID, step, verdict, detail or ""))
end

local function selfcheck()
  failed = false
  local lock = power.lock("screen")
  stop()

  local base, cycles, err = nil, 0, nil
  local first = camera.info()
  for i = 1, 10 do
    local c, e = camera.open{}
    if not c then err = e; break end
    c:close()
    cycles = cycles + 1
    if i == 1 then base = camera.info() end
  end
  local now = camera.info()
  if cycles < 10 or not base then
    sc("open_close", "FAIL", string.format("%d/10 cycles: %s", cycles, tostring(err)))
  else
    local di = base.internal_free - now.internal_free
    local dp = base.psram_free - now.psram_free
    sc("open_close", (di <= 2048 and dp <= 65536) and "PASS" or "FAIL",
       string.format("10/10 cycles, leak internal=%dB psram=%dB, driver init cost internal=%dB",
                     di, dp, first.internal_free - base.internal_free))
  end

  local c, e = camera.open{}
  if not c then
    sc("capture_fps", "FAIL", "open: " .. tostring(e))
    print(string.format("SELFCHECK %s DONE FAIL", ID))
    power.unlock(lock)
    return
  end
  cam = c
  cam:preview(PREVIEW)
  timer.sleep(1500)
  local f0 = cam:frame()
  local imin = camera.info().internal_free
  local t0 = timer.now()
  for _ = 1, 20 do
    timer.sleep(500)
    local m = camera.info().internal_free
    if m < imin then imin = m end
  end
  local f1 = cam:frame()
  local secs = (timer.now() - t0) / 1000
  local fps = (f1.frames - f0.frames) / secs
  local pfps = (f1.shown - f0.shown) / secs
  sc("capture_fps", fps >= 25 and "PASS" or "FAIL",
     string.format("%.1f fps over %.1f s, dropped %d, errors %d, %d buffers (%d KB)", fps, secs,
                   f1.dropped - f0.dropped, f1.errors - f0.errors, f1.buffers, camera.info().buffer_bytes // 1024))
  sc("plane_fps", (f1.visible and pfps >= 15) and "PASS" or "FAIL",
     string.format("%.1f fps shown (target 15), visible=%s", pfps, tostring(f1.visible)))

  local path = "data:/selfcheck.jpg"
  local n, se = cam:still(path)
  if not n then
    sc("still", "FAIL", tostring(se))
  else
    local data = fs.read(path)
    local ok = data and #data == n and data:byte(1) == 0xFF and data:byte(2) == 0xD8 and data:byte(3) == 0xFF
               and data:byte(#data - 1) == 0xFF and data:byte(#data) == 0xD9
    local sof = data and data:find("\xFF\xC0", 1, true)
    local w, h = 0, 0
    if sof then
      h = data:byte(sof + 5) * 256 + data:byte(sof + 6)
      w = data:byte(sof + 7) * 256 + data:byte(sof + 8)
    end
    ok = ok and w == 1280 and h == 720
    sc("still", ok and "PASS" or "FAIL", string.format("%s %d bytes, SOI/EOI %s, %dx%d", path, n,
       ok and "ok" or "bad", w, h))
    fs.remove(path)
  end

  sc("internal_ram", imin >= 60 * 1024 and "PASS" or "FAIL",
     string.format("fast internal floor %d KB while capturing (needs 60)", imin // 1024))

  local vok = pcall(fs.mkdir, "home:/videos")
  if not vok then
    sc("record", "SKIP", "needs the SD card (home:/videos)")
  else
    local vpath = "home:/videos/selfcheck.mp4"
    local ok, err = cam:record(vpath)
    if not ok then
      sc("record", "FAIL", "record: " .. tostring(err))
    else
      local g0 = cam:frame()
      local rmin = camera.info().internal_free
      local t1 = timer.now()
      local lent = cam:record_status().bands_lent
      while timer.now() - t1 < 15000 do
        timer.sleep(500)
        local m = camera.info().internal_free
        if m < rmin then rmin = m end
      end
      local g1 = cam:frame()
      local psecs = (timer.now() - t1) / 1000
      local r, e = cam:stop_record()
      if not r then
        sc("record", "FAIL", "stop: " .. tostring(e))
      else
        local efps = r.secs > 0 and r.frames / r.secs or 0
        local few = math.max(3, r.offered // 100)
        sc("record", (efps >= 25 and r.dropped <= few) and "PASS" or "FAIL",
           string.format("%d frames in %.1f s = %.1f fps encoded, dropped %d of %d (ring %d, capture gaps %d), encode %.1f ms avg"
                         .. " %.1f max, bitrate %.1f..%.1f Mbit/s, ring peak %d%%, card %d KB/s, preview %.1f fps",
                         r.frames, r.secs, efps, r.dropped, r.offered, r.ring_drops, r.lost, r.enc_ms, r.enc_ms_max,
                         r.bitrate_min / 1e6, r.target / 1e6, r.ring_peak, r.write_kbps,
                         (g1.shown - g0.shown) / psecs))
        local p = camera.probe(vpath)
        local mbit = p.secs > 0 and p.size * 8 / p.secs / 1e6 or 0
        local sane = mbit >= 0.25 * r.bitrate_min / 1e6 and mbit <= 1.6 * r.target / 1e6
        local fok = p.ok and p.mp4 and p.sps >= 1 and p.pps >= 1 and p.width == 1280 and p.height == 720
                    and p.frames == r.frames and p.first_idr and sane
        sc("record_file", fok and "PASS" or "FAIL",
           string.format("%s %s: %s, %dx%d, profile %d level %d, SPS %d PPS %d, %d frames (%d IDR), %.1f s,"
                         .. " %.2f Mbit/s", vpath, kb(p.size), p.ok and "valid MP4" or ("bad: " .. tostring(p.why)),
                         p.width, p.height, p.profile, p.level, p.sps, p.pps, p.frames, p.sync, p.secs, mbit))
        timer.sleep(300)
        local back = not cam:record_status().bands_lent
        sc("record_ram", (rmin >= 60 * 1024 and lent and back) and "PASS" or "FAIL",
           string.format("fast internal floor %d KB while recording (needs 60), encoder used %d KB of the lent"
                         .. " band block, block lent=%s back=%s", rmin // 1024, r.arena_used // 1024,
                         tostring(lent), tostring(back)))
      end
      pcall(fs.remove, vpath)
    end
  end

  local before = camera.info().psram_free
  cam:close(); cam = nil
  timer.sleep(200)
  local after = camera.info()
  local freed = after.psram_free - before
  sc("claims", (not after.open and not media.in_use("camera") and after.buffer_bytes == 0) and "PASS" or "FAIL",
     string.format("open=%s in_use=%s buffers=%d, %d KB PSRAM back", tostring(after.open),
                   tostring(media.in_use("camera")), after.buffer_bytes, freed // 1024))

  sc("gallery_fps", "SKIP", "needs the console scrolltest: run tools/hil/camera_check.py")
  print(string.format("SELFCHECK %s DONE %s", ID, failed and "FAIL" or "PASS"))
  power.unlock(lock)
  start()
end

function on_command(id)
  if id == "selfcheck" then selfcheck()
  elseif id == "shot" then shoot_now()
  elseif id == "record" then record_toggle() end
end

function on_suspend() stop() end
function on_resume() if not cam then start() end end

update_opts()
update_line()
-- The window first; then the camera and the list of earlier shots.
timer.after(0, function()
  start()
  -- The SD card folders only once the app has saved there (listing them
  -- earlier would ask for a storage permission before the first shot).
  if kv.get("home_pictures", false) then load_shots("home:/pictures") end
  if kv.get("home_videos", false) then load_shots("home:/videos") end
  load_shots("data:/pictures")
  load_shots("data:/videos")
  refresh_list()
end)
timer.every(1000, show_status)
