local Rayfield = loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
local Window = Rayfield:CreateWindow({
	Name = "Glacier Guardian Helper",
	LoadingTitle = "Glacier Guardian Helper",
	LoadingSubtitle = "dodge + finish skip/start + click spam",
	ConfigurationSaving = { Enabled = false },
	KeySystem = false,
})
local Tab = Window:CreateTab("BossZone", nil)

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Remote = game:GetService("ReplicatedStorage")
	.Shared.Framework.Network.Remote.RemoteEvent

-- ===== CONFIG =====
local BOSS_NAME              = "Glacier Guardian"
local BOSS_CENTER            = Vector3.new(16000, 1005, 1.3)
local MAX_ARENA_RADIUS       = 72      -- updated at runtime from Barrier.Size.Z/2
local HIT_LENIENCY           = 1
local DODGE_LEAD             = 1.75
local AOE_DODGE_LEAD         = 2.0
local SIDEWAY_DODGE_LEAD     = 2.0
local AOE_POST_WAIT          = 0.2
local ATTACK_POST_WAIT       = 0.2
local TP_COOLDOWN            = 0.12
local ZONE_HEIGHT_PAD        = 2.5
local AOE_GAP                = 10
local AOE_GAP_BIAS           = 2.0
local SIDEWAY_SAFE_DIST      = 85
local SIDEWAY_EXTRA_BUFFER   = 8
local MIN_SAFE_RADIUS        = 8
local FINISH_WAIT            = 5.0
local FINISH_TP_POS          = Vector3.new(65.96, 9.29, -94.89)
local TP_CONFIRM_TOL         = 3
local TP_CONFIRM_TIMEOUT     = 10
local CLICK_INTERVAL         = 0.3
-- ================

local RING_WIDTH = { Easy = 20, Medium = 24, Hard = 28, Insane = 32, Demon = 32 }
local SHAPES = {
	AOE           = { Kind = "Rings",  Gap = AOE_GAP },
	SlashSideways = { Kind = "Cone",   Radius = 75, Angle = 150 },
	SlashVertical = { Kind = "Line",   Length = 110, Width = 20 },
	Throw         = { Kind = "Circle", Radius = 16, At = "Target" },
}

local zones = {}
local zoneOrder = {}
local attacks = {}
local ringWidth = RING_WIDTH.Easy

local selectedDifficulty = "Easy"
local autoDodge       = true
local autoStart       = true
local autoClick       = true
local currentZoneId   = nil
local lastTp          = 0
local holdUntil       = 0
local holdPos         = nil
local holdReason      = nil
local finishThread    = nil
local clickThread     = nil
local clickCount      = 0
local minigameActive  = false
local movementLocked  = false

local bossCenter = BOSS_CENTER

local function updateBossCenter()
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("BasePart") and d.Name == "Barrier" then
			local bx, bz = d.Position.X, d.Position.Z
			if math.abs(bx - BOSS_CENTER.X) < 60 and math.abs(bz - BOSS_CENTER.Z) < 60 then
				bossCenter = Vector3.new(bx, BOSS_CENTER.Y, bz)
				return true
			end
		end
	end
	return false
end

local function updateArenaRadius()
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("BasePart") and d.Name == "Barrier" then
			local bx, bz = d.Position.X, d.Position.Z
			if math.abs(bx - BOSS_CENTER.X) < 60 and math.abs(bz - BOSS_CENTER.Z) < 60 then
				MAX_ARENA_RADIUS = math.max(20, d.Size.Z / 2 - 3)
				return true
			end
		end
	end
	return false
end

local function clampToArena(p)
	local off = flat(p - bossCenter)
	if off.Magnitude > MAX_ARENA_RADIUS then
		off = off.Unit * MAX_ARENA_RADIUS
		return Vector3.new(bossCenter.X + off.X, p.Y, bossCenter.Z + off.Z)
	end
	return p
end

local function now() return workspace:GetServerTimeNow() end
local function toVec3(v)
	if typeof(v) == "Vector3" then return v end
	if typeof(v) == "CFrame" then return v.Position end
	return nil
end
local function flat(v) return Vector3.new(v.X, 0, v.Z) end
local function flatDist(a, b) return (flat(a) - flat(b)).Magnitude end

