-- Camera: live preview (the compositor's video plane, not a UI image), Space
-- takes a JPEG still, the left pane lists the last shots.
local ui     = require "tb.ui"
local camera = require "tb.camera"
local timer  = require "tb.timer"
local fs     = require "tb.fs"
local media  = require "tb.media"
local power  = require "tb.power"

local ID = "com.tab5os.camera"
local PREVIEW = { x = 340, y = 0 }          -- right of the shots pane, to the window edge

local s = ui.state{ shots = {}, status = "Opening the camera...", detail = "" }
local cam
local shots = {}            -- newest first: { name, path, size }
local folder                -- "home:/pictures" or "data:/pictures", chosen at the first shot
local busy = false

local function kb(n) return string.format("%d KB", (n + 512) // 1024) end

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
  shots = {}
  for _, e in ipairs(list) do
    if not e.dir and e.name:match("%.jpg$") then
      table.insert(shots, { name = e.name, path = dir .. "/" .. e.name, size = e.size })
    end
  end
  table.sort(shots, function(a, b) return a.name > b.name end)
  refresh_list()
end

local function pick_folder()
  if folder then return folder end
  -- The SD card if there is one (asks for the pictures folder once), else
  -- the app's private storage.
  local ok = pcall(fs.mkdir, "home:/pictures")
  folder = ok and "home:/pictures" or "data:/pictures"
  if not ok then fs.mkdir(folder) end
  return folder
end

local function show_status()
  if not cam then return end
  local ok, f = pcall(cam.frame, cam)
  if not ok then return end
  s.status = string.format("%.0f fps  ·  preview %.0f fps", f.fps, f.plane_fps)
end

local starting = false       -- an open is in flight (camera.open waits)

local function start()
  if cam or starting then return true end
  starting = true
  local ok, c, err = pcall(camera.open, { res = "720p" })
  starting = false
  if not ok then err, c = c, nil end
  if not c then
    s.status = err == "busy" and "Another app is using the camera" or ("Camera: " .. tostring(err))
    return false
  end
  cam = c
  local x, y, w, h = cam:preview(PREVIEW)
  if not x then s.detail = tostring(y) end
  show_status()
  return true
end

local function stop()
  -- A start still waiting in camera.open (the launch's, when a command comes
  -- in right away) would grab the camera after this: let it finish first.
  while starting do timer.sleep(20) end
  if cam then cam:close(); cam = nil end
end

local function shoot()
  if not cam or busy then return end
  busy = true
  local dir = pick_folder()
  local name = os.date("IMG_%Y%m%d_%H%M%S") .. ".jpg"
  local path = dir .. "/" .. name
  local t0 = timer.now()
  local n, err = cam:still(path)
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

local win = ui.window{
  title = "Camera",
  ui.split{ ratio = 0.26,
    ui.column{ grow = 1,
      ui.text{ "Shots", style = "title" },
      ui.list{ items = s.bind.shots, grow = 1,
        on_select = function(_, i) local sh = shots[i]; if sh then s.detail = sh.path .. "  " .. kb(sh.size) end end },
      ui.row{
        ui.button{ "Photo", hint = "Space", on_press = shoot },
        ui.button{ "Record", hint = "R", on_press = function() ui.toast("Recording isn't available yet") end },
      },
      ui.text{ s.bind.status, style = "small" },
      ui.text{ s.bind.detail, style = "small", wrap = true },
    },
    ui.column{},
  },
}
win:on_key("Space", shoot)
win:on_key("r", function() ui.toast("Recording isn't available yet") end)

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

  -- 1. open/close 10x: nothing may leak (the first open initialises the
  --    driver once per boot, so the baseline is taken after it).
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

  -- 2. 10 s of capture with the preview up.
  local c, e = camera.open{}
  if not c then
    sc("capture_fps", "FAIL", "open: " .. tostring(e))
    print(string.format("SELFCHECK %s DONE FAIL", ID))
    power.unlock(lock)
    return
  end
  cam = c
  cam:preview(PREVIEW)
  timer.sleep(1500)                         -- AE settles, the plane is placed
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

  -- 3. A still, and its JPEG header.
  local path = "data:/selfcheck.jpg"
  local n, se = cam:still(path)
  if not n then
    sc("still", "FAIL", tostring(se))
  else
    local data = fs.read(path)
    local ok = data and #data == n and data:byte(1) == 0xFF and data:byte(2) == 0xD8 and data:byte(3) == 0xFF
               and data:byte(#data - 1) == 0xFF and data:byte(#data) == 0xD9
    -- SOF0 frame size (FF C0 len(2) prec(1) h(2) w(2))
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

  -- 4. Close: the claim and the buffers go with it.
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
  elseif id == "shot" then shoot() end
end

function on_suspend() stop() end
function on_resume() if not cam then start() end end

if pcall(fs.list, "data:/pictures") then load_shots("data:/pictures") end
start()
timer.every(1000, show_status)
