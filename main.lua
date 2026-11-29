-- Camera (v2): live preview via compositor video plane, JPEG stills with
-- optional self-timer, H.264 MP4 recording with selectable bitrate, H/V flip,
-- shot metadata inspection & deletion, and full M6 camera self-check.
local ui     = require "tb.ui"
local camera = require "tb.camera"
local timer  = require "tb.timer"
local fs     = require "tb.fs"
local kv     = require "tb.kv"
local media  = require "tb.media"
local power  = require "tb.power"

local ID = "com.tab5os.camera"
local PREVIEW = { x = 340, y = 0 }

local s = ui.state{ shots = {}, status = "Opening the camera...", detail = "", rec = "", opts = "" }
local cam
local shots = {}
local folder
local vfolder
local busy = false
local rec
local rec_btn, shot_list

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
  s.opts = string.format("%s · %.0fM%s · T:%s%s%s",
    still_res, bitrate / 1e6, rec_audio and "+Mic" or "",
    self_timer_s > 0 and (self_timer_s .. "s") or "off",
    hflip and " · HFlip" or "", vflip and " · VFlip" or "")
end

local function kb(n)
  if n >= 10 * 1024 * 1024 then return string.format("%.1f MB", n / 1048576) end
  return string.format("%d KB", (n + 512) // 1024)
end

local function refresh_list()
  local items = {}
  for i, sh in ipairs(shots) do
    items[i] = sh.name .. "\t" .. kb(sh.size)
    if i >= 50 then break end
  end
  s.shots = items
end

local function load_shots(dir)
  local ok, list = pcall(fs.list, dir)
  if not ok or not list then return end
  local seen = {}
  for _, sh in ipairs(shots) do seen[sh.path] = true end
  for _, e in ipairs(list) do
    if not e.dir and (e.name:match("%.jpg$") or e.name:match("%.mp4$") or e.name:match("%.h264$")) then
      local p = dir .. "/" .. e.name
      if not seen[p] then
        seen[p] = true
        table.insert(shots, { name = e.name, path = p, size = e.size })
      end
    end
  end
  table.sort(shots, function(a, b) return a.name:sub(5) > b.name:sub(5) end)
  refresh_list()
end

local function pick_vfolder()
  if vfolder then return vfolder end
  local ok = pcall(fs.mkdir, "home:/videos")
  vfolder = ok and "home:/videos" or "data:/videos"
  if not ok then fs.mkdir(vfolder) end
  return vfolder
end

local function pick_folder()
  if folder then return folder end
  local ok = pcall(fs.mkdir, "home:/pictures")
  folder = ok and "home:/pictures" or "data:/pictures"
  if not ok then fs.mkdir(folder) end
  return folder
end

local function rec_done()
  if rec then
    if rec.lock then power.unlock(rec.lock) end
    rec = nil
  end
  s.rec = ""
  if rec_btn then rec_btn:set_text("Record") end
end

local function show_rec()
  if not rec or not cam then s.rec = ""; return end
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
  s.rec = string.format("● REC%s %d:%02d  %.1f Mbit/s  %.0f fps  %s",
    rec.audio and "+MIC" or "", t // 60, t % 60, r.bitrate / 1e6, r.fps, kb(r.bytes))
end

local function show_status()
  if not cam then return end
  local ok, f = pcall(cam.frame, cam)
  if not ok then return end
  s.status = string.format("%.0f fps  ·  preview %.0f fps", f.fps, f.plane_fps)
  show_rec()
end

local starting = false

local function start()
  if cam or starting then return true end
  starting = true
  local ok, c, err = pcall(camera.open, { res = "720p", hflip = hflip, vflip = vflip })
  starting = false
  if not ok then err, c = c, nil end
  if not c then
    s.status = err == "busy" and "Another app is using the camera" or ("Camera: " .. tostring(err))
    return false
  end
  cam = c
  local x, y = cam:preview(PREVIEW)
  if not x then s.detail = tostring(y) end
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
    s.detail = string.format("%s  %s  %d frames, %.1f s, %d dropped", name, kb(r.bytes), r.frames, r.secs, r.dropped)
    ui.toast("Saved " .. name)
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
  if rec_btn then rec_btn:set_text("Stop") end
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
  s.detail = string.format("%s  %s  (%d ms)", name, kb(n), timer.now() - t0)
  ui.toast("Saved " .. name)
end

local function shoot()
  if rec then ui.toast("Stop the recording to take a photo"); return end
  if not cam or busy then return end
  if self_timer_s > 0 then
    for k = self_timer_s, 1, -1 do
      s.rec = string.format("Timer: %d…", k)
      timer.sleep(1000)
      if not cam or rec then s.rec = ""; return end
    end
    s.rec = ""
  end
  shoot_now()
end

local function inspect_shot(i)
  local sh = shots[i]
  if not sh then return end
  local body = string.format("Path: %s\nSize: %s (%d bytes)", sh.path, kb(sh.size), sh.size)
  if sh.name:match("%.mp4$") or sh.name:match("%.h264$") then
    local ok, p = pcall(camera.probe, sh.path)
    if ok and p and p.ok then
      body = body .. string.format("\nVideo: %dx%d · %.1f s · %d frames (%d IDR)%s",
        p.width, p.height, p.secs, p.frames, p.sync,
        p.has_audio and (" · Audio " .. kb(p.audio_bytes or 0)) or "")
    end
  end
  local c = ui.dialog(sh.name, body, { "Close", "Delete" })
  if c == 2 then
    pcall(fs.remove, sh.path)
    table.remove(shots, i)
    refresh_list()
    s.detail = "Deleted " .. sh.name
  end
end

local function delete_selected()
  local i = shot_list and shot_list:selected()
  local sh = i and shots[i]
  if not sh then return end
  if ui.confirm("Delete " .. sh.name .. "?", "Delete " .. sh.path .. "?") then
    pcall(fs.remove, sh.path)
    table.remove(shots, i)
    refresh_list()
    s.detail = "Deleted " .. sh.name
  end
end

local win = ui.window{
  title = "Camera",
  ui.split{ ratio = 0.26,
    ui.column{ grow = 1,
      ui.text{ "Shots", style = "title" },
      ui.list{ id = "shots", items = s.bind.shots, grow = 1,
        on_select = function(_, i) local sh = shots[i]; if sh then s.detail = sh.path .. "  " .. kb(sh.size) end end,
        on_activate = function(_, i) inspect_shot(i) end },
      ui.row{
        ui.button{ "Photo", hint = "Space", on_press = shoot },
        ui.button{ id = "recbtn", "Record", hint = "R", on_press = function() record_toggle() end },
      },
      ui.text{ s.bind.opts, style = "small" },
      ui.text{ s.bind.rec, style = "title" },
      ui.text{ s.bind.status, style = "small" },
      ui.text{ s.bind.detail, style = "small", wrap = true },
    },
    ui.column{},
  },
}
rec_btn = win:find("recbtn")
shot_list = win:find("shots")

win:command{ id = "photo", title = "Take photo", keys = "Space", fn = shoot }
win:command{ id = "rec", title = "Start / stop recording", keys = "r", fn = record_toggle }
win:command{ id = "timer", title = "Cycle self-timer (off / 3s / 10s)", keys = "t", fn = function()
  for i, v in ipairs(TIMERS) do if v == self_timer_s then self_timer_s = TIMERS[i % #TIMERS + 1]; break end end
  kv.set("timer", self_timer_s); update_opts()
end }
win:command{ id = "bitrate", title = "Cycle video bitrate (3 / 6 / 10 Mbps)", keys = "b", fn = function()
  for i, v in ipairs(BITRATES) do if v == bitrate then bitrate = BITRATES[i % #BITRATES + 1]; break end end
  kv.set("bitrate", bitrate); update_opts()
end }
win:command{ id = "res", title = "Cycle photo resolution (720p / 1600x900 / 1600x1200)", keys = "s", fn = function()
  for i, v in ipairs(STILL_RES) do if v == still_res then still_res = STILL_RES[i % #STILL_RES + 1]; break end end
  kv.set("still_res", still_res); update_opts(); ui.toast("Photo resolution: " .. still_res, 1200)
end }
win:command{ id = "mic", title = "Toggle microphone audio in MP4 recordings", keys = "a", fn = function()
  rec_audio = not rec_audio; kv.set("rec_audio", rec_audio); update_opts()
  ui.toast(rec_audio and "Video audio: On (16 kHz PCM)" or "Video audio: Off", 1200)
end }
win:command{ id = "hflip", title = "Toggle horizontal mirror", keys = "h", fn = function()
  hflip = not hflip; kv.set("hflip", hflip); update_opts(); reopen()
end }
win:command{ id = "vflip", title = "Toggle vertical flip", keys = "v", fn = function()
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
load_shots("data:/pictures")
load_shots("data:/videos")
start()
timer.every(1000, show_status)
