local api = vim.api
local terminal = require('claude-code.terminal')
local git = require('claude-code.git')
local resize = require('multi-agents.resize')

---@class MultiAgent
---@field name string
---@field agent_name string
---@field buf integer
---@field mode 'float'|'vertical'|'horizontal'
---@field command string
---@field started_at integer
---@field pid? integer
---@field job? integer
---@field bracketed_paste? boolean
---@field paste_tail? string
---@field explanation? {prompt: string, submit: boolean}
---@field size? {width?: number|string, height?: number|string}

local M = {}
local config ---@type ClaudeCodeConfig
local agents = {} ---@type MultiAgent[]
local selected ---@type MultiAgent?
local shown ---@type MultiAgent?
local picker ---@type integer?
local toggle_keys = {} ---@type table<string, string>
local has_split_api = vim.fn.has('nvim-0.10') == 1
local has_terminal_jobstart = vim.fn.has('nvim-0.11') == 1
local modes = { 'float', 'vertical', 'horizontal' }
local shells = {
  sh = true,
  bash = true,
  dash = true,
  zsh = true,
  fish = true,
  ksh = true,
  csh = true,
  tcsh = true,
  nu = true,
  pwsh = true,
  ['cmd.exe'] = true,
}

local function parse_open_args(args)
  local mode = config.window.mode
  local command = vim.trim(args or '')
  while command:sub(1, 2) == '--' do
    local flag, rest = command:match('^(%S+)%s*(.*)$')
    if flag == '--' then
      command = rest
      break
    end
    if flag ~= '--mode' then
      error('OpenAgent: unknown option ' .. flag, 0)
    end
    local value, remaining = rest:match('^(%S+)%s*(.*)$')
    if not vim.tbl_contains(modes, value) then
      error('OpenAgent: --mode expects float, vertical, or horizontal', 0)
    end
    mode, command = value, remaining
  end
  return mode, command ~= '' and command or vim.trim(config.command)
end

local agent_names = { codex = true, claude = true, pi = true, agy = true, dsh = true }

