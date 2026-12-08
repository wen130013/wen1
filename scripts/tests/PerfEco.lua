local GameState = require("core.GameState")
local Ledger = require("systems.MilitaryLedger")
local Units = require("data.Units")
require("main")
local gameStart = Start
local frames, done = 0, false
function Start() gameStart(); SubscribeToEvent("Update","H") end
function H()
  frames=frames+1
  if done or frames<60 then return end
  done=true
  local N=10
  -- ① reconcile 单国
  local f = GameState.factions[GameState.playerFactionId]
  local t0=os.clock()
  for _=1,N do Ledger.reconcile(GameState, f) end
  print(string.format("[PerfEco] reconcile 单国 = %.2f ms", (os.clock()-t0)*1000/N))
  -- ② reconcile 全部国家
  local t1=os.clock()
  for _=1,N do
    for _,ff in pairs(GameState.factions) do if ff.alive ~= false then Ledger.reconcile(GameState, ff) end end
  end
  print(string.format("[PerfEco] reconcile 全部国家 = %.2f ms", (os.clock()-t1)*1000/N))
  -- ③ factionMix
  local t2=os.clock()
  for _=1,N do
    for _,ff in pairs(GameState.factions) do if ff.alive ~= false then Units.factionMix(GameState, ff) end end
  end
  print(string.format("[PerfEco] factionMix 全部国家 = %.2f ms", (os.clock()-t2)*1000/N))
  engine:Exit()
end
