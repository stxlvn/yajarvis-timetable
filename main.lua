-- Джарвис.Расписания: плагин YaJarvis. Электрички, поезда, автобусы, рейсы и табло аэропортов.
-- Источники: Туту, Яндекс Расписания (API), 2ГИС (API), FlightAware AeroAPI, табло Шереметьева и Пулкова.

local AGENT = { ['User-Agent'] = 'YaJarvis-plugin-timetable/1.0' }
local TUTU = 'https://www.tutu.ru'
local YANDEX = 'https://api.rasp.yandex-net.ru/v3.0/'
local AERO = 'https://aeroapi.flightaware.com/aeroapi'
local BUS = 'https://bus.tutu.ru/'

---------------------------------------------------------------- мелочи

-- null из JSON приходит не как nil, поэтому типы проверяем явно.
local function str(v) if type(v) == 'string' and v ~= '' then return v end end
local function tab(v) return type(v) == 'table' and v or {} end
-- Класс %s здесь нельзя: байт 0xA0 внутри буквы «Р» местами считается пробелом.
local function trim(s) return (tostring(s or ''):match('^[ \t\r\n]*(.-)[ \t\r\n]*$')) end
local function setting(key) return trim(str(jarvis.settings[key])) end
-- При копировании к ключу цепляются кавычки, пробелы и невидимые знаки, а из них ключ не состоит.
local function secret(key) return (setting(key):gsub('[^A-Za-z0-9%-_.]', '')) end
local function now() return jarvis.now() // 1000 end

local function plural(n, one, few, many)
  local a, b = n % 100, n % 10
  if a > 10 and a < 20 then return n .. ' ' .. many end
  return n .. ' ' .. (b == 1 and one or b >= 2 and b <= 4 and few or many)
end

