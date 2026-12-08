local Ledger = require("systems.MilitaryLedger")
-- 造：甲(1) 有省1；占领了乙(2) 的省 2（occupiedBy=1，但 ownerId=2，且不在甲的 provinces 里）
local gs = { factions = {
    [1] = { id=1, name="甲", provinces={1}, capitalId=1, armySize=0 },
    [2] = { id=2, name="乙", provinces={2}, capitalId=2, armySize=0 },
  }, provinces = {
    [1] = { id=1, ownerId=1, occupiedBy=nil, garrison=100, morale=100, neighbors={2} },
    [2] = { id=2, ownerId=2, occupiedBy=1,   garrison=50,  morale=100, neighbors={1} },
  }, armies={}, battles={}, wars={}, relations={} }
local f = gs.factions[1]
local entries, total = Ledger.snapshot(gs, f)
print("[Chk] 甲 provinces 表 =", #f.provinces, "(只含省1)")
print("[Chk] snapshot 找到的 entries =", #entries, " 总兵力 =", total)
for i,e in ipairs(entries) do print("[Chk]   entry",i,"省",e.source.id,"garrison=",e.size) end
print("[Chk] 期望: 省1(100) + 占领的省2(50) = 150")
