-- A translation can be resumed across page turns. Keep its snapshot immutable.
local char_pattern = "[%z\1-\127\194-\244][\128-\191]*"

local function read(path)
  local file = io.open(path, "rb")
  if not file then return end
  local data = file:read("*a")
  file:close()
  return data
end

local function refresh(env)
  local now = os.time()
  local interval = (not env.version or now - env.started < 30) and 1 or 30
  if env.checked and now >= env.checked and now - env.checked < interval then return end
  env.checked = now
  local version = read(env.path .. ".ver")
  version = version and version:match("^([^\r\n]+)\r?\n?$")
  if not version or version == env.version then return end
  local data = read(env.path .. ".txt")
  if not data then return end
  local header, body = data:match("^([^\r\n]+)\r?\n?(.*)$")
  if header ~= version then return end
  local missing = {}
  for ch in body:gmatch("[^\r\n]+") do
    if not ch:match("^" .. char_pattern .. "$") then return end
    missing[ch] = true
  end
  env.missing, env.version = missing, version
end

local function init(env)
  env.started, env.missing = os.time(), {}
  env.path = rime_api.get_user_data_dir():gsub("\\", "/") .. "/qi_local/qi_missing_glyphs"
  refresh(env)
end

local function supported(text, missing)
  for ch in text:gmatch(char_pattern) do
    if missing[ch] then return false end
  end
  return true
end

local function filter(input, env)
  refresh(env)
  local missing = env.missing
  if not next(missing) then
    for cand in input:iter() do yield(cand) end
    return
  end
  for cand in input:iter() do
    if supported(cand.text, missing) then yield(cand) end
  end
end

return { init = init, func = filter }
