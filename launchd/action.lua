local config = require 'launchd.config'
local plist = require 'launchd.plist'

local M = {}

local function line(parts) return deck.style.line(parts) end
local function text(lines) return deck.style.text(lines) end
local function span(value, color)
  local s = deck.style.span(tostring(value or ''))
  if color and color ~= '' then s = s:fg(color) end
  return s
end

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

-- 预览里优先按这个顺序展示；其余字段按字母序补在后面，不依赖 launchctl 的固定字段集
local PREVIEW_FIELDS = {
  { key = 'domain', label = 'Domain' },
  { key = 'type', label = 'Type' },
  { key = 'state', label = 'State' },
  { key = 'pid', label = 'PID' },
  { key = 'path', label = 'Path', color = 'blue' },
  { key = 'program', label = 'Program', color = 'green' },
  { key = 'arguments', label = 'Arguments', color = 'green' },
  { key = 'stdout path', label = 'Stdout', color = 'yellow' },
  { key = 'stderr path', label = 'Stderr', color = 'yellow' },
  { key = 'runs', label = 'Runs' },
  { key = 'run interval', label = 'Run Interval' },
  { key = 'last exit code', label = 'Last Exit' },
  { key = 'spawn type', label = 'Spawn Type', color = 'yellow' },
  { key = 'minimum runtime', label = 'Min Runtime' },
  { key = 'exit timeout', label = 'Exit Timeout' },
  { key = 'properties', label = 'Properties', color = 'magenta' },
}

local function as_text(value)
  if type(value) == 'table' then
    local parts = {}
    for _, item in ipairs(value) do
      table.insert(parts, tostring(item))
    end
    return table.concat(parts, ' ')
  end
  return tostring(value)
end

local function field_color(key, value)
  if key == 'state' then
    if value == 'running' then return 'green' end
    if value == 'not running' then return 'red' end
    return 'yellow'
  end
  if key == 'last exit code' then
    return (value == '0' or value == '(never exited)') and 'green' or 'red'
  end
  return nil
end

local function candidate_domains(service_info)
  local domains = {}
  local seen = {}

  local function add(value)
    if not value or value == '' or seen[value] then return end
    seen[value] = true
    table.insert(domains, value)
  end

  add(service_info.domain)
  add(config.get().domain)
  add 'system'

  local uid = tostring(config.get().domain or ''):match '^gui/(%d+)$' or tostring(config.get().domain or ''):match '^user/(%d+)$'
  if uid then
    add('gui/' .. uid)
    add('user/' .. uid)
  end

  return domains
end

local function resolve_target(service_info, callback)
  local domains = candidate_domains(service_info)
  local index = 1

  local function try_next()
    local domain = domains[index]
    index = index + 1

    if not domain then
      callback(service_info.domain .. '/' .. service_info.label, service_info.domain, false)
      return
    end

    local target = domain .. '/' .. service_info.label
    deck.system({ config.get().command, 'print', target }, function(out)
      if out.code == 0 then
        callback(target, domain, true, out.stdout)
        return
      end
      try_next()
    end)
  end

  try_next()
end

-- 辅助函数：获取当前选中的服务信息
local function get_selected_service()
  local entry = deck.api.get_hovered()
  if not entry or entry.kind ~= 'service' or not entry.label then return nil end
  return entry
end

-- 辅助函数：获取服务的启用状态
local function get_service_status(service_info, callback)
  resolve_target(service_info, function(_, domain)
    deck.system({ config.get().command, 'print-disabled', domain }, function(out)
      if out.code ~= 0 then
        callback {
          is_enabled = true,
          domain = domain,
        }
        return
      end

      local enabled = true
      local label_pattern = '"' .. service_info.label:gsub('([^%w])', '%%%1') .. '"'
      if out.stdout:match(label_pattern .. '%s*=>%s*disabled') then enabled = false end

      callback {
        is_enabled = enabled,
        domain = domain,
      }
    end)
  end)
