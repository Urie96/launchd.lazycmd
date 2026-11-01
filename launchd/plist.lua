-- `launchctl print` 输出的解析。
--
-- man launchctl 明确说这份输出 "is NOT API in any sense at all"，所以这里不假设任何
-- 字段名，只按花括号嵌套还原结构：
--   key = value / key = { ... } / key => value（environment 那种）/ 裸值（数组元素）
local M = {}

local function strip(value) return (value:gsub('^%s+', ''):gsub('%s+$', '')) end

function M.decode(output)
  local root = {}
  local stack = { root }

  for raw in (output or ''):gmatch '[^\r\n]+' do
    local line = strip(raw)

    if line ~= '' then
      local top = stack[#stack]

      if line == '}' or line == ']' then
        if #stack > 1 then table.remove(stack) end
      else
        local key, value
        local k, v = line:match '^(.-)%s*=>%s*(.*)$'
        if k then
          key, value = k, v
        else
          k, v = line:match '^(.-)%s*=%s*(.*)$'
          if k then key, value = k, v end
        end

        if key then
          key = key:match '^"(.*)"$' or strip(key)
          if value == '{' or value == '[' then
            local child = {}
            top[key] = child
            table.insert(stack, child)
          else
            top[key] = value
          end
        else
          -- 没有分隔符：数组元素（arguments = { /nix/store/... } 里的那种），
          -- 以及 "submitted job. ignore execute allowed" 这类裸标记
          top[#top + 1] = line
        end
      end
    end
  end

  return root
end

-- `launchctl print <target>` 的顶层是 `target = { ... }`，取出那个服务本体。
-- 给了 key（target）就直接取，否则退化成「顶层第一个嵌套表」。
function M.job(decoded, key)
  if type(decoded) ~= 'table' then return {} end
  if key and type(decoded[key]) == 'table' then return decoded[key] end
  for _, value in pairs(decoded) do
    if type(value) == 'table' then return value end
  end
  return decoded
end

return M