local function normalizeAttack(raw)
	local s = tostring(raw or ""):lower():gsub("[%s_%-]", "")
	if s:find("sideways", 1, true) or s:find("sideway", 1, true) then return "SlashSideways" end
	if s:find("vertical", 1, true) then return "SlashVertical" end
	if s:find("throw", 1, true) then return "Throw" end
	if s:find("aoe", 1, true) then return "AOE" end
	return tostring(raw or "")
end

local function getHRP()
	local c = Players.LocalPlayer.Character
	return c and c:FindFirstChild("HumanoidRootPart")
end

local function tpTo(pos)
	local hrp = getHRP()
	if not hrp or typeof(pos) ~= "Vector3" then return false end
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
	hrp.CFrame = CFrame.new(pos)
	return true
end

local function applyDifficulty(diff)
	selectedDifficulty = diff
	ringWidth = RING_WIDTH[diff] or 20
end

local function getIntoRing(rw, gap, distBossToTarget, distBossToPoint)
	local period = rw + gap
	if period <= 0 then return 0 end
	return (distBossToPoint - distBossToTarget + rw / 2) % period
end

local function isInsideAttack(atk, testPos)
	local atkName = normalizeAttack(atk.Attack)
	local shape = SHAPES[atkName]
	if not shape then return false end

	local boss = bossCenter
	local target = atk.Target or boss
	local facing = atk.Facing or Vector3.new(0, 0, 1)
	local origin = (shape.At == "Target") and target or boss

	if shape.Kind == "Circle" then
		return flatDist(testPos, origin) <= math.max(0, shape.Radius - HIT_LENIENCY)

	elseif shape.Kind == "Rings" then
		local dBossTgt = flatDist(boss, target)
		local dBossPt  = flatDist(boss, testPos)
		local into = getIntoRing(ringWidth, shape.Gap, dBossTgt, dBossPt)
		return into >= HIT_LENIENCY and into <= (ringWidth - HIT_LENIENCY)

	elseif shape.Kind == "Cone" then
		local off = flat(testPos - boss)
		local d = off.Magnitude
		if d > math.max(0, shape.Radius - HIT_LENIENCY) then return false end
		if d < 1 then return true end
		local dir = flat(facing)
		if dir.Magnitude < 1e-3 then return true end
		local cosHalf = math.cos(math.rad(shape.Angle) / 2)
		return off.Unit:Dot(dir.Unit) >= cosHalf

	elseif shape.Kind == "Line" then
		local off = flat(testPos - boss)
		local dir = flat(facing)
		if dir.Magnitude < 1e-3 then
			return atk.Target and (flatDist(testPos, atk.Target) <= shape.Width) or false
		end
		dir = dir.Unit
		local along = off:Dot(dir)
		local lateral = math.abs(off:Dot(dir:Cross(Vector3.new(0, 1, 0))))
		local inLine = along >= -4 and along <= math.max(0, shape.Length - HIT_LENIENCY)
			and lateral <= math.max(0, shape.Width / 2 + HIT_LENIENCY)
		local nearTarget = atk.Target and (flatDist(testPos, atk.Target) <= shape.Width * 0.75) or false
		return inLine or nearTarget
	end
	return false
end

local function touchOrder(id)
	for i = #zoneOrder, 1, -1 do
		if zoneOrder[i] == id then table.remove(zoneOrder, i) end
	end
	table.insert(zoneOrder, id)
end
local function removeOrder(id)
	for i = #zoneOrder, 1, -1 do
		if zoneOrder[i] == id then table.remove(zoneOrder, i) end
	end
	if currentZoneId == id then currentZoneId = nil end
end

local function pruneExpired()
	local t = now()
	for id, z in pairs(zones) do
		if z.EndT and t > z.EndT + 2 then
			zones[id] = nil
			removeOrder(id)
		end
	end
	for id, a in pairs(attacks) do
		if a.HitAt and t > a.HitAt + 0.8 then attacks[id] = nil end
	end
end

local function getTwoZones()
	local out = {}
	for i = #zoneOrder, 1, -1 do
		local id = zoneOrder[i]
		local z = zones[id]
		if z then
			table.insert(out, { id = id, z = z })
			if #out == 2 then break end
		end
	end
	if #out == 2 then out[1], out[2] = out[2], out[1] end
	return out
