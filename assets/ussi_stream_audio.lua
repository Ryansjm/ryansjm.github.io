-- Better USSI helper: streaming map capture + experience audio dump
-- Executor: Synapse/compatible (HttpGet, request, writefile, readfile, gethui optional)

local env = (getgenv and getgenv()) or _G

-- Cleanup previous run (GUI/loop) if re-executed
if env.__BetterUSSI_Cleanup then
	pcall(env.__BetterUSSI_Cleanup)
end

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")
local ContentProvider = game:GetService("ContentProvider")
local CoreGui = (gethui and gethui()) or game:GetService("CoreGui")

local CONFIG_FILE = "better_ussi_config.json"
local AUDIO_DIR = "ussi_audio/"
-- Pinned to reviewed commit snapshots (update intentionally)
local USSI_COMMIT = "80f427d6dc18c47ace9cc800df82a3712ee403a9"
local USSI_URL = "https://raw.githubusercontent.com/rbxlx/UniversalSynSaveInstance/" .. USSI_COMMIT .. "/saveinstance.luau"
local ORION_COMMIT = "3b0bcba89893baa65d36b12b33e70e93ebc8b122"
local ORION_URL = "https://raw.githubusercontent.com/GhostDuckyy/UI-Libraries/" .. ORION_COMMIT .. "/Orion/source.lua"

local defaults = {
	mode = "optimized",
	Decompile = true,
	DecompileTimeout = 10,
	SaveBytecode = false,
	NilInstances = false,
	IgnoreDefaultProperties = true,
	Binary = true,
	ShowStatus = true,
	StreamWait = 1.0,
	StreamHeight = 5,
	StreamTimeout = 60,
	AudioPreload = true,
	GridRadius = 400,
	GridStep = 200,
	Delay = 0.25,
	OverwriteAudio = false,
	AutoCache = false,
	AutoCacheDistance = 75,
	AutoCacheInterval = 2,
}

local function copyTable(t)
	local o = {}
	for k, v in pairs(t) do o[k] = v end
	return o
end

local cfg = copyTable(defaults)
if isfile and isfile(CONFIG_FILE) then
	pcall(function()
		local d = HttpService:JSONDecode(readfile(CONFIG_FILE))
		if type(d) == "table" then
			for k, v in pairs(d) do
				if defaults[k] ~= nil then cfg[k] = v end
			end
		end
	end)
end

local function num(v, def, minv, maxv)
	v = tonumber(v)
	if v == nil then return def end
	if minv and v < minv then v = minv end
	if maxv and v > maxv then v = maxv end
	return v
end

local function sanitizeCfg()
	cfg.StreamWait = num(cfg.StreamWait, defaults.StreamWait, 0, 60)
	cfg.StreamHeight = num(cfg.StreamHeight, defaults.StreamHeight, 0, 500)
	cfg.StreamTimeout = num(cfg.StreamTimeout, defaults.StreamTimeout, 1, 300)
	cfg.GridRadius = num(cfg.GridRadius, defaults.GridRadius, 10, 5000)
	cfg.GridStep = num(cfg.GridStep, defaults.GridStep, 10, 1000)
	cfg.Delay = num(cfg.Delay, defaults.Delay, 0, 30)
	cfg.AutoCacheDistance = num(cfg.AutoCacheDistance, defaults.AutoCacheDistance, 5, 5000)
	cfg.AutoCacheInterval = num(cfg.AutoCacheInterval, defaults.AutoCacheInterval, 0.25, 120)
	cfg.DecompileTimeout = num(cfg.DecompileTimeout, defaults.DecompileTimeout, 1, 120)
	if type(cfg.mode) ~= "string" or cfg.mode == "" then cfg.mode = defaults.mode end
	cfg.Decompile = not not cfg.Decompile
	cfg.SaveBytecode = not not cfg.SaveBytecode
	cfg.NilInstances = not not cfg.NilInstances
	cfg.IgnoreDefaultProperties = not not cfg.IgnoreDefaultProperties
	cfg.Binary = not not cfg.Binary
	cfg.ShowStatus = not not cfg.ShowStatus
	cfg.AudioPreload = not not cfg.AudioPreload
	cfg.OverwriteAudio = not not cfg.OverwriteAudio
	cfg.AutoCache = not not cfg.AutoCache
end
sanitizeCfg()

local function saveCfg()
	sanitizeCfg()
	if writefile then
		pcall(writefile, CONFIG_FILE, HttpService:JSONEncode(cfg))
	end
end

local function log(msg)
	print("[BetterUSSI]", msg)
end

local function req()
	return (syn and syn.request) or http_request or request
end

local busy = false
local cancelRequested = false

