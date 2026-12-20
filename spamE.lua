-- Standalone Anti-Idle
-- Sends a harmless key press every 30 seconds to prevent Roblox idle kick.

local VIM = game:GetService("VirtualInputManager")
local Players = game:GetService("Players")

local INTERVAL = 30
local KEY = Enum.KeyCode.E

local function nudge()
	local char = Players.LocalPlayer.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not hum or hum.Health <= 0 then return end
	VIM:SendKeyEvent(true, KEY, false, game)
	task.wait(0.05)
	VIM:SendKeyEvent(false, KEY, false, game)
end

task.spawn(function()
	while true do
		task.wait(INTERVAL)
		nudge()
	end
end)