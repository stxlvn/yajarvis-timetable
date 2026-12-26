"""Стенд: выполняет main.lua в Lua 5.4 с теми же ограничениями, что и ядро YaJarvis.

Нужен пакет lupa. Живой прогон: python tests/stand.py --live
"""
import base64, json, pathlib, sys, time, urllib.error, urllib.parse, urllib.request

import lupa.lua54 as lupa

ROOT = pathlib.Path(__file__).resolve().parent.parent
MANIFEST = json.loads((ROOT / 'plugin.json').read_text(encoding='utf-8'))
NULL = object()  # null из JSON в ядре приходит не как nil


def norm(s):
    s = s.lower().replace('ё', 'е')
    return ' '.join(''.join(c if c.isalnum() or c.isspace() else ' ' for c in s).split())


def allowed(host):
    return any(host == a or a.startswith('*.') and host.endswith(a[1:]) for a in MANIFEST['network_allow'])


def http(method, url, headers, body):
    """Настоящий запрос. Возвращает (код, тело, адрес после переходов)."""
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, r.read(), r.geturl()
    except urllib.error.HTTPError as e:
        return e.code, e.read(), url


class Plugin:
    def __init__(self, settings=None, info=None, web=http, clock=None, store=None):
        self.web, self.requests, self.net, self.log = web, [], 0.0, []
        self.clock = clock or (lambda: int(time.time() * 1000))
        self.store = store if store is not None else {}
        self.lua = lua = lupa.LuaRuntime(unpack_returned_tuples=True, max_memory=12 * 1024 * 1024,
                                         register_eval=False, register_builtins=False)
        for name in ('os', 'io', 'package', 'require', 'debug', 'coroutine', 'dofile', 'loadfile', 'collectgarbage', 'python'):
            lua.globals()[name] = None
        given = {f['key']: f['default'] for f in MANIFEST['settings'] if 'default' in f}
        given.update(settings or {})
        api = {
            'settings': self.table(given),
            'info': self.table(info or {'city': 'Москва', 'timezone': 'Europe/Moscow', 'language': 'ru'}),
            'now': lambda: self.clock(), 'norm': norm, 'normalize': norm, 'fetch': self.fetch,
            'urlencode': lambda s: urllib.parse.quote(s, safe='-_.~'),
            'log': self.log.append, 'status': lambda s: self.log.append('status: ' + s),
            'json': lua.table_from({'decode': self.decode,
                                    'encode': lambda t: json.dumps(self.plain(t), ensure_ascii=False)}),
            'store': lua.table_from({'get': lambda k: self.table(json.loads(self.store[k])) if k in self.store else None,
                                     'set': self.save}),
        }
        lua.globals().jarvis = lua.table_from(api)
        load = lua.globals()['load']
        chunk = load((ROOT / 'main.lua').read_text(encoding='utf-8'), 'main.lua')
        lua.globals()['load'] = None
        self.exports = chunk()
        self.tools = {t['name']: t for t in self.exports['tools'].values()}

    def decode(self, text):
        began = time.time()
        value = self.table(json.loads(text))
        self.net += time.time() - began  # в ядре это делает Rust, к времени Lua не относится
        return value

    def save(self, key, value):
        if value is None:
            self.store.pop(key, None)
        else:
            self.store[key] = json.dumps(self.plain(value), ensure_ascii=False)
        assert sum(len(v.encode()) for v in self.store.values()) <= 256 * 1024, 'хранилище больше 256 КБ'

    def table(self, v):
        if v is None:
            return NULL
        if isinstance(v, dict):
            return self.lua.table_from({k: self.table(x) for k, x in v.items()})
        if isinstance(v, list):
            return self.lua.table_from([self.table(x) for x in v])
        return v

    def plain(self, v):
        if lupa.lua_type(v) != 'table':
            return v
        keys = list(v.keys())
        if keys and all(isinstance(k, int) for k in keys):
            return [self.plain(v[k]) for k in sorted(keys)]
        return {k: self.plain(x) for k, x in v.items()}

    def fetch(self, url, opts=None):
        o = self.plain(opts) if opts is not None else {}
        host = urllib.parse.urlsplit(url).hostname
        if not allowed(host):
            raise RuntimeError('домен не разрешён в network_allow: ' + str(host))
        began, body = time.time(), o.get('body')
        status, data, final = self.web(o.get('method', 'GET'), url, o.get('headers', {}), body.encode() if body else None)
        self.requests.append((url, status, len(data)))
        if final and not allowed(urllib.parse.urlsplit(final).hostname):
            raise RuntimeError('переход на запрещённый домен')
        res = {'status': status, 'ok': 200 <= status < 300}
        if o.get('response_encoding') == 'base64':
            if len(data) > 4 * 1024 * 1024:
                raise RuntimeError('HTTP ответ больше 4 МБ')
            res['body_base64'] = base64.b64encode(data).decode()
        else:
            if len(data) > 1024 * 1024:
                raise RuntimeError('HTTP ответ больше 1 МБ')
            res['body'] = data.decode('utf-8')
        res = self.lua.table_from(res)
        self.net += time.time() - began
        return res

    def tool(self, name, **args):
        return self.tools[name]['handler'](self.table(args), None)

    def say(self, text):
        return self.exports['command'](norm(text), None)


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8')
    routes = [{'name': 'домой', 'from': 'Мытищи', 'to': 'Москва Ярославская'}, {'name': 'на дачу', 'from': 'Москва', 'to': 'Петушки'}]
    p = Plugin({'routes': routes, 'airport': 'Пулково'})
    p.exports['init']()

    def show(title, run):
        p.net, p.requests, began = 0.0, [], time.time()
        try:
            text = run()
        except Exception as e:  # noqa: BLE001 — стенд показывает любую ошибку
            text = 'ОШИБКА ' + repr(e)[:600]
        spent = time.time() - began - p.net
        print(f'\n=== {title}  [Lua {spent * 1000:.0f} мс, сеть и JSON {p.net * 1000:.0f} мс, запросов {len(p.requests)}, '
              f'память {p.lua.get_memory_used() // 1024} КБ]\n{text}')

    for phrase in ('когда ближайшая электричка', 'электричка на дачу', 'последняя электричка домой',
                   'электричка от мытищ до москвы', 'первая электричка завтра', 'табло шереметьево', 'табло прилета',
                   'табло внуково', 'выведи погоду на табло', 'электричка из рельсов сошла', 'ближайший автобус'):
        show('«' + phrase + '»', lambda phrase=phrase: p.say(phrase))
    show('электрички СПб', lambda: p.tool('suburban_trains', **{'from': 'Новый Петергоф', 'to': 'Санкт-Петербург'}))
    show('поезда завтра', lambda: p.tool('long_distance_trains', **{'from': 'Москва', 'to': 'Казань', 'date': 'завтра'}))
    show('поезда Мск — СПб', lambda: p.tool('long_distance_trains', **{'from': 'Москва', 'to': 'Санкт-Петербург', 'date': '2026-12-30', 'time_after': '18:00'}))
    show('автобусы', lambda: p.tool('intercity_buses', **{'from': 'Москва', 'to': 'Тула', 'date': 'завтра'}))
    show('автобусы большая страница', lambda: p.tool('intercity_buses', **{'from': 'Москва', 'to': 'Ростов-на-Дону', 'date': 'вторник'}))
    show('табло SVO прилёт', lambda: p.tool('airport_board', airport='SVO', direction='arrival'))
    show('табло SVO в Казань', lambda: p.tool('airport_board', airport='Шереметьево', direction='departure', city='Казань'))
    show('Стамбул без ключа', lambda: p.tool('airport_board', airport='Стамбул', direction='departure'))
    show('Москва', lambda: p.tool('airport_board', airport='Москва', direction='departure'))
    show('рейс', lambda: p.tool('flight_status', flight='SU 6'))
    show('кнопка', lambda: p.exports['panel_action'](p.table({'action': 'check', 'step': '', 'value': ''}))['message'])
    print('\n', p.log)