end

local function getOtherZone(twoZones)
	for _, e in ipairs(twoZones) do
		if e.id ~= currentZoneId then return e end
	end
	return twoZones[1]
end

local function getActiveAttacks(t)
	local list = {}
	for _, a in pairs(attacks) do
		if not a.HitAt or t <= a.HitAt + 0.8 then
			table.insert(list, a)
		end
	end
	table.sort(list, function(a, b)
		return (a.HitAt or math.huge) < (b.HitAt or math.huge)
	end)
	return list
end

local function aoeSafePosition(atk, twoZones, hrp)
	for _, e in ipairs(twoZones) do
		if not isInsideAttack(atk, e.z.Pos) then
			return e.z.Pos, ("AOE zone #%s"):format(tostring(e.id)), e.id
		end
	end

	local dBossTgt = atk.Target and flatDist(bossCenter, atk.Target) or 0
	local gapMid   = dBossTgt + ringWidth / 2 + AOE_GAP / 2
	local safeDist = math.max(MIN_SAFE_RADIUS, gapMid - AOE_GAP_BIAS)

	local baseDir = (atk.Target and flat(atk.Target - bossCenter)) or flat(hrp.Position - bossCenter)
	if baseDir.Magnitude < 1e-3 then baseDir = Vector3.new(1, 0, 0) end
	baseDir = baseDir.Unit

	local probeAngles = { 0, 0.35, -0.35, 0.7, -0.7, 1.05, -1.05, 1.4, -1.4, math.pi }
	local probeRadii  = { safeDist, safeDist + 4, safeDist - 4, gapMid, gapMid + 5 }

	for _, ang in ipairs(probeAngles) do
		local c, s = math.cos(ang), math.sin(ang)
		local dir = Vector3.new(baseDir.X * c - baseDir.Z * s, 0, baseDir.X * s + baseDir.Z * c).Unit
		for _, r in ipairs(probeRadii) do
			r = math.max(MIN_SAFE_RADIUS, r)
			local cand = Vector3.new(bossCenter.X + dir.X * r, bossCenter.Y, bossCenter.Z + dir.Z * r)
			if not isInsideAttack(atk, cand) then
				return clampToArena(cand), ("AOE gap r=%.0f ang=%.2f"):format(r, ang), nil
			end
		end
	end

	local fallback = Vector3.new(
		bossCenter.X + baseDir.X * (safeDist + 30),
		bossCenter.Y,
		bossCenter.Z + baseDir.Z * (safeDist + 30)
	)
	return clampToArena(fallback), ("AOE outer r=%.0f"):format(safeDist + 30), nil
end

local function sidewaySafePosition(atk, twoZones, hrp)
	local facing = atk.Facing and flat(atk.Facing)
	if not facing or facing.Magnitude < 1e-3 then
		local away = flat(hrp.Position - bossCenter)
		if away.Magnitude < 1e-3 then away = Vector3.new(1, 0, 0) end
		facing = away.Unit
	else
		facing = facing.Unit
	end

	local behindDir = (-facing)
	local targetDist = SIDEWAY_SAFE_DIST + SIDEWAY_EXTRA_BUFFER

	local dest = Vector3.new(
		bossCenter.X + behindDir.X * targetDist,
		bossCenter.Y,
		bossCenter.Z + behindDir.Z * targetDist
	)

	local guard = 0
	while isInsideAttack(atk, dest) and guard < 6 do
		guard = guard + 1
		targetDist = targetDist + 5
		dest = Vector3.new(
			bossCenter.X + behindDir.X * targetDist,
			bossCenter.Y,
			bossCenter.Z + behindDir.Z * targetDist
		)
	end

	return clampToArena(dest), ("Sideway behind r=%.0f"):format(flatDist(dest, bossCenter)), nil
end

-- ===== BOSS CLICK SPAM =====
local function startClicks()
	if clickThread then task.cancel(clickThread); clickThread = nil end
	clickThread = task.spawn(function()
		while autoClick and minigameActive and not movementLocked do
			clickCount = clickCount + 1
			Remote:FireServer("BossClick", clickCount)
			task.wait(CLICK_INTERVAL)
		end
		clickThread = nil
	end)
end

