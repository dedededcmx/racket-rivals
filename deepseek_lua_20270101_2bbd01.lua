--[[
	JAX · RACKET RIVALS — AUTO PLAY
	Delta / Luau executor. Self-resolving: hit remote, ball, court side.

	Wire format discovered from public Racket Rivals clients:
		HitEvent:FireServer(targetPos)   — RemoteEvent inside the Racket Tool
		                                    (fallback: ReplicatedStorage.RacketHitEvent)
		client cooldown 0.28s, client hit range 7.5 studs, court half-length 25,
		court center X = 0, ball candidates named *Ball* / *Shuttle* / *Tennis*.

	Anything not named above is learned at runtime by a __namecall observer:
	dash / ability remotes are picked up the moment the game fires them once.
]]

local Players            = game:GetService("Players")
local RunService         = game:GetService("RunService")
local UserInputService   = game:GetService("UserInputService")
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local ReplicatedFirst    = game:GetService("ReplicatedFirst")
local VirtualInputManager= game:GetService("VirtualInputManager")
local TweenService       = game:GetService("TweenService")

local LP = Players.LocalPlayer
if not LP then return end

local KEY_DASH    = Enum.KeyCode.Q
local KEY_ABILITY = Enum.KeyCode.E
local KEY_JUMP    = Enum.KeyCode.Space

local CFG = {
	autoPlay   = false,
	range      = 7.5,      -- studs, client-side swing gate
	cooldown   = 0.30,     -- seconds, above the 0.28 client value
	reaction   = 0.10,     -- seconds of human delay before committing to a swing
	aimDepth   = 55,       -- studs past the net on the opponent's side
	aimJitter  = 5,        -- studs of X randomness on each shot
	autoSmash  = true,
	autoJump   = true,
	autoDash   = true,
	perfectHit = true,     -- hook RacketMoveBase.DidHit
	esp        = true,
	humanize   = true,
	ballScan   = 0.20,     -- seconds between ball rescans
}

local Stats = { swings = 0, hits = 0, state = "IDLE", ball = "—", t0 = tick() }

local function log(fmt, ...)
	local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
	print("[JAX] " .. msg)
end

local function wrap(fn)
	if newcclosure then
		local ok, res = pcall(newcclosure, fn)
		if ok then return res end
	end
	return fn
end

local function ours()
	return checkcaller and checkcaller() or false
end

-- ---------------------------------------------------------------------------
-- 1 · Remote learning
-- ---------------------------------------------------------------------------

local learned = {}

local function installObserver()
	local gmt = getrawmetatable and getrawmetatable(game)
	if not gmt then return end
	local old = gmt.__namecall
	if not old then return end

	local observed = wrap(function(self, ...)
		if ours() then
			return old(self, ...)
		end
		local method = getnamecallmethod and getnamecallmethod() or ""
		if method == "FireServer" or method == "InvokeServer" then
			local ok, cls = pcall(function() return self.ClassName end)
			if ok and (cls == "RemoteEvent" or cls == "RemoteFunction") then
				local ok2, name = pcall(function() return self.Name end)
				if ok2 and name then
					local rec = learned[name]
					if rec then
						rec.count = rec.count + 1
						rec.inst  = self
					else
						learned[name] = { inst = self, count = 1 }
					end
				end
			end
		end
		return old(self, ...)
	end)

	pcall(setreadonly, gmt, false)
	gmt.__namecall = observed
	pcall(setreadonly, gmt, true)
end

local function learnedMatch(pattern)
	local best, bestCount
	for name, rec in pairs(learned) do
		if string.find(string.lower(name), pattern, 1, true) then
			if not best or rec.count > bestCount then
				best, bestCount = rec.inst, rec.count
			end
		end
	end
	return best
end

-- ---------------------------------------------------------------------------
-- 2 · Hit remote resolution
-- ---------------------------------------------------------------------------

local hitRemote