local function getUSSI()
	local src = game:HttpGet(USSI_URL, true)
	local fn, err = loadstring(src, "saveinstance")
	if not fn then error("USSI compile failed: " .. tostring(err)) end
	return fn()
end

local function hrp()
	local lp = Players.LocalPlayer
	local c = lp and lp.Character
	return c and c:FindFirstChild("HumanoidRootPart")
end

-- ===== Streaming capture =====
-- Keep cache nil-parented to avoid collisions/duplicate saves/running scripts.
local StreamCache = env.__USSI_StreamCache or Instance.new("Folder")
StreamCache.Name = "USSI_StreamCache"
if StreamCache.Parent ~= nil then
	StreamCache.Parent = nil
end
env.__USSI_StreamCache = StreamCache

-- Strong-key map of original instance -> cloned instance. Persists across re-exec.
local cloneOf = env.__USSI_CloneOf or {}
env.__USSI_CloneOf = cloneOf

local function isCapturable(inst)
	if not inst or not inst.Parent then return false end
	if inst == StreamCache then return false end
	if inst:IsA("Terrain") or inst:IsA("Camera") then return false end
	local lp = Players.LocalPlayer
	if lp and lp.Character and (inst == lp.Character or inst:IsDescendantOf(lp.Character)) then return false end
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character and (inst == p.Character or inst:IsDescendantOf(p.Character)) then return false end
	end
	return true
end

local function shallowClone(src)
	-- Clone only the root node (no children) so we can merge additively.
	local saved = {}
	for _, child in ipairs(src:GetChildren()) do
		local okSave, oldArch = pcall(function()
			local v = child.Archivable
			child.Archivable = false
			return v
		end)
		if okSave then
			saved[child] = oldArch
		end
	end

	local oldRootArch = src.Archivable
	local okClone, copyOrErr = pcall(function()
		src.Archivable = true
		return src:Clone()
	end)
	-- Always restore original archivable flags, even on clone failure.
	pcall(function() src.Archivable = oldRootArch end)
	for child, oldArch in pairs(saved) do
		pcall(function() child.Archivable = oldArch end)
	end

	if not okClone or not copyOrErr then
		return nil, copyOrErr
	end
	copyOrErr.Archivable = true
	return copyOrErr
end

local function merge(src, parent)
	if not isCapturable(src) then return false end
	local copy = cloneOf[src]
	local created = false
	if not copy or not copy.Parent then
		local err
		copy, err = shallowClone(src)
		if not copy then
			-- Fallback: container for clonable children (loses root props)
			local folder = Instance.new("Folder")
			folder.Name = tostring(src.Name) .. "_partial"
			folder.Parent = parent
			cloneOf[src] = folder
			copy = folder
			created = true
			log("Partial clone fallback for " .. tostring(src:GetFullName()) .. ": " .. tostring(err))
		else
			copy.Parent = parent
			cloneOf[src] = copy
			created = true
		end
	end
	for _, child in ipairs(src:GetChildren()) do
		merge(child, copy)
	end
	return created
end

local function remapRefs()
	for _, inst in ipairs(StreamCache:GetDescendants()) do
		if inst:IsA("ObjectValue") then
			local v = inst.Value
			if v and cloneOf[v] then inst.Value = cloneOf[v] end
		end
		if inst:IsA("JointInstance") then
			pcall(function() if inst.Part0 and cloneOf[inst.Part0] then inst.Part0 = cloneOf[inst.Part0] end end)
			pcall(function() if inst.Part1 and cloneOf[inst.Part1] then inst.Part1 = cloneOf[inst.Part1] end end)
		end
		-- WeldConstraint/constraints/attachments use these property names in many classes
		pcall(function() if inst.Part0 and cloneOf[inst.Part0] then inst.Part0 = cloneOf[inst.Part0] end end)
		pcall(function() if inst.Part1 and cloneOf[inst.Part1] then inst.Part1 = cloneOf[inst.Part1] end end)
		pcall(function() if inst.Attachment0 and cloneOf[inst.Attachment0] then inst.Attachment0 = cloneOf[inst.Attachment0] end end)
		pcall(function() if inst.Attachment1 and cloneOf[inst.Attachment1] then inst.Attachment1 = cloneOf[inst.Attachment1] end end)
		pcall(function() if inst.Adornee and cloneOf[inst.Adornee] then inst.Adornee = cloneOf[inst.Adornee] end end)
		if inst:IsA("Model") then
			pcall(function()
				local pp = inst.PrimaryPart
				if pp and cloneOf[pp] then inst.PrimaryPart = cloneOf[pp] end
			end)
		end
	end
end