local function stopClicks()
	if clickThread then task.cancel(clickThread); clickThread = nil end
end

-- ===== FINISH-TRIGGERED SKIP + START =====
local function triggerSkipAndStart()
	if finishThread then task.cancel(finishThread); finishThread = nil end
	finishThread = task.spawn(function()
		tpTo(FINISH_TP_POS)

		local deadline = now() + TP_CONFIRM_TIMEOUT
		local confirmed = false
		while now() < deadline do
			local hrp = getHRP()
			if hrp and (hrp.Position - FINISH_TP_POS).Magnitude <= TP_CONFIRM_TOL then
				confirmed = true
				break
			end
			tpTo(FINISH_TP_POS)
			task.wait(0.1)
		end
		if not confirmed then finishThread = nil; return end

		local waitEnd = now() + FINISH_WAIT
		while now() < waitEnd do
			if not autoStart then finishThread = nil; return end
			local hrp = getHRP()
			if hrp and (hrp.Position - FINISH_TP_POS).Magnitude > TP_CONFIRM_TOL then
				tpTo(FINISH_TP_POS)
			end
			task.wait(0.1)
		end
		if not autoStart then finishThread = nil; return end

		applyDifficulty(selectedDifficulty)
		Remote:FireServer("SkipMinigameCooldown", BOSS_NAME)
		task.wait(0.5)
		if autoStart then
			Remote:FireServer("StartMinigame", BOSS_NAME, selectedDifficulty)
		end
		finishThread = nil
	end)
end

-- ===== LISTENER =====
Remote.OnClientEvent:Connect(function(name, ...)
	local args = { ... }

	if name == "FinishMinigame" then
		minigameActive = false
		movementLocked = true
		stopClicks()
		zones = {}; zoneOrder = {}; attacks = {}
		currentZoneId = nil
		holdUntil = 0; holdPos = nil; holdReason = nil; lastTp = 0
		if autoStart then triggerSkipAndStart() end

	elseif name == "BossZone" then
		local id, posArg, radius, startT, endT, replacedId = args[1], args[2], args[3], args[4], args[5], args[6]
		if id == nil then return end
		local pos = toVec3(posArg)
		if pos == nil then
			zones[id] = nil
			removeOrder(id)
		else
			if replacedId and zones[replacedId] then
				zones[replacedId] = nil
				removeOrder(replacedId)
			end
			zones[id] = {
				Pos = pos,
				Radius = tonumber(radius) or 12,
				StartT = tonumber(startT),
				EndT = tonumber(endT),
			}
			touchOrder(id)
		end

	elseif name == "BossAttack" then
		local list = args[1]
		if type(list) ~= "table" then return end
		local arr = (list[1] and type(list[1]) == "table") and list or { list }
		for _, d in ipairs(arr) do
			if type(d) == "table" and (d.Id or d.Attack) then
				local id = d.Id or ("atk_" .. tostring(d.Attack))
				attacks[id] = {
					Id = id,
					Attack = normalizeAttack(d.Attack),
					Target = toVec3(d.Target),
					Facing = toVec3(d.Facing),
					StartedAt = tonumber(d.StartedAt),
					HitAt = tonumber(d.HitAt),
				}
			end
		end

	elseif name == "BossAttackResolved" then
		local id = args[1]
		if id ~= nil then attacks[id] = nil end

	elseif name == "StartMinigame" then
		minigameActive = true
		movementLocked = false
		zones = {}; zoneOrder = {}; attacks = {}
		currentZoneId = nil
		holdUntil = 0; holdPos = nil; holdReason = nil
		clickCount = 0
		local payload = args[1]
		if type(payload) == "table" and payload.Difficulty then
			applyDifficulty(payload.Difficulty)
		else
			applyDifficulty(selectedDifficulty)
		end
		updateBossCenter()
		updateArenaRadius()
		if autoClick then startClicks() end
	end
end)

-- ===== UI =====
local zonesParagraph  = Tab:CreateParagraph({ Title = "BossZones (0)", Content = "Waiting..." })
local attackParagraph = Tab:CreateParagraph({ Title = "Incoming Attack", Content = "None" })
local stateParagraph  = Tab:CreateParagraph({ Title = "Dodge State", Content = "Idle" })