local function scoreName(n)
	local l = string.lower(n)
	if l == "rackethitevent" then return 100 end
	if l == "hitevent" then return 95 end
	if string.find(l, "hit", 1, true) then return 80 end
	if string.find(l, "swing", 1, true) then return 70 end
	return 0
end

local function scanContainer(root, depth, best, bestScore)
	if depth < 0 then return best, bestScore end
	for _, d in ipairs(root:GetChildren()) do
		if d:IsA("RemoteEvent") then
			local s = scoreName(d.Name)
			if s > bestScore then best, bestScore = d, s end
		end
		if depth > 0 then
			local ok, b, s = pcall(scanContainer, d, depth - 1, best, bestScore)
			if ok then best, bestScore = b, s end
		end
	end
	return best, bestScore
end

local function toolHitRemote()
	local char = LP.Character
	if not char then return nil end
	for _, tool in ipairs(char:GetChildren()) do
		if tool:IsA("Tool") then
			local ev = tool:FindFirstChild("HitEvent")
			if ev and ev:IsA("RemoteEvent") then return ev end
		end
	end
	return nil
end

local function resolveHit()
	if hitRemote and hitRemote.Parent then return hitRemote end

	local direct = ReplicatedStorage:FindFirstChild("RacketHitEvent")
	if direct and direct:IsA("RemoteEvent") then
		hitRemote = direct
		return hitRemote
	end

	local tool = toolHitRemote()
	if tool then
		hitRemote = tool
		return hitRemote
	end

	local best, bestScore = scanContainer(ReplicatedStorage, 2, nil, 0)
	if best and bestScore >= 80 then
		hitRemote = best
		return hitRemote
	end

	local l = learnedMatch("hit")
	if l then
		hitRemote = l
		return hitRemote
	end

	return nil
end

-- ---------------------------------------------------------------------------
-- 3 · Ball + opponents
-- ---------------------------------------------------------------------------

local BALL_PATTERNS = { "ball", "shuttle", "shuttlecock", "puck", "tennis" }

local function isCharacterPart(part)
	local node = part
	for _ = 1, 6 do
		if not node or node == workspace then break end
		if node:IsA("Model") and node:FindFirstChildOfClass("Humanoid") then return true end
		if node:IsA("Tool") then return true end
		node = node.Parent
	end
	return false
end

local function nameIsBall(name)
	local l = string.lower(name)
	for _, p in ipairs(BALL_PATTERNS) do
		if string.find(l, p, 1, true) then return true end
	end
	return false
end

local function findBall()
	local best, bestScore
	local queue = {}
	for _, c in ipairs(workspace:GetChildren()) do
		table.insert(queue, c)
		if #c:GetChildren() > 0 and c:IsA("Folder") or c:IsA("Model") then
			for _, cc in ipairs(c:GetChildren()) do
				table.insert(queue, cc)
			end
		end
	end

	for _, d in ipairs(queue) do
		if d:IsA("BasePart") and not isCharacterPart(d) then
			local score = 0
			if nameIsBall(d.Name) then
				score = 100
			elseif CFG.aggressiveBall and not d.Anchored then
				score = 30
			end
			if score > 0 then
				if d.Anchored then score = score - 30 end
				if d.Transparency >= 0.97 then score = score - 20 end
				if not best or score > bestScore then
					best, bestScore = d, score
				end
			end
		end
	end
	return best
end

local function ballVelocity(ball)
	local ok, v = pcall(function() return ball.AssemblyLinearVelocity end)
	if ok and v then return v end
	local ok2, v2 = pcall(function() return ball.Velocity end)
	if ok2 and v2 then return v2 end
	return Vector3.zero
end

local function opponents()
	local list = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p ~= LP then
			local ch = p.Character
			local root = ch and ch:FindFirstChild("HumanoidRootPart")
			local hum = ch and ch:FindFirstChildOfClass("Humanoid")
			if root and hum and hum.Health > 0 then
				table.insert(list, { player = p, root = root, hum = hum })
			end
		end
	end
	return list
end

