local Placeholder = { max_bytes = 1024 * 1024 }

-- The book id written inside a placeholder by the server, or nil for any
-- other file. Only small files are opened; a real book is never unzipped here.
function Placeholder.readId(path, lfs, json)
    local attributes = lfs.attributes(path)
    if not attributes or attributes.mode ~= "file" or attributes.size > Placeholder.max_bytes then
        return nil
    end
    local ok_require, Archiver = pcall(require, "ffi/archiver")
    if not ok_require then return nil end
    local arc = Archiver.Reader:new()
    if not arc:open(path) then return nil end
    -- The reader only knows an entry once it has walked past it, so a lookup
    -- by name before iterating finds nothing.
    local ok, content = pcall(function()
        for entry in arc:iterate() do
            if entry.path == "META-INF/cwng-placeholder.json" then
                return arc:extractToMemory(entry.path)
            end
        end
    end)
    pcall(arc.close, arc)
    if not ok or type(content) ~= "string" or content == "" then return nil end
    if not json then return tonumber(content:match('"book_id"%s*:%s*"?(%d+)')) end
    local ok_json, data = pcall(json.decode, content)
    if ok_json and type(data) == "table" then return tonumber(data.book_id) end
    return nil
end

function Placeholder.matches(placeholders, path, lfs, readId)
    if not placeholders then return false end
    local size = placeholders.sizes and placeholders.sizes[path]
    if size then return lfs.attributes(path, "size") == size end
    local prefix = placeholders.prefix
    if (placeholders.recorded and placeholders.recorded[path]) or not prefix
            or path:sub(1, #prefix) ~= prefix then
        return false
    end
    return readId ~= nil and readId(path) ~= nil
end

return Placeholder