local function span(sec)
  local m = (sec + 30) // 60
  local d, h = m // 1440, m % 1440 // 60
  m = m % 60
  local out = {}
  if d > 0 then out[#out + 1] = plural(d, 'день', 'дня', 'дней') end
  if h > 0 then out[#out + 1] = plural(h, 'час', 'часа', 'часов') end
  if m > 0 or #out == 0 then out[#out + 1] = plural(m, 'минуту', 'минуты', 'минут') end
  return table.concat(out, ' ')
end

local function cut(s, chars) -- первые chars букв
  local p = utf8.offset(s, chars + 1)
  return p and s:sub(1, p - 1) or s
end

local function lower_first(s) -- string.lower кириллицу не понимает
  local a, b = s:byte(1, 2)
  if a == 0xD0 and b and b >= 0x90 and b <= 0x9F then return string.char(0xD0, b + 0x20) .. s:sub(3) end
  if a == 0xD0 and b and b >= 0xA0 and b <= 0xAF then return string.char(0xD1, b - 0x20) .. s:sub(3) end
  return s
end

---------------------------------------------------------------- время

local function days(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = y // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  return era * 146097 + yoe * 365 + yoe // 4 - yoe // 100 + doy - 719468
end

local function civil(z)
  z = z + 719468
  local era = z // 146097
  local doe = z - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mp = (5 * doy + 2) // 153
  local m = mp + (mp < 10 and 3 or -9)
  return yoe + era * 400 + (m <= 2 and 1 or 0), m, doy - (153 * mp + 2) // 5 + 1
end

local function weekday(day) return (day + 4) % 7 end -- 0 — воскресенье
local function nth(y, m, wd, n) -- n-й день недели месяца
  local first = days(y, m, 1)
  return first + (wd - weekday(first)) % 7 + 7 * (n - 1)
end
local function last(y, m, wd)
  local e = (m == 12 and days(y + 1, 1, 1) or days(y, m + 1, 1)) - 1
  return e - (weekday(e) - wd) % 7
end

-- Правила перевода часов: true, если в момент t (UTC) действует летнее время.
local RULES = {
  eu = function(t, y) return t >= last(y, 3, 0) * 86400 + 3600 and t < last(y, 10, 0) * 86400 + 3600 end,
  us = function(t, y, off)
    return t >= nth(y, 3, 0, 2) * 86400 + 7200 - off and t < nth(y, 11, 0, 1) * 86400 + 3600 - off
  end,
  au = function(t, y, off)
    return t < nth(y, 4, 0, 1) * 86400 + 7200 - off or t >= nth(y, 10, 0, 1) * 86400 + 7200 - off
  end,
  nz = function(t, y, off)
    return t < nth(y, 4, 0, 1) * 86400 + 7200 - off or t >= last(y, 9, 0) * 86400 + 7200 - off
  end,
  eg = function(t, y, off) return t >= last(y, 4, 5) * 86400 - off and t < last(y, 10, 4) * 86400 + 82800 - off end,
  il = function(t, y, off)
    return t >= (last(y, 3, 0) - 2) * 86400 + 7200 - off and t < last(y, 10, 0) * 86400 + 3600 - off
  end,
}

local ZONES = {}
for _, row in ipairs({
  { 0, nil, 'UTC Etc/UTC GMT Atlantic/Reykjavik Africa/Abidjan Africa/Accra Africa/Dakar' },
  { -1, 'eu', 'Atlantic/Azores' },
  { 0, 'eu', 'Europe/London Europe/Dublin Europe/Lisbon Atlantic/Madeira Atlantic/Canary' },
  { 1, 'eu', 'Europe/Berlin Europe/Paris Europe/Rome Europe/Madrid Europe/Amsterdam Europe/Brussels Europe/Vienna '
    .. 'Europe/Zurich Europe/Prague Europe/Budapest Europe/Warsaw Europe/Stockholm Europe/Oslo Europe/Copenhagen '
    .. 'Europe/Belgrade Europe/Podgorica Europe/Zagreb Europe/Ljubljana Europe/Bratislava Europe/Sarajevo '
    .. 'Europe/Skopje Europe/Tirane Europe/Luxembourg Europe/Monaco Europe/Malta Europe/Andorra' },
  { 2, 'eu', 'Europe/Helsinki Europe/Athens Europe/Riga Europe/Vilnius Europe/Tallinn Europe/Bucharest Europe/Sofia '
    .. 'Europe/Kyiv Europe/Kiev Europe/Chisinau Asia/Nicosia Asia/Famagusta' },
  { 1, nil, 'Africa/Tunis Africa/Algiers Africa/Lagos' },
  { 2, nil, 'Europe/Kaliningrad Africa/Johannesburg Africa/Tripoli Africa/Harare Africa/Lusaka' },
  { 2, 'eg', 'Africa/Cairo' }, { 2, 'il', 'Asia/Jerusalem Asia/Tel_Aviv' },
  { 3, nil, 'Europe/Moscow Europe/Simferopol Europe/Kirov Europe/Volgograd Europe/Minsk Europe/Istanbul Asia/Istanbul '
    .. 'Asia/Riyadh Asia/Qatar Asia/Kuwait Asia/Bahrain Asia/Baghdad Asia/Amman Asia/Damascus Africa/Nairobi '
    .. 'Africa/Addis_Ababa Africa/Dar_es_Salaam' },
  { 3.5, nil, 'Asia/Tehran' },
  { 4, nil, 'Europe/Samara Europe/Saratov Europe/Ulyanovsk Europe/Astrakhan Asia/Dubai Asia/Muscat Asia/Baku '
    .. 'Asia/Tbilisi Asia/Yerevan Indian/Mauritius Indian/Mahe' },
  { 4.5, nil, 'Asia/Kabul' },
  { 5, nil, 'Asia/Yekaterinburg Asia/Almaty Asia/Qyzylorda Asia/Aqtobe Asia/Aqtau Asia/Atyrau Asia/Oral Asia/Qostanay '
    .. 'Asia/Tashkent Asia/Samarkand Asia/Dushanbe Asia/Ashgabat Asia/Karachi Indian/Maldives' },
  { 5.5, nil, 'Asia/Kolkata Asia/Calcutta Asia/Colombo' }, { 5.75, nil, 'Asia/Kathmandu' },
  { 6, nil, 'Asia/Omsk Asia/Bishkek Asia/Dhaka' }, { 6.5, nil, 'Asia/Yangon' },
  { 7, nil, 'Asia/Novosibirsk Asia/Krasnoyarsk Asia/Barnaul Asia/Tomsk Asia/Novokuznetsk Asia/Bangkok '
    .. 'Asia/Ho_Chi_Minh Asia/Saigon Asia/Jakarta Asia/Phnom_Penh Asia/Vientiane' },
  { 8, nil, 'Asia/Irkutsk Asia/Shanghai Asia/Hong_Kong Asia/Macau Asia/Taipei Asia/Singapore Asia/Kuala_Lumpur '
    .. 'Asia/Manila Asia/Makassar Asia/Ulaanbaatar Australia/Perth' },
  { 9, nil, 'Asia/Yakutsk Asia/Chita Asia/Khandyga Asia/Tokyo Asia/Seoul' },
  { 10, nil, 'Asia/Vladivostok Asia/Ust-Nera Australia/Brisbane' },
  { 10, 'au', 'Australia/Sydney Australia/Melbourne Australia/Hobart Australia/Canberra' },
  { 11, nil, 'Asia/Magadan Asia/Sakhalin Asia/Srednekolymsk' }, { 12, nil, 'Asia/Kamchatka Asia/Anadyr' },
  { 12, 'nz', 'Pacific/Auckland' },
  { -3, nil, 'America/Sao_Paulo America/Argentina/Buenos_Aires America/Buenos_Aires America/Bahia America/Montevideo' },
  { -4, nil, 'America/Santo_Domingo America/Puerto_Rico America/Caracas America/Barbados America/La_Paz' },
  { -4, 'us', 'America/Halifax' },
  { -5, nil, 'America/Bogota America/Lima America/Panama America/Cancun America/Jamaica America/Guayaquil' },
  { -5, 'us', 'America/New_York America/Toronto America/Detroit America/Montreal America/Nassau '
    .. 'America/Indiana/Indianapolis America/Kentucky/Louisville' },
  { -6, nil, 'America/Mexico_City America/Costa_Rica America/Guatemala America/El_Salvador' },
  { -6, 'us', 'America/Chicago America/Winnipeg America/Menominee' },
  { -7, nil, 'America/Phoenix' }, { -7, 'us', 'America/Denver America/Edmonton America/Boise' },
  { -8, 'us', 'America/Los_Angeles America/Tijuana' }, { -9, 'us', 'America/Anchorage' },
  { -10, nil, 'Pacific/Honolulu' },
}) do
  for name in row[3]:gmatch('%S+') do ZONES[name] = { math.tointeger(row[1] * 3600), row[2] } end
end

local function zone(name, t) -- сдвиг от UTC в секундах; nil — пояс незнаком
  local z = ZONES[name or '']
  if not z then return nil end
  if z[2] and RULES[z[2]](t, (civil(t // 86400)), z[1]) then return z[1] + 3600 end
  return z[1]
end

local function home(t) return zone(str(tab(jarvis.info).timezone), t or now()) or 10800 end

-- «2026-12-26T21:45:00+03:00» → время Unix и сдвиг пояса. Без пояса в строке берём default.
local function parse(s, default)
  s = str(s)
  if not s then return nil end
  local y, m, d, h, mi, rest = s:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d)(.*)$')
  if not y then return nil end
  local sec, off = rest:match('^:(%d%d)'), default or 0
  local sign, oh, om = rest:match('([+-])(%d%d):?(%d%d)$')
  if sign then off = (oh * 3600 + om * 60) * (sign == '-' and -1 or 1) elseif rest:find('Z$') then off = 0 end
  local t = days(tonumber(y), tonumber(m), tonumber(d)) * 86400 + h * 3600 + mi * 60 + (tonumber(sec) or 0) - off
  return math.tointeger(t), math.tointeger(off)
end

local function hm(t, off)
  local s = (t + off) % 86400
  return ('%02d:%02d'):format(s // 3600, s % 3600 // 60)
end
local function day_of(t, off) return (t + off) // 86400 end
local function iso(day) return ('%04d-%02d-%02d'):format(civil(day)) end

local MONTHS = { 'января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября',
  'ноября', 'декабря' }
local WEEK = { ['воскресенье'] = 0, ['понедельник'] = 1, ['вторник'] = 2, ['среда'] = 3, ['среду'] = 3,
  ['четверг'] = 4, ['пятница'] = 5, ['пятницу'] = 5, ['суббота'] = 6, ['субботу'] = 6 }
local WORDS = { ['сегодня'] = 0, ['завтра'] = 1, ['послезавтра'] = 2, today = 0, tomorrow = 1 }

local function day_name(day, today)
  local n = day - today
  if n == 0 then return 'сегодня' elseif n == 1 then return 'завтра' elseif n == 2 then return 'послезавтра' end
  local _, m, d = civil(day)
  return d .. ' ' .. MONTHS[m]
end

local function parse_day(s, today)
  s = trim(s)
  if s == '' then return today end
  local y, m, d = s:match('^(%d%d%d%d)%-(%d%d?)%-(%d%d?)')
  if y then
    m, d = tonumber(m), tonumber(d)
    if m >= 1 and m <= 12 and d >= 1 and d <= 31 then return days(tonumber(y), m, d) end
    return nil
  end
  s = jarvis.norm(s):gsub('^во? ', '')
  if WORDS[s] then return today + WORDS[s] end
  if WEEK[s] then return today + (WEEK[s] - weekday(today)) % 7 end
end

local function parse_clock(s)
  local h, m = trim(s):match('^(%d%d?):?(%d?%d?)$')
  h, m = tonumber(h), tonumber(m) or 0
  if h and h < 24 and m < 60 then return h * 3600 + m * 60 end
end

---------------------------------------------------------------- сеть

local function fetch(url, opts)
  opts = opts or {}
  opts.headers = opts.headers or AGENT
  opts.timeout_ms = opts.timeout_ms or 9000
  local ok, res = pcall(jarvis.fetch, url, opts)
  if not ok then
    jarvis.log('сеть: ' .. tostring(res):gsub('key=[^& ]+', 'key=***'):sub(1, 200)) -- ключу в журнале не место
    return nil, 'нет связи'
  end
  return res
end

local function decode(text)
  local ok, data = pcall(jarvis.json.decode, text)
  if ok and type(data) == 'table' then return data end
end

local function get_json(url, opts)
  local res, err = fetch(url, opts)
  if not res then return nil, err end
  if res.status == 204 then return {} end
  local data = decode(res.body)
  if not res.ok then return nil, 'ответ ' .. res.status, data, res.status end
  if not data then return nil, 'непонятный ответ' end
  return data
end

-- Небольшой кеш в памяти: повторный вопрос не должен снова качать страницу.
local cache, order = {}, {}
local function memo(key, ttl, build)
  local hit = cache[key]
  if hit and now() - hit.t < ttl then return hit.v end
  local v, err = build()
  if v == nil then return nil, err end
  if not hit then order[#order + 1] = key end
  cache[key] = { t = now(), v = v }
  if #order > 16 then cache[table.remove(order, 1)] = nil end
  return v
end

-- Справочник городов и станций меняется редко: храним на колонке, но не бесконечно.
local function remember(key, build)
  key = cut(key, 60)
  local book = tab(jarvis.store.get('places'))
  if book[key] ~= nil then return book[key] end
  local v, err = build()
  if v == nil then return nil, err end
  local n = 0
  for _ in pairs(book) do n = n + 1 end
  if n >= 300 then book = {} end
  book[key] = v
  pcall(jarvis.store.set, 'places', book)
  return v
end

---------------------------------------------------------------- большие страницы Туту

-- Страница Туту бывает больше мегабайта, а обычный ответ ядро ограничивает одним. Берём её в base64
-- (там предел 4 МБ) и раскодируем только нужные куски: памяти у плагина всего 12 МБ.
local ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local CODE = {}
for i = 1, 64 do CODE[ALPHABET:byte(i)] = i - 1 end
CODE[61] = 0 -- «=» в конце

local function b64encode(s)
  return (s:gsub('...', function(g)
    local a, b, c = g:byte(1, 3)
    local n = a << 16 | b << 8 | c
    local function ch(shift) local i = (n >> shift & 63) + 1; return ALPHABET:sub(i, i) end
    return ch(18) .. ch(12) .. ch(6) .. ch(0)
  end))
end

-- from и to — номера байтов исходного текста с нуля, to не включая. Развёрнуто по 16 знаков ради скорости.
local function b64decode(s, from, to)
  local out, n, byte, char, C = {}, 0, string.byte, string.char, CODE
  local i, stop = from // 3 * 4 + 1, math.min((to + 2) // 3 * 4, #s)
  while i + 15 <= stop do
    local a, b, c, d, e, f, g, h, j, k, l, m, o, p, q, r = byte(s, i, i + 15)
    local w = C[a] << 18 | C[b] << 12 | C[c] << 6 | C[d]
    local x = C[e] << 18 | C[f] << 12 | C[g] << 6 | C[h]
    local y = C[j] << 18 | C[k] << 12 | C[l] << 6 | C[m]
    local z = C[o] << 18 | C[p] << 12 | C[q] << 6 | C[r]
    n = n + 1
    out[n] = char(w >> 16, w >> 8 & 255, w & 255, x >> 16, x >> 8 & 255, x & 255,
      y >> 16, y >> 8 & 255, y & 255, z >> 16, z >> 8 & 255, z & 255)
    i = i + 16
  end
  while i + 3 <= stop do
    local a, b, c, d = byte(s, i, i + 3)
    local w = C[a] << 18 | C[b] << 12 | C[c] << 6 | C[d]
    n = n + 1
    out[n] = char(w >> 16, w >> 8 & 255, w & 255)
    i = i + 4
  end
  return table.concat(out):sub(from % 3 + 1)
end

-- Номер байта сразу после marker. Текст в base64 может начаться с любого из трёх сдвигов, ищем все три.
-- Идём окнами: так поиск останавливается вскоре после находки, а не читает страницу до конца трижды.
local function b64find(s, marker, init)
  local parts = {}
  for skip = 0, 2 do
    local part = marker:sub(skip + 1)
    parts[skip] = b64encode(part:sub(1, #part - #part % 3))
  end
  local start = init // 3 * 4 + 1
  while start <= #s do
    local window, best = s:sub(start, start + 65535 + #parts[0] + 4), nil
    for skip = 0, 2 do
      local p = window:find(parts[skip], 1, true)
      while p do
        if (p - 1) % 4 == 0 then
          local at = (start + p - 2) // 4 * 3 - skip
          if at >= init and (not best or at < best) and b64decode(s, at, at + #marker):sub(1, #marker) == marker then
            best = at
            break
          end
        end
        p = window:find(parts[skip], p + 1, true)
      end
    end
    if best then return best + #marker end
    start = start + 65536
  end
end

-- Значение JSON после ключа: объект или список целиком, до парной скобки.
local function b64value(s, key, init, raw)
  local at = b64find(s, key, init)
  if not at then return nil end
  local text, to, total, step = '', at, #s // 4 * 3, 24576
  while to < total do
    text = text .. b64decode(s, to, to + step)
    if not text:find('^[%[{]') then return nil end -- там null
    to = (to + step + 2) // 3 * 3 -- раскодированы целые тройки байтов, продолжаем со следующей
    local body = text:match(text:sub(1, 1) == '[' and '^%b[]' or '^%b{}')
    if body then return raw and body or decode(body) end
    step = step * 2
  end
end

local function tutu_page(url)
  local began = jarvis.now()
  local res, err = fetch(url, { response_encoding = 'base64', timeout_ms = 7500 })
  -- Связь с Туту иногда рвётся на полпути, второй попытки обычно хватает. Если сайт молчит, не ждём его дважды:
  -- на весь ответ у плагина 20 секунд.
  if not res and jarvis.now() - began < 5000 then
    res, err = fetch(url, { response_encoding = 'base64', timeout_ms = 7500 })
  end
  if not res then return nil, 'Туту: ' .. err end
  if res.status == 404 then return nil, 'Туту: такого маршрута нет', true end
  if not res.ok then return nil, 'Туту: ответ ' .. res.status end
  return res.body_base64
end

---------------------------------------------------------------- Яндекс Расписания

local function yandex(method, query)
  local key = secret('yandex_key')
  local data, err, body, status = get_json(YANDEX .. method .. '/?format=json&lang=ru_RU&' .. query,
    { headers = { ['User-Agent'] = AGENT['User-Agent'], Authorization = key } })
  if data then return data end
  if status == 404 then return { segments = {}, schedule = {} } end -- «ничего не найдено»
  if status == 400 or status == 401 or status == 403 then
    local text = str(tab(tab(body).error).text)
    if text and jarvis.norm(text):find('ключ', 1, true) or status ~= 400 then
      return nil, 'Яндекс Расписания не приняли ключ, проверьте его в настройках плагина'
    end
    return nil, 'Яндекс Расписания: ' .. (text or err)
  end
  return nil, 'Яндекс Расписания: ' .. err
end

-- Код станции или города. suburban ищет среди станций электричек, all_suggests — везде.
local function yandex_point(name, suburban)
  return remember('ya' .. (suburban and 's:' or 'a:') .. jarvis.norm(name), function()
    local url = 'https://suggests.rasp.yandex.net/'
      .. (suburban and 'suburban?query=' or 'all_suggests?part=') .. jarvis.urlencode(name)
      .. '&format=old&lang=ru&national_version=ru'
    local data, err = get_json(url)
    if not data then return nil, 'Яндекс Расписания: ' .. err end
    local first = tab(tab(data[2])[1])
    if not str(first[1]) then return nil, 'Яндекс Расписания не нашли «' .. name .. '», нужен город или станция' end
    return { code = first[1], name = str(first[2]) or name }
  end)
end

local function yandex_search(kind, from, to, day)
  return memo(table.concat({ 'ya', kind, from.code, to.code, day }, '|'), 900, function()
    local list, offset = {}, 0
    for _ = 1, 3 do
      local data, err = yandex('search', 'transport_types=' .. kind .. '&limit=100&offset=' .. offset
        .. '&from=' .. from.code .. '&to=' .. to.code .. '&date=' .. iso(day))
      if not data then return nil, err end
      for _, s in ipairs(tab(data.segments)) do
        local dep, off = parse(s.departure)
        local arr, off2 = parse(s.arrival)
        local th = tab(s.thread)
        if dep then
          list[#list + 1] = {
            dep = dep, off = off, arr = arr, off2 = off2, num = str(th.number),
            from = str(tab(s.from).title), to = str(tab(s.to).title),
            title = str(th.title), carrier = str(tab(th.carrier).title),
            kind = str(tab(th.transport_subtype).title), platform = str(s.departure_platform),
            terminal = str(s.departure_terminal),
          }
        end
      end
      offset = offset + 100
      if offset >= (tonumber(tab(data.pagination).total) or 0) then break end
    end
    table.sort(list, function(a, b) return a.dep < b.dep end)
    return list
  end)
end

---------------------------------------------------------------- электрички

-- «Мытищи (Яросл. напр.)» → «мытищи»
local function base(label) return jarvis.norm((label:gsub(' *%(.*$', ''))) end

-- Название могли сказать в падеже: «из Мытищ», «до Москвы». Укорачиваем слово, пока Туту не узнает станцию.
local function pick(list, name, label)
  local want, best, score = jarvis.norm(name), nil, nil
  for i, item in ipairs(list) do
    local b = base(label(item))
    local s = b == want and 0 or 10 + math.abs((utf8.len(b) or 99) - (utf8.len(want) or 0))
    if s + i / 100 < (score or 1e9) then best, score = item, s + i / 100 end
  end
  return best, score
end

local function tries(name)
  local n = utf8.len(name) or 0
  local out = { name }
  for drop = 1, 3 do if n - drop >= 3 then out[#out + 1] = cut(name, n - drop) end end
  return out
end

local function tutu_station(name)
  return remember('ts:' .. jarvis.norm(name), function()
    for _, q in ipairs(tries(trim(name))) do
      local list, err = get_json(TUTU .. '/station/suggest.php?name=' .. jarvis.urlencode(q))
      if not list then return nil, 'Туту: ' .. err end
      local best, score = pick(list, name, function(x) return str(x.label) or '' end)
      -- Слово сильно длиннее сказанного — это уже другая станция.
      if best and str(best.value) and (q == name or score < 14) then
        return { code = best.value, name = (str(best.label):gsub(' *%(.*$', '')) }
      end
    end
    return nil, 'Не нашёл станцию «' .. name .. '»'
  end)
end

local function tutu_url(from, to)
  local a, ra = from:match('^([^|]+)%-(%a+)')
  local b, rb = to:match('^([^|]+)%-(%a+)')
  if ra == 'spb' and rb == 'spb' then
    return '/spb/rasp.php?st1=' .. a .. '-spb&st2=' .. b .. '-spb'
  end
  return '/rasp.php?st1=' .. (a or from) .. '&st2=' .. (b or to)
end

local function case(point, form)
  local names = tab(tab(point).name)
  return str(names[form or 'nominative']) or str(names.nominative)
end

local function tutu_suburban(from, to)
  return memo('tutu|' .. from.code .. '|' .. to.code, 600, function()
    local page, err = tutu_page(TUTU .. tutu_url(from.code, to.code))
    if not page then return nil, err end
    local at = b64find(page, '"serverSearchData":{', 0)
    local segments = at and b64value(page, '"segments":', at)
    if not segments then return nil, 'Туту изменил страницу, расписание не читается' end
    -- Такие же ключи есть у самолётов и автобусов, нужен раздел электричек.
    at = b64find(page, '"etrain":{', at) or at
    local voyages = tab(b64value(page, '"voyages":', at))
    local points = tab(b64value(page, '"points":', at))
    local vehicles = tab(b64value(page, '"vehicles":', at))
    local names = {}
    for _, p in pairs(points) do names[tostring(tab(p).id)] = p end
    local list = {}
    for _, s in pairs(segments) do
      local dep, off = parse(s.departureDateTime)
      local arr, off2 = parse(s.arrivalDateTime)
      if dep then
        local v = tab(voyages[s.voyageNumber])
        local train = tab(vehicles[s.vehicleId])
        local final = tostring(v.finalArrivalId)
        local platform = str(tab(v.platformDeparture).platformNumber)
        list[#list + 1] = {
          dep = dep, off = off, arr = arr, off2 = off2, num = str(v.number),
          from = case(names[tostring(s.departureGeoPointId)]), to = case(names[tostring(s.arrivalGeoPointId)]),
          final = final ~= tostring(s.arrivalGeoPointId) and case(names[final], 'genitive') or nil,
          kind = train.code ~= 'simple' and str(train.name) or nil,
          platform = platform or str(tab(v.platformDeparture).comment),
        }
      end
    end
    table.sort(list, function(a, b) return a.dep < b.dep end)
    return list
  end)
end

-- Туту без ключа отдаёт только сегодняшний день, остальные даты — через Яндекс.
local function suburban(from, to, day, today)
  local key = secret('yandex_key') ~= ''
  local err
  if day == today then
    local a, e1 = tutu_station(from)
    local b, e2 = tutu_station(to)
    if a and b then
      local list, e = tutu_suburban(a, b)
      if list and (#list > 0 or not key) then return list, 'Туту', a.name, b.name end
      err = e
    else
      err = e1 or e2
    end
    if not key then return nil, err end
  elseif not key then
    return nil, 'Без ключа Яндекс Расписаний вижу электрички только на сегодня. Бесплатный ключ впишите в настройках плагина'
  end
  local a, e1 = yandex_point(from, true)
  local b, e2 = yandex_point(to, true)
  if not (a and b) then return nil, e1 or e2 end
  local list, e = yandex_search('suburban', a, b, day)
  if not list then return nil, e end
  return list, 'Яндекс Расписания', a.name, b.name
end

local function routes(key)
  local out = {}
  for _, r in ipairs(tab(jarvis.settings[key or 'routes'])) do
    local from, to = trim(str(r.from)), trim(str(r.to))
    if from ~= '' and to ~= '' then out[#out + 1] = { name = jarvis.norm(trim(str(r.name))), from = from, to = to } end
  end
  return out
end

-- Чего не назвали, берём из избранного маршрута.
local function fill(from, to, key)
  from, to = trim(from), trim(to)
  local first = routes(key)[1]
  if from == '' and to == '' then
    if first then return first.from, first.to end
  elseif from == '' and first then
    if jarvis.norm(first.from) ~= jarvis.norm(to) then return first.from, to end
    return first.to, to
  elseif to == '' and first then
    if jarvis.norm(first.to) ~= jarvis.norm(from) then return from, first.to end
    return from, first.from
  end
  if from == '' or to == '' then return nil end
  return from, to
end

local function limit() return math.max(1, math.min(5, math.tointeger(tonumber(jarvis.settings.count)) or 3)) end

local function platform_text(s)
  if not s then return nil end
  s = s:gsub('пл%. ', 'платформа '):gsub('^(%d+)$', 'платформа %1')
  return s
end

local function later(times)
  if #times == 0 then return '' end
  local tail = table.remove(times)
  return ' Потом в ' .. (#times > 0 and table.concat(times, ', ') .. ' и ' or '') .. tail .. '.'
end

-- which: 'first' | 'last' | nil; brief — короткий ответ для голоса, иначе список для модели.
local function suburban_answer(a, brief)
  local from, to = fill(a.from, a.to)
  if not from then return nil, 'Скажите, от какой станции и до какой, или добавьте маршрут в настройках плагина.' end
  local t = now()
  local off = home(t)
  local today = day_of(t, off)
  local day = parse_day(a.date, today)
  if not day then return nil, 'Не понял дату.' end
  if day < today then return nil, 'Этот день уже прошёл.' end
  local list, source, from_name, to_name = suburban(from, to, day, today)
  if not list then return nil, source .. '.' end
  local after = parse_clock(a.time_after)
  local since = day * 86400 - off
  if after then since = since + after
  elseif day == today and a.which ~= 'first' then since = t + 60 * (tonumber(jarvis.settings.walk) or 0) end
  local rows = {}
  for _, s in ipairs(list) do if s.dep >= since then rows[#rows + 1] = s end end
  local title = from_name .. ' — ' .. to_name
  local when = day_name(day, today)
  if #list == 0 then return title .. ': прямых электричек ' .. when .. ' нет.' end
  if #rows == 0 then return title .. ': ' .. when .. (after and ' после этого времени' or '') .. ' электричек больше нет.' end
  local function extra(s)
    local out = ''
    if s.kind then out = out .. ', ' .. s.kind end
    if s.platform then out = out .. ', ' .. platform_text(s.platform) end
    return out
  end
  if a.which == 'last' then rows = { rows[#rows] } elseif a.which == 'first' then rows = { rows[1] } end
  if brief then
    local s = rows[1]
    local wait = s.dep - t
    local head = a.which == 'last' and 'Последняя электричка ' or a.which == 'first' and 'Первая электричка '
      or 'Ближайшая электричка '
    local text = head .. title .. ' ' .. (day ~= today and when .. ' ' or '') .. 'в ' .. hm(s.dep, s.off)
    if day == today and wait >= 0 and wait < 3 * 3600 then
      text = text .. ', ' .. (wait < 60 and 'прямо сейчас' or 'через ' .. span(wait))
    end
    if s.arr then text = text .. ', прибывает в ' .. hm(s.arr, s.off2) end
    text = text .. extra(s) .. '.'
    local more = {}
    for i = 2, math.min(#rows, limit()) do more[#more + 1] = hm(rows[i].dep, rows[i].off) end
    return text .. later(more)
  end
  local out = { ('Электрички %s, %s. Сейчас %s.'):format(title, when, hm(t, off)) }
  for i = 1, math.min(#rows, 12) do
    local s = rows[i]
    local line = hm(s.dep, s.off)
    if s.arr then line = line .. '–' .. hm(s.arr, s.off2) .. ', в пути ' .. span(s.arr - s.dep) end
    if s.from and s.from ~= from_name then line = line .. ', от станции ' .. s.from end
    if s.to and s.to ~= to_name then line = line .. ', до станции ' .. s.to end
    if s.final then line = line .. ', идёт до ' .. s.final end
    out[#out + 1] = line .. extra(s)
  end
  if #rows > 12 then
    out[#out + 1] = ('Ещё %d, последняя в %s.'):format(#rows - 12, hm(rows[#rows].dep, rows[#rows].off))
  end
  out[#out + 1] = 'Источник: ' .. source .. '.'
  return table.concat(out, '\n')
end

---------------------------------------------------------------- поезда дальнего следования

local function rail_city(name)
  return remember('rc:' .. jarvis.norm(name), function()
    for _, q in ipairs(tries(trim(name))) do
      local list, err = get_json(TUTU .. '/suggest/railway_simple/?name=' .. jarvis.urlencode(q))
      if not list then return nil, 'Туту: ' .. err end
      local best, score = pick(list, name, function(x) return str(x.value) or '' end)
      if best and best.id and (q == name or score < 14) then return { code = tostring(best.id), name = best.value } end
    end
    return nil, 'Не нашёл на железной дороге «' .. name .. '»'
  end)
end

local function tutu_trains(from, to)
  return memo('rail|' .. from.code .. '|' .. to.code, 1800, function()
    local page, err, missing = tutu_page(TUTU .. '/poezda/rasp_d.php?nnst1=' .. from.code .. '&nnst2=' .. to.code)
    if missing then return {} end
    if not page then return nil, err end
    local at = b64find(page, '"pageData":{', 0)
    local all = at and b64value(page, '"routes":', at)
    if not all then return nil, 'Туту изменил страницу, расписание не читается' end
    local dict = b64find(page, '"dictionary":{', at) or at
    local stations = tab(b64value(page, '"stations":', dict))
    local trains = tab(b64value(page, '"trains":', dict))
    local list = {}
    for _, r in ipairs(all) do
      local seg = tab(r.segments)
      local s = tab(seg[1])
      local dep = parse(tab(s.departure).departureDateTime)
      local arr = parse(tab(s.arrival).arrivalDateTime)
      if #seg == 1 and dep and arr then
        local a = tab(stations[tostring(math.tointeger(s.departure.departureGeoId))])
        local b = tab(stations[tostring(math.tointeger(s.arrival.arrivalGeoId))])
        local tr = tab(trains[s.trainHash])
        local dates = {}
        for _, d in ipairs(tab(r.calendar)) do dates[d] = true end
        local price = tonumber(tab(s.minPrice).amount)
        list[#list + 1] = {
          dep = dep, off = zone(str(a.tzName), dep) or 10800, arr = arr, off2 = zone(str(b.tzName), arr) or 10800,
          from = case(a), to = case(b), num = str(tr.humanNumber) or str(tr.number), name = str(tr.name),
          price = price and price > 0 and math.tointeger(price // 100) or nil, dates = dates,
        }
      end
    end
    return list
  end)
end

local function train_answer(a)
  local from, to = trim(a.from), trim(a.to)
  if from == '' or to == '' then return nil, 'Нужны город отправления и город прибытия.' end
  local t = now()
  local off = home(t)
  local today = day_of(t, off)
  local day = parse_day(a.date, today)
  if not day then return nil, 'Не понял дату.' end
  if day < today then return nil, 'Этот день уже прошёл.' end
  local p, e1 = rail_city(from)
  local q, e2 = rail_city(to)
  local list, err, source
  if p and q then list, err = tutu_trains(p, q) else err = e1 or e2 end
  source = 'Туту'
  local rows, nearest = {}, nil
  local after = parse_clock(a.time_after) or 0
  for _, s in ipairs(list or {}) do
    -- Страница даёт ближайший рейс и календарь; переносим время на нужный день.
    local shift = day - day_of(s.dep, s.off)
    local dep = s.dep + shift * 86400
    if s.dates[iso(day)] then
      if dep >= t and (dep + s.off) % 86400 >= after then
        rows[#rows + 1] = { s = s, dep = dep, arr = s.arr + shift * 86400, price = shift == 0 and s.price or nil }
      end
    else
      for d in pairs(s.dates) do if d > iso(day) and (not nearest or d < nearest) then nearest = d end end
    end
  end
  if not list or #list == 0 then
    if secret('yandex_key') == '' then
      if not list then return nil, err .. '.' end
      return ('Прямых поездов %s — %s Туту не показывает.'):format(p.name, q.name)
    end
    local x, e3 = yandex_point(from)
    local y, e4 = yandex_point(to)
    if not (x and y) then return nil, (e3 or e4) .. '.' end
    local found, e = yandex_search('train', x, y, day)
    if not found then return nil, e .. '.' end
    source, p, q = 'Яндекс Расписания', x, y
    for _, s in ipairs(found) do
      if s.dep >= t and (s.dep + s.off) % 86400 >= after then rows[#rows + 1] = { s = s, dep = s.dep, arr = s.arr } end
    end
  end
  -- Один поезд бывает на странице несколько раз, с разными календарями.
  local seen, unique = {}, {}
  for _, x in ipairs(rows) do
    local id = (x.s.num or '') .. x.dep
    if not seen[id] then
      seen[id] = x
      unique[#unique + 1] = x
    elseif not seen[id].price then
      seen[id].price = x.price
    end
  end
  rows = unique
  table.sort(rows, function(x, y) return x.dep < y.dep end)
  local when = day_name(day, today)
  if #rows == 0 then
    local text = ('%s — %s: прямых поездов %s%s нет.'):format(p.name, q.name, when, after > 0 and ' после этого времени' or '')
    if nearest then
      text = text .. ' Ближайший день, когда они идут: ' .. day_name(parse_day(nearest, today), today) .. '.'
    end
    return text
  end
  local out = { ('Поезда %s — %s, отправление %s. Всего %d. Время местное.'):format(p.name, q.name, when, #rows) }
  for i = 1, math.min(#rows, 15) do
    local r = rows[i]
    local s = r.s
    local line = hm(r.dep, s.off) .. ' поезд ' .. (s.num or 'без номера')
    if s.name then line = line .. ' «' .. s.name .. '»' end
    if s.from then line = line .. ', ' .. s.from .. ' — ' .. (s.to or q.name) end
    if r.arr then
      local d = day_of(r.arr, s.off2)
      line = line .. ', прибытие ' .. (d ~= day and day_name(d, today) .. ' ' or '') .. 'в ' .. hm(r.arr, s.off2)
        .. ', в пути ' .. span(r.arr - r.dep)
    end
    if r.price then line = line .. ', билеты от ' .. plural(r.price, 'рубля', 'рублей', 'рублей') end
    out[#out + 1] = line
  end
  if #rows > 15 then out[#out + 1] = ('И ещё %d позже.'):format(#rows - 15) end
  out[#out + 1] = 'Источник: ' .. source .. '.'
  return table.concat(out, '\n')
end

---------------------------------------------------------------- автобусы между городами

-- Справочник остановок бывает на сотни килобайт: достаём имена только нужных, за один проход.
local function stop_names(text, need)
  local names = {}
  for at, id in text:gmatch('(){"id":(%d+),') do
    if need[id] and not names[id] then
      local _, from = text:find('"langCode":"ru_RU","name":"', at, true)
      local stop = from
      while stop do
        stop = text:find('"', stop + 1, true)
        if not stop or text:sub(stop - 1, stop - 1) ~= '\\' then break end
      end
      if stop then names[id] = str(tab(decode('[' .. text:sub(from, stop) .. ']'))[1]) end
    end
  end
  return names
end

local function tutu_buses(from, to)
  return memo('bus|' .. jarvis.norm(from) .. '|' .. jarvis.norm(to), 3600, function()
    local function part(name) return jarvis.urlencode((trim(name):gsub(' +', '_'))) end
    local page, err, missing = tutu_page(BUS .. jarvis.urlencode('расписание_автобусов') .. '/' .. part(from) .. '/' .. part(to) .. '/')
    if missing then return {} end
    if not page then return nil, err end
    local offers = b64value(page, '"schedule/setScheduleOffers","payload":', 0)
    if not offers then return nil, 'Туту изменил страницу, расписание не читается' end
    local refs = b64find(page, '"root/addReferences","payload":{', 0)
    local stops = refs and b64value(page, '"busStops":', refs, true) or ''
    -- departurePoint и arrivalPoint — концы всего маршрута, а время дано для остановок пассажира: ищем их по времени.
    local function stop_at(o, at, id)
      local found
      local function same(x) -- дату не сверяем: у ночных рейсов Туту сбивается на сутки
        x = tonumber(tab(x).timestamp)
        return x and tonumber(at) and (x - at) % 86400 == 0
      end
      for _, s in ipairs(tab(o.stops)) do
        if same(s.departureTime) or same(s.arrivalTime) then
          if s.busStopId == id then return tostring(id) end
          found = found or tostring(s.busStopId)
        end
      end
      return found or not o.stops and tostring(id) or nil
    end
    local need = {}
    for _, o in ipairs(offers) do
      o.board = stop_at(o, tab(o.departureDateTime).timestamp, o.departurePoint)
      o.leave = stop_at(o, tab(o.arrivalDateTime).timestamp, o.arrivalPoint)
      for _, id in ipairs({ o.board or false, o.leave or false, tostring(o.arrivalPoint) }) do need[id] = true end
    end
    local names = stop_names(stops, need)
    local list = {}
    for _, o in ipairs(offers) do
      local function moment(p)
        p = tab(p)
        local sign, h, m = (str(p.timezoneOffset) or ''):match('([+-])(%d%d)(%d%d)')
        local off = sign and (h * 3600 + m * 60) * (sign == '-' and -1 or 1) or 10800
        return math.tointeger(tonumber(p.timestamp)), math.tointeger(off)
      end
      local dep, off = moment(o.departureDateTime)
      local arr, off2 = moment(o.arrivalDateTime)
      local mode = tab(o.activeDaysData).mode
      local ride = math.tointeger(tonumber(o.duration))
      ride = ride and ride > 0 and ride * 60 or arr and dep and arr - dep
      -- У рейсов после полуночи прибытие бывает записано на сутки позже, чем следует из времени в пути.
      if arr and dep then arr = arr - (arr - dep - ride + 43200) // 86400 * 86400 end
      local final = names[tostring(o.arrivalPoint)]
      if dep then
        list[#list + 1] = {
          dep = dep, off = off, arr = arr, off2 = off2, num = str(o.runNumber), carrier = str(o.carrierName),
          from = names[o.board or ''], to = names[o.leave or ''], ride = ride,
          final = o.leave ~= tostring(o.arrivalPoint) and final or nil,
          -- Биты дней недели, младший — понедельник. nil — ходит по особому графику.
          days = mode == 'daily' and 127 or mode == 'exactWeekdays' and math.tointeger(tonumber(o.activeDays)) or nil,
          -- Приблизительную цену Туту считает сам и промахивается в разы: 631 рубль за 17 минут или вовсе 0.
          price = o.approximatedPrice ~= true and math.tointeger(tonumber(tab(o.price).value)) or nil,
        }
      end
    end
    return list
  end)
end

-- Рейсы Туту на нужный день, начиная с момента t и не раньше after.
local function bus_rows(list, day, after, t)
  local rows = {}
  for _, s in ipairs(list or {}) do
    local shift = (day - day_of(s.dep, s.off)) * 86400
    local dep = s.dep + shift
    if (not s.days or s.days >> (weekday(day) + 6) % 7 & 1 == 1) and dep >= t and (dep + s.off) % 86400 >= after then
      rows[#rows + 1] = { s = s, dep = dep, arr = s.arr and s.arr + shift, note = not s.days }
    end
  end
  table.sort(rows, function(x, y) return x.dep < y.dep end)
  return rows
end

local function bus_list(rows, from, to, day, today, source)
  local out = { ('Автобусы %s — %s, %s. Всего %d. Время местное.'):format(from, to, day_name(day, today), #rows) }
  for i = 1, math.min(#rows, 15) do
    local r = rows[i]
    local s = r.s
    out[#out + 1] = hm(r.dep, s.off) .. (s.num and ' рейс ' .. s.num or '') .. (s.carrier and ', ' .. s.carrier or '')
      .. (s.from and ', от: ' .. s.from or '') .. (s.to and ', до: ' .. s.to or '')
      .. (r.arr and ', прибытие ' .. (day_of(r.arr, s.off2) ~= day and day_name(day_of(r.arr, s.off2), today) .. ' ' or '')
        .. 'в ' .. hm(r.arr, s.off2) .. ', в пути ' .. span(s.ride or r.arr - r.dep) or '')
      .. (s.final and ', конечная: ' .. s.final or '')
      .. (s.price and ', билет ' .. plural(s.price, 'рубль', 'рубля', 'рублей') or '')
      .. (r.note and ', ходит не каждый день, дату надо уточнить' or '')
  end
  if #rows > 15 then out[#out + 1] = ('И ещё %d.'):format(#rows - 15) end
  out[#out + 1] = 'Источник: ' .. source .. '.'
  return table.concat(out, '\n')
end

local function bus_answer(a)
  local from, to = trim(a.from), trim(a.to)
  if from == '' or to == '' then return nil, 'Нужны город отправления и город прибытия.' end
  local t = now()
  local off = home(t)
  local today = day_of(t, off)
  local day = parse_day(a.date, today)
  if not day then return nil, 'Не понял дату.' end
  if day < today then return nil, 'Этот день уже прошёл.' end
  local after = parse_clock(a.time_after) or 0
  local source = 'Туту'
  local list, err = tutu_buses(from, to)
  local rows = bus_rows(list, day, after, t)
  if #rows == 0 and secret('yandex_key') ~= '' then
    local x, e1 = yandex_point(from)
    local y, e2 = yandex_point(to)
    if not (x and y) then return nil, (e1 or e2) .. '.' end
    local found, e = yandex_search('bus', x, y, day)
    if not found then return nil, e .. '.' end
    source, err = 'Яндекс Расписания', nil
    for _, s in ipairs(found) do
      if s.dep >= t and (s.dep + s.off) % 86400 >= after then rows[#rows + 1] = { s = s, dep = s.dep, arr = s.arr } end
    end
  end
  if err then return nil, err .. '.' end
  if #rows == 0 then return ('%s — %s: прямых автобусов %s не вижу.'):format(from, to, day_name(day, today)) end
  return bus_list(rows, from, to, day, today, source)
end

local function words(list)
  local out = {}
  for w in list:gmatch('[^ ]+') do out[jarvis.norm(w)] = true end
  return out
end

-- «станция Уваровка, первый путь», «Уваровка · перрон 1» → «Уваровка». Номер выбрасываем только рядом с перроном,
-- платформой и подобным: «Ленина 5» — это адрес, а не посёлок.
-- Род посёлка снимаем только спереди: в «Красном Селе» это часть имени.
local HEAD = words('город г поселок пос деревня д село с')
local SPOT = words('станция ст платформа пл автостанция автовокзал вокзал остановка ост площадь путь перрон первый второй третий четвертый')
local function town(name)
  name = trim(name):gsub(',.*$', ''):gsub('%.', ' ')
  local all, out = {}, {}
  for w in name:gmatch('[^ ]+') do
    if jarvis.norm(w) ~= '' then all[#all + 1] = w end -- точки и тире между словами
  end
  local function spot(i) return all[i] and SPOT[jarvis.norm(all[i])] end
  for i, w in ipairs(all) do
    if w:find('[0-9]') then
      if not (spot(i - 1) or spot(i + 1)) then return nil end
    elseif not spot(i) and not (#out == 0 and HEAD[jarvis.norm(w)]) then
      out[#out + 1] = w
    end
  end
  return #out > 0 and table.concat(out, ' ') or nil
end

-- «площадь Бородина» бывает и площадью в Бородине: «Бородина» → «Бородино». Догадка, поэтому только в крайнем случае.
local function nominative(name)
  return name and (name:gsub('ина$', 'ино'):gsub('ова$', 'ово'):gsub('ева$', 'ево'))
end

-- Автобусы между посёлками ходят по расписанию Туту, а 2ГИС ищет дорогу внутри города.
local function town_buses(from, to, a, brief)
  if not (from and to) or jarvis.norm(from) == jarvis.norm(to) then return nil end
  local list, err = tutu_buses(from, to)
  if not list or #list == 0 then return nil, err end
  local t = now()
  local today = day_of(t, home(t))
  local after = parse_clock(a.time_after)
  local number = jarvis.norm(tostring(a.number or '')):gsub('^0+', '')
  local mine = {}
  for _, s in ipairs(list) do
    if number == '' or jarvis.norm(s.num or ''):gsub('^0+', '') == number then mine[#mine + 1] = s end
  end
  local day = today
  local rows = bus_rows(mine, day, after or 0, t)
  if #rows == 0 and not after then
    day = today + 1
    rows = bus_rows(mine, day, 0, t)
  end
  if #rows == 0 then return nil end
  if not brief then return bus_list(rows, from, to, day, today, 'Туту') end
  local r, more = rows[1], {}
  local s, wait = r.s, r.dep - t
  for i = 2, math.min(#rows, limit()) do more[#more + 1] = hm(rows[i].dep, rows[i].s.off) end
  return ('Ближайший автобус %s — %s%s в %s%s%s%s.%s'):format(from, to, day ~= today and ' завтра' or '', hm(r.dep, s.off),
    day == today and wait < 3 * 3600 and ', ' .. (wait < 60 and 'прямо сейчас' or 'через ' .. span(wait)) or '',
    s.num and ', рейс ' .. s.num or '', r.arr and ', прибывает в ' .. hm(r.arr, s.off2) or '', later(more))
end

---------------------------------------------------------------- городские автобусы

local function gis(url, opts)
  local data, err, _, status = get_json(url, opts)
  if data then return data end
  if status == 401 or status == 403 then return nil, '2ГИС не принял ключ: проверьте его и срок действия в настройках плагина' end
  if status == 429 then return nil, '2ГИС: закончился лимит запросов' end
  if status == 400 or status == 422 then return nil, '2ГИС не смог построить такой маршрут, назовите места точнее' end
  return nil, '2ГИС: ' .. err
end

-- 2ГИС всегда что-нибудь находит: вместо площади Колумба предложит улицу Колобова. Сверяем найденное с вопросом
-- по основам слов, а слова вроде «улица» или «остановка» не считаем: они совпадут у чего угодно.
local COMMON = words('улица ул проспект пр переулок пер шоссе бульвар набережная проезд метро дом корпус строение торговый центр '
  .. 'на в у и до от')
local function similar(name, found)
  local own = name:match('^[^,]*,(.+)$')
  local function count(text)
    local all, hit = 0, 0
    for w in jarvis.norm(text):gmatch('[^ ]+') do
      if not (COMMON[w] or SPOT[w] or HEAD[w] or w:find('^[0-9]')) then
        all = all + 1
        local n = utf8.len(w) or 0
        if found:find(' ' .. cut(w, n > 5 and n - 2 or n > 3 and n - 1 or n), 1, true) then hit = hit + 1 end
      end
    end
    return all, hit
  end
  local all, hit = count(own or name)
  if all == 0 and own then all, hit = count(name) end
  return hit * 2 >= all, all == 0
end

-- Остановка, адрес или место. Сначала ищем в городе из настроек колонки, если его не назвали через запятую.
local function gis_point(name)
  local city = trim(str(tab(jarvis.info).city))
  local plain = name:find(',', 1, true) or city == '' or jarvis.norm(name) == jarvis.norm(city)
  -- Возвращает место; если нашлось не то — nil, текст ошибки и найденное.
  local function find(q, near)
    local data, err = gis('https://catalog.api.2gis.com/3.0/items?page_size=1&locale=ru_RU'
      .. '&fields=items.point,items.adm_div,items.full_address_name,items.rubrics&q=' .. jarvis.urlencode(q)
      .. (near and near.lon and '&location=' .. near.lon .. ',' .. near.lat or '') .. '&key=' .. jarvis.urlencode(secret('gis_key')))
    if not data then return nil, err end
    local item = tab(tab(tab(data.result).items)[1])
    local point = tab(item.point)
    if not (tonumber(point.lat) and tonumber(point.lon)) then
      local code = tonumber(tab(data.meta).code)
      if code == 401 or code == 403 then return nil, '2ГИС не принял ключ: проверьте его и срок действия в настройках плагина' end
      return nil, '2ГИС не нашёл «' .. name .. '»', {}
    end
    local place
    for _, x in ipairs(tab(item.adm_div)) do
      if x.type == 'city' or x.type == 'settlement' then place = str(x.name) or place end
    end
    local p = { lat = point.lat, lon = point.lon, name = str(item.name) or name, town = place }
    local about = { p.name, str(item.full_name) or '', str(item.address_name) or '', str(item.full_address_name) or '' }
    for _, r in ipairs(tab(item.rubrics)) do about[#about + 1] = str(r.name) or '' end
    local ok, vague = similar(name, ' ' .. jarvis.norm(table.concat(about, ' ')))
    local whole = jarvis.norm(p.name) == jarvis.norm(city)
    if ok and not (vague and whole) then return p end
    -- Чего в городе нет, 2ГИС подменяет самим городом («Москва, Уваровка» → «Москва») или похожим словом.
    local other = not whole and ', ближе всего «' .. p.name .. '». Назовите место точнее' or ''
    return nil, '2ГИС не нашёл «' .. name .. '»' .. other, p
  end
  return remember('g3:' .. jarvis.norm((plain and '' or city .. ' ') .. name), function()
    if plain then
      local p, err = find(name)
      return p, err
    end
    local p, err, wrong = find(city .. ', ' .. name)
    if p or not wrong then return p, err end
    p, err = find(name, wrong)
    return p, err
  end)
end

local function gis_routes(from, to, start)
  return memo(('gis|%s,%s|%s,%s|%d'):format(from.lat, from.lon, to.lat, to.lon, (start or now()) // 60), 60, function()
    local function point(p) return { point = { lat = p.lat, lon = p.lon }, name = p.name } end
    local data, err = gis('https://routing.api.2gis.com/public_transport/2.0?key=' .. jarvis.urlencode(secret('gis_key')), {
      method = 'POST',
      headers = { ['User-Agent'] = AGENT['User-Agent'], ['Content-Type'] = 'application/json' },
      body = jarvis.json.encode({
        locale = 'ru', source = point(from), target = point(to), start_time = start, enable_schedule = true,
        max_result_count = 6, transport = { 'bus', 'trolleybus', 'tram', 'shuttle_bus' },
      }),
    })
    if not data then return nil, err end
    local list = {}
    for _, r in ipairs(data) do
      local legs = {}
      for _, m in ipairs(tab(tab(r).movements)) do
        if m.type == 'passage' then
          local names, numbers = {}, {}
          for _, line in ipairs(tab(m.routes)) do
            local n = {}
            for _, x in ipairs(tab(line.names)) do
              n[#n + 1] = tostring(x)
              numbers[jarvis.norm(tostring(x))] = true
            end
            names[#names + 1] = (str(line.subtype_name) or 'автобус') .. ' ' .. table.concat(n, ', ')
          end
          if #names > 0 then
            legs[#legs + 1] = { text = table.concat(names, ' или '), stop = str(tab(m.waypoint).name), numbers = numbers }
          end
        end
      end
      if #legs > 0 then
        local times = {}
        for _, s in ipairs(tab(r.schedules)) do
          times[#times + 1] = { at = math.tointeger(tonumber(s.start_time_utc)),
            every = s.type == 'periodic' and tonumber(s.period) or nil }
        end
        list[#list + 1] = { legs = legs, times = times, walk = str(r.total_walkway_distance),
          total = math.tointeger(tonumber(r.total_duration)) }
      end
    end
    return list
  end)
end

local function city_bus_answer(a, brief)
  local from, to = fill(a.from, a.to, 'buses')
  if not from then return nil, 'Скажите, откуда и куда ехать, или добавьте маршрут в настройках плагина.' end
  local from_town, to_town = town(from), town(to)
  local local_bus, tutu_err = town_buses(from_town, to_town, a, brief)
  if local_bus then return local_bus end
  -- Точные способы кончились. Посёлок мог подсказать 2ГИС, даже если нашёл только одно из двух мест.
  local function guess(p, q)
    if tutu_err then return nil end
    local x, y = p and p.town or from_town, q and q.town or to_town
    return town_buses(x, y, a, brief) or town_buses(nominative(x), nominative(y), a, brief)
  end
  if secret('gis_key') == '' then
    local_bus = guess()
    if local_bus then return local_bus end
    if tutu_err then return nil, tutu_err .. '.' end
    return nil, 'Для городских автобусов нужен ключ 2ГИС, впишите его в настройках плагина.'
  end
  local t = now()
  local off = home(t)
  local clock = parse_clock(a.time_after)
  local start = clock and day_of(t, off) * 86400 - off + clock or nil
  if start and start < t then start = nil end
  local p, e1 = gis_point(from)
  local q, e2 = gis_point(to)
  if not (p and q) then
    local_bus = guess(p, q)
    if local_bus then return local_bus end
    return nil, (tutu_err or e1 or e2) .. '.'
  end
  if p.lat == q.lat and p.lon == q.lon then
    return nil, 'Откуда и куда получилось одно место: ' .. p.name .. '. Назовите остановки точнее.'
  end
  local list, err = gis_routes(p, q, start)
  local number = jarvis.norm(tostring(a.number or ''))
  local out = {}
  for _, r in ipairs(list or {}) do
    if number == '' or r.legs[1].numbers[number] then
      local times, every = {}, nil
      for _, x in ipairs(r.times) do
        if x.every and x.every < 1000 then every = every or x.every
        elseif x.at and x.at >= t - 60 and #times < limit() then times[#times + 1] = hm(x.at, off) end
      end
      local leg = r.legs[1]
      local line = leg.text .. (leg.stop and ', остановка «' .. leg.stop .. '»' or '')
      if #times > 0 then line = line .. ', отправление в ' .. table.concat(times, ', ')
      elseif every then line = line .. ', ходит примерно раз в ' .. span(every * 60) end
      for i = 2, #r.legs do line = line .. ', затем ' .. r.legs[i].text .. (r.legs[i].stop and ' от остановки «' .. r.legs[i].stop .. '»' or '') end
      if r.total then line = line .. ', весь путь ' .. span(r.total) end
      out[#out + 1] = line
    end
  end
  if #out == 0 then
    -- Площадь или улицу Туту не знает, зато 2ГИС подсказал, в каких они посёлках.
    local_bus = guess(p, q)
    if local_bus then return local_bus end
    if err then return nil, err .. '.' end
    return ('%s — %s: подходящих автобусов не вижу.'):format(p.name, q.name)
  end
  if brief then
    return ('До «%s»: %s.'):format(q.name, table.concat(out, '. ', 1, math.min(#out, 2)))
  end
  return ('Городской транспорт %s — %s. Сейчас %s.\n%s\nИсточник: 2ГИС, время по расписанию.')
    :format(p.name, q.name, hm(t, off), table.concat(out, '\n'))
end

---------------------------------------------------------------- аэропорты

-- Город или аэропорт по-русски → код ИАТА. Подсказки Travelpayouts знают весь мир и открыты без ключа.
local function places(q)
  return get_json('https://autocomplete.travelpayouts.com/places2?locale=ru&types[]=airport&types[]=city&term='
    .. jarvis.urlencode(q))
end

local function airport(name)
  name = trim(name)
  if name:match('^%a%a%a$') then name = name:upper() end
  return remember('ap:' .. (name:match('^%u%u%u$') or jarvis.norm(name)), function()
    local q = jarvis.norm(name):gsub('^международный ', ''):gsub('^аэропорт[^ ]* ', '')
    for _, try in ipairs(tries(q)) do
      local list, err = places(name:match('^%u%u%u$') or try)
      if not list then return nil, 'Справочник аэропортов: ' .. err end
      local first
      for _, x in ipairs(list) do
        if str(x.code) == name or (not first and (x.type == 'airport' or x.type == 'city')) then
          first = x
          if x.code == name then break end
        end
      end
      if first then
        if first.type == 'airport' then
          return { code = first.code, name = str(first.name) or first.code, city = str(first.city_name) or str(first.name) }
        end
        local own = {}
        for _, x in ipairs(list) do
          if x.type == 'airport' and x.city_code == first.code then own[#own + 1] = { x.code, str(x.name) or x.code } end
        end
        local city = str(first.name) or first.code
        if #own > 1 then return { city = city, name = city, many = own } end
        return { code = own[1] and own[1][1] or first.code, name = own[1] and own[1][2] or city, city = city }
      end
    end
    return nil, 'Не нашёл аэропорт «' .. name .. '»'
  end)
end

local function city_ru(code) -- FlightAware называет города по-английски
  if not code then return nil end
  local v = remember('ct:' .. code, function()
    local list = places(code)
    for _, x in ipairs(list or {}) do
      if x.code == code then return str(x.city_name) or str(x.name) end
    end
  end)
  return str(v)
end

local function flight_no(s)
  s = trim(s):gsub('[ %-]', '')
  -- Буквы кода могли прийти русскими: «су 1334».
  local ru = { ['с'] = 'S', ['у'] = 'U', ['С'] = 'S', ['У'] = 'U', ['д'] = 'D', ['Д'] = 'D', ['п'] = 'P', ['П'] = 'P',
    ['ф'] = 'F', ['Ф'] = 'F', ['в'] = 'V', ['В'] = 'V', ['н'] = 'N', ['Н'] = 'N' }
  s = s:gsub(utf8.charpattern, ru):upper()
  local code, num = s:match('^(%w%w)0*(%d+)%a?$')
  if code and not code:match('^%d%d$') then return code .. num, num end
  code, num = s:match('^(%a%a%a)0*(%d+)%a?$')
  if code then return code .. num, num end
  num = s:match('^0*(%d+)$')
  return num, num
end

local function late(f) return f.est and f.sched and f.est - f.sched or 0 end

-- Шереметьево: официальное табло.
local function svo(dir, since, till)
  return memo(('svo|%s|%d|%d'):format(dir, since // 600, till // 600), 120, function()
    local function stamp(t) return iso(day_of(t, 10800)) .. 'T' .. hm(t, 10800) .. ':00%2B03:00' end
    local list, arrival = {}, dir == 'arrival'
    for page = 1, 6 do
      local data, err = get_json(('https://svo.su/timetable/?direction=%s&dateStart=%s&dateEnd=%s&perPage=80&page=%d&locale=ru')
        :format(dir, stamp(since), stamp(till), page))
      if not data then return nil, 'Табло Шереметьева: ' .. err end
      local items = tab(data.items)
      for _, i in ipairs(items) do
        local code, num = str(tab(i.co).code) or '', tostring(i.flt or '')
        local place = tab(arrival and i.mar1 or i.mar2)
        local status = str(i.vip_status_rus)
        if arrival and status then
          -- «Задержан в LED до 23:05» — это про вылет оттуда, а не про посадку.
          status = status:gsub('^Задержан в %u%u%u до', 'вылет задержан до')
        end
        list[#list + 1] = {
          num = code .. ' ' .. num, id = flight_no(code .. num), share = str(i.main_flight) ~= nil,
          city = str(place.city) or str(place.description), code = str(place.iata), off = 10800,
          sched = parse(i.t_st), est = parse(i.t_et), act = parse(i.t_at), status = status,
          terminal = str(i.term), gate = not arrival and str(i.gate_id) or nil, belt = arrival and str(i.bbel_id) or nil,
          carrier = str(tab(i.co).name),
        }
      end
      if page * 80 >= (tonumber(tab(data.pagination).totalItems) or 0) or #items == 0 then break end
    end
    return list
  end)
end

-- Пулково: официальное табло, десять ближайших рейсов или поиск.
local function led(dir, search)
  return memo('led|' .. dir .. '|' .. (search or ''), 120, function()
    local data, err = get_json('https://pulkovoairport.ru/api/?type=' .. dir
      .. (search and '&search=' .. jarvis.urlencode(search) or ''))
    if not data then return nil, 'Табло Пулкова: ' .. err end
    local list, arrival = {}, dir == 'arrival'
    local p = arrival and 'OA_' or 'OD_'
    for _, i in ipairs(data) do
      local num = trim(i[p .. 'FLIGHT_NUMBER']):gsub(' +', ' ')
      list[#list + 1] = {
        num = num, id = flight_no(num), off = 10800,
        city = str(i[arrival and 'OA_RAP_ORIGIN_NAME_RU' or 'OD_RAP_DESTINATION_NAME_RU']),
        code = str(i[arrival and 'OA_RAP_CODE_ORIGIN' or 'OD_RAP_CODE_DESTINATION']),
        sched = parse(i[arrival and 'OA_STA' or 'OD_STD'], 10800), est = parse(i[arrival and 'OA_ETA' or 'OD_ETD'], 10800),
        act = parse(i[arrival and 'OA_ATA' or 'OD_ATD'], 10800), status = str(i[p .. 'STATUS_RU']),
        terminal = str(i[p .. 'RTRM_CODE']), gate = not arrival and str(i.OD_GATES) or nil,
        belt = arrival and str(i.OA_BAGGAGEBELTS) or nil, carrier = str(i[p .. 'RAL_NAME_RUS']),
      }
    end
    return list
  end)
end

-- Отказ FlightAware: пока он свежий, служба не спрашивается, а табло берётся у самих аэропортов.
local aero_denied

local function aero_ready()
  if aero_denied and now() - aero_denied.t >= 600 then aero_denied = nil end
  return secret('aero_key') ~= '' and not aero_denied
end

-- FlightAware: одна порция — 15 рейсов и 0,005 доллара. Считаем порции, чтобы не выйти за бесплатные 5 долларов.
local function aero(path, units)
  local month = iso(day_of(now(), 0)):sub(1, 7)
  local used = tab(jarvis.store.get('aero'))
  if used.month ~= month then used = { month = month, n = 0 } end
  local cap = tonumber(jarvis.settings.aero_limit) or 900
  if used.n + units > cap then
    return nil, 'Лимит запросов FlightAware на этот месяц исчерпан, его можно изменить в настройках плагина'
  end
  used.n = used.n + units
  jarvis.store.set('aero', used)
  local data, err, _, status = get_json(AERO .. path,
    { headers = { ['User-Agent'] = AGENT['User-Agent'], ['x-apikey'] = secret('aero_key') } })
  if data then
    local pages = tonumber(data.num_pages)
    if pages and pages < units then
      used.n = used.n - units + pages
      jarvis.store.set('aero', used)
    end
    return data
  end
  if status == 401 or status == 403 then
    used.n = used.n - units -- отклонённые запросы ничего не стоят
    jarvis.store.set('aero', used)
    aero_denied = { t = now(), text = status == 401 and 'FlightAware не принял ключ, скопируйте его заново из кабинета AeroAPI'
      or 'FlightAware закрыл доступ этому ключу, проверьте тариф и оплату в кабинете AeroAPI' }
    return nil, aero_denied.text
  end
  if status == 429 then return nil, 'FlightAware просит подождать минуту' end
  if status == 400 or status == 404 then return nil, 'FlightAware ничего не нашёл' end
  return nil, 'FlightAware: ' .. err
end

local function utc(t) return iso(t // 86400) .. 'T' .. hm(t, 0) .. ':00Z' end

local function aero_flight(f, arrival)
  local here, there = tab(arrival and f.destination or f.origin), tab(arrival and f.origin or f.destination)
  local function at(prefix)
    if arrival then return parse(f[prefix .. '_in']) or parse(f[prefix .. '_on']) end
    return parse(f[prefix .. '_out']) or parse(f[prefix .. '_off'])
  end
  local r = {
    num = str(f.ident_iata) or str(f.ident) or '', sched = at('scheduled'), est = at('estimated'), act = at('actual'),
    code = str(there.code_iata), city = str(there.city) or str(there.name), english = true,
    terminal = str(arrival and f.terminal_destination or f.terminal_origin),
    gate = str(arrival and f.gate_destination or f.gate_origin), belt = arrival and str(f.baggage_claim) or nil,
    cancelled = f.cancelled == true, diverted = f.diverted == true,
    flying = arrival and str(f.actual_off) ~= nil,
  }
  r.id = flight_no(r.num)
  r.off = zone(str(here.timezone), r.sched or now())
  return r
end

local function aero_board(code, dir, since, till, pages)
  return memo(('aero|%s|%s|%d|%d|%d'):format(code, dir, since // 600, till // 600, pages), 180, function()
    local key = dir == 'arrival' and 'scheduled_arrivals' or 'scheduled_departures'
    local data, err = aero(('/airports/%s/flights/%s?type=Airline&max_pages=%d&start=%s&end=%s')
      :format(code, key, pages, utc(since), utc(till)), pages)
    if not data then return nil, err end
    local list = {}
    for _, f in ipairs(tab(data[key])) do list[#list + 1] = aero_flight(f, dir == 'arrival') end
    return list
  end)
end

local function yandex_board(code, dir, day)
  return memo(('yab|%s|%s|%d'):format(code, dir, day), 900, function()
    local list, offset = {}, 0
    for _ = 1, 4 do
      local data, err = yandex('schedule', ('transport_types=plane&system=iata&station=%s&event=%s&date=%s&limit=100&offset=%d')
        :format(code, dir, iso(day), offset))
      if not data then return nil, err end
      for _, s in ipairs(tab(data.schedule)) do
        local th = tab(s.thread)
        local sched, off = parse(s[dir])
        -- «Москва — Сочи»: нужен другой конец маршрута.
        local a, b = (str(th.title) or ''):match('^(.-) [—–-] (.+)$')
        if sched then
          list[#list + 1] = { num = str(th.number) or '', id = flight_no(str(th.number)), sched = sched, off = off,
            city = dir == 'arrival' and a or b, terminal = str(s.terminal), carrier = str(tab(th.carrier).title) }
        end
      end
      offset = offset + 100
      if offset >= (tonumber(tab(data.pagination).total) or 0) then break end
    end
    return list
  end)
end

local function time_of(f, t)
  if f.off then return hm(t, f.off) end
  return hm(t, 0) .. ' по Гринвичу'
end

local function status_text(f, arrival)
  if f.cancelled then return 'отменён' end
  if f.diverted then return 'ушёл на запасной аэродром' end
  local text = f.status and trim(f.status) or nil
  if not text then
    if f.act then return (arrival and 'прибыл в ' or 'вылетел в ') .. time_of(f, f.act) end
    if f.flying then text = 'в полёте' end
  end
  text = text and lower_first(text)
  local function add(part) text = text and text .. ', ' .. part or part end
  if f.act then
    if text == 'прибыл' or text == 'вылетел' then text = nil end
    if not (text or ''):find('%d%d:%d%d') then add((arrival and 'прибыл в ' or 'вылетел в ') .. time_of(f, f.act)) end
  elseif f.est then
    -- Новое время и задержку добавляем, если статус сам о них не говорит.
    if math.abs(late(f)) >= 300 and not (text or ''):find(time_of(f, f.est), 1, true) then
      add((arrival and 'прилёт' or 'вылет') .. ' ожидается в ' .. time_of(f, f.est))
    end
    if late(f) >= 900 then add('позже плана на ' .. span(late(f))) end
  end
  return text or f.est and 'по расписанию' or nil
end

-- brief — фразу сразу произнесут, поэтому английские названия FlightAware переводим по справочнику.
-- Модели хватает английского названия с кодом: пятнадцать запросов к справочнику заняли бы секунды.
local function flight_line(f, arrival, planned, brief)
  local city = f.city or 'неизвестно'
  if f.english then city = brief and city_ru(f.code) or f.code and city .. ' (' .. f.code .. ')' or city end
  local line = f.num .. (arrival and ' из: ' or ' в: ') .. city
  if f.sched then line = line .. ', по плану ' .. time_of(f, f.sched) end
  local st = not planned and status_text(f, arrival)
  if st then line = line .. ', ' .. st end
  if f.terminal then line = line .. ', терминал ' .. f.terminal end
  if f.gate then line = line .. ', выход ' .. f.gate end
  if f.belt then line = line .. ', багажная лента ' .. f.belt end
  return line
end

-- Источник табло. Лицензия FlightAware запрещает смешивать их данные с другими живыми табло,
-- поэтому с ключом FlightAware спрашиваем только его.
local function board(place, dir, since, till, search)
  if aero_ready() then
    local list, err = aero_board(place.code, dir, since, till, search and 4 or 1)
    -- Отказали в доступе — данных FlightAware у нас нет, смешивать нечего.
    if list or not aero_denied then return list, err or 'FlightAware' end
  end
  local note = aero_denied and '. ' .. aero_denied.text or ''
  if place.code == 'SVO' then
    local list, err = svo(dir, since, till)
    return list, (err or 'табло Шереметьева') .. note
  elseif place.code == 'LED' then
    local list, err = led(dir, search)
    return list, (err or 'табло Пулкова') .. note
  elseif secret('yandex_key') ~= '' then
    local list, err = yandex_board(place.code, dir, day_of(since, home(since)))
    return list, (err or 'Яндекс Расписания, без учёта задержек') .. note, true
  end
  if aero_denied then return nil, aero_denied.text end
  return nil, 'Живое табло без ключа есть только для Шереметьева и Пулкова. Чтобы видеть '
    .. place.name .. ' и другие аэропорты мира, впишите в настройках плагина ключ FlightAware'
end

local function board_answer(a, brief)
  local name = trim(a.airport)
  if name == '' then name = setting('airport') end
  if name == '' then return nil, 'Скажите, какой аэропорт.' end
  local place, err = airport(name)
  if not place then return nil, err .. '.' end
  if place.many then
    local names = {}
    for _, x in ipairs(place.many) do names[#names + 1] = brief and x[2] or x[2] .. ' (' .. x[1] .. ')' end
    return nil, 'Город ' .. place.city .. ', аэропортов несколько: ' .. table.concat(names, ', ') .. '. Уточните, какой нужен.'
  end
  local arrival = a.direction == 'arrival'
  local dir = arrival and 'arrival' or 'departure'
  local t = now()
  local off = home(t)
  local since, till = t - 1800, t + 6 * 3600
  local after = parse_clock(a.time_after)
  if after then
    since = day_of(t, off) * 86400 - off + after
    if since < t - 6 * 3600 then since = since + 86400 end
    till = since + 6 * 3600
  end
  local city = trim(a.city)
  if city ~= '' then till = since + 18 * 3600 end
  local list, source, planned = board(place, dir, since, till, city ~= '' and city or nil)
  if not list then return nil, source .. '.' end
  local rows = {}
  local want = jarvis.norm(city)
  if (utf8.len(want) or 0) > 4 then want = cut(want, utf8.len(want) - 1) end
  local codes = {} -- FlightAware сверяем по кодам: в Лондоне, например, их пять
  if city ~= '' and list[1] and list[1].english then
    local target = airport(city)
    for _, x in ipairs(tab(tab(target).many)) do codes[x[1]] = true end
    if target and target.code then codes[target.code] = true end
  end
  for _, f in ipairs(list) do
    local when = f.act or f.est or f.sched
    if when and not f.share and when >= since and f.sched <= till then
      if want == '' or codes[f.code or ''] or jarvis.norm(f.city or ''):find(want, 1, true) or f.code == city:upper() then rows[#rows + 1] = f end
    end
  end
  table.sort(rows, function(x, y) return x.sched < y.sched end)
  local what = arrival and 'прилёт' or 'вылет'
  if #rows == 0 then
    return ('%s, %s: %s рейсов не вижу.'):format(place.name, what, city ~= '' and 'подходящих' or 'ближайших')
  end
  if brief then
    -- Голосом перечисляем только то, что ещё впереди.
    local next_rows = {}
    for _, f in ipairs(rows) do if not f.act and #next_rows < limit() then next_rows[#next_rows + 1] = f end end
    if #next_rows > 0 then rows = next_rows end
    local out = {}
    for i = 1, math.min(#rows, limit()) do out[i] = flight_line(rows[i], arrival, planned, true) end
    return place.name .. ', ' .. what .. '. ' .. table.concat(out, '. ') .. '.' .. (planned and ' Это план, без учёта задержек.' or '')
  end
  local out = { ('%s (%s), %s. Время местное для аэропорта, там сейчас %s.')
    :format(place.name, place.code, what, time_of(rows[1], t)) }
  for i = 1, math.min(#rows, 15) do out[#out + 1] = flight_line(rows[i], arrival, planned) end
  if #rows > 15 then out[#out + 1] = ('И ещё %d.'):format(#rows - 15) end
  out[#out + 1] = 'Источник: ' .. source .. '.'
  return table.concat(out, '\n')
end

local function flight_answer(a)
  local id, digits = flight_no(a.flight)
  if not id then return nil, 'Не понял номер рейса.' end
  local t = now()
  local data, err
  if aero_ready() then
    if id == digits then return nil, 'Назовите номер вместе с кодом авиакомпании, например SU 1334.' end
    data, err = memo('fl|' .. id, 180, function()
      return aero(('/flights/%s?ident_type=designator&max_pages=1&start=%s&end=%s'):format(id, utc(t - 86400), utc(t + 129600)), 1)
    end)
    if not data and not aero_denied then return nil, err .. '.' end
  end
  if data then
    local best, gap
    for _, f in ipairs(tab(data.flights)) do
      local dep, arr = aero_flight(f, false), aero_flight(f, true)
      local start, stop = dep.act or dep.est or dep.sched, arr.act or arr.est or arr.sched
      if start then
        -- В полёте сейчас важнее всего, иначе ближайший по времени.
        local g = t < start and start - t or stop and t > stop and (t - stop) * 2 or 0
        if not gap or g < gap then best, gap = { dep, arr }, g end
      end
    end
    if not best then return 'Рейс ' .. id .. ' на ближайшие сутки не нашёлся.' end
    return ('Рейс %s, вылет %s.\n%s.\n%s.\nИсточник: FlightAware.'):format(id,
      best[1].sched and day_name(day_of(best[1].sched, best[1].off or 0), day_of(t, home(t))) or '',
      flight_line(best[1], false), flight_line(best[2], true))
  end
  local out, seen = {}, {}
  err = nil
  local function look(list, e, arrival, where)
    if not list then err = err or e return end
    for _, f in ipairs(list) do
      if (f.id == id or id == digits and f.id and f.id:match('%d+$') == digits) and not seen[where .. f.num .. tostring(f.sched)] then
        seen[where .. f.num .. tostring(f.sched)] = true
        out[#out + 1] = where .. ', ' .. day_name(day_of(f.sched, 10800), day_of(t, 10800)) .. ': ' .. flight_line(f, arrival)
      end
    end
  end
  for _, dir in ipairs({ 'departure', 'arrival' }) do
    local list, e = svo(dir, t - 6 * 3600, t + 12 * 3600)
    look(list, e, dir == 'arrival', 'Шереметьево, ' .. (dir == 'arrival' and 'прилёт' or 'вылет'))
  end
  if #out == 0 then
    for _, dir in ipairs({ 'departure', 'arrival' }) do
      local list, e = led(dir, digits)
      look(list, e, dir == 'arrival', 'Пулково, ' .. (dir == 'arrival' and 'прилёт' or 'вылет'))
    end
  end
  if #out > 0 then
    out[#out + 1] = 'Источник: официальные табло аэропортов.'
    return table.concat(out, '\n')
  end
  if err then return nil, err .. '.' end
  if aero_denied then return nil, aero_denied.text .. '. На табло Шереметьева и Пулкова рейса ' .. id .. ' нет.' end
  return nil, 'Рейса ' .. id .. ' нет на табло Шереметьева и Пулкова. Для остальных аэропортов нужен ключ FlightAware в настройках плагина.'
end

local function between_answer(a)
  local from, to = trim(a.from), trim(a.to)
  if from == '' or to == '' then return nil, 'Нужны город вылета и город прилёта.' end
  local t = now()
  local off = home(t)
  local today = day_of(t, off)
  local day = parse_day(a.date, today)
  if not day then return nil, 'Не понял дату.' end
  if day < today then return nil, 'Этот день уже прошёл.' end
  if secret('yandex_key') == '' then
    if day == today then return board_answer({ airport = from, direction = 'departure', city = to, time_after = a.time_after }) end
    return nil, 'Рейсы на другие дни вижу только с ключом Яндекс Расписаний. Бесплатный ключ впишите в настройках плагина.'
  end
  local x, e1 = yandex_point(from)
  local y, e2 = yandex_point(to)
  if not (x and y) then return nil, (e1 or e2) .. '.' end
  local list, err = yandex_search('plane', x, y, day)
  if not list then return nil, err .. '.' end
  local after, rows = parse_clock(a.time_after) or 0, {}
  for _, s in ipairs(list) do
    if s.dep >= t and (s.dep + s.off) % 86400 >= after then rows[#rows + 1] = s end
  end
  local when = day_name(day, today)
  if #rows == 0 then return ('%s — %s: прямых рейсов %s не вижу.'):format(x.name, y.name, when) end
  local out = { ('Рейсы %s — %s, %s. Всего %d. Время местное.'):format(x.name, y.name, when, #rows) }
  for i = 1, math.min(#rows, 15) do
    local s = rows[i]
    out[#out + 1] = hm(s.dep, s.off) .. ' ' .. (s.num or '') .. (s.carrier and ' ' .. s.carrier or '')
      .. (s.from and ', ' .. s.from .. ' — ' .. (s.to or y.name) or '')
      .. (s.arr and ', прилёт в ' .. hm(s.arr, s.off2) .. ', в пути ' .. span(s.arr - s.dep) or '')
      .. (s.terminal and ', терминал ' .. s.terminal or '')
  end
  if #rows > 15 then out[#out + 1] = ('И ещё %d.'):format(#rows - 15) end
  out[#out + 1] = 'Источник: Яндекс Расписания, без учёта задержек.'
  return table.concat(out, '\n')
end

---------------------------------------------------------------- голос

local function set(words)
  local out = {}
  for w in words:gmatch('[^ ]+') do out[w] = true end
  return out
end
local LEAD = set('когда во сколько скажи подскажи покажи какая какие какой есть ли ближайшая ближайшие ближайшую ближайший '
  .. 'следующая следующие следующую следующий последняя последнюю первая первую расписание будет идет едет отходит '
  .. 'уходит отправляется придет приедет')
local TRAIL = set('будет идет едет отходит уходит отправляется придет приедет ближайшая ближайший следующая следующий')
local TRAIN = set('электричка электрички электричку электричек')
local COACH = set('автобус автобуса автобусы автобусов')

-- Разбираем только фразы, понятные целиком: любое лишнее слово — и вопрос уходит модели.
local function split(text, kinds)
  local words, at = {}, nil
  for w in text:gmatch('[^ ]+') do
    words[#words + 1] = w
    if kinds[w] and not at then at = #words end
  end
  if not at then return nil end
  local ask, rest = {}, {}
  for i = 1, at - 1 do
    if not LEAD[words[i]] then return nil end
    if words[i]:find('^последн') then ask.which = 'last' elseif words[i]:find('^перв') then ask.which = 'first' end
  end
  for i = at + 1, #words do
    if WORDS[words[i]] then ask.date = words[i]
    elseif not (#rest == 0 and TRAIL[words[i]]) then rest[#rest + 1] = words[i] end
  end
  return ask, table.concat(rest, ' ')
end

local function favourite(key, tail)
  for _, r in ipairs(routes(key)) do if r.name == tail then return r end end
end

local function suburban_command(text)
  local ask, tail = split(text, TRAIN)
  if not ask then return nil end
  local first = routes()[1]
  if tail == '' then return first and ask or nil end
  local mine = favourite('routes', tail)
  if mine then
    ask.from, ask.to = mine.from, mine.to
    return ask
  end
  if tail == 'обратно' and first then
    ask.from, ask.to = first.to, first.from
    return ask
  end
  for _, prep in ipairs({ 'из ', 'от ', 'с ', 'со ' }) do
    if tail:sub(1, #prep) == prep then
      local rest = tail:sub(#prep + 1)
      for _, mid in ipairs({ ' до ', ' в ', ' на ' }) do
        local i, j = rest:find(mid, 1, true)
        if i and i > 1 and j < #rest then
          ask.from, ask.to, ask.named = rest:sub(1, i - 1), rest:sub(j + 1), true
          return ask
        end
      end
      return nil
    end
  end
  local to = tail:match('^до (.+)$')
  if not to or not first then return nil end
  ask.to, ask.named = to, true
  return ask
end

-- Автобус без маршрута из настроек может быть и городским, и дальним: такое решает модель.
local function bus_command(text)
  local ask, tail = split(text, COACH)
  if not ask or ask.date or ask.which then return nil end
  local mine = tail == '' and routes('buses')[1] or favourite('buses', tail)
  if not mine then return nil end
  return { from = mine.from, to = mine.to }
end

local BOARD = {
  { '^табло вылета%s*(.*)$', 'departure' }, { '^табло прилета%s*(.*)$', 'arrival' },
  { '^табло прибытия%s*(.*)$', 'arrival' }, { '^онлайн табло%s*(.*)$', 'departure' },
  { '^табло аэропорта%s*(.*)$', 'departure' }, { '^табло%s+(.+)$', 'departure' }, { '^табло$', 'departure' },
}

local function board_command(text)
  text = text:gsub('^покажи ', ''):gsub('^что на табло', 'табло'):gsub('^открой ', '')
  for _, rule in ipairs(BOARD) do
    local name = text:match(rule[1])
    if name then
      name = name:gsub('^аэропорта ', ''):gsub('^в ', '')
      if name == '' and setting('airport') == '' then return nil end
      return { airport = name, direction = rule[2] }
    end
  end
end

---------------------------------------------------------------- наружу

local function status()
  local parts = {}
  local r = routes()[1]
  if r then parts[#parts + 1] = r.from .. ' — ' .. r.to end
  parts[#parts + 1] = 'Яндекс: ' .. (secret('yandex_key') ~= '' and 'ключ есть' or 'без ключа')
  if secret('gis_key') ~= '' then parts[#parts + 1] = '2ГИС: ключ есть' end
  parts[#parts + 1] = 'табло: ' .. (secret('aero_key') ~= '' and 'весь мир' or 'Шереметьево и Пулково')
  jarvis.status(table.concat(parts, ', '))
end

local function tool(answer)
  return function(args)
    local text, err = answer(tab(args))
    return text or err
  end
end

local function check()
  local out = {}
  local r = routes()[1]
  if r then
    local text, err = suburban_answer({}, true)
    out[#out + 1] = text or err
  else
    out[#out + 1] = 'Маршрут электрички не задан.'
  end
  if secret('yandex_key') ~= '' then
    local list, err = yandex_board('SVO', 'departure', day_of(now(), 10800))
    out[#out + 1] = list and 'Яндекс Расписания: ключ работает.' or err .. '.'
  end
  local mine = routes('buses')[1]
  if mine then
    local text, err = city_bus_answer(mine, true)
    out[#out + 1] = text or err
  end
  if secret('gis_key') ~= '' then
    local data, err = gis('https://catalog.api.2gis.com/3.0/items?page_size=1&q=' .. jarvis.urlencode('Москва, вокзал')
      .. '&key=' .. jarvis.urlencode(secret('gis_key')))
    local code = data and tonumber(tab(data.meta).code) or 200
    out[#out + 1] = data and code ~= 401 and code ~= 403 and '2ГИС: ключ работает.' or (err or '2ГИС не принял ключ') .. '.'
  end
  if secret('aero_key') ~= '' then
    aero_denied = nil
    local list, err = aero_board('IST', 'departure', now(), now() + 7200, 1)
    local used = tab(jarvis.store.get('aero'))
    out[#out + 1] = list and ('FlightAware: ключ работает, за месяц запросов: %d.'):format(used.n or 0) or err .. '.'
  end
  return { message = cut(table.concat(out, ' '), 480) }
end

return {
  init = status,
  configure = function()
    cache, order, aero_denied = {}, {}, nil
    status()
  end,
  panel_action = check,
  command = function(text)
    if jarvis.settings.fast == false then return nil end
    local ask = suburban_command(text)
    if ask then
      local answer, err = suburban_answer(ask, true)
      -- Станции назвали вслух, а разобрать не вышло — пусть попробует модель.
      if not answer and ask.named then return nil end
      return answer or err
    end
    ask = bus_command(text)
    if ask then
      local answer, err = city_bus_answer(ask, true)
      return answer or err
    end
    ask = board_command(text)
    if ask then
      local answer, err = board_answer(ask, true)
      if not answer and not err:find('Уточните', 1, true) and not err:find('ключ', 1, true) then return nil end
      return answer or err
    end
  end,
  tools = {
    {
      name = 'suburban_trains',
      description = 'Расписание электричек (пригородных поездов) между двумя станциями. Станции не назвали — не передавай '
        .. 'их, возьмётся маршрут из настроек. Время, номера и станции бери только из ответа.',
      parameters = {
        type = 'object',
        properties = {
          from = { type = 'string', description = 'Станция отправления в именительном падеже: Мытищи' },
          to = { type = 'string', description = 'Станция прибытия в именительном падеже: Москва' },
          date = { type = 'string', description = 'сегодня, завтра или ГГГГ-ММ-ДД. По умолчанию сегодня' },
          time_after = { type = 'string', description = 'Не раньше этого времени, ЧЧ:ММ' },
          which = { type = 'string', enum = { 'next', 'first', 'last' }, description = 'Ближайшие, первая или последняя за день' },
        },
      },
      handler = tool(suburban_answer),
    },
    {
      name = 'long_distance_trains',
      description = 'Расписание поездов дальнего следования между городами на дату: номера, время, вокзалы, цена от.',
      parameters = {
        type = 'object',
        properties = {
          from = { type = 'string', description = 'Город или вокзал отправления: Москва' },
          to = { type = 'string', description = 'Город или вокзал прибытия: Казань' },
          date = { type = 'string', description = 'сегодня, завтра или ГГГГ-ММ-ДД. По умолчанию сегодня' },
          time_after = { type = 'string', description = 'Отправление не раньше, ЧЧ:ММ' },
        },
        required = { 'from', 'to' },
      },
      handler = tool(train_answer),
    },
    {
      name = 'intercity_buses',
      description = 'Расписание автобусов между двумя городами, посёлками или деревнями на дату: время, остановки, перевозчик, цена.',
      parameters = {
        type = 'object',
        properties = {
          from = { type = 'string', description = 'Город или посёлок отправления в именительном падеже: Москва' },
          to = { type = 'string', description = 'Город или посёлок прибытия в именительном падеже: Тула' },
          date = { type = 'string', description = 'сегодня, завтра или ГГГГ-ММ-ДД. По умолчанию сегодня' },
          time_after = { type = 'string', description = 'Отправление не раньше, ЧЧ:ММ' },
        },
        required = { 'from', 'to' },
      },
      handler = tool(bus_answer),
    },
    {
      name = 'city_buses',
      description = 'Ближайшие городские и пригородные автобусы, троллейбусы, трамваи и маршрутки от места до места: номера, '
        .. 'остановка посадки, время отправления. Места не назвали — не передавай их, возьмётся маршрут из настроек.',
      parameters = {
        type = 'object',
        properties = {
          from = { type = 'string', description = 'Остановка, адрес или место. Другой город — через запятую: Тула, вокзал' },
          to = { type = 'string', description = 'Остановка, адрес или место назначения' },
          number = { type = 'string', description = 'Номер автобуса, если спросили про конкретный' },
          time_after = { type = 'string', description = 'Сегодня не раньше этого времени, ЧЧ:ММ' },
        },
      },
      handler = tool(city_bus_answer),
    },
    {
      name = 'airport_board',
      description = 'Онлайн-табло аэропорта: ближайшие вылеты или прилёты, задержки, терминал, выход, багажная лента. '
        .. 'Можно отобрать по городу. Аэропорт не назвали — не передавай его.',
      parameters = {
        type = 'object',
        properties = {
          airport = { type = 'string', description = 'Аэропорт, город или код ИАТА: Шереметьево, Стамбул, SVO' },
          direction = { type = 'string', enum = { 'departure', 'arrival' }, description = 'Вылет или прилёт' },
          city = { type = 'string', description = 'Куда или откуда летит рейс, город по-русски' },
          time_after = { type = 'string', description = 'Не раньше этого времени, ЧЧ:ММ' },
        },
        required = { 'direction' },
      },
      handler = tool(board_answer),
    },
    {
      name = 'flight_status',
      description = 'Статус одного рейса по номеру: вылетел ли, задержан ли, когда прилетит.',
      parameters = {
        type = 'object',
        properties = { flight = { type = 'string', description = 'Номер с кодом авиакомпании: SU1334' } },
        required = { 'flight' },
      },
      handler = tool(flight_answer),
    },
    {
      name = 'flight_schedule',
      description = 'Расписание самолётов между двумя городами на дату.',
      parameters = {
        type = 'object',
        properties = {
          from = { type = 'string', description = 'Город или аэропорт вылета' },
          to = { type = 'string', description = 'Город или аэропорт прилёта' },
          date = { type = 'string', description = 'сегодня, завтра или ГГГГ-ММ-ДД. По умолчанию сегодня' },
          time_after = { type = 'string', description = 'Вылет не раньше, ЧЧ:ММ' },
        },
        required = { 'from', 'to' },
      },
      handler = tool(between_answer),
    },
  },
}
