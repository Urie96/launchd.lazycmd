local config = require 'launchd.config'
local action = require 'launchd.action'

local M = {}

function M.meta()
  return {
    icon = '󰒋',
    desc = 'macOS launchd service manager',
    color = 'magenta',
  }
end

local function info_entry(key, message, detail, color)
  return {
    key = key,
    kind = 'info',
    selectable = false,
    title = 'launchd',
    message = message,
    detail = detail,
    color = color or 'darkgray',
    display = deck.style.line {
      deck.style.span(message):fg(color or 'darkgray'),
    },
  }
end

local function span(value, color)
  local s = deck.style.span(tostring(value or ''))
  if color and color ~= '' then s = s:fg(color) end
  return s
end

local function status_color(category)
  if category == 'running' then return 'green' end
  if category == 'failed' then return 'yellow' end
  return 'darkgray'
end

local function domain_label(domain)
  if domain == 'system' then return 'system' end
  return 'user'
end

local function domain_color(domain)
  if domain == 'system' then return 'red' end
  return 'cyan'
end

-- 两个来源的字段要归一化：
--   launchctl list          PID / Status / Label，未运行的 PID 是 "-"
--   launchctl print system  PID / Status / Label，未运行的 PID 是 0，Status 是 "-" 表示从未退出
local function make_service_entry(label, pid, status, domain)
  pid = tostring(pid or ''):gsub('%s+', '')
  status = tostring(status or ''):gsub('%s+', '')
  if pid == '' or pid == '-' or pid == '0' then pid = '-' end
  if status == '' then status = '-' end

  local category = 'stopped'
  if pid ~= '-' then
    category = 'running'
  elseif status ~= '0' and status ~= '-' then
    category = 'failed'
  end

  return {
    -- 同一个 label 可能同时存在于 user 域和 system 域，key 必须带上域
    key = (domain or '') .. '/' .. label,
    kind = 'service',
    label = label,
    pid = pid,
    status = status,
    category = category,
    domain = domain,
    display = deck.style.line {
      span('[' .. domain_label(domain) .. ']', domain_color(domain)),
      span(' ' .. label, status_color(category)),
    },
  }
end

-- `launchctl list`：只有当前用户域（legacy 命令不接受 domain 前缀）
local function parse_list_output(stdout, domain)
  local entries = {}
  for i, raw in ipairs((stdout or ''):split '\n') do
    if not (i == 1 or raw:trim() == '' or raw:match '^PID') then
      local pid, status, label = raw:match '^(%S+)%s+(%S+)%s+(%S+)'
      if label then table.insert(entries, make_service_entry(label, pid, status, domain)) end
    end
  end
  return entries
end

-- `launchctl print system`：从 services = { PID Status Label } 段里取（这是唯一
-- 能列出 system 域服务的非 root 途径）
local function parse_print_output(stdout, domain)
  local entries = {}
  local in_services = false

  for raw in (stdout or ''):gmatch '[^\n]+' do
    if in_services then
      if raw:match '^%s*}%s*$' then break end
      local pid, status, label = raw:match '^%s*(%d+)%s+(%S+)%s+(%S+)%s*$'
      if label then table.insert(entries, make_service_entry(label, pid, status, domain)) end
    elseif raw:match '^%s*services%s*=%s*{%s*$' then
      in_services = true
    end
  end

  return entries
end

local function permission_denied(out)
  local msg = ((out.stderr or '') .. '\n' .. (out.stdout or '')):lower()
  return msg:find('denied', 1, true) ~= nil or msg:find('not permitted', 1, true) ~= nil
end

-- 只读地查询 system 域在正常 macOS 上不需要 root（man launchctl："Anyone may read or
-- query the system domain, but root privileges are required to make modifications"）。
-- 只有被拒绝时才用 sudo 兜底：deck.system.exec 的 sudo 字段会先探免密，需要时弹
-- 一个 masked 输入框要密码（和 systemd 插件控制类动作走的是同一条路）。
local function read_system_domain(cb)
  local cmd = { config.get().command, 'print', 'system' }
  deck.system.exec(cmd, function(out)
    if out.code == 0 or not permission_denied(out) then
      cb(out)
      return
    end
    deck.system.exec(cmd, { sudo = true }, cb)
  end)
end

local function register_page_keymaps()
  local keymap = (config.get() or {}).keymap or {}
  local path = '/launchd/**'

  local function map(key, callback, desc)
    if key and key ~= '' then
      deck.keymap.set('main', key, callback, { path = path, desc = desc })
    end
  end

  map(keymap.action, action.select_action, 'service actions')
  map(keymap.detail, action.detail, 'service detail')
  map(keymap.follow, action.follow, 'follow stdout/stderr')
  map(keymap.start, action.start, 'start service')
  map(keymap.stop, action.stop, 'stop service')
  map(keymap.enable, action.enable, 'enable service')
  map(keymap.disable, action.disable, 'disable service')
  map(keymap.bootout, action.bootout, 'bootout service')
  map(keymap.kill, action.kill, 'kill service')
  map(keymap.kill9, action.kill9, 'kill service with SIGKILL')
end

function M.setup(opt)
  config.setup(opt or {})
  register_page_keymaps()
end

function M.list(_, cb)
  local user_domain = config.get().domain
  local groups = {}
  local order = {}
  local errors = {}
  local pending = 0

  local function push(domain, entries)
    groups[domain] = groups[domain] or {}
    for _, entry in ipairs(entries or {}) do table.insert(groups[domain], entry) end
  end

  local function finish()
    pending = pending - 1
    if pending > 0 then return end

    local items = {}
    for _, domain in ipairs(order) do
      local entries = groups[domain] or {}
      table.sort(entries, function(a, b) return a.label < b.label end)
      for _, entry in ipairs(entries) do table.insert(items, entry) end
    end

    if #items == 0 then
      local detail = #errors > 0 and table.concat(errors, '; ') or 'Check domain or launchctl permissions.'
      deck.log('error', 'Failed to list services: {}', detail)
      cb({ info_entry('error', 'Failed to list services', detail, 'red') })
      return
    end

    -- 某个域读失败时不静默丢一半服务，把原因挂在列表末尾
    if #errors > 0 then
      table.insert(items, info_entry('error', 'Some domains could not be listed', table.concat(errors, '; '), 'yellow'))
    end

    cb(items)
  end

  -- 用户域（root 下 config domain 就是 system，别重复列）
  if user_domain ~= 'system' then
    table.insert(order, user_domain)
    pending = pending + 1
  end

  table.insert(order, 'system')
  pending = pending + 1

  if user_domain ~= 'system' then
    deck.system.exec({ config.get().command, 'list' }, function(out)
      if out.code == 0 then
        push(user_domain, parse_list_output(out.stdout, user_domain))
      else
        table.insert(errors, 'list ' .. user_domain .. ': ' .. ((out.stderr or ''):trim()))
      end
      finish()
    end)
  end

  read_system_domain(function(out)
    if out.code == 0 then
      push('system', parse_print_output(out.stdout, 'system'))
    else
      table.insert(errors, 'print system: ' .. ((out.stderr or ''):trim()))
    end
    finish()
  end)
end

function M.preview(entry, cb)
  if not entry then
    cb(deck.style.text { deck.style.line { 'launchd' } })
    return
  end

  if entry.kind == 'service' then
    action.preview_service(entry, cb)
    return
  end

  cb(action.preview_info(entry))
end

return M