Tab:CreateButton({
	Name = "Skip & Start Now",
	Callback = function()
		task.spawn(function()
			applyDifficulty(selectedDifficulty)
			Remote:FireServer("SkipMinigameCooldown", BOSS_NAME)
			task.wait(0.5)
			Remote:FireServer("StartMinigame", BOSS_NAME, selectedDifficulty)
		end)
	end,
})

Tab:CreateToggle({
	Name = "Auto Skip & Start (on Finish)",
	CurrentValue = true,
	Callback = function(v) autoStart = v end,
})

Tab:CreateDropdown({
	Name = "Difficulty",
	Options = { "Easy", "Medium", "Hard", "Insane", "Demon" },
	CurrentOption = { "Easy" },
	MultipleOptions = false,
	Callback = function(option)
		applyDifficulty(type(option) == "table" and option[1] or option)
	end,
})

Tab:CreateToggle({
	Name = "Auto Dodge",
	CurrentValue = true,
	Callback = function(v) autoDodge = v end,
})

Tab:CreateToggle({
	Name = "Auto BossClick Spam (0.3s)",
	CurrentValue = true,
	Callback = function(v)
		autoClick = v
		if v and minigameActive and not movementLocked then startClicks()
		elseif not v then stopClicks() end
	end,
})

-- ===== MAIN LOOP =====
RunService.Heartbeat:Connect(function()
	pruneExpired()

	if movementLocked then
		stateParagraph:Set({ Title = "Dodge State", Content = "LOCKED (finish/start transition)" })
		return
	end
	if not minigameActive then
		stateParagraph:Set({ Title = "Dodge State", Content = "IDLE (not in minigame)" })
		return
	end
	if not autoDodge then return end

	local t = now()
	local twoZones = getTwoZones()
	local hrp = getHRP()
	if not hrp then return end

	if currentZoneId == nil then
		if #twoZones > 0 then
			currentZoneId = twoZones[#twoZones].id
		else
			local newest, newestOrder = nil, -1
			for id, z in pairs(zones) do
				if z and not (z.EndT and t > z.EndT) then
					for i = #zoneOrder, 1, -1 do
						if zoneOrder[i] == id and i > newestOrder then
							newestOrder = i
							newest = id
							break
						end
					end
				end
			end
			if newest then
				currentZoneId = newest
			end
		end
	end

	if holdPos and t < holdUntil then
		local activeNow = getActiveAttacks(t)
		local newThreat = nil
		for _, a in ipairs(activeNow) do
			local rem = a.HitAt and (a.HitAt - t) or math.huge
			local lead = DODGE_LEAD
			if a.Attack == "AOE" then lead = AOE_DODGE_LEAD
			elseif a.Attack == "SlashSideways" then lead = SIDEWAY_DODGE_LEAD end
			if rem <= lead and rem > -0.25 and isInsideAttack(a, holdPos) then
				newThreat = a
				break
			end
		end

		if not newThreat then
			if flatDist(hrp.Position, holdPos) > 4 and (t - lastTp) >= TP_COOLDOWN then
				tpTo(holdPos + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
				lastTp = t
			end
			stateParagraph:Set({
				Title = "Dodge State",
				Content = ("HOLD %s (%.2fs)"):format(tostring(holdReason or "SAFE"), holdUntil - t),
			})
			return
		end

		holdPos = nil
		holdReason = nil
		holdUntil = 0
	elseif holdPos and t >= holdUntil then
		holdPos = nil
		holdReason = nil
	end

	local activeList = getActiveAttacks(t)
	local soonest = activeList[1]
	local curZone = currentZoneId and zones[currentZoneId] or nil

	if soonest then
		local rem = soonest.HitAt and (soonest.HitAt - t) or 0
		local atkName = soonest.Attack

		local lead = DODGE_LEAD
		if atkName == "AOE" then lead = AOE_DODGE_LEAD
		elseif atkName == "SlashSideways" then lead = SIDEWAY_DODGE_LEAD end

		if rem <= lead and rem > -0.25 then

			if atkName == "AOE" then
				local needsAoe = isInsideAttack(soonest, hrp.Position)
					or (curZone and isInsideAttack(soonest, curZone.Pos))
				if needsAoe then
					local dest, why, zoneId = aoeSafePosition(soonest, twoZones, hrp)
					if zoneId then
						currentZoneId = zoneId
						holdPos = nil
						holdReason = nil
					else
						holdPos = dest
						holdReason = why
						holdUntil = (soonest.HitAt or t) + AOE_POST_WAIT
					end
					if (t - lastTp) >= TP_COOLDOWN then
						tpTo(dest + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
						lastTp = t
					end
					stateParagraph:Set({ Title = "Dodge State", Content = why })
					return
				end

			elseif atkName == "SlashSideways" then
				local needsSideway = isInsideAttack(soonest, hrp.Position)
					or (curZone and isInsideAttack(soonest, curZone.Pos))
				if needsSideway then
					local dest, why, zoneId = sidewaySafePosition(soonest, twoZones, hrp)
					if zoneId then
						currentZoneId = zoneId
					end
					holdPos = dest
					holdReason = why
					holdUntil = (soonest.HitAt or t) + ATTACK_POST_WAIT
					if (t - lastTp) >= TP_COOLDOWN then
						tpTo(dest + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
						lastTp = t
					end
					stateParagraph:Set({ Title = "Dodge State", Content = why })
					return
				end

			elseif atkName == "Throw" or atkName == "SlashVertical" then
				local threatened = isInsideAttack(soonest, hrp.Position)
					or (curZone and isInsideAttack(soonest, curZone.Pos))
				if threatened and #twoZones >= 2 then
					local other = getOtherZone(twoZones)
					if other and other.id ~= currentZoneId then
						currentZoneId = other.id
						if (t - lastTp) >= TP_COOLDOWN then
							tpTo(other.z.Pos + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
							lastTp = t
						end
						stateParagraph:Set({
							Title = "Dodge State",
							Content = ("%s -> Zone #%s (stay)"):format(atkName, tostring(other.id)),
						})
						return
					end
				end
			end
		end
	end

	if curZone then
		if flatDist(hrp.Position, curZone.Pos) > 5 and (t - lastTp) >= TP_COOLDOWN then
			tpTo(curZone.Pos + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
			lastTp = t
		end
		stateParagraph:Set({
			Title = "Dodge State",
			Content = ("HOLD Zone #%s"):format(tostring(currentZoneId)),
		})
	else
		stateParagraph:Set({ Title = "Dodge State", Content = "Waiting for BossZone..." })
	end
end)

-- ===== DISPLAY LOOP =====
task.spawn(function()
	while true do
		local list = getTwoZones()
		if #list == 0 then
			zonesParagraph:Set({ Title = "BossZones (0)", Content = "Waiting..." })
		else
			local lines = {}
			for idx, e in ipairs(list) do
				local cur = (e.id == currentZoneId) and " [CUR]" or ""
				table.insert(lines, ("Zone %d (#%s)%s: (%.1f, %.1f, %.1f) r=%.1f"):format(
					idx, tostring(e.id), cur,
					e.z.Pos.X, e.z.Pos.Y, e.z.Pos.Z, e.z.Radius or 0))
			end
			zonesParagraph:Set({
				Title = ("BossZones (%d)"):format(#list),
				Content = table.concat(lines, "\n"),
			})
		end

		local atk = getActiveAttacks(now())[1]
		if atk then
			local rem = atk.HitAt and (atk.HitAt - now()) or 0
			attackParagraph:Set({
				Title = ("Incoming Attack (#%s)"):format(tostring(atk.Id or "?")),
				Content = ("%s | rem=%.2fs | tgt=%s"):format(
					atk.Attack, rem,
					atk.Target and ("(%.1f, %.1f, %.1f)"):format(atk.Target.X, atk.Target.Y, atk.Target.Z) or "nil"),
			})
		else
			attackParagraph:Set({ Title = "Incoming Attack", Content = "None" })
		end

		task.wait(0.1)
	end
end)

-- ===== AUTO START ON EXECUTION =====
task.spawn(function()
	task.wait(5)
	if autoStart and not minigameActive and not movementLocked then
		applyDifficulty(selectedDifficulty)
		Remote:FireServer("SkipMinigameCooldown", BOSS_NAME)
		task.wait(0.5)
		if autoStart and not minigameActive and not movementLocked then
			Remote:FireServer("StartMinigame", BOSS_NAME, selectedDifficulty)
		end
	end
end)