end

-- 控制类动作：非交互执行，system 域通过 deck.system.exec 的 sudo 字段升级为 sudo
local CONTROL_ACTIONS = {
  start = true,
  stop = true,
  bootout = true,
  enable = true,
  disable = true,
  kill = true,
  kill9 = true,
}

-- 辅助函数：执行服务操作
local function do_service_action(action_name)
  local service_info = get_selected_service()
  if not service_info then
    deck.notify 'Please select a service first'
    return
  end

  local cmd = { config.get().command }
  local label = service_info.label ---@type string
  resolve_target(service_info, function(target, domain)
    service_info.domain = domain

    if action_name == 'start' then
      -- system 域不能用 legacy `launchctl start <label>`：那条命令只作用于调用者自己的
      -- 域（man launchctl 里 start/stop 只接受 label），必须用 kickstart + 完整 target。
      if domain == 'system' then
        table.insert(cmd, 'kickstart')
        table.insert(cmd, target)
      else
        table.insert(cmd, 'start')
        table.insert(cmd, label)
      end
    elseif action_name == 'stop' then
      if domain == 'system' then
        -- man launchctl: kill <signal-name|signal-number> <service-target>
        table.insert(cmd, 'kill')
        table.insert(cmd, 'SIGTERM')
        table.insert(cmd, target)
      else
        table.insert(cmd, 'stop')
        table.insert(cmd, label)
      end
    elseif action_name == 'bootout' then
      table.insert(cmd, 'bootout')
      table.insert(cmd, target)
    elseif action_name == 'enable' then
      table.insert(cmd, 'enable')
      table.insert(cmd, target)
    elseif action_name == 'disable' then
      table.insert(cmd, 'disable')
      table.insert(cmd, target)
    elseif action_name == 'kill' then
      table.insert(cmd, 'kill')
      table.insert(cmd, 'SIGTERM')
      table.insert(cmd, target)
    elseif action_name == 'kill9' then
      table.insert(cmd, 'kill')
      table.insert(cmd, 'SIGKILL')
      table.insert(cmd, target)
    elseif action_name == 'print' then
      table.insert(cmd, 'print')
      table.insert(cmd, target)
    else
      deck.notify('Unknown action: ' .. action_name)
      return
    end

    -- system 域的服务需要 root：通过 sudo 字段升级（先探测免密，需要时弹输入框输入密码）
    local needs_sudo = domain == 'system' or tostring(domain or ''):match '^system/'

    if CONTROL_ACTIONS[action_name] then
      deck.system.exec(cmd, { sudo = needs_sudo }, function(out)
        if out.code == 0 then
          deck.notify(action_name .. ' for ' .. label .. ' successful')
        else
          local detail = (out.stderr or ''):gsub('%s+$', '')
          if detail == '' then detail = (out.stdout or ''):gsub('%s+$', '') end
          deck.notify(action_name .. ' for ' .. label .. ' failed' .. (detail ~= '' and (': ' .. detail) or ''))
        end
        deck.cmd 'reload'
      end)
      return
    end

    -- 非控制类动作（如 print）：保持 interactive
    deck.interactive(cmd, { wait_confirm = function(exit_code) return exit_code ~= 0 end }, function(exit_code)
      if exit_code == 0 then
        deck.notify(action_name .. ' for ' .. label .. ' successful')
        deck.cmd 'reload'
      else
        deck.notify(action_name .. ' for ' .. label .. ' failed')
      end
    end)
  end)
end

function M.start() do_service_action 'start' end
function M.stop() do_service_action 'stop' end
function M.bootout() do_service_action 'bootout' end
function M.enable() do_service_action 'enable' end
function M.disable() do_service_action 'disable' end
function M.kill() do_service_action 'kill' end
function M.kill9() do_service_action 'kill9' end

