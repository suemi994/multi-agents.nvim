-- Run with: nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/multi_agents.lua
local api = vim.api
local agents = require('multi-agents')

local function eq(expected, actual)
  assert(
    vim.deep_equal(expected, actual),
    ('Expected %s, got %s'):format(vim.inspect(expected), vim.inspect(actual))
  )
end

local function keys(input)
  api.nvim_feedkeys(api.nvim_replace_termcodes(input, true, false, true), 'xt', false)
end

local function visible(buf)
  return #vim.fn.win_findbuf(buf) > 0
end

local function live(buf)
  return vim.fn.jobwait({ vim.b[buf].terminal_job_id }, 0)[1] == -1
end

local function split_side()
  eq('', api.nvim_win_get_config(0).relative)
  local windows = vim.fn.winlayout()
  local first = windows[2][1][2] == api.nvim_get_current_win()
  if windows[1] == 'col' then
    return first and 'above' or 'below'
  end
  eq('row', windows[1])
  return first and 'left' or 'right'
end

local function run()
  eq(vim.o.shell, require('claude-code.config').parse_config().command)
  local legacy = require('claude-code')
  legacy.setup({
    command = 'cat',
    command_variants = { custom = '--custom' },
    keymaps = { toggle = { variants = { custom = '<F8>' } } },
    refresh = { enable = false },
  })
  eq({}, vim.fn.getcompletion('ClaudeCode', 'command'))
  for _, mode in ipairs({ 'n', 't' }) do
    eq('<Cmd>ToggleAgent<CR>', vim.fn.maparg('<C-,>', mode))
  end
  eq('', vim.fn.maparg('<leader>cC', 'n'))
  eq('', vim.fn.maparg('<leader>cV', 'n'))
  eq(nil, legacy.config.command_variants.continue)
  eq(nil, legacy.config.command_variants.verbose)
  local variant_called
  legacy.toggle_with_variant = function(name)
    variant_called = name
  end
  vim.fn.maparg('<F8>', 'n', false, true).callback()
  eq('custom', variant_called)

  local editor = api.nvim_get_current_buf()
  vim.env.MULTI_AGENTS_INHERITED = 'inherited'
  local env_value = [[contains spaces ' " $ `]]
  agents.setup({
    command = 'cat',
    env = { MULTI_AGENTS_VALUE = env_value },
    window = {
      mode = 'vertical',
      vertical = { side = 'left', split_ratio = 0.4 },
      float = { width = 32, height = 8, row = 2, col = 3, border = 'single' },
      enter_insert = false,
    },
    git = { use_git_root = false },
  })

  local before_open = os.time()
  keys('<C-,>')
  local one = api.nvim_get_current_buf()
  eq('cat', vim.fn.fnamemodify(api.nvim_buf_get_name(one), ':t'))
  eq('terminal', vim.bo[one].buftype)
  eq(false, vim.bo[one].buflisted)
  eq('left', split_side())
  eq(math.floor(vim.o.columns * 0.4), api.nvim_win_get_width(0))
  keys('i<C-,>')
  assert(not visible(one) and live(one))
  keys('<C-,>')
  eq(one, api.nvim_get_current_buf())

  vim.cmd('OpenAgent --mode float cat -u')
  local after_open = os.time()
  local two = api.nvim_get_current_buf()
  eq('cat-2', vim.fn.fnamemodify(api.nvim_buf_get_name(two), ':t'))
  eq('editor', api.nvim_win_get_config(0).relative)
  eq(32, api.nvim_win_get_width(0))
  eq(8, api.nvim_win_get_height(0))
  assert(vim.wo.winhighlight:find('Normal:Normal', 1, true))
  assert(not visible(one) and live(one) and live(two) and not vim.bo[two].buflisted)

  local agent_float = api.nvim_win_get_config(0)
  vim.cmd.ListAgent()
  local list_float = api.nvim_win_get_config(0)
  for _, field in ipairs({ 'relative', 'row', 'col', 'border' }) do
    eq(agent_float[field], list_float[field])
  end
  eq(math.floor(vim.o.columns * 0.7), list_float.width)
  eq(math.floor((vim.o.lines - vim.o.cmdheight - 1) * 0.5), list_float.height)
  eq(0, vim.wo.winblend)
  assert(vim.wo.winhighlight:find('NormalFloat:Normal', 1, true))
  eq(true, vim.wo.cursorline)
  eq(false, vim.wo.wrap)

  local rows = api.nvim_buf_get_lines(0, 0, -1, false)
  local function check_row(row, label, buf)
    local pid = vim.fn.jobpid(vim.b[buf].terminal_job_id)
    local prefix = label .. '  PID ' .. pid .. '  '
    assert(vim.startswith(row, prefix), row)
    local time = row:sub(#prefix + 1)
    local format = '%Y-%m-%d %H:%M:%S'
    assert(time >= os.date(format, before_open) and time <= os.date(format, after_open), row)
  end
  eq(2, #rows)
  check_row(rows[1], '  [cat] cat  [vertical]', one)
  check_row(rows[2], '* [cat-2] cat -u  [float]', two)
  eq(2, api.nvim_win_get_cursor(0)[1])
  keys('<Up>')
  eq(1, api.nvim_win_get_cursor(0)[1])
  keys('<Down>')
  eq(2, api.nvim_win_get_cursor(0)[1])
  keys('<Up><CR>')
  vim.cmd.ListAgent()
  eq(1, api.nvim_win_get_cursor(0)[1])
  check_row(api.nvim_get_current_line(), '* [cat] cat  [vertical]', one)
  keys('<Esc>')
  vim.cmd.ToggleAgent()
  eq(one, api.nvim_get_current_buf())
  assert(not visible(two) and live(two))
  vim.cmd.ToggleAgent()
  assert(not visible(one) and live(one))
  eq(editor, api.nvim_get_current_buf())

  eq({ 'cat', 'cat-2' }, vim.fn.getcompletion('ToggleAgent ca', 'cmdline'))
  vim.cmd('ToggleAgent cat-2')
  eq(two, api.nvim_get_current_buf())
  eq('editor', api.nvim_win_get_config(0).relative)
  assert(vim.wo.winhighlight:find('Normal:Normal', 1, true))
  vim.cmd(
    'OpenAgent --mode vertical sh -c \'printf "%s\\n" "$MULTI_AGENTS_VALUE" "$MULTI_AGENTS_INHERITED" "$1"; exec cat\' sh --continue'
  )
  local three = api.nvim_get_current_buf()
  assert(
    vim.wait(2000, function()
      local lines = api.nvim_buf_get_lines(three, 0, 3, false)
      return vim.deep_equal(lines, { env_value, 'inherited', '--continue' })
    end),
    vim.inspect(api.nvim_buf_get_lines(three, 0, 3, false))
  )
  eq(nil, vim.env.MULTI_AGENTS_VALUE)

  for _, input in ipairs({
    'OpenAgent --mode grid',
    'OpenAgent --mode',
    'OpenAgent --unknown opt cat',
    'ToggleAgent absent',
  }) do
    assert(not pcall(vim.cmd, input), input)
    eq(three, api.nvim_get_current_buf())
  end

  vim.cmd('ToggleAgent ' .. two)
  eq(two, api.nvim_get_current_buf())
  local closed_job = vim.b[two].terminal_job_id
  vim.cmd.CloseAgent()
  assert(not api.nvim_buf_is_valid(two))
  assert(vim.fn.jobwait({ closed_job }, 2000)[1] ~= -1)
  vim.cmd.ToggleAgent()
  eq(three, api.nvim_get_current_buf())
  vim.cmd('CloseAgent ' .. three)
  vim.cmd.ToggleAgent()
  eq(one, api.nvim_get_current_buf())

  local exited = agents.open('true')
  assert(vim.wait(2000, function()
    return not api.nvim_buf_is_valid(exited)
  end))
  vim.cmd.ToggleAgent()
  eq(one, api.nvim_get_current_buf())
  api.nvim_buf_delete(one, { force = true })
  vim.cmd.ToggleAgent()
  local recreated = api.nvim_get_current_buf()
  assert(recreated ~= one and live(recreated))
  local replacement = agents.open('cat')
  assert(not visible(recreated) and visible(replacement) and live(recreated))
  eq(math.floor(vim.o.columns * 0.4), api.nvim_win_get_width(0))
  vim.cmd.CloseAgent()
  vim.cmd.CloseAgent()
  eq({}, vim.fn.getcompletion('CloseAgent ca', 'cmdline'))
  vim.cmd.ReshapeAgent()
  eq(editor, api.nvim_get_current_buf())

  local reshaped = agents.open('cat')
  local job = vim.b[reshaped].terminal_job_id
  eq({ 'cat' }, vim.fn.getcompletion('ReshapeAgent ca', 'cmdline'))
  eq(
    { '--layout', 'float', 'vertical', 'horizontal' },
    vim.fn.getcompletion('ReshapeAgent cat ', 'cmdline')
  )
  vim.cmd.ReshapeAgent()
  eq('below', split_side())
  eq(math.floor((vim.o.lines - vim.o.cmdheight - 1) * 0.5), api.nvim_win_get_height(0))
  vim.cmd.ReshapeAgent()
  eq(reshaped, api.nvim_get_current_buf())
  eq('editor', api.nvim_win_get_config(0).relative)
  eq(32, api.nvim_win_get_width(0))
  eq(8, api.nvim_win_get_height(0))
  eq(1, #vim.fn.win_findbuf(reshaped))
  local float_win = api.nvim_get_current_win()
  vim.cmd('ReshapeAgent float')
  eq(float_win, api.nvim_get_current_win())
  vim.cmd('ReshapeAgent float --layout 25%,6')
  eq(float_win, api.nvim_get_current_win())
  eq(math.floor(vim.o.columns / 4), api.nvim_win_get_width(0))
  eq(6, api.nvim_win_get_height(0))
  vim.cmd.ToggleAgent()
  vim.cmd.ToggleAgent()
  eq(6, api.nvim_win_get_height(0))
  vim.cmd('ReshapeAgent float')
  eq(32, api.nvim_win_get_width(0))
  eq(8, api.nvim_win_get_height(0))
  vim.cmd('ReshapeAgent ' .. reshaped .. ' vertical --layout 22,3')
  eq(reshaped, api.nvim_get_current_buf())
  eq('left', split_side())
  eq(22, api.nvim_win_get_width(0))
  assert(api.nvim_win_get_height(0) > 3)
  vim.cmd('ReshapeAgent vertical')
  eq(math.floor(vim.o.columns * 0.4), api.nvim_win_get_width(0))
  eq(job, vim.b[reshaped].terminal_job_id)
  assert(live(reshaped))

  local other = agents.open('cat')
  vim.cmd('ReshapeAgent cat float --layout 28,7')
  eq(other, api.nvim_get_current_buf())
  assert(not visible(reshaped) and live(reshaped))
  vim.cmd.ListAgent()
  local layouts = api.nvim_buf_get_lines(0, 0, -1, false)
  assert(vim.startswith(layouts[1], '  [cat] cat  [float]'))
  assert(vim.startswith(layouts[2], '* [cat-2] cat  [vertical]'))
  keys('<Esc>')
  for _, input in ipairs({
    'cat grid',
    'absent float',
    'cat float extra',
    'float --layout',
    'float --layout 40',
    'float --layout 0,5',
    'float --layout 20,101%',
    '--layout 20,8 float',
  }) do
    assert(not pcall(vim.cmd, 'ReshapeAgent ' .. input), input)
    eq(other, api.nvim_get_current_buf())
  end
  vim.cmd('ToggleAgent cat')
  eq('editor', api.nvim_win_get_config(0).relative)
  eq(28, api.nvim_win_get_width(0))
  eq(7, api.nvim_win_get_height(0))
  eq(job, vim.b[reshaped].terminal_job_id)
  vim.cmd.CloseAgent()
  vim.cmd.CloseAgent()

  agents.setup({ command = 'cat', window = { mode = 'float' }, git = { use_git_root = false } })
  vim.cmd('OpenAgent --')
  eq('editor', api.nvim_win_get_config(0).relative)
  vim.cmd.CloseAgent()
  vim.cmd('OpenAgent --mode vertical')
  eq('right', split_side())
  vim.cmd.CloseAgent()

  vim.cmd.OpenVertical()
  eq('right', split_side())
  eq('cat', vim.fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))
  vim.cmd('OpenFloat --mode vertical cat -u')
  eq('editor', api.nvim_win_get_config(0).relative)
  vim.cmd.ListAgent()
  assert(vim.startswith(api.nvim_get_current_line(), '* [cat-2] cat -u  [float]'))
  keys('<Esc>')
  vim.cmd.CloseAgent()
  vim.cmd.CloseAgent()

  vim.cmd('OpenAgent --mode horizontal cat -u')
  eq('below', split_side())
  vim.cmd.CloseAgent()

  agents.setup({
    command = 'cat',
    window = {
      mode = 'horizontal',
      horizontal = { side = 'top', split_ratio = 0.4 },
      enter_insert = false,
    },
    git = { use_git_root = false },
  })
  vim.cmd.OpenAgent()
  local horizontal = api.nvim_get_current_buf()
  local horizontal_job = vim.b[horizontal].terminal_job_id
  local available = vim.o.lines - vim.o.cmdheight - 1
  eq('above', split_side())
  eq(math.floor(available * 0.4), api.nvim_win_get_height(0))
  vim.cmd('ReshapeAgent horizontal --layout 1,25%')
  eq(math.floor(available * 0.25), api.nvim_win_get_height(0))
  eq(vim.o.columns, api.nvim_win_get_width(0))
  vim.cmd.ToggleAgent()
  assert(not visible(horizontal) and live(horizontal))
  vim.cmd('ReshapeAgent horizontal --layout 1,7')
  vim.cmd.ToggleAgent()
  eq(7, api.nvim_win_get_height(0))
  eq(horizontal_job, vim.b[horizontal].terminal_job_id)
  vim.cmd('OpenHorizontal --mode float')
  eq('above', split_side())
  eq(math.floor(available * 0.4), api.nvim_win_get_height(0))
  assert(not visible(horizontal) and live(horizontal))
  vim.cmd.CloseAgent()
  vim.cmd.ToggleAgent()
  eq(horizontal, api.nvim_get_current_buf())
  eq(7, api.nvim_win_get_height(0))
  vim.cmd('ReshapeAgent horizontal')
  eq(math.floor(available * 0.4), api.nvim_win_get_height(0))
  vim.cmd.CloseAgent()

  agents.setup({ command = 'cat', window = { mode = 'float' }, git = { use_git_root = false } })
  for _, name in ipairs({ 'codex', 'claude', 'pi', 'agy', 'dsh' }) do
    local command = ([[sh -c 'exec cat' "/some/path/%s"]]):format(name)
    local first = agents.open(command)
    local second = agents.open(command)
    eq(name, vim.fn.fnamemodify(api.nvim_buf_get_name(first), ':t'))
    eq(name .. '-2', vim.fn.fnamemodify(api.nvim_buf_get_name(second), ':t'))
    vim.cmd.CloseAgent()
    vim.cmd.CloseAgent()
  end
  local codex_command = [[sh -c 'exec cat' /some/path/codex]]
  local first_codex = agents.open(codex_command)
  local second_codex = agents.open(codex_command)
  local first_pid = tostring(vim.fn.jobpid(vim.b[first_codex].terminal_job_id))
  eq({ 'codex', 'codex-2' }, vim.fn.getcompletion('SelectAgent cod', 'cmdline'))
  eq({ first_pid }, vim.fn.getcompletion('SelectAgent ' .. first_pid, 'cmdline'))
  vim.cmd('SelectAgent codex-2')
  vim.cmd('ToggleAgent')
  assert(not visible(second_codex) and live(second_codex))

  -- Renaming both buffers lets us exercise the agent-name fallback independently.
  api.nvim_buf_set_name(first_codex, 'first-codex')
  api.nvim_buf_set_name(second_codex, 'second-codex')
  vim.cmd('SelectAgent codex')
  eq(editor, api.nvim_get_current_buf())
  vim.cmd('ToggleAgent')
  eq(first_codex, api.nvim_get_current_buf())
  api.nvim_buf_set_name(second_codex, 'codex')
  vim.cmd('SelectAgent codex')
  eq(first_codex, api.nvim_get_current_buf())
  vim.cmd('ToggleAgent')
  eq(second_codex, api.nvim_get_current_buf())

  vim.cmd('SelectAgent ' .. first_pid)
  vim.cmd('ToggleAgent')
  eq(first_codex, api.nvim_get_current_buf())
  api.nvim_buf_set_name(second_codex, first_pid)
  vim.cmd('SelectAgent ' .. first_pid)
  assert(not pcall(vim.cmd, 'SelectAgent unknown-agent'))
  assert(not pcall(vim.cmd, 'SelectAgent'))
  vim.cmd('ToggleAgent')
  eq(second_codex, api.nvim_get_current_buf())
  vim.cmd('CloseAgent ' .. first_codex)
  vim.cmd('SelectAgent codex')
  vim.cmd('CloseAgent')
  assert(not api.nvim_buf_is_valid(second_codex))

  local long = "sh -c 'exec cat' pilot codex-helper " .. string.rep('长', vim.o.columns)
  local fallback = agents.open(long)
  eq('sh', vim.fn.fnamemodify(api.nvim_buf_get_name(fallback), ':t'))
  vim.cmd.ListAgent()
  eq(1, api.nvim_buf_line_count(0))
  assert(vim.startswith(api.nvim_get_current_line(), '* [sh] ' .. long .. '  [float]'))
  keys('zL')
  assert(vim.fn.winsaveview().leftcol > 0)
  keys('<Esc>')
  vim.cmd.CloseAgent()

  local source = api.nvim_create_buf(true, false)
  api.nvim_set_current_buf(source)
  api.nvim_buf_set_name(source, vim.fn.tempname() .. ' source.lua')
  local path = api.nvim_buf_get_name(source)
  api.nvim_buf_set_lines(source, 0, -1, false, { 'xαβy', '  second line', string.rep('x', 2001) })

  local first_input, second_input = vim.fn.tempname(), vim.fn.tempname()
  local function capture_command(output)
    local script = [[stty raw -echo; printf '\033[?20'; sleep 0.05; printf '04h'; exec cat > ]]
    return 'env sh -c ' .. vim.fn.shellescape(script .. vim.fn.shellescape(output))
  end
  local function expect_input(path, expected)
    assert(
      vim.wait(2000, function()
        return vim.fn.getfsize(path) >= #expected
      end),
      'Timed out waiting for ExplainCode input'
    )
    eq(expected, table.concat(vim.fn.readfile(path, 'b'), '\n'))
  end

  agents.setup({
    command = capture_command(first_input),
    window = { mode = 'float', enter_insert = false },
  })
  assert(not pcall(vim.cmd.ExplainCode))
  eq(source, api.nvim_get_current_buf())
  keys('0lv<Right><Esc>')
  vim.fn.setreg('z', { regcontents = { 'preserved register' }, regtype = 'V' })
  vim.fn.setreg('a', { regcontents = { 'preserved unnamed register' }, isunnamed = true })
  local saved_register, unnamed = vim.fn.getreginfo('z'), vim.fn.getreginfo('"')
  vim.cmd.ExplainCode()
  eq(saved_register, vim.fn.getreginfo('z'))
  eq(unnamed, vim.fn.getreginfo('"'))
  local explained = api.nvim_get_current_buf()
  assert(explained ~= source and live(explained))
  local explained_job = vim.b[explained].terminal_job_id
  local short = '\27[200~请为我解释这段代码:\n' .. path .. ':1-1\n\nαβ\27[201~\r'
  expect_input(first_input, short)

  local other_agent = agents.open(capture_command(second_input))
  vim.cmd('SelectAgent ' .. vim.fn.fnamemodify(api.nvim_buf_get_name(explained), ':t'))
  api.nvim_set_current_win(vim.fn.win_findbuf(source)[1])
  vim.cmd('3ExplainCode')
  eq(explained, api.nvim_get_current_buf())
  eq(explained_job, vim.b[explained].terminal_job_id)
  assert(not visible(other_agent) and live(other_agent))
  local long = '\27[200~请为我解释这段代码:\n' .. path .. ':3-3\27[201~'
  expect_input(first_input, short .. long)

  vim.cmd.ToggleAgent()
  eq(source, api.nvim_get_current_buf())
  api.nvim_win_set_cursor(0, { 1, 0 })
  keys('Vj:ExplainCode<CR>')
  eq(explained, api.nvim_get_current_buf())
  local lines = '\27[200~请为我解释这段代码:\n'
    .. path
    .. ':1-2\n\nxαβy\n  second line\27[201~\r'
  expect_input(first_input, short .. long .. lines)

  vim.cmd.ToggleAgent()
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.keymap.set('x', '<F7>', '<Cmd>ExplainCode<CR>', { buffer = source })
  keys('<C-v>j<Right><F7>')
  eq(explained, api.nvim_get_current_buf())
  local block = '\27[200~请为我解释这段代码:\n' .. path .. ':1-2\n\nxα\n  \27[201~\r'
  expect_input(first_input, short .. long .. lines .. block)

  local agent_win = api.nvim_get_current_win()
  api.nvim_set_current_win(vim.fn.win_findbuf(source)[1])
  eq({ agent_win }, vim.fn.win_findbuf(explained))
  vim.cmd('3ExplainCode')
  eq(agent_win, api.nvim_get_current_win())
  eq({ agent_win }, vim.fn.win_findbuf(explained))
  expect_input(first_input, short .. long .. lines .. block .. long)

  expect_input(second_input, '')
  vim.cmd.CloseAgent()
  vim.cmd.CloseAgent()
  vim.fn.delete(first_input)
  vim.fn.delete(second_input)

  agents.setup({ keymaps = { toggle = { normal = '<F9>', terminal = false } } })
  eq('', vim.fn.maparg('<C-,>', 'n'))
  eq('', vim.fn.maparg('<C-,>', 't'))
  eq('<Cmd>ToggleAgent<CR>', vim.fn.maparg('<F9>', 'n'))
end

local ok, err = xpcall(run, debug.traceback)
if not ok then
  io.stderr:write(err .. '\n')
  vim.cmd.cquit({ bang = true })
end
print('Multi-agent integration checks passed')
vim.cmd.quitall({ bang = true })