-- ---------------------------------------------------------------------------
-- 4 · Court math
-- ---------------------------------------------------------------------------

local COURT_HALF   = 25
local COURT_LIMIT  = 25   -- X bounds, studs

local function ownSide(root)
	return root.Position.Z >= 0 and 1 or -1
end

local function interceptPoint(ball, root)
	local pos = ball.Position
	local vel = ballVelocity(ball)
	local g   = workspace.Gravity
	local targetH = root.Position.Y + 2.5

	local t = 0
	if vel.Y ~= 0 or math.abs(vel.Y) > 0.01 then
		local disc = vel.Y * vel.Y - 2 * g * (targetH - pos.Y)
		if disc >= 0 then
			local sq = math.sqrt(disc)
			local t1 = (vel.Y + sq) / g
			local t2 = (vel.Y - sq) / g
			t = math.max(t1, t2)
			if t < 0 then t = 0 end
		end
	end

	local p = pos + vel * t
	local side = ownSide(root)
	local zMin, zMax = 0, COURT_HALF * side
	if side < 0 then zMin, zMax = -COURT_HALF, 0 end

	p = Vector3.new(
		math.clamp(p.X, -COURT_LIMIT, COURT_LIMIT),
		targetH,
		math.clamp(p.Z, math.min(zMin, zMax), math.max(zMin, zMax))
	)
	return p, t
end

local function pickTargetX(root, opps)
	local sumX, n = 0, 0
	for _, o in ipairs(opps) do
		sumX = sumX + o.root.Position.X
		n = n + 1
	end
	local avg = n > 0 and (sumX / n) or 0
	local x = -math.sign(avg) * 18
	if CFG.humanize then
		x = x + math.random(-CFG.aimJitter, CFG.aimJitter)
	end
	return math.clamp(x, -22, 22)
end

-- ---------------------------------------------------------------------------
-- 5 · Actions
-- ---------------------------------------------------------------------------

local function sendKey(key)
	local ok = pcall(function()
		if keypress and keyrelease then
			keypress(key)
			task.delay(0.04, keyrelease, key)
		else
			VirtualInputManager:SendKeyEvent(true, key, false, game)
			task.delay(0.04, function()
				VirtualInputManager:SendKeyEvent(false, key, false, game)
			end)
		end
	end)
	return ok
end

local function swing(targetPos)
	local ev = resolveHit()
	if not ev then return false end
	local ok, err = pcall(function()
		ev:FireServer(targetPos)
	end)
	Stats.swings = Stats.swings + 1
	if not ok then
		log("fire failed: %s", tostring(err))
		return false
	end
	return true
end

-- ---------------------------------------------------------------------------
-- 6 · ESP
-- ---------------------------------------------------------------------------

local espBall, espBallAdorn
local espPlayers = {}

local function ensureBallAdorn(ball)
	if espBall ~= ball then
		if espBallAdorn then
			pcall(function() espBallAdorn:Destroy() end)
		end
		espBall = ball
		local a = Instance.new("BoxHandleAdornment")
		a.Name = "JAX_BALL"
		a.Size = Vector3.new(2.4, 2.4, 2.4)
		a.Adornee = ball
		a.AlwaysOnTop = true
		a.ZIndex = 5
		a.Transparency = 0.55
		a.Color3 = Color3.fromRGB(0, 220, 255)
		a.Parent = ball
		espBallAdorn = a
	end
end

local function updateESP(ball)
	if not CFG.esp then
		if espBallAdorn then pcall(function() espBallAdorn:Destroy() end) espBallAdorn = nil espBall = nil end
		for p, h in pairs(espPlayers) do
			if h then pcall(function() h:Destroy() end) end
			espPlayers[p] = nil
		end
		return
	end

	if ball then ensureBallAdorn(ball) end

	for p, h in pairs(espPlayers) do
		if not p.Parent or not p.Character then
			if h then pcall(function() h:Destroy() end) end
			espPlayers[p] = nil
		end
	end

	for _, o in ipairs(opponents()) do
		if not espPlayers[o.player] then
			local h = Instance.new("Highlight")
			h.Name = "JAX_ESP"
			h.Adornee = o.player.Character
			h.FillColor = Color3.fromRGB(255, 60, 60)
			h.FillTransparency = 0.75
			h.OutlineColor = Color3.fromRGB(255, 120, 120)
			h.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
			h.Parent = o.player.Character
			espPlayers[o.player] = h
		end
	end