function M.preview_service(entry, cb)
  if not entry or not entry.label then
    cb(text {
      line { span('Select a service to view details', 'darkgray') },
    })
    return
  end

  resolve_target(entry, function(target, domain, found, stdout)
    if not found then
      local pid = entry.pid == '-' and 'not running' or entry.pid
      cb(text {
        line { span('Label', 'cyan'), span(': ' .. entry.label, 'white') },
        line { span('PID', 'cyan'), span(': ' .. pid, 'white') },
        line { span('Status', 'cyan'), span(': ' .. tostring(entry.status or ''), 'white') },
        line { span('Domain', 'cyan'), span(': ' .. entry.domain, 'white') },
        line { '' },
        line { span('Unable to get detailed info', 'red') },
        line { span('Reading the system domain should not need root; if this keeps failing, try running lazydeck with sudo.', 'darkgray') },
      })
      return
    end

    entry.domain = domain
    local data = plist.job(plist.decode(stdout), target)
    local lines = {
      line { span('Label', 'cyan'), span(': ' .. entry.label, 'white') },
    }
    local shown = {}

    for _, field in ipairs(PREVIEW_FIELDS) do
      local value = data[field.key]
      if value ~= nil and as_text(value) ~= '' then
        shown[field.key] = true
        local rendered = as_text(value)
        table.insert(lines, line {
          span(field.label, 'cyan'),
          span(': ' .. rendered, field_color(field.key, rendered) or field.color or 'white'),
        })
      end
    end

    -- 其余标量字段（active count / jetsam priority / run interval ...）：不写死，
    -- 新版本 launchd 多加的字段也能看到
    local rest = {}
    for key, value in pairs(data) do
      if type(key) == 'string' and not shown[key] and type(value) ~= 'table' then
        table.insert(rest, key)
      end
    end
    table.sort(rest)
    for _, key in ipairs(rest) do
      table.insert(lines, line { span(key, 'cyan'), span(': ' .. as_text(data[key]), 'white') })
    end

    -- 嵌套块：default environment / environment / resource coalition / ...
    local blocks = {}
    for key, value in pairs(data) do
      if type(key) == 'string' and type(value) == 'table' and not shown[key] then table.insert(blocks, key) end
    end
    table.sort(blocks)
    for _, key in ipairs(blocks) do
      local block = data[key]
      table.insert(lines, line { span(key, 'cyan') })
      local keys = {}
      for k in pairs(block) do
        if type(k) == 'string' then table.insert(keys, k) end
      end
      table.sort(keys)
      for _, k in ipairs(keys) do
        table.insert(lines, line { span('  ' .. k, 'darkgray'), span(' = ' .. as_text(block[k]), 'white') })
      end
      for _, item in ipairs(block) do
        table.insert(lines, line { span('  ' .. as_text(item), 'white') })
      end
    end

    table.insert(lines, line { '' })
    table.insert(lines, line { span('i', 'yellow'), span(': full detail   ', 'darkgray'), span('f', 'yellow'), span(': follow stdout/stderr', 'darkgray') })

    cb(text(lines))
  end)
end

-- 完整信息：直接把 `launchctl print` 的原始输出交给 less 翻页看。
-- 只读操作在 system 域也不需要 root，所以这里不用 sudo。
function M.detail()
  local service_info = get_selected_service()
  if not service_info then
    deck.notify 'Please select a service first'
    return
  end

  resolve_target(service_info, function(target, _, found)
    if not found then
      deck.notify('Unable to locate ' .. service_info.label)
      return
    end

    local script = config.get().command .. ' print ' .. shell_quote(target) .. ' | less -R'

    deck.interactive({ '/bin/sh', '-c', script }, {
      wait_confirm = function(exit_code) return exit_code ~= 0 end,
    })
  end)
end

