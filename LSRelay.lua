_addon.name = 'LSRelay'
_addon.author = 'Frodobald'
_addon.version = '1.4.2'
_addon.commands = {'lsrelay', 'lsr'}

require('strings')
local packets = require('packets')
require('tables')
require('chat')
local res = require('resources')
local extdata = require('extdata')
local config = require('config')
local socket = require('socket')
local has_ssl, ssl = pcall(require, 'ssl')
local bit = require('bit')

-- Default addon configuration
local defaults = {
    tcp_host = 'dads.homepokerleague.com',
    tcp_port = 443,
    use_websocket = true,
    use_tls = true,
    client_tokens = {},
    linkshell_slots = {},
    relay_tells = true,
    relay_gm = true,
    gm_unload_addons = 'trust,react,cureplease,autoinvite',
    gm_stop_actions = true,
    debug = false
}

local settings = config.load(defaults)

-- State variables
local client = nil
local is_connected = false
local conn_state = 'disconnected' -- 'disconnected', 'connecting', 'ws_handshake', 'connected'
local connect_started_at = 0
local last_connect_attempt = 0
local connect_retry_interval = 5.0
local read_buffer = ""
local ws_frag_buf = ""

-- Queue for rate-limiting incoming Discord messages into FFXI chat
local chat_queue = {}
local max_queue_size = 20
local last_chat_time = 0
local chat_delay = 1.25 -- 1250ms between injected chat lines to prevent command collisions

-- Outgoing message buffer for handling disconnects/reconnects without loss
local outgoing_queue = {}
local max_outgoing_queue = 50
local outgoing_queue_ttl = 60.0 -- Discard messages older than 60s
local last_traffic_time = os.clock()
local ping_interval = 30.0 -- 30s idle keepalive ping
local inventory_ready = true
local recent_outgoing_packets = {}
local packet_dedup_ttl = 10.0

-- Echo suppression cache for locally injected Discord chat
local recent_injected_chats = {}
local function record_injected_chat(text)
    local clean = text:gsub('%z', ''):match('^%s*(.-)%s*$')
    if clean and #clean > 0 then
        recent_injected_chats[clean] = os.clock()
    end
end

local function is_recent_injected_chat(text)
    local clean = text:gsub('%z', ''):match('^%s*(.-)%s*$')
    if clean and recent_injected_chats[clean] then
        if (os.clock() - recent_injected_chats[clean]) <= 3.0 then
            return true
        else
            recent_injected_chats[clean] = nil
        end
    end
    return false
end

-- Resolve active server name from Windower resources
local function get_server_name()
    local info = windower.ffxi.get_info()
    if info and info.server and res and res.servers and res.servers[info.server] then
        return res.servers[info.server].en
    end
    return nil
end

local function get_char_slot_map(player_name)
    if not player_name or type(settings.linkshell_slots) ~= 'table' then
        return nil
    end
    return settings.linkshell_slots[player_name:lower()]
end

local function set_char_slot_mapping(player_name, bag_id, bag_slot, ls_slot)
    if not player_name or (ls_slot ~= 1 and ls_slot ~= 2) then return end
    if type(settings.linkshell_slots) ~= 'table' then
        settings.linkshell_slots = {}
    end
    local char_key = player_name:lower()
    if type(settings.linkshell_slots[char_key]) ~= 'table' then
        settings.linkshell_slots[char_key] = {}
    end
    local map = settings.linkshell_slots[char_key]
    local target_key = 'b' .. tostring(bag_id) .. '_' .. tostring(bag_slot)
    for k, v in pairs(map) do
        if v == ls_slot and k ~= target_key then
            map[k] = nil
        end
    end
    map[target_key] = ls_slot
    config.save(settings)
end

-- Resolve equipped linkshell names for Slot 1 (/l) and Slot 2 (/l2)
local function get_equipped_linkshells()
    local player = windower.ffxi.get_player()
    local ls1_name = (player and player.linkshell and type(player.linkshell) == 'string' and player.linkshell ~= '') and player.linkshell or nil
    local ls2_name = nil

    if not inventory_ready then
        local inv = windower.ffxi.get_items(0)
        if not inv or not inv.count or inv.count == 0 then
            return ls1_name, nil
        end
        inventory_ready = true
    end

    local slot_map = player and get_char_slot_map(player.name) or nil
    local unmapped_pearls = {}

    -- Find equipped pearls (status == 19) in equippable bags (Inventory, Satchel, Sack, Case)
    local equippable_bags = {0, 5, 6, 7}
    for _, bag_id in ipairs(equippable_bags) do
        local bag = windower.ffxi.get_items(bag_id)
        if bag and type(bag) == 'table' then
            for idx = 1, (bag.max or 80) do
                local it = bag[idx]
                if it and it.id and (it.id >= 512 and it.id <= 528) and it.status == 19 then
                    local ok, parsed = pcall(extdata.decode, it)
                    if ok and parsed and parsed.name and #parsed.name > 0 then
                        local mapped_slot = slot_map and slot_map['b' .. tostring(bag_id) .. '_' .. tostring(idx)] or nil
                        if mapped_slot == 1 then
                            ls1_name = parsed.name
                        elseif mapped_slot == 2 then
                            ls2_name = parsed.name
                        else
                            table.insert(unmapped_pearls, parsed.name)
                        end
                    end
                end
            end
        end
    end

    for _, pearl_name in ipairs(unmapped_pearls) do
        if not ls1_name then
            ls1_name = pearl_name
        elseif not ls2_name and pearl_name:lower() ~= ls1_name:lower() then
            ls2_name = pearl_name
        end
    end

    return ls1_name, ls2_name
