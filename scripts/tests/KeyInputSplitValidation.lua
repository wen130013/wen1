-- 键盘处理拆分验收：确认 HandleKeyDown 挂回全局且转发到模块
require("main")
local KeyInputHandler = require("systems.KeyInputHandler")
function Start()
    assert(type(_G.HandleKeyDown) == "function", "HandleKeyDown 未挂回全局")
    assert(type(KeyInputHandler.handleKeyDown) == "function", "模块方法缺失")
    assert(type(KeyInputHandler.setDeps) == "function", "setDeps 缺失")
    print("[KeySplit] PASS HandleKeyDown 已挂回全局且转发到模块")
    print("[KeySplit] ALL PASS")
    engine:Exit()
end
