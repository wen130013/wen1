-- 截图钩子：进局 → 打开左侧导航抽屉 → 截图
local okMain, errMain = pcall(require, "main")
local gameStart = _G.Start
local done = false
local step = 0

local function gameStartSafe()
    if type(gameStart) == "function" then gameStart() end
end

function Start()
    gameStartSafe()
    local node = Node()
    local recv = node:CreateScriptObject("LuaScriptObject")
    recv:SubscribeToEvent("Update", function()
        if done then return end
        local GS = require("core.GameState")
        if GS.phase ~= "playing" or not GS.playerFactionId then return end
        step = step + 1
        if step ~= 30 then return end
        done = true
        local ok, err = pcall(function()
            local Time = require("core.TimeSystem")
            Time.pause()
            local GameUI = require("ui.GameUI")
            local Nav = require("ui.NavigationHUD")
            local r = GameUI.refs
            local okOpen = (GameUI.toggleNavigation and GameUI.toggleNavigation()) or Nav.open(r)
            print("[NAVSHOT] 打开导航=" .. tostring(okOpen)
                .. " navMenuTitle=" .. tostring(r.navMenuTitle and r.navMenuTitle.props.text)
                .. " navCloseBtn=" .. tostring(r.navCloseBtn and r.navCloseBtn.props.text)
                .. " 条目数=" .. tostring(#(r.navigationEntries or {})))
        end)
        if not ok then print("[NAVSHOT] FAIL " .. tostring(err)) end
    end)
end