end

-- ---------------------------------------------------------------------------
-- 7 · Brain
-- ---------------------------------------------------------------------------

local state = {
	ball         = nil,
	nextBallScan = 0,
	lastSwing    = 0,
	reactAt      = 0,
	lastThink    = 0,
	moveTarget   = nil,
	lastMoveSent = 0,
	dashAt       = 0,
	lastRootPos  = nil,
	teleportAt   = 0,
}

local function onHeartbeat(dt)
	if not CFG.autoPlay then
		Stats.state = "IDLE"
		return
	end

	local char = LP.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	local hum  = char and char:FindFirstChildOfClass("Humanoid")
	if not root or not hum or hum.Health <= 0 then
		Stats.state = "NO CHARACTER"
		return
	end

	local now = tick()

	-- teleport guard: don't fight the game when it moves us (spawn, lock-in)
	if state.lastRootPos and (root.Position - state.lastRootPos).Magnitude > 60 then
		state.teleportAt = now + 0.6
	end
	state.lastRootPos = root.Position
	if state.teleportAt and now < state.teleportAt then
		Stats.state = "TELEPORT"
		return
	end

	if now >= state.nextBallScan then
		state.nextBallScan = now + CFG.ballScan
		state.ball = findBall()
	end
	local ball = state.ball
	if not ball or not ball.Parent then
		Stats.state = "NO BALL"
		Stats.ball = "—"
		return
	end

	-- lobby guard: don't act until a real match is on (ball + an opponent)
	if #opponents() == 0 then
		Stats.state = "LOBBY"
		Stats.ball = "—"
		hum:MoveTo(root.Position)
		return
	end

	local bpos = ball.Position
	local dist = (root.Position - bpos).Magnitude
	Stats.ball = string.format("%.1f st", dist)

	local side = ownSide(root)
	local ballSide = bpos.Z >= 0 and 1 or -1
	local incoming = ballSide == side

	-- react gate: a fresh look at a ball on our side costs `reaction` seconds
	if incoming and state.reactAt == 0 then
		state.reactAt = now + CFG.reaction
	elseif not incoming then
		state.reactAt = 0
	end

	local target, eta = interceptPoint(ball, root)

	if incoming then
		-- dash when the ball lands far from us
		if CFG.autoDash and now >= state.dashAt and eta > 0.35 and dist > 12 then
			state.dashAt = now + 1.2
			sendKey(KEY_DASH)
		end

		if now - state.lastMoveSent > 0.05 then
			state.lastMoveSent = now
			hum:MoveTo(target)
		end

		if CFG.autoJump and eta < 0.35 and bpos.Y > root.Position.Y + 6 and dist < 14 then
			hum.Jump = true
		end

		if dist <= CFG.range and now >= state.reactAt and now - state.lastSwing >= CFG.cooldown then
			local opps = opponents()
			local tx = pickTargetX(root, opps)
			local tz = -side * CFG.aimDepth
			local smash = CFG.autoSmash and (bpos.Y > root.Position.Y + 5.5) and (dist < 10)

			if smash and CFG.autoJump and hum.FloorMaterial ~= Enum.Material.Air then
				hum.Jump = true
				task.delay(0.16, function()
					if CFG.autoPlay then
						swing(Vector3.new(tx, 0, tz))
					end
				end)
			else
				swing(Vector3.new(tx, 0, tz))
			end

			state.lastSwing = now
			state.reactAt = 0
			Stats.state = smash and "SMASH" or "SWING"
		else
			Stats.state = "CHASE"
		end
	else
		-- ball is on the opponent's side: hold a court position near the middle
		local home = Vector3.new(0, root.Position.Y, side * 14)
		if (root.Position - home).Magnitude > 6 then
			if now - state.lastMoveSent > 0.15 then
				state.lastMoveSent = now
				hum:MoveTo(home)
			end
		end
		Stats.state = "WAIT"
	end