local function capturePass()
	-- Additive merge: never replace existing cached clones (avoids losing streamed-out parts).
	local addedRoots = 0
	for _, root in ipairs(Workspace:GetChildren()) do
		if isCapturable(root) then
			local existed = cloneOf[root] and cloneOf[root].Parent ~= nil
			merge(root, StreamCache)
			if not existed and cloneOf[root] and cloneOf[root].Parent ~= nil then
				addedRoots = addedRoots + 1
			end
		end
	end
	remapRefs()
	return {added = addedRoots, total = #StreamCache:GetChildren()}
end

local function requestStream(pos)
	local lp = Players.LocalPlayer
	if not lp then return false, "no LocalPlayer" end
	local timeout = num(cfg.StreamTimeout, defaults.StreamTimeout, 1, 300)
	local ok, err = pcall(function()
		-- Client API: Player:RequestStreamAroundAsync(target, timeOut)
		return lp:RequestStreamAroundAsync(pos, timeout)
	end)
	if ok then return true end
	return false, tostring(err)
end

local function streamTo(pos, waitAfter)
	local okReq, errReq = requestStream(pos)
	task.wait(num(waitAfter or cfg.StreamWait, defaults.StreamWait, 0, 60))
	local res = capturePass()
	res.streamOk = okReq
	res.streamErr = errReq
	return okReq, res
end

local function makeGrid(center, radius, step, y)
	local pts = {}
	radius = num(radius, 400, 10, 5000)
	step = num(step, 200, 10, 1000)
	local cx, cz = center.X, center.Z
	y = y or center.Y
	local n = math.floor(radius / step)
	for ix = -n, n do
		for iz = -n, n do
			table.insert(pts, Vector3.new(cx + ix * step, y, cz + iz * step))
		end
	end
	if #pts == 0 then
		table.insert(pts, Vector3.new(cx, y, cz))
	end
	return pts
end

local function estimateGridCount(radius, step)
	radius = num(radius, 400, 10, 5000)
	step = num(step, 200, 10, 1000)
	local n = math.floor(radius / step)
	local side = (n * 2) + 1
	return side * side
end

local function capturePositions(positions, opts)
	opts = opts or {}
	sanitizeCfg()
	local waitAfter = num(opts.waitAfter or cfg.StreamWait, defaults.StreamWait, 0, 60)
	local teleport = opts.teleport == true
	local height = num(opts.height or cfg.StreamHeight, defaults.StreamHeight, 0, 500)
	local delay = num(opts.delay or cfg.Delay, defaults.Delay, 0, 30)
	local maxPoints = num(opts.maxPoints, 5000, 1, 20000)

	if busy then
		return nil, "busy (another capture is running)"
	end
	busy = true
	cancelRequested = false

	local totalAdded = 0
	local okRun, resultOrErr = pcall(function()
		local originalCFrame = nil
		local root = hrp()
		if teleport and root then
			originalCFrame = root.CFrame
		end

		local count = math.min(#positions, maxPoints)
		for i = 1, count do
			if cancelRequested then
				return {added = totalAdded, total = #StreamCache:GetChildren(), cancelled = true, processed = i - 1}
			end
			local pos = positions[i]
			local p = (typeof(pos) == "CFrame" and pos.Position) or pos
			if typeof(p) ~= "Vector3" then continue end

			-- Request stream first (no teleport required for API call).
			local okReq, errReq = requestStream(p)

			if teleport then
				local r = hrp()
				if r then
					pcall(function() r.CFrame = CFrame.new(p + Vector3.new(0, height, 0)) end)
				end
			end

			task.wait(waitAfter)
			local res = capturePass()
			totalAdded = totalAdded + (res.added or 0)
			log(("pos %d/%d (%.0f,%.0f,%.0f) req=%s +%d roots (cache=%d)%s"):format(
				i, count, p.X, p.Y, p.Z, tostring(okReq), res.added or 0, res.total or #StreamCache:GetChildren(),
				okReq and "" or (" err=" .. tostring(errReq))
			))

			if delay > 0 then task.wait(delay) end
		end

		if originalCFrame then
			local r = hrp()
			if r then
				pcall(function() r.CFrame = originalCFrame end)
			end
		end

		return {added = totalAdded, total = #StreamCache:GetChildren(), cancelled = false, processed = count}
	end)

	busy = false
	if not okRun then
		cancelRequested = false
		return nil, resultOrErr
	end
	cancelRequested = false
	return resultOrErr
end

-- ===== Audio dump =====
local function ensureAudioDir()
	if makefolder and not (isfolder and isfolder(AUDIO_DIR)) then
		pcall(makefolder, AUDIO_DIR)
	end
end

local function parseAssetId(v)
	if type(v) ~= "string" then return nil end
	local id = v:match("rbxassetid://(%d+)")
		or v:match("[?&]id=(%d+)")
		or v:match("://(%d+)")
		or v:match("^%s*(%d+)%s*$")
	return id
end

local function collectSounds()
	local found = {}
	local list = {}
	local function add(id, src, soundId)
		if not id or found[id] then return end
		found[id] = true
		table.insert(list, {id = id, source = src, soundId = soundId})
	end
	for _, inst in ipairs(game:GetDescendants()) do
		if inst:IsA("Sound") then
			local id = parseAssetId(inst.SoundId)
			if id then add(id, inst:GetFullName(), inst.SoundId) end
		end
	end
	return list
end

local function preloadSounds(sounds)
	local objs = {}
	for _, s in ipairs(sounds) do
		local snd = Instance.new("Sound")
		snd.SoundId = "rbxassetid://" .. s.id
		snd.Volume = 0
		snd.Parent = (gethui and gethui()) or CoreGui
		table.insert(objs, snd)
	end
	pcall(function() ContentProvider:PreloadAsync(objs) end)
	for _, o in ipairs(objs) do
		pcall(function() o:Destroy() end)
	end
	return #objs
end

local function detectAudioExt(bytes)
	if type(bytes) ~= "string" or #bytes < 4 then return nil end
	local b1, b2, b3, b4 = bytes:byte(1, 4)
	if b1 == 0x4F and b2 == 0x67 and b3 == 0x67 and b4 == 0x53 then return "ogg" end -- OggS
	if b1 == 0x52 and b2 == 0x49 and b3 == 0x46 and b4 == 0x46 then return "wav" end -- RIFF
	if b1 == 0x49 and b2 == 0x44 and b3 == 0x33 then return "mp3" end -- ID3
	if b1 == 0xFF and b2 and b2 >= 0xE0 then return "mp3" end -- MPEG frame sync
	if bytes:sub(1, 4) == "fLaC" then return "flac" end
	return nil
end

local function fetchAudioBytes(id)
	local r = req()
	local tries = {}
	if r then
		table.insert(tries, "https://assetdelivery.roblox.com/v2/assetId/" .. id)
		table.insert(tries, "https://assetdelivery.roblox.com/v1/asset/?id=" .. id)
		table.insert(tries, "https://www.roblox.com/asset/?id=" .. id)
	end
	for _, url in ipairs(tries) do
		local ok, res = pcall(function()
			return r({Url = url, Method = "GET", Headers = {["User-Agent"] = "Roblox/WinInet"}})
		end)
		if ok and type(res) == "table" then
			local body = res.Body
			local code = res.StatusCode or res.Status
			if type(body) == "string" and (code == 200 or code == 302 or code == 304) then
				if body:sub(1, 1) == "{" or body:sub(1, 1) == "[" then
					local okj, j = pcall(function() return HttpService:JSONDecode(body) end)
					if okj and type(j) == "table" then
						local loc = j.location or j.Location
						if not loc and j.locations and j.locations[1] then
							loc = j.locations[1].location or j.locations[1].Location
						end
						if type(loc) == "string" and #loc > 8 then
							local ok2, res2 = pcall(function()
								return r({Url = loc, Method = "GET", Headers = {["User-Agent"] = "Roblox/WinInet"}})
							end)
							if ok2 and type(res2) == "table" and type(res2.Body) == "string" and #res2.Body > 64 then
								return res2.Body, "v2-location", (res2.StatusCode or res2.Status)
							end
						end
					end
				elseif #body > 64 then
					return body, url, code
				end
			end
		end
	end
	local okg, body = pcall(function()
		return game:HttpGet("https://assetdelivery.roblox.com/v1/asset/?id=" .. id)
	end)
	if okg and type(body) == "string" and #body > 64 then
		return body, "HttpGet", 200
	end
	return nil, "fetch failed (asset may be private/unauthorized for this context)", nil
end

local function removeOldAudioVariants(base)
	for _, ext in ipairs({"ogg", "mp3", "wav", "flac", "bin"}) do
		local p = base .. "." .. ext
		if isfile and isfile(p) then
			pcall(function() delfile(p) end)
		end
	end
end

local function findExistingAudio(base)
	for _, ext in ipairs({"ogg", "mp3", "wav", "flac", "bin"}) do
		local p = base .. "." .. ext
		if isfile and isfile(p) then return p, ext end
	end
	return nil
end

local function dumpAudios(opts)
	opts = opts or {}
	sanitizeCfg()
	ensureAudioDir()
	local sounds = collectSounds()
	log("found " .. #sounds .. " unique sound ids")

	local doPreload = opts.preload
	if doPreload == nil then doPreload = cfg.AudioPreload end
	if doPreload then
		log("preloading sounds via ContentProvider (in-game load only; does not grant file access)...")
		pcall(function() preloadSounds(sounds) end)
	end

	local overwrite = opts.overwrite
	if overwrite == nil then overwrite = cfg.OverwriteAudio end

	local okCount, failCount = 0, 0
	local manifest = {}
	for i, s in ipairs(sounds) do
		local base = AUDIO_DIR .. s.id
		local existingPath, existingExt = findExistingAudio(base)
		if existingPath and not overwrite then
			okCount = okCount + 1
			table.insert(manifest, {id = s.id, file = existingPath, ext = existingExt, source = s.source, soundId = s.soundId, skipped = true})
		else
			local body, src, code = fetchAudioBytes(s.id)
			local ext = body and detectAudioExt(body) or nil
			if body and ext and writefile then
				if overwrite then
					removeOldAudioVariants(base)
				end
				local path = base .. "." .. ext
				local okW, wErr = pcall(writefile, path, body)
				if okW then
					okCount = okCount + 1
					table.insert(manifest, {id = s.id, file = path, bytes = #body, ext = ext, source = s.source, soundId = s.soundId, via = src, status = code})
					log(("saved %s (%d bytes, %s) [%d/%d]"):format(path, #body, ext, i, #sounds))
				else
					failCount = failCount + 1
					table.insert(manifest, {id = s.id, error = "write failed: " .. tostring(wErr), source = s.source, soundId = s.soundId})
				end
			else
				failCount = failCount + 1
				local errMsg = tostring(src)
				if body and not ext then
					errMsg = "unrecognized audio format (not saved)"
				end
				table.insert(manifest, {id = s.id, error = errMsg, status = code, source = s.source, soundId = s.soundId})
				warn("[BetterUSSI] audio failed " .. tostring(s.id) .. ": " .. errMsg)
			end
			task.wait(num(opts.delay, 0.15, 0, 10))
		end
	end
	pcall(function()
		if writefile then
			writefile(AUDIO_DIR .. "manifest.json", HttpService:JSONEncode(manifest))
		end
	end)
	return {total = #sounds, saved = okCount, failed = failCount, dir = AUDIO_DIR, manifest = AUDIO_DIR .. "manifest.json"}
end

-- ===== Auto cache =====
local autoRunning = false
local autoGen = 0
local lastAutoPos = nil
local lastAutoTime = 0
local autoConnAdded = nil

local function autoCacheTick(force)
	sanitizeCfg()
	if busy then return false, "busy" end
	local p = hrp()
	if not p then return false, "no HRP" end
	local pos = p.Position
	local now = os.clock()
	local moved = (not lastAutoPos) or ((pos - lastAutoPos).Magnitude >= cfg.AutoCacheDistance)
	local due = (now - lastAutoTime) >= cfg.AutoCacheInterval
	local nudged = lastAutoTime == 0
	-- Rescan on movement or DescendantAdded nudge; interval is fallback.
	if not (force or moved or nudged or due) then return false, "skip" end
	if (not force) and (not moved) and (not nudged) and due then
		-- standing still: only periodic fallback every interval; still allow
	end

	busy = true
	local okRun, a, b = pcall(function()
		local okReqInner, errReq = requestStream(pos)
		task.wait(cfg.StreamWait)
		local res = capturePass()
		res.streamOk = okReqInner
		res.streamErr = errReq
		return okReqInner, res
	end)
	busy = false

	if not okRun then
		lastAutoTime = os.clock()
		return false, tostring(a)
	end

	local okReq, res = a, b
	if okReq then
		lastAutoPos = pos
		lastAutoTime = os.clock()
	else
		-- don't advance lastAutoPos on failure; advance time to avoid tight loop
		lastAutoTime = os.clock()
	end

	return okReq, {
		streamOk = okReq,
		streamErr = res and res.streamErr,
		added = res and res.added or 0,
		total = res and res.total or #StreamCache:GetChildren(),
	}
end

local function stopAutoCache()
	autoRunning = false
	autoGen = autoGen + 1
	cfg.AutoCache = false
	if autoConnAdded then
		pcall(function() autoConnAdded:Disconnect() end)
		autoConnAdded = nil
	end
	saveCfg()
	log("Auto-cache stopped")
end

local function startAutoCache()
	if autoRunning then return end
	autoRunning = true
	autoGen = autoGen + 1
	local myGen = autoGen
	cfg.AutoCache = true
	lastAutoTime = 0
	saveCfg()
	log("Auto-cache started")

	-- Wake early when new descendants appear.
	if autoConnAdded then pcall(function() autoConnAdded:Disconnect() end) end
	autoConnAdded = Workspace.DescendantAdded:Connect(function(desc)
		if isCapturable(desc) then
			lastAutoTime = 0 -- nudge
		end
	end)

	task.spawn(function()
		while autoRunning and myGen == autoGen do
			local ok, res = pcall(autoCacheTick, false)
			if ok and res ~= false and type(res) == "table" then
				-- successful tick; optionally log verbose
				if (res.added or 0) > 0 then
					log(("auto-cache: +%d roots (cache=%d)"):format(res.added or 0, res.total or 0))
				end
			elseif ok == false then
				log("auto-cache tick error: " .. tostring(res))
			end
			task.wait(0.5)
		end
	end)
end

-- ===== Save wrapper =====
local function saveWithUSSI(extra)
	sanitizeCfg()
	local synsaveinstance = getUSSI()
	local opts = {
		mode = cfg.mode,
		Decompile = cfg.Decompile,
		DecompileTimeout = cfg.DecompileTimeout,
		SaveBytecode = cfg.SaveBytecode,
		NilInstances = cfg.NilInstances,
		IgnoreDefaultProperties = cfg.IgnoreDefaultProperties,
		Binary = cfg.Binary,
		ShowStatus = cfg.ShowStatus,
	}
	if type(extra) == "table" then
		for k, v in pairs(extra) do
			opts[k] = v
		end
	end
	return synsaveinstance(opts)
end

-- ===== Public API (exported before UI so it's available even if UI load fails) =====
local api = {
	capturePositions = capturePositions,
	makeGrid = makeGrid,
	streamTo = streamTo,
	dumpAudios = dumpAudios,
	collectSounds = collectSounds,
	saveWithUSSI = saveWithUSSI,
	StreamCache = StreamCache,
	cfg = cfg,
	saveCfg = saveCfg,
	sanitizeCfg = sanitizeCfg,
	startAutoCache = startAutoCache,
	stopAutoCache = stopAutoCache,
	autoCacheTick = autoCacheTick,
	capturePass = capturePass,
	requestStream = requestStream,
	cancel = function() cancelRequested = true end,
	isBusy = function() return busy end,
}
env.BetterUSSI = api

-- ===== Minimal GUI (Orion) =====
local gui = nil

local function makeGui()
	local okLib, OrionLib = pcall(function()
		return loadstring(game:HttpGet(ORION_URL))()
	end)
	if not okLib or not OrionLib then
		warn("[BetterUSSI] Orion UI failed to load: " .. tostring(OrionLib))
		return nil
	end

	local Window = OrionLib:MakeWindow({
		Name = "Better USSI (rbxlx fork)",
		HidePremium = false,
		SaveConfig = true,
		ConfigFolder = "BetterUSSI_Orion",
		IntroEnabled = false
	})

	local function notify(msg)
		msg = tostring(msg)
		log(msg)
		pcall(function()
			OrionLib:MakeNotification({Name = "BetterUSSI", Content = msg:sub(1, 180), Time = 3})
		end)
	end

	local TabStream = Window:MakeTab({Name = "Stream/Save", Icon = "rbxassetid://4483345998", PremiumOnly = false})
	local TabAudio = Window:MakeTab({Name = "Audio", Icon = "rbxassetid://4483345998", PremiumOnly = false})
	local TabInfo = Window:MakeTab({Name = "Info", Icon = "rbxassetid://4483345998", PremiumOnly = false})

	TabStream:AddSection({Name = "USSI Save"})
	TabStream:AddButton({Name = "Save (optimized) via USSI", Callback = function()
		task.spawn(function()
			notify("Saving optimized...")
			local ok, err = pcall(function() saveWithUSSI({mode = "optimized"}) end)
			if ok then notify("Save done (optimized).") else notify("Save error: " .. tostring(err)) end
		end)
	end})
	TabStream:AddButton({Name = "Save StreamCache via USSI", Callback = function()
		task.spawn(function()
			notify("Saving USSI_StreamCache (client-side clone cache; Terrain not included)...")
			local ok, err = pcall(function()
				saveWithUSSI({mode = "full", Object = StreamCache, FilePath = "streamcache_" .. tostring(game.PlaceId)})
			end)
			if ok then notify("Saved StreamCache.") else notify("Save error: " .. tostring(err)) end
		end)
	end})

	TabStream:AddSection({Name = "Auto Cache (while moving)"})
	TabStream:AddToggle({Name = "Auto-cache as I move (requests stream + merges)", Default = cfg.AutoCache == true, Callback = function(v)
		sanitizeCfg()
		if v then startAutoCache() else stopAutoCache() end
	end})
	TabStream:AddButton({Name = "Auto-cache tick now", Callback = function()
		task.spawn(function()
			local ok, res = autoCacheTick(true)
			if ok and type(res) == "table" then
				notify(("Auto tick: added=%s total=%s"):format(tostring(res.added), tostring(res.total)))
			else
				notify("Auto tick: " .. tostring(type(res) == "table" and (res.streamErr or "failed") or res))
			end
		end)
	end})

	TabStream:AddSection({Name = "Streaming Capture"})
	TabStream:AddButton({Name = "Capture around player (1 pos)", Callback = function()
		task.spawn(function()
			local p = hrp(); if not p then return notify("No HumanoidRootPart") end
			local ok, res = streamTo(p.Position, cfg.StreamWait)
			if ok and type(res) == "table" then
				notify(("Capture ok. added=%s total=%s"):format(tostring(res.added), tostring(res.total)))
			else
				local err = (type(res) == "table" and res.streamErr) or res
				notify("Capture failed: " .. tostring(err))
			end
		end)
	end})
	TabStream:AddButton({Name = "Capture grid (uses radius/step)", Callback = function()
		task.spawn(function()
			local p = hrp(); if not p then return notify("No HumanoidRootPart") end
			sanitizeCfg()
			local est = estimateGridCount(cfg.GridRadius, cfg.GridStep)
			if est > 5000 then
				return notify(("Grid too large (%d points). Increase step or lower radius."):format(est))
			end
			local pts = makeGrid(p.Position, cfg.GridRadius, cfg.GridStep, p.Position.Y)
			notify("Streaming " .. #pts .. " points...")
			local res, err = capturePositions(pts, {waitAfter = cfg.StreamWait, teleport = false, delay = cfg.Delay})
			if res then
				notify(("Grid done. added=%d total=%d%s"):format(res.added or 0, res.total or 0, res.cancelled and " (cancelled)" or ""))
			else
				notify("Grid error: " .. tostring(err))
			end
		end)
	end})
	TabStream:AddButton({Name = "Teleport + capture grid", Callback = function()
		task.spawn(function()
			local p = hrp(); if not p then return notify("No HumanoidRootPart") end
			sanitizeCfg()
			local est = estimateGridCount(cfg.GridRadius, cfg.GridStep)
			if est > 5000 then
				return notify(("Grid too large (%d points). Increase step or lower radius."):format(est))
			end
			local pts = makeGrid(p.Position, cfg.GridRadius, cfg.GridStep, p.Position.Y)
			notify("Teleport-capturing " .. #pts .. " points (will restore CFrame)...")
			local res, err = capturePositions(pts, {waitAfter = cfg.StreamWait, teleport = true, height = cfg.StreamHeight, delay = cfg.Delay})
			if res then
				notify(("Teleport grid done. added=%d total=%d%s"):format(res.added or 0, res.total or 0, res.cancelled and " (cancelled)" or ""))
			else
				notify("Grid error: " .. tostring(err))
			end
		end)
	end})
	TabStream:AddButton({Name = "Cancel capture", Callback = function()
		cancelRequested = true
		notify("Cancel requested.")
	end})
	TabStream:AddButton({Name = "Clear StreamCache", Callback = function()
		for _, c in ipairs(StreamCache:GetChildren()) do pcall(function() c:Destroy() end) end
		for k in pairs(cloneOf) do cloneOf[k] = nil end
		notify("StreamCache cleared.")
	end})

	TabStream:AddSection({Name = "Capture Settings"})
	TabStream:AddSlider({Name = "Grid Radius", Min = 50, Max = 5000, Default = cfg.GridRadius, Color = Color3.fromRGB(255,255,255), Increment = 50, ValueName = "studs", Callback = function(v) cfg.GridRadius = num(v, defaults.GridRadius, 10, 5000); saveCfg() end})
	TabStream:AddSlider({Name = "Grid Step", Min = 25, Max = 1000, Default = cfg.GridStep, Color = Color3.fromRGB(255,255,255), Increment = 25, ValueName = "studs", Callback = function(v) cfg.GridStep = num(v, defaults.GridStep, 10, 1000); saveCfg() end})
	TabStream:AddSlider({Name = "Stream Wait", Min = 0, Max = 10, Default = cfg.StreamWait, Color = Color3.fromRGB(255,255,255), Increment = 0.25, ValueName = "sec", Callback = function(v) cfg.StreamWait = num(v, defaults.StreamWait, 0, 60); saveCfg() end})
	TabStream:AddSlider({Name = "Move Delay", Min = 0, Max = 5, Default = cfg.Delay, Color = Color3.fromRGB(255,255,255), Increment = 0.05, ValueName = "sec", Callback = function(v) cfg.Delay = num(v, defaults.Delay, 0, 30); saveCfg() end})
	TabStream:AddSlider({Name = "Teleport Height", Min = 0, Max = 200, Default = cfg.StreamHeight, Color = Color3.fromRGB(255,255,255), Increment = 1, ValueName = "studs", Callback = function(v) cfg.StreamHeight = num(v, defaults.StreamHeight, 0, 500); saveCfg() end})
	TabStream:AddSlider({Name = "Stream Timeout", Min = 1, Max = 120, Default = cfg.StreamTimeout, Color = Color3.fromRGB(255,255,255), Increment = 1, ValueName = "sec", Callback = function(v) cfg.StreamTimeout = num(v, defaults.StreamTimeout, 1, 300); saveCfg() end})
	TabStream:AddSlider({Name = "Auto-cache distance", Min = 10, Max = 1000, Default = cfg.AutoCacheDistance, Color = Color3.fromRGB(255,255,255), Increment = 5, ValueName = "studs", Callback = function(v) cfg.AutoCacheDistance = num(v, defaults.AutoCacheDistance, 5, 5000); saveCfg() end})
	TabStream:AddSlider({Name = "Auto-cache interval", Min = 0.5, Max = 30, Default = cfg.AutoCacheInterval, Color = Color3.fromRGB(255,255,255), Increment = 0.5, ValueName = "sec", Callback = function(v) cfg.AutoCacheInterval = num(v, defaults.AutoCacheInterval, 0.25, 120); saveCfg() end})

	TabAudio:AddSection({Name = "Audio Dump"})
	TabAudio:AddParagraph("How it works", "Scans game for Sound.SoundId, optionally preloads via ContentProvider (in-game load only), then downloads bytes via request/assetdelivery and writes to ussi_audio/<id>.<ext>. Extension is detected from bytes (ogg/mp3/wav/flac). Unrecognized formats are not saved. Private/experience-only assets may 403.")
	TabAudio:AddToggle({Name = "Preload before download", Default = cfg.AudioPreload == true, Callback = function(v) cfg.AudioPreload = not not v; saveCfg() end})
	TabAudio:AddToggle({Name = "Overwrite existing files", Default = cfg.OverwriteAudio == true, Callback = function(v) cfg.OverwriteAudio = not not v; saveCfg() end})
	TabAudio:AddButton({Name = "Dump experience audio", Callback = function()
		task.spawn(function()
			notify("Collecting/dumping sounds...")
			local ok, res = pcall(function()
				return dumpAudios({preload = cfg.AudioPreload, overwrite = cfg.OverwriteAudio, delay = 0.15})
			end)
			if ok then
				notify(("Audio done. total=%d saved=%d failed=%d dir=%s"):format(res.total, res.saved, res.failed, res.dir))
			else
				notify("Audio error: " .. tostring(res))
			end
		end)
	end})

	TabInfo:AddSection({Name = "Notes / Limits"})
	TabInfo:AddParagraph("Streaming", "Uses Player:RequestStreamAroundAsync(pos, timeout). After wait, merges Workspace roots additively into a nil-parented cache (no replace on stream-out). Client-side clones are best-effort and NOT a full server-side map. Terrain is not cloned.")
	TabInfo:AddParagraph("Audio", "Download is not conversion. Files keep detected format; .mp3 is only used when bytes look like MP3. Private assets may require authorization and can fail with 403.")
	TabInfo:AddParagraph("Safety", "USSI/Orion are loaded from pinned commit URLs (not floating main). Review code before running. Use only on experiences/assets you own or have permission to copy.")
	TabInfo:AddParagraph("API", "getgenv().BetterUSSI = {capturePositions, makeGrid, streamTo, dumpAudios, collectSounds, saveWithUSSI, StreamCache, cfg, saveCfg, startAutoCache, stopAutoCache, autoCacheTick, cancel, isBusy}")
	TabInfo:AddButton({Name = "Copy API snippet", Callback = function()
		local s = [[local B=getgenv().BetterUSSI
-- capture around player:
local p=game.Players.LocalPlayer.Character.HumanoidRootPart.Position
B.streamTo(p,1)
-- grid:
local pts=B.makeGrid(p,500,200,p.Y)
B.capturePositions(pts,{waitAfter=1,teleport=false,delay=0.25})
-- save cache (client-side, no terrain):
B.saveWithUSSI({mode="full",Object=B.StreamCache,FilePath="map_cache"})
-- audio:
B.dumpAudios({preload=true,overwrite=false})]]
		if setclipboard then setclipboard(s); notify("API snippet copied.") else notify("No setclipboard.") end
	end})

	gui = Window
	return Window
end

local okGui, guiErr = pcall(makeGui)
if not okGui then
	warn("[BetterUSSI] GUI error: " .. tostring(guiErr))
end

if cfg.AutoCache then
	startAutoCache()
end

env.__BetterUSSI_Cleanup = function()
	pcall(stopAutoCache)
	cancelRequested = true
	if gui and gui.Destroy then
		pcall(function() gui:Destroy() end)
	end
	pcall(function()
		for _, g in ipairs(CoreGui:GetChildren()) do
			if g.Name == "Orion" then pcall(function() g:Destroy() end) end
		end
	end)
end

log("Loaded. BetterUSSI API exported to getgenv().BetterUSSI")
