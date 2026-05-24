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

local function status_color(category)
  if category == 'running' then return 'green' end
  if category == 'failed' then return 'yellow' end
  return 'darkgray'
end

local function service_entry(label, pid, status, category)
  return {
    key = label,
    kind = 'service',
    label = label,
    pid = pid,
    status = status,
    category = category,
    domain = config.get().domain,
    display = deck.style.line {
      deck.style.span(label):fg(status_color(category)),
    },
  }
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
  deck.system({ config.get().command, 'list' }, function(out)
    if out.code ~= 0 then
      deck.log('error', 'Failed to list services: {}', out.stderr or 'Unknown error')
      cb({
        info_entry('error', 'Failed to list services', out.stderr or 'Unknown error', 'red'),
      })
      return
    end

    local entries = {}
    local lines = out.stdout:split '\n'
    for i, raw in ipairs(lines) do
      if not (i == 1 or raw:trim() == '' or raw:match '^PID') then
        local parts = raw:gsub('%s+', ' '):trim():split ' '
        if #parts >= 3 then
          local pid = parts[1]
          local status = parts[2]
          local label = parts[3]

          local category = 'stopped'
          if pid ~= '-' then
            category = 'running'
          elseif status ~= '0' then
            category = 'failed'
          end

          table.insert(entries, service_entry(label, pid, status, category))
        end
      end
    end

    if #entries == 0 then
      cb({
        info_entry('empty', 'No launchd services found', 'Check domain or launchctl permissions.', 'yellow'),
      })
      return
    end

    cb(entries)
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
