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
local BOSS_NAME          = "Glacier Guardian"
local BOSS_CENTER        = Vector3.new(16000, 1005, 1.3)   -- fallback if Barrier not found
local HIT_LENIENCY       = 1
local DODGE_LEAD         = 0.5
local POST_DODGE_HOLD    = 0.2
local TP_COOLDOWN        = 0.12
local ZONE_HEIGHT_PAD    = 3
local AOE_GAP            = 10
local FINISH_WAIT        = 5.0
local FINISH_TP_POS      = Vector3.new(65.96, 9.29, -94.89)
local TP_CONFIRM_TOL     = 3
local TP_CONFIRM_TIMEOUT = 10
local CLICK_INTERVAL     = 0.3
local DEBUG_DODGE        = true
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
local dodgeUntil      = 0
local finishThread    = nil
local clickThread     = nil
local clickCount      = 0
local minigameActive  = false
local movementLocked  = false

-- ===== RUNTIME BOSS CENTER =====
local bossCenter = BOSS_CENTER
local function updateBossCenter()
	-- Find the Barrier part of the active arena
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("BasePart") and d.Name == "Barrier" then
			local bc = Vector3.new(d.Position.X, bossCenter.Y, d.Position.Z)
			if (bc - bossCenter).Magnitude > 1 then
				bossCenter = bc
			end
			return true
		end
	end
	return false
end
-- =============================

local function now() return workspace:GetServerTimeNow() end
local function toVec3(v)
	if typeof(v) == "Vector3" then return v end
	if typeof(v) == "CFrame" then return v.Position end
	return nil
end
local function flat(v) return Vector3.new(v.X, 0, v.Z) end
local function flatDist(a, b) return (flat(a) - flat(b)).Magnitude end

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
	return (distBossToPoint - distBossToTarget + rw / 2) % (rw + gap)
end

local function isInsideAttack(atk, testPos)
	local shape = SHAPES[atk.Attack]
	if not shape then return false end

	local boss = bossCenter
	local target = atk.Target or boss
	local facing = atk.Facing or Vector3.new(0, 0, 1)
	local origin = boss
	if shape.At == "Target" then origin = target end

	if shape.Kind == "Circle" then
		return flatDist(testPos, origin) <= shape.Radius - HIT_LENIENCY

	elseif shape.Kind == "Rings" then
		local dBossTgt = flatDist(boss, target)
		local dBossPt  = flatDist(boss, testPos)
		local into = getIntoRing(ringWidth, shape.Gap, dBossTgt, dBossPt)
		return into >= HIT_LENIENCY and into <= ringWidth - HIT_LENIENCY

	elseif shape.Kind == "Cone" then
		local off = flat(testPos - origin)
		local d = off.Magnitude
		if d > shape.Radius - HIT_LENIENCY then return false end
		if d < 1 then return true end
		local dir = flat(facing)
		if dir.Magnitude < 1e-3 then return true end
		local cosHalf = math.cos(math.rad(shape.Angle) / 2)
		return off.Unit:Dot(dir.Unit) >= cosHalf

	elseif shape.Kind == "Line" then
		local off = flat(testPos - origin)
		local dir = flat(facing)
		if dir.Magnitude < 1e-3 then return false end
		dir = dir.Unit
		local along = off:Dot(dir)
		local lateral = off:Dot(dir:Cross(Vector3.new(0, 1, 0)))
		return along >= 0 and along <= shape.Length - HIT_LENIENCY
			and math.abs(lateral) <= shape.Width / 2 - HIT_LENIENCY
	end
	return false
end

local function aoeSafePosition(target)
	local dir = flat(target - bossCenter)
	if dir.Magnitude < 1 then dir = Vector3.new(1, 0, 0) end
	dir = dir.Unit
	local dTarget = flatDist(bossCenter, target)
	local off = ringWidth / 2 + AOE_GAP / 2
	local safeRadius = dTarget + off
	if safeRadius < off then safeRadius = off end
	local p = bossCenter + dir * safeRadius
	return Vector3.new(p.X, p.Y, p.Z)
end

local function isSafeFromAll(pos)
	local t = now()
	for id, a in pairs(attacks) do
		local rem = a.HitAt and (a.HitAt - t) or math.huge
		if rem > -0.05 and rem <= DODGE_LEAD + 0.3 then
			if isInsideAttack(a, pos) then
				return false, a
			end
		end
	end
	return true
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
		if a.HitAt and t > a.HitAt + 0.5 then attacks[id] = nil end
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

local function getSoonestAttack()
	local t = now()
	local best = nil
	for _, a in pairs(attacks) do
		if not a.HitAt or t <= a.HitAt + 0.5 then
			if not best or (a.HitAt or math.huge) < (best.HitAt or math.huge) then
				best = a
			end
		end
	end
	return best
end

local function pickDestFor(atk, twoZones, hrp)
	if atk.Attack == "AOE" and atk.Target then
		local safePos = aoeSafePosition(atk.Target)
		local safe, blocker = isSafeFromAll(safePos)
		if safe then
			return safePos, ("AOE safeR=%.0f"):format(flatDist(bossCenter, safePos))
		end
		-- Fallback: try the opposite side
		local dir = flat(atk.Target - bossCenter)
		if dir.Magnitude < 1 then dir = Vector3.new(1, 0, 0) end
		dir = dir.Unit
		local dTarget = flatDist(bossCenter, atk.Target)
		local off = ringWidth / 2 + AOE_GAP / 2
		local p = bossCenter - dir * (dTarget + off)
		return Vector3.new(p.X, p.Y, p.Z), ("AOE oppR blocked by %s"):format(tostring(blocker and blocker.Attack))
	end

	local safeZones = {}
	for _, e in ipairs(twoZones) do
		local safe = isSafeFromAll(e.z.Pos)
		if safe then
			table.insert(safeZones, e)
		end
	end
	if #safeZones > 0 then
		local best, bd = nil, math.huge
		for _, e in ipairs(safeZones) do
			local d = flatDist(hrp.Position, e.z.Pos)
			if d < bd then best, bd = e, d end
		end
		return best.z.Pos, ("zone #%s"):format(tostring(best.id))
	end

	local away = flat(hrp.Position - (atk.Target or bossCenter))
	if away.Magnitude < 1 then away = Vector3.new(1, 0, 0) end
	return hrp.Position + away.Unit * 30, "runaway"