end

-- Fallback JSON stringifier with control code escaping
local function to_json(val)
    local t = type(val)
    if t == 'string' then
        local escaped = val:gsub('\\', '\\\\')
                           :gsub('"', '\\"')
                           :gsub('\n', '\\n')
                           :gsub('\r', '\\r')
                           :gsub('\t', '\\t')
        return '"' .. escaped .. '"'
    elseif t == 'number' or t == 'boolean' then
        return tostring(val)
    elseif t == 'nil' then
        return 'null'
    elseif t == 'table' then
        local is_array = true
        local max_idx = 0
        local count = 0
        for k, _ in pairs(val) do
            count = count + 1
            if type(k) == 'number' and k > 0 and math.floor(k) == k then
                if k > max_idx then max_idx = k end
            else
                is_array = false
            end
        end
        if is_array and max_idx == count then
            local parts = {}
            for i = 1, max_idx do
                table.insert(parts, to_json(val[i]))
            end
            return '[' .. table.concat(parts, ',') .. ']'
        else
            local parts = {}
            for k, v in pairs(val) do
                table.insert(parts, '"' .. tostring(k) .. '":' .. to_json(v))
            end
            return '{' .. table.concat(parts, ',') .. '}'
        end
    else
        return '"' .. tostring(val) .. '"'
    end
end