local function get_agent_name(command)
  for word in command:gmatch([[[^%s'";|&()<>]+]]) do
    local executable = word:match('[^/]+$')
    if executable and agent_names[executable] then
      return executable
    end
  end
  return command:match('^%S+')
end

local function unique_name(base)
  local used_names = {}
  for _, agent in ipairs(agents) do
    used_names[agent.name] = true
  end
  local buffer_names = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    buffer_names[api.nvim_buf_get_name(buf)] = true
  end

  local name, suffix = base, 2
  while used_names[name] or buffer_names[vim.fn.fnamemodify(name, ':p')] do
    name = base .. '-' .. suffix
    suffix = suffix + 1
  end
  return name
end

local function remove(agent)
  for index, entry in ipairs(agents) do
    if entry == agent then
      table.remove(agents, index)
      if agent.explanation then
        agent.explanation = nil
        vim.notify('ExplainCode: agent closed before the prompt was pasted', vim.log.levels.WARN)
      end
      if selected == agent then
        selected = agents[index] or agents[1]
      end
      if shown == agent then
        shown = nil
      end
      return true
    end
  end
  return false
end

local function close(agent)
  if remove(agent) and api.nvim_buf_is_valid(agent.buf) then
    api.nvim_buf_delete(agent.buf, { force = true })
  end
end

local function get_agent(name)
  for _, agent in ipairs(agents) do
    if agent.name == name then
      return agent
    end
  end
  for _, agent in ipairs(agents) do
    if tostring(agent.buf) == name then
      return agent
    end
  end
end

local function find_agent(name)
  return get_agent(name) or error('Unknown agent: ' .. name, 0)
end

local function hide(agent)
  for _, win in ipairs(vim.fn.win_findbuf(agent.buf)) do
    if not pcall(api.nvim_win_hide, win) then
      -- A split can become the last window in its tab if others were closed.
      api.nvim_win_set_buf(win, api.nvim_create_buf(true, false))
    end
  end
end

local function parse_layout(layout)
  if not layout then
    return nil
  end
  local width, height = layout:match('^(%d+%%?),(%d+%%?)$')
  local function dimension(value)
    local cells = tonumber(value)
    if cells and cells >= 1 and cells <= 2147483647 then
      return cells
    end
    local percent = tonumber((value or ''):match('^(%d+)%%$'))
    if percent and percent >= 1 and percent <= 100 then
      return value
    end
  end
  local size = { width = dimension(width), height = dimension(height) }
  if not size.width or not size.height then
    error('ReshapeAgent: --layout expects width,height (positive integers or 1%-100%)', 0)
  end
  return size
end

local function split_dimension(value, available, ratio)
  if type(value) == 'string' then
    value = available * tonumber(value:sub(1, -2)) / 100
  end
  return math.max(1, math.min(available, math.floor(value or available * ratio)))
end

local function split_width(size)
  return split_dimension(size and size.width, vim.o.columns, config.window.vertical.split_ratio)
end

local function split_height(size)
  local available = vim.o.lines - vim.o.cmdheight - 1
  return split_dimension(size and size.height, available, config.window.horizontal.split_ratio)
end

local function resize_split(win, mode, size)
  if mode == 'vertical' then
    api.nvim_win_set_width(win, split_width(size))
  elseif mode == 'horizontal' then
    api.nvim_win_set_height(win, split_height(size))
  end
end

local function float_layout(size)
  local layout = config.window.float
  if size then
    layout = vim.tbl_extend('force', layout, size)
    -- Avoid submitting a window size outside the editor when cells are used.
    if type(layout.width) == 'number' then
      layout.width = math.min(layout.width, vim.o.columns)
    end
    if type(layout.height) == 'number' then
      layout.height = math.min(layout.height, math.max(1, vim.o.lines - vim.o.cmdheight - 1))
    end
  end
  return terminal.float_config(layout)
end

local function open_window(agent, mode, enter, size)
  local window = config.window
  local win
  if mode == 'float' then
    win = api.nvim_open_win(agent.buf, enter, float_layout(size))
    vim.wo[win].winhighlight = 'Normal:Normal'
  elseif has_split_api then
    if mode == 'horizontal' then
      win = api.nvim_open_win(agent.buf, enter, {
        split = window.horizontal.side == 'top' and 'above' or 'below',
        win = -1,
        height = split_height(size),
      })
    else
      win = api.nvim_open_win(agent.buf, enter, {
        split = window.vertical.side,
        win = -1,
        width = split_width(size),
      })
    end
  else
    local previous = api.nvim_get_current_win()
    if mode == 'horizontal' then
      local side = window.horizontal.side == 'top' and 'topleft' or 'botright'
      vim.cmd(('%s sbuffer %d'):format(side, agent.buf))
    else
      local side = window.vertical.side == 'left' and 'topleft' or 'botright'
      vim.cmd(('%s vertical sbuffer %d'):format(side, agent.buf))
    end
    win = api.nvim_get_current_win()
    resize_split(win, mode, size)
    if not enter then
      api.nvim_set_current_win(previous)
    end
  end
  if window.hide_numbers then
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
  end
  if window.hide_signcolumn then
    vim.wo[win].signcolumn = 'no'
  end
  return win
end

local function activate(agent, win)
  if shown and shown ~= agent then
    hide(shown)
    -- 'equalalways' may resize the new split when the previous one closes.
    resize_split(win, agent.mode, agent.size)
  end
  selected, shown = agent, agent
  if config.window.enter_insert and not config.window.start_in_normal_mode then
    vim.cmd.startinsert()
  end
end

local function send_explanation(agent)
  local request = agent.explanation
  if not request or not agent.bracketed_paste then
    return
  end
  agent.explanation = nil
  local input = '\27[200~' .. request.prompt .. '\27[201~'
  local ok = pcall(api.nvim_chan_send, agent.job, input .. (request.submit and '\r' or ''))
  if not ok then
    vim.notify('ExplainCode: unable to paste into the agent terminal', vim.log.levels.WARN)
  end
end

local function track_bracketed_paste(agent, data)
  -- Terminal output callbacks can split an escape sequence across chunks.
  local output = (agent.paste_tail or '') .. table.concat(data, '\n')
  agent.paste_tail = output:sub(-7)
  for mode in output:gmatch('\27%[%?2004([hl])') do
    agent.bracketed_paste = mode == 'h'
  end
  if agent.bracketed_paste and agent.explanation then
    vim.schedule(function()
      send_explanation(agent)
    end)
  end
end

function M.open(args, forced_mode)
  local mode, command = parse_open_args(args)
  mode = forced_mode or mode
  local agent_name = get_agent_name(command)
  local name = unique_name(agent_name)
  local cwd = config.git.use_git_root and git.get_git_root() or nil
  local buf = api.nvim_create_buf(false, true)
  local agent = {
    name = name,
    agent_name = agent_name,
    buf = buf,
    mode = mode,
    command = command,
    started_at = os.time(),
  }
  vim.bo[buf].bufhidden = 'hide'

  local ok, win_or_err = pcall(function()
    local win = open_window(agent, agent.mode, true)
    local job = api.nvim_buf_call(buf, function()
      -- Extend the child process environment without changing shell quoting or Neovim's environment.
      local opts = {
        cwd = cwd,
        env = next(config.env) and config.env or nil,
        on_stdout = function(_, data)
          track_bracketed_paste(agent, data)
        end,
        on_exit = vim.schedule_wrap(function()
          close(agent)
        end),
      }
      if has_terminal_jobstart then
        opts.term = true
        return vim.fn.jobstart(command, opts)
      end
      return vim.fn.termopen(command, opts)
    end)
    if job <= 0 then
      error('Unable to start terminal job', 0)
    end
    agent.job = job
    local has_pid, pid = pcall(vim.fn.jobpid, job)
    if has_pid and pid > 0 then
      agent.pid = pid
    end
    api.nvim_buf_set_name(buf, name)
    vim.bo[buf].buflisted = false
    api.nvim_create_autocmd('BufUnload', {
      buffer = buf,
      once = true,
      callback = function()
        remove(agent)
      end,
    })
    return win
  end)
  if not ok then
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
    error('OpenAgent: ' .. tostring(win_or_err), 0)
  end

  table.insert(agents, agent)
  activate(agent, win_or_err)
  return buf
end

local function explain_code(cmd)
  local prompt, submit, visual = require('multi-agents.explain').prompt(cmd)
  local agent = selected
  local command = agent and agent.command or vim.trim(config.command)
  local executable = get_agent_name(command):match('[^/\\]+$')
  if command == vim.o.shell or shells[executable] then
    error('ExplainCode: select an agent CLI or set opts.command to one', 0)
  end
  if agent and agent.explanation then
    error('ExplainCode: an explanation is already waiting for the agent', 0)
  end
  if visual then
    local escape = api.nvim_replace_termcodes('<Esc>', true, false, true)
    vim.cmd.normal({ args = { escape }, bang = true })
  end
  if agent then
    local win = vim.fn.win_findbuf(agent.buf)[1]
    if win then
      api.nvim_set_current_win(win)
    else
      win = open_window(agent, agent.mode, true, agent.size)
    end
    activate(agent, win)
  else
    agent = find_agent(tostring(M.open()))
  end

  local request = { prompt = prompt, submit = submit }
  agent.explanation = request
  if agent.bracketed_paste then
    send_explanation(agent)
  else
    vim.defer_fn(function()
      if agent.explanation == request then
        agent.explanation = nil
        vim.notify('ExplainCode: agent did not enable bracketed paste', vim.log.levels.WARN)
      end
    end, 10000)
  end
end

function M.toggle(name)
  local agent = name and name ~= '' and find_agent(name) or selected
  if not agent then
    return M.open()
  end
  if #vim.fn.win_findbuf(agent.buf) > 0 then
    hide(agent)
    selected = agent
    if shown == agent then
      shown = nil
    end
  else
    activate(agent, open_window(agent, agent.mode, true, agent.size))
  end
end

local function reshape_window(agent, win, mode, size)
  local tab = api.nvim_win_get_tabpage(win)
  local anchor = win
  for _, other in ipairs(api.nvim_tabpage_list_wins(tab)) do
    if other ~= win and api.nvim_win_get_config(other).relative == '' then
      anchor = other
      break
    end
  end

  local focused = win == api.nvim_get_current_win()
  local replacement = api.nvim_win_call(anchor, function()
    local new_win = open_window(agent, mode, false, size)
    if mode == 'float' and anchor == win then
      -- Keep a normal window when the agent is the only split in its tab.
      api.nvim_win_set_buf(win, api.nvim_create_buf(true, false))
    else
      api.nvim_win_hide(win)
    end
    resize_split(new_win, mode, size)
    return new_win
  end)
  if focused then
    api.nvim_set_current_win(replacement)
  end
end

---@param layout? string Comma-separated width and height in cells or percentages
function M.reshape(name, mode, layout)
  local size = parse_layout(layout)
  if mode ~= nil and not vim.tbl_contains(modes, mode) then
    error('ReshapeAgent: mode must be float, vertical, or horizontal', 0)
  end
  local agent = name and name ~= '' and find_agent(name) or selected
  if not agent then
    return
  end
  if not mode then
    local index = vim.fn.index(modes, agent.mode)
    mode = modes[(index + 1) % #modes + 1]
  end
  if size then
    if mode == 'vertical' then
      size.height = nil
    elseif mode == 'horizontal' then
      size.width = nil
    end
  end
  if mode ~= agent.mode then
    for _, win in ipairs(vim.fn.win_findbuf(agent.buf)) do
      reshape_window(agent, win, mode, size)
    end
  elseif size or agent.size then
    for _, win in ipairs(vim.fn.win_findbuf(agent.buf)) do
      if mode == 'float' then
        local target = float_layout(size)
        local current = api.nvim_win_get_config(win)
        current.width, current.height = target.width, target.height
        current.row, current.col = target.row, target.col
        api.nvim_win_set_config(win, current)
      else
        resize_split(win, mode, size)
      end
    end
  end
  agent.mode, agent.size = mode, size
end

function M.close(name)
  local agent = name and name ~= '' and find_agent(name) or selected
  if agent then
    close(agent)
  end
end

function M.select(target)
  target = tostring(target)
  local by_name, by_pid
  for _, agent in ipairs(agents) do
    local buffer_name = api.nvim_buf_get_name(agent.buf)
    if target == buffer_name or target == vim.fn.fnamemodify(buffer_name, ':t') then
      selected = agent
      return agent.buf
    end
    if not by_name and target == agent.agent_name then
      by_name = agent
    end
    if not by_pid and agent.pid and target == tostring(agent.pid) then
      by_pid = agent
    end
  end

  local agent = by_name or by_pid
  if not agent then
    error('SelectAgent: unknown agent: ' .. target, 0)
  end
  selected = agent
  return agent.buf
end

function M.list()
  if picker and api.nvim_win_is_valid(picker) then
    api.nvim_win_close(picker, true)
    return
  end
  if #agents == 0 then
    vim.notify('No active agents', vim.log.levels.INFO)
    return
  end

  local layout = vim.tbl_extend('force', config.window.float, { width = '70%', height = '50%' })
  local win_config = terminal.float_config(layout)
  local entries = vim.list_extend({}, agents)
  local lines, cursor = {}, 1
  for index, agent in ipairs(entries) do
    local is_selected = agent == selected
    lines[index] = ('%s [%s] %s  [%s]  PID %s  %s'):format(
      is_selected and '*' or ' ',
      vim.fn.strtrans(agent.name),
      vim.fn.strtrans(agent.command),
      agent.mode,
      agent.pid or '-',
      os.date('%Y-%m-%d %H:%M:%S', agent.started_at)
    )
    if is_selected then
      cursor = index
    end
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.cmd.stopinsert()
  local win = api.nvim_open_win(buf, true, win_config)
  picker = win
  vim.wo[win].winhighlight = 'Normal:Normal,NormalFloat:Normal'
  vim.wo[win].winblend = 0
  vim.wo[win].cursorline = true
  vim.wo[win].cursorlineopt = 'line'
  vim.wo[win].wrap = false
  api.nvim_win_set_cursor(win, { cursor, 0 })

  local function dismiss()
    api.nvim_win_close(win, true)
  end
  local function current_index()
    return api.nvim_win_get_cursor(win)[1]
  end
  local function move(delta)
    return function()
      local index = math.max(1, math.min(#entries, current_index() + delta))
      api.nvim_win_set_cursor(win, { index, 0 })
    end
  end
  local opts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set('n', '<Up>', move(-1), opts)
  vim.keymap.set('n', '<Down>', move(1), opts)
  vim.keymap.set('n', '<Esc>', dismiss, opts)
  vim.keymap.set('n', 'q', dismiss, opts)
  vim.keymap.set('n', '<CR>', function()
    local agent = entries[current_index()]
    if vim.tbl_contains(agents, agent) then
      selected = agent
    end
    dismiss()
  end, opts)
end

local function complete_names(lead)
  local matches = {}
  for _, agent in ipairs(agents) do
    if vim.startswith(agent.name, lead) then
      table.insert(matches, agent.name)
    end
  end
  return matches
end

local function complete_select(lead)
  local matches, seen = {}, {}
  local function add(value)
    if not seen[value] and vim.startswith(value, lead) then
      seen[value] = true
      table.insert(matches, value)
    end
  end
  for _, agent in ipairs(agents) do
    local buffer_name = api.nvim_buf_get_name(agent.buf)
    add(vim.fn.fnamemodify(buffer_name, ':t'))
    add(agent.agent_name)
    if agent.pid then
      add(tostring(agent.pid))
    end
  end
  return matches
end

local function complete_reshape(lead, cmdline, cursorpos)
  local ok, cmd = pcall(api.nvim_parse_cmd, cmdline:sub(1, cursorpos - #lead), {})
  local nargs = ok and #cmd.args or 0
  if ok and vim.tbl_contains(cmd.args, '--layout') then
    return {}
  end
  local matches = {}
  if vim.startswith('--layout', lead) then
    table.insert(matches, '--layout')
  end
  local name = ok and cmd.args[1] or nil
  if nargs >= 2 or (nargs == 1 and vim.tbl_contains(modes, name) and not get_agent(name)) then
    return matches
  end
  if nargs == 0 then
    vim.list_extend(matches, complete_names(lead))
  end
  for _, mode in ipairs(modes) do
    if vim.startswith(mode, lead) and not vim.tbl_contains(matches, mode) then
      table.insert(matches, mode)
    end
  end
  return matches
end

local function set_toggle_key(mode, lhs)
  local rhs, desc = '<Cmd>ToggleAgent<CR>', 'Toggle terminal agent'
  local previous = toggle_keys[mode]
  local current = lhs and api.nvim_replace_termcodes(lhs, true, true, true) or nil
  if previous and previous ~= current then
    for _, mapping in ipairs(api.nvim_get_keymap(mode)) do
      if mapping.lhsraw == previous and mapping.rhs == rhs and mapping.desc == desc then
        vim.keymap.del(mode, mapping.lhs)
        break
      end
    end
  end

  if lhs then
    vim.keymap.set(mode, lhs, rhs, { silent = true, desc = desc })
  end
  toggle_keys[mode] = current
end

function M.setup(opts)
  config = opts
  api.nvim_create_user_command('OpenAgent', function(cmd)
    M.open(cmd.args)
  end, { nargs = '*', desc = 'Open a new terminal agent' })
  api.nvim_create_user_command('OpenFloat', function(cmd)
    M.open(cmd.args, 'float')
  end, { nargs = '*', desc = 'Open a new terminal agent in a floating window' })
  api.nvim_create_user_command('OpenVertical', function(cmd)
    M.open(cmd.args, 'vertical')
  end, { nargs = '*', desc = 'Open a new terminal agent in a vertical split' })
  api.nvim_create_user_command('OpenHorizontal', function(cmd)
    M.open(cmd.args, 'horizontal')
  end, { nargs = '*', desc = 'Open a new terminal agent in a horizontal split' })
  api.nvim_create_user_command('ListAgent', M.list, { desc = 'Select the default terminal agent' })
  api.nvim_create_user_command('SelectAgent', function(cmd)
    M.select(cmd.args)
  end, { nargs = 1, complete = complete_select, desc = 'Set the default terminal agent' })
  api.nvim_create_user_command('ToggleAgent', function(cmd)
    M.toggle(cmd.args)
  end, { nargs = '?', complete = complete_names, desc = 'Toggle a terminal agent' })
  api.nvim_create_user_command('ExplainCode', explain_code, {
    range = true,
    desc = 'Ask the selected agent to explain code',
  })
  api.nvim_create_user_command('ReshapeAgent', function(cmd)
    local args, layout = cmd.fargs, nil
    local option = vim.fn.index(args, '--layout') + 1
    if option > 0 and option == #args - 1 then
      layout = table.remove(args)
      table.remove(args)
    end
    if #args > 2 or vim.tbl_contains(args, '--layout') then
      error('ReshapeAgent: expected [BufferName] [mode] [--layout width,height]', 0)
    end
    local name, mode = unpack(args)
    if not mode and vim.tbl_contains(modes, name) and not get_agent(name) then
      name, mode = nil, name
    end
    M.reshape(name, mode, layout)
  end, { nargs = '*', complete = complete_reshape, desc = 'Change an agent window layout' })
  api.nvim_create_user_command('CloseAgent', function(cmd)
    M.close(cmd.args)
  end, { nargs = '?', complete = complete_names, desc = 'Close a terminal agent' })
  set_toggle_key('n', config.keymaps.toggle.normal)
  set_toggle_key('t', config.keymaps.toggle.terminal)
  resize.setup(function(win)
    local buf = api.nvim_win_get_buf(win)
    for _, agent in ipairs(agents) do
      if agent.buf == buf then
        return agent
      end
    end
  end)
end

return M
