print("[Mem] 开始")
local t0 = collectgarbage("count")
print(string.format("[Mem] 初始 %.1f MB", t0/1024))
-- 模拟 3690 万格的 Lua table
local n = 36900000
local t = {}
for i = 0, n - 1 do t[i] = i * 0.001 end
local t1 = collectgarbage("count")
print(string.format("[Mem] 装入 %d 个数字后 %.1f MB（增量 %.1f MB）", n, t1/1024, (t1-t0)/1024))
print(string.format("[Mem] 每个数字占 %.1f 字节", (t1-t0)*1024/n))