-- Fast, robust, dependency-free JSON parser for incoming LSRelay messages
local function parse_json_line(str)
    local res = {}
    local pos = 1
    local len = #str
    while pos <= len do
        local key_start, key_end, key = str:find('"([%w_]+)"%s*:%s*', pos)
        if not key_start then break end
        local val_start = key_end + 1
        local first_char = str:sub(val_start, val_start)
        if first_char == '"' then
            local i = val_start + 1
            local escaped = false
            while i <= len do
                local c = str:sub(i, i)
                if c == '\\' and not escaped then
                    escaped = true
                elseif c == '"' and not escaped then
                    break
                else
                    escaped = false
                end
                i = i + 1
            end
            local raw_val = str:sub(val_start + 1, i - 1)
            res[key] = raw_val:gsub('\\"', '"'):gsub('\\\\', '\\'):gsub('\\n', '\n'):gsub('\\r', '\r'):gsub('\\t', '\t')
            pos = i + 1
        else
            local tail = str:sub(val_start)
            local num_str = tail:match('^(%-?%d+%.?%d*)')
            if num_str then
                res[key] = tonumber(num_str)
                pos = val_start + #num_str
            else
                local bool_str = tail:match('^(%a+)')
                if bool_str == 'true' then res[key] = true
                elseif bool_str == 'false' then res[key] = false
                end
                pos = val_start + (bool_str and #bool_str or 1)
            end
        end
    end
    return res
end

local function print_msg(msg)
    windower.add_to_chat(207, '[LSRelay] ' .. msg)
end

local function print_error(msg)
    windower.add_to_chat(167, '[LSRelay Error] ' .. msg)
end

local flush_outgoing_queue -- forward declaration

local B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local function b64_encode(data)
    local out = {}
    local n = #data
    for i = 1, n, 3 do
        local b1 = data:byte(i)
        local b2 = (i + 1 <= n) and data:byte(i + 1) or 0
        local b3 = (i + 2 <= n) and data:byte(i + 2) or 0
        local triple = b1 * 65536 + b2 * 256 + b3
        out[#out + 1] = B64_CHARS:sub(math.floor(triple / 262144) % 64 + 1, math.floor(triple / 262144) % 64 + 1)
        out[#out + 1] = B64_CHARS:sub(math.floor(triple / 4096) % 64 + 1, math.floor(triple / 4096) % 64 + 1)
        out[#out + 1] = (i + 1 <= n) and B64_CHARS:sub(math.floor(triple / 64) % 64 + 1, math.floor(triple / 64) % 64 + 1) or '='
        out[#out + 1] = (i + 2 <= n) and B64_CHARS:sub(triple % 64 + 1, triple % 64 + 1) or '='
    end
    return table.concat(out)
end

local function ws_encode_frame(opcode, payload)
    payload = payload or ''
    local len = #payload
    local header = { string.char(0x80 + (opcode % 16)) }
    if len < 126 then
        header[#header + 1] = string.char(0x80 + len)
    elseif len < 65536 then
        header[#header + 1] = string.char(0x80 + 126, math.floor(len / 256) % 256, len % 256)
    else
        local b = {}
        local rem = len
        for idx = 8, 1, -1 do
            b[idx] = rem % 256
            rem = math.floor(rem / 256)
        end
        header[#header + 1] = string.char(0x80 + 127, unpack(b))
    end

    local m1 = math.random(0, 255)
    local m2 = math.random(0, 255)
    local m3 = math.random(0, 255)
    local m4 = math.random(0, 255)
    local mask = { m1, m2, m3, m4 }
    header[#header + 1] = string.char(m1, m2, m3, m4)

    local masked = {}
    for i = 1, len do
        masked[i] = string.char(bit.bxor(payload:byte(i), mask[(i - 1) % 4 + 1]))
    end
    return table.concat(header) .. table.concat(masked)
end

local function ws_decode_frame(buf)
    if #buf < 2 then return nil end
    local b1, b2 = buf:byte(1, 2)
    local fin = bit.band(b1, 0x80) ~= 0
    local opcode = bit.band(b1, 0x0F)
    local masked = bit.band(b2, 0x80) ~= 0
    local len = bit.band(b2, 0x7F)
    local pos = 3

    if len == 126 then
        if #buf < pos + 1 then return nil end
        local h, l = buf:byte(pos, pos + 1)
        len = h * 256 + l
        pos = pos + 2
    elseif len == 127 then
        if #buf < pos + 7 then return nil end
        len = 0
        for i = 0, 7 do
            len = len * 256 + buf:byte(pos + i)
        end
        pos = pos + 8
    end

    local mask_key = nil
    if masked then
        if #buf < pos + 3 then return nil end
        mask_key = { buf:byte(pos, pos + 3) }
        pos = pos + 4
    end

    if #buf < pos + len - 1 then return nil end
    local payload = buf:sub(pos, pos + len - 1)
    local rest = buf:sub(pos + len)

    if mask_key and len > 0 then
        local out = {}
        for i = 1, len do
            out[i] = string.char(bit.bxor(payload:byte(i), mask_key[(i - 1) % 4 + 1]))
        end
        payload = table.concat(out)
    end

    return fin, opcode, payload, rest
end

local function send_payload(payload, can_queue)
    if can_queue == nil then can_queue = true end

    local function queue_if_eligible()
        if can_queue and payload and payload.type and payload.type ~= 'ping' and payload.type ~= 'hello' then
            if #outgoing_queue >= max_outgoing_queue then
                table.remove(outgoing_queue, 1)
            end
            table.insert(outgoing_queue, { payload = payload, timestamp = os.clock() })
            if settings.debug then
                print_msg('Buffered outgoing ' .. tostring(payload.type) .. ' (' .. #outgoing_queue .. ' queued).')
            end
            if not is_connected and conn_state == 'disconnected' and (os.clock() - last_connect_attempt) >= connect_retry_interval then
                try_connect()
            end
        end
    end

    if not client or not is_connected then
        if settings.debug then
            print_error('Cannot send: socket not connected.')
        end
        queue_if_eligible()
        return false
    end

    local json_str = to_json(payload) .. '\n'
    if settings.debug and payload.type ~= 'ping' then
        print_msg('Sending: ' .. json_str:gsub('\n', ''))
    end

    local wire_data = settings.use_websocket and ws_encode_frame(0x1, json_str) or json_str

    -- Give send a 100ms window so it never drops on Windows sockets
    client:settimeout(0.1)
    local sent, err = client:send(wire_data)
    client:settimeout(0)

    if not sent then
        print_error('Send failed: ' .. tostring(err))
        if err == 'closed' then
            is_connected = false
            conn_state = 'disconnected'
            pcall(function() client:close() end)
            client = nil
        end
        queue_if_eligible()
        return false
    end
    last_traffic_time = os.clock()
    return true
end

function flush_outgoing_queue()
    if not is_connected or not client or #outgoing_queue == 0 then return end
    local now = os.clock()
    local pending = outgoing_queue
    outgoing_queue = {}
    for _, entry in ipairs(pending) do
        if (now - entry.timestamp) <= outgoing_queue_ttl then
            send_payload(entry.payload, false)
        end
    end
end

local function disconnect()
    if client then
        pcall(function() client:close() end)
        client = nil
    end
    if is_connected then
        is_connected = false
        if settings.debug then
            print_msg('Disconnected from Hub.')
        end
    end
    conn_state = 'disconnected'
    read_buffer = ""
    ws_frag_buf = ""
    chat_queue = {}
    outgoing_queue = {}
end

local function get_client_token(player_name)
    if not player_name or type(settings.client_tokens) ~= 'table' then
        return nil
    end
    local tok = settings.client_tokens[player_name:lower()]
    if type(tok) == 'string' and tok ~= '' then
        return tok
    end
    return nil
end

local function on_connected()
    if not client then return end
    client:settimeout(0)
    is_connected = true
    conn_state = 'connected'
    last_traffic_time = os.clock()
    print_msg('Connected to Hub')
    local player = windower.ffxi.get_player()
    local player_name = player and player.name or 'Unknown'
    local server_name = get_server_name()
    send_payload({
        type = 'hello',
        player = player_name,
        server = server_name,
        version = _addon.version,
        token = get_client_token(player_name)
    })
    flush_outgoing_queue()
end

local function start_ws_handshake()
    if not client then return end
    local raw_key = {}
    for i = 1, 16 do
        raw_key[i] = string.char(math.random(0, 255))
    end
    local ws_key = b64_encode(table.concat(raw_key))
    local host_hdr = settings.tcp_host
    if settings.tcp_port ~= 80 and settings.tcp_port ~= 443 then
        host_hdr = host_hdr .. ':' .. tostring(settings.tcp_port)
    end
    local req = table.concat({
        'GET / HTTP/1.1',
        'Host: ' .. host_hdr,
        'Upgrade: websocket',
        'Connection: Upgrade',
        'Sec-WebSocket-Key: ' .. ws_key,
        'Sec-WebSocket-Version: 13',
        '',
        ''
    }, '\r\n')
    client:settimeout(0.1)
    local sent, err = client:send(req)
    client:settimeout(0)
    if not sent then
        if settings.debug then
            print_error('WebSocket handshake send failed: ' .. tostring(err))
        end
        disconnect()
        return
    end
    conn_state = 'ws_handshake'
    read_buffer = ""
end

local function start_tls_handshake()
    if not client then return end
    if not has_ssl or not ssl then
        print_error('LuaSec (ssl) library not available; cannot connect with TLS.')
        disconnect()
        return
    end
    local ca_path = windower.addon_path .. 'cacert.pem'
    local ssl_sock, wrap_err = ssl.wrap(client, {
        mode = 'client',
        protocol = 'any',
        options = {'all', 'no_sslv2', 'no_sslv3', 'no_tlsv1'},
        verify = 'peer',
        cafile = ca_path,
    })
    if not ssl_sock then
        print_error('TLS wrap failed: ' .. tostring(wrap_err))
        disconnect()
        return
    end
    if ssl_sock.sni then
        pcall(function() ssl_sock:sni(settings.tcp_host) end)
    end
    ssl_sock:settimeout(0)
    client = ssl_sock
    conn_state = 'tls_handshake'
    connect_started_at = os.clock()
end

local function try_connect()
    last_connect_attempt = os.clock()

    local info = windower.ffxi.get_info()
    if not info or not info.logged_in then
        return
    end
    local player = windower.ffxi.get_player()
    if not player or not player.name then
        return
    end

    disconnect()

    if settings.debug then
        local proto = settings.use_websocket and (settings.use_tls and 'WSS' or 'WS') or (settings.use_tls and 'TLS' or 'TCP')
        print_msg('Connecting to Hub at ' .. settings.tcp_host .. ':' .. settings.tcp_port .. ' (' .. proto .. ')...')
    end
    local sock, err = socket.tcp()
    if not sock then
        print_error('Failed to create socket: ' .. tostring(err))
        return
    end

    sock:setoption('tcp-nodelay', true)
    sock:settimeout(0)
    local res, conn_err = sock:connect(settings.tcp_host, settings.tcp_port)

    if res == 1 or conn_err == 'already connected' then
        client = sock
        connect_started_at = os.clock()
        if settings.use_tls then
            start_tls_handshake()
        elseif settings.use_websocket then
            start_ws_handshake()
        else
            on_connected()
        end
    elseif conn_err == 'timeout' or conn_err == 'Operation already in progress' or conn_err == 'inprogress' then
        client = sock
        conn_state = 'connecting'
        connect_started_at = os.clock()
    else
        if settings.debug then
            print_error('Failed to connect: ' .. tostring(conn_err))
        end
        sock:close()
        client = nil
        is_connected = false
        conn_state = 'disconnected'
    end
end

local function handle_incoming_server_message(line)
    if settings.debug then
        print_msg('Received: ' .. line)
    end
    last_traffic_time = os.clock()
    local data = parse_json_line(line)
    if not data or not data.type then
        return
    end

    if data.type == 'pong' then
        return
    end

    if data.type == 'auth_token' then
        local player = windower.ffxi.get_player()
        local key = (data.player or (player and player.name) or ''):lower()
        if key ~= '' and type(data.token) == 'string' and data.token ~= '' then
            if type(settings.client_tokens) ~= 'table' then
                settings.client_tokens = {}
            end
            settings.client_tokens[key] = data.token
            config.save(settings)
            print_msg('Authentication token saved for ' .. tostring(data.player or key) .. '.')
        end
        return
    elseif data.type == 'auth_error' then
        print_error('Hub authentication failed: ' .. tostring(data.message or 'Invalid token'))
        print_error('Run //lsr link to re-link your character and obtain a new token.')
        return
    elseif data.type == 'error' then
        print_error('Hub error: ' .. tostring(data.message or 'Unknown error'))
        return
    end

    if data.type == 'pair_code' then
        local code = data.code or 'UNKNOWN'
        local expires = tonumber(data.expires_in) or 300
        windower.add_to_chat(200, '--------------------------------------------------')
        windower.add_to_chat(200, '[LSRelay] Your Discord pairing code is: ' .. code)
        windower.add_to_chat(200, '[LSRelay] In Discord, type: !lslink ' .. code)
        windower.add_to_chat(200, '[LSRelay] (Code expires in ' .. math.floor(expires / 60) .. ' minutes)')
        windower.add_to_chat(200, '--------------------------------------------------')
    elseif data.type == 'inject_chat' then
        local target = data.target
        local msg = data.message or ''
        if msg ~= '' then
            if #chat_queue >= max_queue_size then
                table.remove(chat_queue, 1)
            end
            table.insert(chat_queue, {
                is_tell = (data.mode == 'tell' or target ~= nil),
                target = target,
                server = data.server,
                linkshell = data.linkshell,
                message = msg
            })
            if settings.debug then
                local dest = data.linkshell or (target and ('tell:' .. tostring(target))) or 'LS'
                print_msg('Queued chat for ' .. dest .. ': ' .. msg)
            end
        end
    end
end

local function poll_socket()
    if not client or conn_state == 'disconnected' then
        if (os.clock() - last_connect_attempt) >= connect_retry_interval then
            try_connect()
        end
        return
    end

    if conn_state == 'connecting' then
        local _, writable = socket.select(nil, { client }, 0)
        if writable and #writable > 0 then
            if settings.use_tls then
                start_tls_handshake()
            elseif settings.use_websocket then
                start_ws_handshake()
            else
                on_connected()
            end
        elseif (os.clock() - connect_started_at) >= 3.0 then
            if settings.debug then
                print_error('Connection timed out.')
            end
            disconnect()
        end
        return
    end

    if conn_state == 'tls_handshake' then
        local ok, err = client:dohandshake()
        if ok then
            if client.getpeercertificate then
                local cert = client:getpeercertificate()
                if cert and cert.validatename and not cert:validatename(settings.tcp_host) then
                    print_error('TLS hostname verification failed for ' .. tostring(settings.tcp_host))
                    disconnect()
                    return
                end
            end
            if settings.use_websocket then
                start_ws_handshake()
            else
                on_connected()
            end
        elseif err == 'wantread' or err == 'wantwrite' or err == 'timeout' then
            if (os.clock() - connect_started_at) >= 5.0 then
                if settings.debug then
                    print_error('TLS handshake timed out.')
                end
                disconnect()
            end
        else
            print_error('TLS handshake failed: ' .. tostring(err))
            disconnect()
        end
        return
    end

    if conn_state == 'ws_handshake' then
        local data, err, partial = client:receive(4096)
        local chunk = data or partial
        if chunk and #chunk > 0 then
            read_buffer = read_buffer .. chunk
            local hdr_end = read_buffer:find('\r\n\r\n', 1, true)
            if hdr_end then
                local hdrs = read_buffer:sub(1, hdr_end - 1)
                local first_line = hdrs:match('^([^\r\n]+)') or ''
                if first_line:find('101', 1, true) then
                    read_buffer = read_buffer:sub(hdr_end + 4)
                    on_connected()
                else
                    if settings.debug then
                        print_error('WebSocket handshake rejected: ' .. first_line)
                    end
                    disconnect()
                end
                return
            end
        end
        if err == 'closed' or (os.clock() - connect_started_at) >= 5.0 then
            if settings.debug then
                print_error('WebSocket handshake closed or timed out.')
            end
            disconnect()
        end
        return
    end

    if settings.use_websocket then
        while true do
            local data, err, partial = client:receive(4096)
            local chunk = data or partial
            if chunk and #chunk > 0 then
                read_buffer = read_buffer .. chunk
            end

            local processed_any = false
            while true do
                local fin, opcode, payload, rest = ws_decode_frame(read_buffer)
                if fin == nil then break end
                read_buffer = rest
                processed_any = true
                if opcode == 0x8 then
                    print_msg('Hub disconnected.')
                    disconnect()
                    return
                elseif opcode == 0x9 then
                    client:settimeout(0.1)
                    client:send(ws_encode_frame(0xA, payload))
                    client:settimeout(0)
                    last_traffic_time = os.clock()
                elseif opcode == 0xA then
                    last_traffic_time = os.clock()
                elseif opcode == 0x1 or opcode == 0x0 then
                    ws_frag_buf = ws_frag_buf .. payload
                    if fin then
                        local full_msg = ws_frag_buf
                        ws_frag_buf = ""
                        for line in full_msg:gmatch('[^\r\n]+') do
                            handle_incoming_server_message(line)
                        end
                    end
                end
            end

            if err == 'closed' then
                print_msg('Hub disconnected.')
                disconnect()
                return
            end
            if not chunk or #chunk == 0 then
                if not processed_any then break end
            end
        end
        return
    end

    -- Read raw TCP data from server line by line
    while true do
        local line, err, partial = client:receive('*l')
        local full_line = nil
        if line then
            if read_buffer ~= "" then
                full_line = read_buffer .. line
                read_buffer = ""
            else
                full_line = line
            end
        elseif partial and #partial > 0 then
            read_buffer = read_buffer .. partial
            local nl = read_buffer:find('\n')
            if nl then
                full_line = read_buffer:sub(1, nl - 1)
                read_buffer = read_buffer:sub(nl + 1)
            end
        end

        if full_line then
            handle_incoming_server_message(full_line:gsub('\r$', ''))
        else
            if err == 'closed' then
                print_msg('Hub disconnected.')
                disconnect()
            end
            break
        end
    end
end

local function validate_send(is_tell, target, message)
    local clean = tostring(message or ''):gsub('[%z\1-\31\127]', ''):gsub(';', ','):match('^%s*(.-)%s*$') or ''
    if clean == '' or clean:sub(1, 1) == '/' then
        return nil, nil, 'Blocked empty or slash-prefixed message'
    end
    if is_tell then
        local clean_target = tostring(target or ''):match('^%s*(.-)%s*$') or ''
        if #clean_target < 3 or #clean_target > 15 or not clean_target:match('^[A-Za-z]+$') then
            return nil, nil, 'Invalid tell target: ' .. tostring(target)
        end
        return clean_target, clean, nil
    end
    return nil, clean, nil
end

local function process_chat_queue()
    if #chat_queue == 0 then
        return
    end

    local info = windower.ffxi.get_info()
    if not info or not info.logged_in or info.zone == 0 then
        return
    end

    local now = os.clock()
    if (now - last_chat_time) < chat_delay then
        return
    end

    local item = table.remove(chat_queue, 1)
    local clean_target, clean_msg, val_err = validate_send(item.is_tell, item.target, item.message)
    if val_err then
        if settings.debug then
            print_error('validate_send blocked message: ' .. val_err)
        end
        return
    end

    local cmd = nil
    if item.is_tell then
        cmd = '/t ' .. clean_target .. ' ' .. clean_msg
        record_injected_chat('tell:' .. clean_target:lower() .. ':' .. clean_msg)
    else
        local ls1_name, ls2_name = get_equipped_linkshells()
        local target_ls = item.linkshell and item.linkshell:lower() or nil
        local use_ls2 = (target_ls and ls2_name and target_ls == ls2_name:lower())
        local prefix = use_ls2 and '/l2 ' or '/l '
        cmd = prefix .. clean_msg
        record_injected_chat(clean_msg)
    end

    windower.chat.input(cmd)
    last_chat_time = now
end

local function trigger_gm_safety_protocol(sender)
    windower.add_to_chat(167, '==================================================')
    windower.add_to_chat(167, '[LSRelay ALERT] GM MESSAGE RECEIVED FROM: ' .. tostring(sender))
    windower.add_to_chat(167, '[LSRelay ALERT] Executing safety protocol...')
    windower.add_to_chat(167, '==================================================')

    pcall(function() windower.play_sound(windower.addon_path .. 'alert.wav') end)

    if settings.gm_unload_addons and settings.gm_unload_addons ~= '' then
        for addon in settings.gm_unload_addons:gmatch('[^,%s]+') do
            local clean_addon = addon:lower()
            if clean_addon ~= 'lsrelay' and clean_addon ~= 'lsr' then
                windower.send_command('lua unload ' .. clean_addon)
            end
        end
    end

    if settings.gm_stop_actions then
        windower.send_command('input /attack off; input //trust stop')
    end
end

local function check_keepalive()
    if not is_connected or not client then return end
    local now = os.clock()
    if (now - last_traffic_time) >= ping_interval then
        send_payload({ type = 'ping' }, false)
        last_traffic_time = now
    end
end

-- Windower Render Loop
windower.register_event('prerender', function()
    poll_socket()
    process_chat_queue()
    check_keepalive()
end)

-- Listen for in-game Linkshell chat messages
windower.register_event('chat message', function(message, sender, mode, gm)
    if settings.debug then
        print_msg('Chat event: mode=' .. tostring(mode) .. ' sender=' .. tostring(sender) .. ' msg=' .. tostring(message))
    end
    -- GM Detection (gm boolean flag, or mode 12/13)
    if gm or mode == 12 or mode == 13 then
        if settings.relay_gm then
            local clean_msg = message
            if clean_msg.strip_format then
                clean_msg = clean_msg:strip_format()
            end
            send_payload({
                type = 'gm',
                server = get_server_name(),
                sender = sender or 'GM',
                message = clean_msg
            })
            trigger_gm_safety_protocol(sender or 'GM')
        end
        return
    end

    -- Player Tell Detection (mode 3 = incoming tell)
    if mode == 3 then
        if settings.relay_tells then
            local clean_msg = message
            if clean_msg.strip_format then
                clean_msg = clean_msg:strip_format()
            end
            send_payload({
                type = 'tell',
                server = get_server_name(),
                sender = sender or 'Unknown',
                message = clean_msg
            })
        end
        return
    end

    local ls_mode = nil
    if mode == 5 then
        ls_mode = 'ls1'
    elseif mode == 27 then
        ls_mode = 'ls2'
    else
        return
    end

    local clean_msg = message
    if clean_msg.strip_format then
        clean_msg = clean_msg:strip_format()
    end

    local player = windower.ffxi.get_player()
    local my_name = player and player.name
    if my_name and sender and sender:lower() == my_name:lower() then
        if is_recent_injected_chat(clean_msg) then
            if settings.debug then
                print_msg('Suppressed chat message echo for: ' .. clean_msg)
            end
            return
        end
    end

    local ls1_name, ls2_name = get_equipped_linkshells()
    local server_name = get_server_name()
    local active_ls = (ls_mode == 'ls2') and ls2_name or ls1_name

    send_payload({
        type = 'chat',
        server = server_name,
        linkshell = active_ls,
        sender = sender,
        message = clean_msg
    })
end)

-- Track inventory ready (0x01D) and linkshell equip (0x0E0) packets
windower.register_event('incoming chunk', function(id, data, modified, injected, blocked)
    if id == 0x01D and data:byte(5) == 1 then
        inventory_ready = true
    elseif id == 0x0E0 then
        local ls_slot = data:byte(5)
        local bag_slot = data:byte(6)
        local bag_id = data:byte(7)
        local player = windower.ffxi.get_player()
        if player and player.name and (ls_slot == 1 or ls_slot == 2) and bag_slot and bag_id then
            set_char_slot_mapping(player.name, bag_id, bag_slot, ls_slot)
            if settings.debug then
                print_msg('Tracked LS' .. tostring(ls_slot) .. ' equip at bag ' .. tostring(bag_id) .. ':' .. tostring(bag_slot))
            end
        end
    end
end)

local function is_duplicate_outgoing_packet(id, data)
    local now = os.clock()
    for k, ts in pairs(recent_outgoing_packets) do
        if (now - ts) > packet_dedup_ttl then
            recent_outgoing_packets[k] = nil
        end
    end
    local key = tostring(id) .. ':' .. data
    if recent_outgoing_packets[key] and (now - recent_outgoing_packets[key]) <= packet_dedup_ttl then
        return true
    end
    recent_outgoing_packets[key] = now
    return false
end

-- Catch own outgoing chat packets (0x0B5 = Linkshell speech, 0x0B6 = Tell)
windower.register_event('outgoing chunk', function(id, data, modified, injected, blocked)
    if blocked or injected then return end

    if id == 0x0B5 then
        if is_duplicate_outgoing_packet(id, data) then return end
        local ok, err = pcall(function()
            local p = packets.parse('outgoing', data)
            local mode = p['Mode'] or p['mode']
            local raw_msg = p['Message'] or p['message'] or ''
            local clean_msg = raw_msg:gsub('%z', ''):match('^%s*(.-)%s*$')

            if clean_msg and #clean_msg > 0 then
                if is_recent_injected_chat(clean_msg) then
                    if settings.debug then
                        print_msg('Suppressed 0x0B5 outgoing echo for: ' .. clean_msg)
                    end
                    return
                end

                local ls_mode = (mode == 5 and 'ls1') or (mode == 27 and 'ls2') or nil
                if ls_mode then
                    if clean_msg.strip_format then
                        clean_msg = clean_msg:strip_format()
                    end

                    local player = windower.ffxi.get_player()
                    local sender_name = player and player.name or 'Unknown'
                    local ls1_name, ls2_name = get_equipped_linkshells()
                    local server_name = get_server_name()
                    local active_ls = (ls_mode == 'ls2') and ls2_name or ls1_name

                    if settings.debug then
                        print_msg('Outgoing 0x0B5: mode=' .. tostring(mode) .. ' (' .. tostring(active_ls) .. ') msg=' .. clean_msg)
                    end

                    send_payload({
                        type = 'chat',
                        server = server_name,
                        linkshell = active_ls,
                        sender = sender_name,
                        message = clean_msg
                    })
                end
            end
        end)
        if not ok and settings.debug then
            print_error('0x0B5 error: ' .. tostring(err))
        end
    elseif id == 0x0B6 and settings.relay_tells then
        if is_duplicate_outgoing_packet(id, data) then return end
        local ok, err = pcall(function()
            local p = packets.parse('outgoing', data)
            local target = (p['Target Name'] or p['target_name'] or ''):gsub('%z', ''):match('^%s*(.-)%s*$')
            local raw_msg = p['Message'] or p['message'] or ''
            local clean_msg = raw_msg:gsub('%z', ''):match('^%s*(.-)%s*$')

            if target and #target > 0 and clean_msg and #clean_msg > 0 then
                if clean_msg.strip_format then
                    clean_msg = clean_msg:strip_format()
                end
                if is_recent_injected_chat('tell:' .. target:lower() .. ':' .. clean_msg) then
                    if settings.debug then
                        print_msg('Suppressed 0x0B6 outgoing tell echo to ' .. target)
                    end
                    return
                end
                if settings.debug then
                    print_msg('Outgoing 0x0B6 tell to ' .. target .. ': ' .. clean_msg)
                end
                send_payload({
                    type = 'outgoing_tell',
                    target = target,
                    message = clean_msg
                })
            end
        end)
        if not ok and settings.debug then
            print_error('0x0B6 error: ' .. tostring(err))
        end
    end
end)

-- In-game addon commands
windower.register_event('addon command', function(command, ...)
    local args = {...}
    command = (command or 'status'):lower()

    if command == 'status' then
        local player = windower.ffxi.get_player()
        local server_name = get_server_name()
        local ls1_name, ls2_name = get_equipped_linkshells()
        local proto = settings.use_websocket and (settings.use_tls and 'WSS' or 'WS') or (settings.use_tls and 'TLS' or 'TCP')
        local has_tok = player and player.name and get_client_token(player.name) ~= nil
        print_msg('Status:')
        print_msg('  Character: ' .. (player and player.name or 'Unknown'))
        print_msg('  Hub: ' .. tostring(settings.tcp_host) .. ':' .. tostring(settings.tcp_port) .. ' (' .. proto .. ')')
        print_msg('  Auth Token: ' .. (has_tok and 'Saved' or 'None (run //lsr link if linked)'))
        print_msg('  Linkshell 1 (/l): ' .. (ls1_name or 'None'))
        print_msg('  Linkshell 2 (/l2): ' .. (ls2_name or 'None'))
        print_msg('  ' .. (is_connected and 'Connected' or 'Disconnected'))
        print_msg('  Private Tells: ' .. (settings.relay_tells and 'ON' or 'OFF'))
        print_msg('  GM Alerts: ' .. (settings.relay_gm and 'ON' or 'OFF'))
        if settings.relay_gm and settings.gm_unload_addons ~= '' then
            print_msg('  GM Unload Addons: ' .. settings.gm_unload_addons)
        end
        print_msg('  Queued Incoming: ' .. tostring(#chat_queue) .. ' | Queued Outgoing: ' .. tostring(#outgoing_queue))
    elseif command == 'link' then
        if not is_connected then
            print_error('Not connected to LSRelay Hub. Type //lsr reconnect or check host.')
            return
        end
        local player = windower.ffxi.get_player()
        if not player or not player.name then
            print_error('Unable to determine character name. Please ensure you are logged into FFXI.')
            return
        end
        local server_name = get_server_name()
        print_msg('Requesting pairing code for ' .. player.name .. '...')
        send_payload({
            type = 'request_pair_code',
            player = player.name,
            server = server_name,
            version = _addon.version,
            token = get_client_token(player.name)
        })
    elseif command == 'host' then
        local new_host = args[1]
        if not new_host or new_host == '' then
            print_error('Usage: //lsr host <ip-or-domain>')
            return
        end
        settings.tcp_host = new_host
        config.save(settings)
        print_msg('Hub host set to: ' .. new_host .. '. Reconnecting...')
        try_connect()
    elseif command == 'port' then
        local new_port = tonumber(args[1])
        if not new_port or new_port <= 0 or new_port > 65535 then
            print_error('Usage: //lsr port <number>')
            return
        end
        settings.tcp_port = new_port
        config.save(settings)
        print_msg('Hub port set to: ' .. tostring(new_port) .. '. Reconnecting...')
        try_connect()
    elseif command == 'ws' then
        local arg = args[1] and args[1]:lower()
        if arg == 'on' then settings.use_websocket = true
        elseif arg == 'off' then settings.use_websocket = false
        else settings.use_websocket = not settings.use_websocket end
        config.save(settings)
        print_msg('WebSocket mode: ' .. (settings.use_websocket and 'ON' or 'OFF') .. '. Reconnecting...')
        try_connect()
    elseif command == 'tls' then
        local arg = args[1] and args[1]:lower()
        if arg == 'on' then settings.use_tls = true
        elseif arg == 'off' then settings.use_tls = false
        else settings.use_tls = not settings.use_tls end
        config.save(settings)
        print_msg('TLS mode: ' .. (settings.use_tls and 'ON' or 'OFF') .. '. Reconnecting...')
        try_connect()
    elseif command == 'tells' then
        local arg = args[1] and args[1]:lower()
        if arg == 'on' then settings.relay_tells = true
        elseif arg == 'off' then settings.relay_tells = false
        else settings.relay_tells = not settings.relay_tells end
        config.save(settings)
        print_msg('Private Tells relay: ' .. (settings.relay_tells and 'ON' or 'OFF'))
    elseif command == 'gm' then
        local arg = args[1] and args[1]:lower()
        if arg == 'on' then settings.relay_gm = true
        elseif arg == 'off' then settings.relay_gm = false
        else settings.relay_gm = not settings.relay_gm end
        config.save(settings)
        print_msg('GM Emergency Alerts: ' .. (settings.relay_gm and 'ON' or 'OFF'))
    elseif command == 'gmunload' then
        local list = args[1]
        if not list or list == '' then
            print_msg('Current GM unload addons: ' .. tostring(settings.gm_unload_addons))
            print_msg('Usage: //lsr gmunload <addon1,addon2,...>')
            return
        end
        settings.gm_unload_addons = list
        config.save(settings)
        print_msg('GM unload addons updated to: ' .. list)
    elseif command == 'reconnect' then
        print_msg('Reconnecting to Hub...')
        try_connect()
    elseif command == 'debug' then
        settings.debug = not settings.debug
        config.save(settings)
        print_msg('Debug mode: ' .. (settings.debug and 'ON' or 'OFF'))
    else
        print_msg('Commands:')
        print_msg('  //lsr link - Request a 5-minute pairing code to link with Discord')
        print_msg('  //lsr status - View Hub connection status and settings')
        print_msg('  //lsr host <host> - Set Hub IP or domain')
        print_msg('  //lsr port <port> - Set Hub TCP port')
        print_msg('  //lsr tls [on|off] - Toggle TLS (wss://) encryption')
        print_msg('  //lsr tells [on|off] - Toggle private tells relay to your Discord DM')
        print_msg('  //lsr gm [on|off] - Toggle high-priority GM alerts and safety protocol')
        print_msg('  //lsr gmunload <addons> - Comma-separated addons to unload on GM alert')
        print_msg('  //lsr reconnect - Force reconnect to Hub')
        print_msg('  //lsr debug - Toggle debug output')
    end
end)

windower.register_event('load', function()
    if windower.ffxi.get_player() then
        try_connect()
    end
end)

windower.register_event('login', function(name)
    inventory_ready = false
    config.reload(settings)
    try_connect()
end)

windower.register_event('zone change', function(new_id, old_id)
    if new_id ~= old_id then
        inventory_ready = false
    end
end)

windower.register_event('logout', function()
    disconnect()
end)

windower.register_event('unload', function()
    disconnect()
end)
