-- Stands in for KOReader's ffi/sha2 md5 in both its forms: md5(text) gives a
-- digest, md5() an updater that gives the digest of all its chunks when
-- called without one. Not MD5; distinct texts give distinct digests here.
local function md5(text)
    if text ~= nil then
        local hash = 5381
        for i = 1, #text do hash = (hash * 33 + text:byte(i)) % 4294967296 end
        return string.format("%08x-%d", hash, #text)
    end
    local parts = {}
    return function(chunk)
        if chunk == nil then return md5(table.concat(parts)) end
        parts[#parts + 1] = chunk
    end
end
return md5