end

-- ---------------------------------------------------------------------------
-- 8 · Perfect-hit hook
-- ---------------------------------------------------------------------------

local function installPerfectHit()
	if not CFG.perfectHit then return end
	local rf = ReplicatedFirst:FindFirstChild("Classes")
	if not rf then return end
	local rh = rf:FindFirstChild("RacketHandler")
	local mv = rh and rh:FindFirstChild("Moves")
	local base = mv and mv:FindFirstChild("RacketMoveBase")
	if not base then return end

	local ok = pcall(function()
		local module = require(base)
		local old = module.DidHit
		if not old then return end
		module.DidHit = function(...)
			local ok2, res = pcall(old, ...)
			if ok2 and res then Stats.hits = Stats.hits + 1 end
			if CFG.perfectHit then return true end
			if ok2 then return res end
			return false
		end
	end)
	if not ok then log("DidHit hook unavailable") end
end

-- ---------------------------------------------------------------------------
-- 9 · UI
-- ---------------------------------------------------------------------------

local ACCENT   = Color3.fromRGB(0, 210, 255)
local BG       = Color3.fromRGB(14, 15, 18)
local BG_ROW   = Color3.fromRGB(24, 26, 31)
local TEXT     = Color3.fromRGB(230, 232, 236)
local MUTED    = Color3.fromRGB(120, 126, 138)
local GOOD     = Color3.fromRGB(50, 220, 140)

local function new(class, props, children)
	local inst = Instance.new(class)
	for k, v in pairs(props or {}) do inst[k] = v end
	for _, c in ipairs(children or {}) do c.Parent = inst end
	return inst
end

local function corner(inst, r)
	return new("UICorner", { CornerRadius = UDim.new(0, r or 8), Parent = inst })
end

local function stroke(inst, color, thickness)
	return new("UIStroke", {
		Color = color or Color3.fromRGB(45, 48, 55),
		Thickness = thickness or 1,
		Parent = inst,
	})
end

local function makeDraggable(obj, handle)
	handle = handle or obj
	local dragging, dragStart, startPos
	handle.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = obj.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then dragging = false end
			end)
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if not dragging then return end
		if input.UserInputType ~= Enum.UserInputType.MouseMovement
			and input.UserInputType ~= Enum.UserInputType.Touch then return end
		local d = input.Position - dragStart
		local vp = workspace.CurrentCamera.ViewportSize
		local absX = obj.AbsolutePosition.X + d.X
		local absY = obj.AbsolutePosition.Y + d.Y
		absX = math.clamp(absX, 0, math.max(0, vp.X - obj.AbsoluteSize.X))
		absY = math.clamp(absY, 0, math.max(0, vp.Y - obj.AbsoluteSize.Y))
		obj.Position = UDim2.fromOffset(absX, absY)
	end)
end

local ui = {}
local parentGui

