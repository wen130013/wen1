function Start()
    local ok, err = pcall(function()
        local MP = require("data.MapPack")
        local fs = GetFileSystem()
        for _, mm in ipairs(MP.listAvailable()) do
            local e = mm.entry or {}
            local cand = e.NEUTRAL_WHOLE_IMAGE_PATH or e.WHOLE_IMAGE_PATH or e.BITMAP_PATH
            local ex = "nil"
            if cand then
                local okE, r = pcall(function() return fs:FileExists(cand) end)
                ex = okE and tostring(r) or ("ERR "..tostring(r))
            end
            print(string.format("[PP] %-8s %-32s exists=%s", mm.id, tostring(cand), ex))
        end
    end)
    if not ok then print("[PP] ERR "..tostring(err)) end
    engine:Exit()
end