end

-- ===== BOSS CLICK SPAM =====
local function startClicks()
	if clickThread then
		task.cancel(clickThread)
		clickThread = nil
	end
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
	if clickThread then
		task.cancel(clickThread)
		clickThread = nil
	end
end

-- ===== FINISH-TRIGGERED SKIP + START =====
local function triggerSkipAndStart()
	if finishThread then
		task.cancel(finishThread)
		finishThread = nil
	end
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

		if not confirmed then
			warn("[GG] could not confirm finish TP, aborting start")
			finishThread = nil
			return
		end

		local waitEnd = now() + FINISH_WAIT
		while now() < waitEnd do
			if not autoStart then
				finishThread = nil
				return
			end
			local hrp = getHRP()
			if hrp and (hrp.Position - FINISH_TP_POS).Magnitude > TP_CONFIRM_TOL then
				tpTo(FINISH_TP_POS)
			end
			task.wait(0.1)
		end

		if not autoStart then
			finishThread = nil
			return
		end

		applyDifficulty(selectedDifficulty)

		Remote:FireServer("SkipMinigameCooldown", BOSS_NAME)
		task.wait(0.5)

		if not autoStart then
			finishThread = nil
			return
		end

		Remote:FireServer("StartMinigame", BOSS_NAME, selectedDifficulty)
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
		dodgeUntil = 0
		lastTp = 0
		if autoStart then
			triggerSkipAndStart()
		end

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
		local arr
		if list[1] and type(list[1]) == "table" then
			arr = list
		elseif list.Id or list.Attack then
			arr = { list }
		else
			return
		end
		for _, d in ipairs(arr) do
			if type(d) == "table" and (d.Id or d.Attack) then
				local id = d.Id or (#attacks + 1)
				attacks[id] = {
					Id = id,
					Attack = d.Attack,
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
		dodgeUntil = 0
		clickCount = 0
		updateBossCenter()
		if autoClick then
			startClicks()
		end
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
		if v and minigameActive and not movementLocked then
			startClicks()
		elseif not v then
			stopClicks()
		end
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

	if currentZoneId == nil and #twoZones > 0 then
		currentZoneId = twoZones[#twoZones].id
	end

	-- dodgeUntil no longer blocks a NEW imminent attack
	if t < dodgeUntil then
		local upcoming = getSoonestAttack()
		local upcomingRem = upcoming and upcoming.HitAt and (upcoming.HitAt - t) or math.huge
		if upcomingRem > DODGE_LEAD then
			stateParagraph:Set({
				Title = "Dodge State",
				Content = ("HOLD POST-DODGE (%.2fs)"):format(dodgeUntil - t),
			})
			return
		end
	end

	local atk = getSoonestAttack()
	if atk then
		local rem = atk.HitAt and (atk.HitAt - t) or 0
		if rem <= DODGE_LEAD and rem > -0.05 then
			local myPos = hrp.Position
			local curZone = currentZoneId and zones[currentZoneId] or nil
			local needsMove = isInsideAttack(atk, myPos)
				or (curZone and isInsideAttack(atk, curZone.Pos))

			if needsMove then
				local dest, why = pickDestFor(atk, twoZones, hrp)
				if dest and (t - lastTp) >= TP_COOLDOWN then
					tpTo(dest + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
					lastTp = t
					dodgeUntil = (atk.HitAt or t) + POST_DODGE_HOLD
					stateParagraph:Set({
						Title = "Dodge State",
						Content = ("%s -> %s (hold %.2fs)"):format(atk.Attack, why, dodgeUntil - t),
					})
					if DEBUG_DODGE then
						print(("[GG] ATK=%s rem=%.2f myPos=(%.0f,%.0f,%.0f) curZone=%s insideMe=%s insideZone=%s bossCenter=(%.0f,%.0f,%.0f)"):format(
							atk.Attack, rem,
							myPos.X, myPos.Y, myPos.Z,
							tostring(currentZoneId),
							tostring(isInsideAttack(atk, myPos)),
							tostring(curZone and isInsideAttack(atk, curZone.Pos) or false),
							bossCenter.X, bossCenter.Y, bossCenter.Z
						))
					end
				end
				return
			end
		end
	end

	local hold = currentZoneId and zones[currentZoneId] or nil
	if hold then
		if flatDist(hrp.Position, hold.Pos) > 5 and (t - lastTp) >= TP_COOLDOWN then
			tpTo(hold.Pos + Vector3.new(0, ZONE_HEIGHT_PAD, 0))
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

		local atk = getSoonestAttack()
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
	if autoStart then
		applyDifficulty(selectedDifficulty)
		Remote:FireServer("SkipMinigameCooldown", BOSS_NAME)
		task.wait(0.5)
		Remote:FireServer("StartMinigame", BOSS_NAME, selectedDifficulty)
	end
end)