local function buildRow(parent, y, label, getter, onToggle)
	local row = new("TextButton", {
		BackgroundColor3 = BG_ROW,
		BorderSizePixel = 0,
		AutoButtonColor = false,
		Text = "",
		Size = UDim2.new(1, 0, 0, 30),
		Position = UDim2.new(0, 0, 0, y),
		Parent = parent,
	})
	corner(row, 6)
	new("TextLabel", {
		BackgroundTransparency = 1,
		Text = label,
		TextColor3 = TEXT,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Left,
		Position = UDim2.new(0, 10, 0, 0),
		Size = UDim2.new(1, -70, 1, 0),
		Parent = row,
	})
	local pill = new("TextLabel", {
		BackgroundColor3 = Color3.fromRGB(40, 43, 50),
		BorderSizePixel = 0,
		Text = getter() and "ON" or "OFF",
		TextColor3 = getter() and GOOD or MUTED,
		Font = Enum.Font.GothamBold,
		TextSize = 10,
		Position = UDim2.new(1, -52, 0.5, -9),
		Size = UDim2.fromOffset(44, 18),
		Parent = row,
	})
	corner(pill, 9)

	row.MouseButton1Click:Connect(function()
		onToggle()
		pill.Text = getter() and "ON" or "OFF"
		pill.TextColor3 = getter() and GOOD or MUTED
		pill.BackgroundColor3 = getter() and Color3.fromRGB(20, 60, 45) or Color3.fromRGB(40, 43, 50)
	end)
	return row
end

local function buildSlider(parent, y, label, min, max, getter, setter, fmt)
	local holder = new("Frame", {
		BackgroundColor3 = BG_ROW,
		BorderSizePixel = 0,
		Size = UDim2.new(1, 0, 0, 40),
		Position = UDim2.new(0, 0, 0, y),
		Parent = parent,
	})
	corner(holder, 6)
	new("TextLabel", {
		BackgroundTransparency = 1,
		Text = label,
		TextColor3 = TEXT,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Left,
		Position = UDim2.new(0, 10, 0, 4),
		Size = UDim2.new(0.6, 0, 0, 16),
		Parent = holder,
	})
	local valLbl = new("TextLabel", {
		BackgroundTransparency = 1,
		Text = fmt(getter()),
		TextColor3 = ACCENT,
		Font = Enum.Font.GothamBold,
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Right,
		Position = UDim2.new(1, -90, 0, 4),
		Size = UDim2.new(0, 80, 0, 16),
		Parent = holder,
	})
	local track = new("Frame", {
		BackgroundColor3 = Color3.fromRGB(45, 48, 55),
		BorderSizePixel = 0,
		Position = UDim2.new(0, 10, 0, 26),
		Size = UDim2.new(1, -20, 0, 6),
		Parent = holder,
	})
	corner(track, 3)
	local fill = new("Frame", {
		BackgroundColor3 = ACCENT,
		BorderSizePixel = 0,
		Size = UDim2.new((getter() - min) / (max - min), 0, 1, 0),
		Parent = track,
	})
	corner(fill, 3)
	local knob = new("TextButton", {
		BackgroundColor3 = Color3.new(1, 1, 1),
		BorderSizePixel = 0,
		Text = "",
		Size = UDim2.fromOffset(12, 12),
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.new((getter() - min) / (max - min), 0, 0.5, 0),
		Parent = track,
	})
	corner(knob, 6)

	local dragging = false
	local function setFromX(x)
		local rel = math.clamp((x - track.AbsolutePosition.X) / track.AbsoluteSize.X, 0, 1)
		local value = min + (max - min) * rel
		setter(value)
		fill.Size = UDim2.new(rel, 0, 1, 0)
		knob.Position = UDim2.new(rel, 0, 0.5, 0)
		valLbl.Text = fmt(value)
	end

	knob.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if not dragging then return end
		if input.UserInputType == Enum.UserInputType.MouseMovement
			or input.UserInputType == Enum.UserInputType.Touch then
			setFromX(input.Position.X)
		end
	end)

	return holder
end