-- 跟日志：launchd 会把服务的 stdout/stderr 重定向到 plist 里的
-- `stdout path` / `stderr path`，这两个就是全部可跟的东西（两者相同时只跟一个）。
function M.follow()
  local service_info = get_selected_service()
  if not service_info then
    deck.notify 'Please select a service first'
    return
  end

  resolve_target(service_info, function(target, _, found)
    if not found then
      deck.notify('Unable to locate ' .. service_info.label)
      return
    end

    deck.system.exec({ config.get().command, 'print', target }, function(out)
      if out.code ~= 0 then
        deck.notify('Failed to read ' .. target .. ': ' .. ((out.stderr or ''):trim()))
        return
      end

      local data = plist.job(plist.decode(out.stdout), target)
      local paths, seen = {}, {}
      for _, key in ipairs { 'stdout path', 'stderr path' } do
        local path = data[key]
        if type(path) == 'table' then path = table.concat(path, ' ') end
        if path and path ~= '' and not seen[path] then
          seen[path] = true
          table.insert(paths, path)
        end
      end

      if #paths == 0 then
        deck.notify(service_info.label .. ': no stdout/stderr path (logs go to the unified log)')
        return
      end

      -- 有的 system 域服务把日志文件设成 root-only：就地测可读性，不可读就交给
      -- sudo（密码由 sudo 自己在 tty 上要，不需要 deck 输入框）。
      local probe = { '/bin/sh', '-c', 'for f in "$@"; do [ -r "$f" ] || exit 1; done', 'sh' }
      for _, path in ipairs(paths) do table.insert(probe, path) end

      deck.system.exec(probe, function(check)
        local cmd = {}
        if check.code ~= 0 then table.insert(cmd, 'sudo') end
        for _, part in ipairs { 'tail', '-n', '200', '-F' } do table.insert(cmd, part) end
        for _, path in ipairs(paths) do table.insert(cmd, path) end

        deck.interactive(cmd, { wait_confirm = false })
      end)
    end)
  end)
end

function M.preview_info(entry)
  return text {
    line { span(entry.title or 'launchd', 'cyan') },
    line { span(entry.message or '', entry.color or 'darkgray') },
    line { span(entry.detail or '', 'darkgray') },
  }
end

-- 显示可用操作的选择对话框
function M.select_action()
  local service_info = get_selected_service()
  if not service_info then
    deck.notify 'Please select a service first'
    return
  end

  get_service_status(service_info, function(status)
    local options = {}

    table.insert(options, {
      value = 'follow',
      display = deck.style.line { ('󰒍 Follow Logs'):fg 'cyan' },
    })
    table.insert(options, {
      value = 'detail',
      display = deck.style.line { ('󰋽 Detail'):fg 'cyan' },
    })

    -- 根据状态显示不同操作
    -- 如果 PID 不是 '-'，说明服务正在运行（可能有错误或正常）
    if service_info.pid ~= '-' then
      table.insert(options, {
        value = 'stop',
        display = deck.style.line { ('󰓛 Stop'):fg 'red' },
      })
      table.insert(options, {
        value = 'kill',
        display = deck.style.line { ('󰚌 Kill (SIGTERM)'):fg 'red' },
      })
      table.insert(options, {
        value = 'kill9',
        display = deck.style.line { ('󰚌 Kill (SIGKILL)'):fg 'red' },
      })
    else
      table.insert(options, {
        value = 'start',
        display = deck.style.line { ('󰐊 Start'):fg 'green' },
      })
    end

    -- 启用/禁用操作
    if status.is_enabled then
      table.insert(options, {
        value = 'disable',
        display = deck.style.line { ('󰌾 Disable'):fg 'red' },
      })
    else
      table.insert(options, {
        value = 'enable',
        display = deck.style.line { ('󰌿 Enable'):fg 'green' },
      })
    end

    table.insert(options, {
      value = 'bootout',
      display = deck.style.line { ('󰩺 Bootout'):fg 'red' },
    })

    deck.select({
      prompt = 'Select an action for ' .. service_info.label,
      options = options,
    }, function(choice)
      if choice then M[choice]() end
    end)
  end)
end

return M