local function buildUI()
	local ok, core = pcall(function()
		if gethui then return gethui() end
		return game:GetService("CoreGui")
	end)
	parentGui = (ok and core) or LP:WaitForChild("PlayerGui")

	local gui = new("ScreenGui", {
		Name = "JaxRacketUI",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		Parent = parentGui,
	})
	ui.gui = gui

	-- floating toggle button ------------------------------------------------
	local fab = new("TextButton", {
		Size = UDim2.fromOffset(50, 50),
		Position = UDim2.new(1, -66, 1, -108),
		BackgroundColor3 = BG,
		BorderSizePixel = 0,
		Text = "JX",
		TextColor3 = ACCENT,
		Font = Enum.Font.GothamBold,
		TextSize = 16,
		Parent = gui,
	})
	corner(fab, 25)
	stroke(fab, Color3.fromRGB(45, 48, 55), 1)

	-- main window -----------------------------------------------------------
	local win = new("Frame", {
		Size = UDim2.fromOffset(330, 500),
		Position = UDim2.new(0.5, -165, 0.5, -250),
		BackgroundColor3 = BG,
		BorderSizePixel = 0,
		Visible = false,
		Parent = gui,
	})
	corner(win, 12)
	stroke(win, Color3.fromRGB(45, 48, 55), 1)
	ui.window = win

	local header = new("Frame", {
		Size = UDim2.new(1, 0, 0, 42),
		BackgroundColor3 = Color3.fromRGB(18, 20, 24),
		BorderSizePixel = 0,
		Parent = win,
	})
	corner(header, 12)
	new("TextLabel", {
		BackgroundTransparency = 1,
		Text = "JAX · RACKET RIVALS",
		TextColor3 = TEXT,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
		TextXAlignment = Enum.TextXAlignment.Left,
		Position = UDim2.new(0, 14, 0, 0),
		Size = UDim2.new(1, -90, 1, 0),
		Parent = header,
	})
	local closeBtn = new("TextButton", {
		BackgroundTransparency = 1,
		Text = "×",
		TextColor3 = MUTED,
		Font = Enum.Font.GothamBold,
		TextSize = 20,
		Position = UDim2.new(1, -34, 0, 0),
		Size = UDim2.new(0, 34, 1, 0),
		Parent = header,
	})
	closeBtn.MouseButton1Click:Connect(function() win.Visible = false end)

	-- body
	local body = new("Frame", {
		BackgroundTransparency = 1,
		Position = UDim2.new(0, 14, 0, 52),
		Size = UDim2.new(1, -28, 1, -100),
		Parent = win,
	})

	local y = 0
	local function nextY(h) local v = y; y = y + h + 6; return v end

	local playRow = buildRow(body, nextY(30), "Auto Play", function() return CFG.autoPlay end, function()
		CFG.autoPlay = not CFG.autoPlay
		if not CFG.autoPlay then
			local char = LP.Character
			local root = char and char:FindFirstChild("HumanoidRootPart")
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			if hum and root then
				hum:MoveTo(root.Position)
			end
		end
	end)
	playRow.BackgroundColor3 = Color3.fromRGB(18, 30, 40)

	buildRow(body, nextY(30), "Auto Smash", function() return CFG.autoSmash end, function() CFG.autoSmash = not CFG.autoSmash end)
	buildRow(body, nextY(30), "Auto Jump", function() return CFG.autoJump end, function() CFG.autoJump = not CFG.autoJump end)
	buildRow(body, nextY(30), "Auto Dash", function() return CFG.autoDash end, function() CFG.autoDash = not CFG.autoDash end)
	buildRow(body, nextY(30), "Perfect Hit", function() return CFG.perfectHit end, function()
		CFG.perfectHit = not CFG.perfectHit
		if CFG.perfectHit then installPerfectHit() end
	end)
	buildRow(body, nextY(30), "ESP", function() return CFG.esp end, function() CFG.esp = not CFG.esp end)
	buildRow(body, nextY(30), "Humanize", function() return CFG.humanize end, function() CFG.humanize = not CFG.humanize end)

	buildSlider(body, nextY(40), "Hit Range", 5, 14, function() return CFG.range end, function(v) CFG.range = v end, function(v)
		return string.format("%.1f st", v)
	end)
	buildSlider(body, nextY(40), "Reaction", 0, 0.35, function() return CFG.reaction end, function(v) CFG.reaction = v end, function(v)
		return string.format("%.0f ms", v * 1000)
	end)
	buildSlider(body, nextY(40), "Aim Depth", 30, 70, function() return CFG.aimDepth end, function(v) CFG.aimDepth = v end, function(v)
		return string.format("%.0f st", v)
	end)
	buildSlider(body, nextY(40), "Aim Jitter", 0, 12, function() return CFG.aimJitter end, function(v) CFG.aimJitter = v end, function(v)
		return string.format("±%.0f", v)
	end)

	-- footer status
	local foot = new("Frame", {
		BackgroundColor3 = Color3.fromRGB(18, 20, 24),
		BorderSizePixel = 0,
		Position = UDim2.new(0, 0, 1, -48),
		Size = UDim2.new(1, 0, 0, 48),
		Parent = win,
	})
	corner(foot, 12)

	local status = new("TextLabel", {
		BackgroundTransparency = 1,
		Text = "IDLE",
		TextColor3 = ACCENT,
		Font = Enum.Font.Code,
		TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Left,
		Position = UDim2.new(0, 14, 0, 6),
		Size = UDim2.new(1, -28, 0, 16),
		Parent = foot,
	})
	local counters = new("TextLabel", {
		BackgroundTransparency = 1,
		Text = "swings 0 · hits 0 · ball —",
		TextColor3 = MUTED,
		Font = Enum.Font.Code,
		TextSize = 10,
		TextXAlignment = Enum.TextXAlignment.Left,
		Position = UDim2.new(0, 14, 0, 24),
		Size = UDim2.new(1, -28, 0, 16),
		Parent = foot,
	})
	ui.status = status
	ui.counters = counters

	local function refreshStatus()
		status.Text = Stats.state
		counters.Text = string.format("swings %d · hits %d · ball %s", Stats.swings, Stats.hits, Stats.ball)
	end
	task.spawn(function()
		while gui.Parent do
			refreshStatus()
			task.wait(0.15)
		end
	end)

	makeDraggable(win, header)

	-- fab drag vs click
	local fabDragging, fabStart, fabStartPos, moved = false, nil, nil, false
	fab.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			fabDragging = true
			moved = false
			fabStart = input.Position
			fabStartPos = fab.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					fabDragging = false
					if not moved then
						win.Visible = not win.Visible
						win.Position = UDim2.new(0.5, -165, 0.5, -250)
					end
				end
			end)
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if not fabDragging then return end
		if input.UserInputType ~= Enum.UserInputType.MouseMovement
			and input.UserInputType ~= Enum.UserInputType.Touch then return end
		local d = input.Position - fabStart
		if d.Magnitude > 6 then moved = true end
		local vp = workspace.CurrentCamera.ViewportSize
		local ax = math.clamp(fabStartPos.X.Offset + d.X, 0, vp.X - 50)
		local ay = math.clamp(fabStartPos.Y.Offset + d.Y, 0, vp.Y - 50)
		fab.Position = UDim2.fromOffset(ax, ay)
	end)
end

-- ---------------------------------------------------------------------------
-- 10 · Boot
-- ---------------------------------------------------------------------------

if getgenv().JaxRacket then
	pcall(getgenv().JaxRacket.destroy)
end

installObserver()
buildUI()
installPerfectHit()

RunService.Heartbeat:Connect(function(dt)
	local ok, err = pcall(onHeartbeat, dt)
	if not ok then
		log("brain error: %s", tostring(err))
	end
end)

task.spawn(function()
	while true do
		task.wait(CFG.ballScan)
		pcall(updateESP, state.ball)
	end
end)

getgenv().JaxRacket = {
	destroy = function()
		CFG.autoPlay = false
		if ui.gui then pcall(function() ui.gui:Destroy() end) end
		if espBallAdorn then pcall(function() espBallAdorn:Destroy() end) end
		for p, h in pairs(espPlayers) do
			if h then pcall(function() h:Destroy() end) end
			espPlayers[p] = nil
		end
		getgenv().JaxRacket = nil
		log("destroyed")
	end,
	config = CFG,
	stats = Stats,
}

log("loaded — click JX, then Auto Play")