"""Проверки без сети. Запуск: python tests/test_plugin.py (нужен пакет lupa)."""
import calendar, json, sys, unittest, urllib.parse

from stand import MANIFEST, Plugin, norm

NOW = calendar.timegm((2026, 12, 26, 19, 0, 0))  # суббота, 22:00 в Москве


def page(body, pad=0):
    return ('<html>' + 'x' * pad + body + '</html>').encode()


def suburban_page(trips, pad=0):
    seg, voy = {}, {}
    for n, (dep, arr, extra) in enumerate(trips):
        seg[f's{n}'] = {'departureDateTime': dep, 'arrivalDateTime': arr, 'departureGeoPointId': 1, 'arrivalGeoPointId': 2,
                        'vehicleId': extra.get('vehicle', 'v1'), 'voyageNumber': f'n{n}'}
        voy[f'n{n}'] = {'number': str(6000 + n), 'finalArrivalId': extra.get('final', 2),
                        'platformDeparture': extra.get('platform', {}), 'stops': []}
    data = {'abCampaignsData': {'segments': {'ложный': 'след'}}, 'serverSearchData': {'dictionary': {
        'avia': {'points': None, 'vehicles': None, 'voyages': None}, 'bus': {'points': {}, 'voyages': {}},
        'common': {'segments': seg, 'transfers': None},
        'etrain': {'points': {'1': {'id': 1, 'name': {'nominative': 'Мытищи', 'genitive': 'Мытищ'}},
                              '2': {'id': 2, 'name': {'nominative': 'Москва Ярославская', 'genitive': 'Москвы Ярославской'}},
                              '3': {'id': 3, 'name': {'nominative': 'Усово', 'genitive': 'Усова'}}},
                   'vehicles': {'v1': {'code': 'simple', 'name': 'Электричка'}, 'v2': {'code': 'ivolga', 'name': 'Иволга'}},
                   'voyages': voy}}}}
    return page(json.dumps(data, ensure_ascii=False, separators=(',', ':')), pad)


class Web:
    """Подставная сеть: список пар «кусок адреса — ответ»."""

    def __init__(self, *rules):
        self.rules, self.seen = rules, []

    def __call__(self, method, url, headers, body):
        plain = urllib.parse.unquote(url)
        self.seen.append((method, plain, headers, body))
        for part, answer in self.rules:
            if part in plain:
                if callable(answer):
                    answer = answer(plain, headers, body)
                if isinstance(answer, Exception):
                    raise answer
                status, data = answer if isinstance(answer, tuple) else (200, answer)
                return status, data if isinstance(data, bytes) else json.dumps(data, ensure_ascii=False).encode(), url
        raise RuntimeError('нет ответа для ' + plain)

    def count(self, part):
        return sum(part in u for _, u, _, _ in self.seen)


STATIONS = ('station/suggest.php', lambda u, h, b: [
    x for x in ({'value': '46707-msk', 'label': 'Мытищи (Яросл. напр.)'}, {'value': '20000-msk', 'label': 'Москва (все вокзалы)'},
                {'value': '45807-msk', 'label': 'Москва Ярославская'}, {'value': '1901-spb', 'label': 'Новый Петергоф (Балтийское напр.)'},
                {'value': '101-spb', 'label': 'Санкт-Петербург-Балт.'})
    if norm(x['label']).startswith(norm(u.split('name=')[1]))])
ROUTES = [{'name': 'Домой', 'from': 'Мытищи', 'to': 'Москва Ярославская'}]
TRIPS = [('2026-12-26T21:40:00+03:00', '2026-12-26T22:10:00+03:00', {}),
         ('2026-12-26T22:12:30+03:00', '2026-12-26T22:42:00+03:00', {'vehicle': 'v2', 'platform': {'platformNumber': '', 'comment': 'обычно пл. 3 путь 5'}}),
         ('2026-12-26T22:30:00+03:00', '2026-12-26T23:00:00+03:00', {'final': 3}),
         ('2026-12-27T00:14:00+03:00', '2026-12-27T00:44:00+03:00', {})]


def make(web, settings=None, now=NOW, **kw):
    return Plugin({'routes': ROUTES, **(settings or {})}, web=web, clock=lambda: now * 1000, **kw)


class Suburban(unittest.TestCase):
    def test_next_train_at_every_alignment(self):
        for pad in range(3):
            p = make(Web(STATIONS, ('rasp.php', suburban_page(TRIPS, 70000 + pad))))
            self.assertEqual(p.say('Когда ближайшая электричка?'),
                             'Ближайшая электричка Мытищи — Москва Ярославская в 22:12, через 13 минут, прибывает в 22:42, '
                             'Иволга, обычно платформа 3 путь 5. Потом в 22:30 и 00:14.')

    def test_long_page_is_joined_without_loss(self):
        trips = [(f'2026-12-26T{22 + m // 60:02}:{m % 60:02}:00+03:00', '2026-12-26T23:59:00+03:00', {}) for m in range(1, 110)] * 6
        p = make(Web(STATIONS, ('rasp.php', suburban_page(trips, 1))))
        self.assertIn('Ещё 642', p.tool('suburban_trains'))

    def test_walk_last_and_named_routes(self):
        web = Web(STATIONS, ('rasp.php', suburban_page(TRIPS)))
        p = make(web, {'walk': 20})
        self.assertIn('в 22:30, через 30 минут', p.say('электричка домой'))
        self.assertIn('Последняя электричка Мытищи — Москва Ярославская в 00:14', p.say('последняя электричка'))
        self.assertEqual(web.count('rasp.php'), 1, 'повторный вопрос берёт страницу из памяти')

    def test_spoken_cases_and_petersburg_address(self):
        web = Web(STATIONS, ('rasp.php', suburban_page(TRIPS)))
        p = make(web)
        self.assertIn('Мытищи — Москва в 22:12', p.say('электричка из мытищ в москву'))
        p.tool('suburban_trains', **{'from': 'Новый Петергоф', 'to': 'Санкт-Петербург-Балт.'})
        self.assertEqual(web.count('/spb/rasp.php?st1=1901-spb&st2=101-spb'), 1)
        self.assertEqual(web.count('/rasp.php?st1=46707&st2=20000'), 1)

    def test_foreign_phrases_go_to_model(self):
        p = make(Web(STATIONS))
        for phrase in ('переведи слово электричка', 'электричка сошла с рельсов', 'сколько стоит электричка', 'выведи погоду на табло',
                       'автобус', 'табло', 'расскажи про автобусы', 'какая погода', 'электричка от горшка до вершка'):
            self.assertIsNone(p.say(phrase), phrase)

    def test_fast_answers_can_be_turned_off(self):
        self.assertIsNone(make(Web(), {'fast': False}).say('ближайшая электричка'))

    def test_tomorrow_needs_yandex_key(self):
        self.assertIn('ключ', make(Web(STATIONS)).say('первая электричка завтра'))

    def test_broken_connection_is_retried(self):
        answers = [RuntimeError('обрыв'), suburban_page(TRIPS)]
        p = make(Web(STATIONS, ('rasp.php', lambda *a: answers.pop(0))))
        self.assertIn('в 22:12', p.say('ближайшая электричка'))
        p = make(Web(STATIONS, ('rasp.php', RuntimeError('обрыв'))))
        self.assertEqual(p.say('ближайшая электричка'), 'Туту: нет связи.')

    def test_changed_page_is_reported(self):
        p = make(Web(STATIONS, ('rasp.php', page('новый дизайн'))))
        self.assertIn('Туту изменил страницу', p.say('ближайшая электричка'))


def yandex_segment(dep, arr, number, **extra):
    return {'departure': dep, 'arrival': arr, 'from': {'title': 'Мытищи'}, 'to': {'title': 'Москва Ярославская'},
            'departure_platform': '', 'departure_terminal': None,
            'thread': {'number': number, 'title': 'А — Б', 'carrier': {'title': 'ЦППК'},
                       'transport_subtype': {'title': 'Пригородный поезд', 'code': 'suburban'}}, **extra}


class Yandex(unittest.TestCase):
    SUGGEST = ('suggests.rasp.yandex.net', lambda u, h, b: [None, [['s1' if 'ытищ' in u else 's2', 'Мытищи' if 'ытищ' in u else 'Москва Ярославская', '', '']]])

    def test_tomorrow(self):
        web = Web(self.SUGGEST, ('/v3.0/search', {'pagination': {'total': 1}, 'segments': [
            yandex_segment('2026-12-27T05:10:00+03:00', '2026-12-27T05:40:00+03:00', '6001')]}))
        p = make(web, {'yandex_key': 'k-1'})
        self.assertIn('Первая электричка Мытищи — Москва Ярославская завтра в 05:10', p.say('первая электричка завтра'))
        call = next(x for x in web.seen if '/search' in x[1])
        self.assertIn('from=s1&to=s2&date=2026-12-27', call[1])
        self.assertEqual(call[2]['Authorization'], 'k-1')
        self.assertNotIn('k-1', call[1], 'ключ не должен попадать в адрес')

    def test_bad_key(self):
        web = Web(self.SUGGEST, ('/v3.0/search', (400, {'error': {'text': 'Не указан ключ'}})))
        self.assertIn('не приняли ключ', make(web, {'yandex_key': 'x'}).say('электричка завтра'))

    def test_flights_between_cities(self):
        web = Web(self.SUGGEST, ('/v3.0/search', {'pagination': {'total': 1}, 'segments': [
            yandex_segment('2026-12-28T09:00:00+03:00', '2026-12-28T14:00:00+05:00', 'SU 1400', departure_terminal='B')]}))
        text = make(web, {'yandex_key': 'k'}).tool('flight_schedule', **{'from': 'Москва', 'to': 'Екатеринбург', 'date': 'понедельник'})
        self.assertIn('09:00 SU 1400 ЦППК', text)
        self.assertIn('прилёт в 14:00, в пути 3 часа', text)
        self.assertIn('Источник: Яндекс Расписания', text)


class Trains(unittest.TestCase):
    CITY = ('railway_simple', lambda u, h, b: [{'id': '2000000', 'value': 'Москва'}] if 'оскв' in u else [{'id': '2060615', 'value': 'Казань'}])

    def data(self):
        def route(dep, arr, hash_, dates, price):
            return {'segments': [{'departure': {'departureGeoId': 1, 'departureDateTime': dep}, 'arrival': {'arrivalGeoId': 2, 'arrivalDateTime': arr},
                                  'trainHash': hash_, 'minPrice': {'amount': price}}], 'calendar': dates}
        both = ['2026-12-27', '2026-12-28']
        name = lambda x: {'name': {'nominative': x}, 'tzName': 'Europe/Moscow'}
        return page(json.dumps({'pageData': {'routes': [
            route('2026-12-26T21:20:00.000Z', '2026-12-27T10:27:00.000Z', 'h1', both, 191730),
            route('2026-12-26T21:20:00.000Z', '2026-12-27T10:27:00.000Z', 'h1', ['2026-12-28'], None),
            route('2026-12-27T17:40:00.000Z', '2026-12-28T05:00:00.000Z', 'h2', ['2026-12-27'], 0)],
            'dictionary': {'stations': {'1': name('Москва Казанская'), '2': name('Казань Пасс')},
                           'trains': {'h1': {'humanNumber': '130Х', 'name': ''}, 'h2': {'humanNumber': '002Й', 'name': 'Премиум'}}}}},
            ensure_ascii=False, separators=(',', ':')))

    def test_dates_from_calendar(self):
        p = make(Web(self.CITY, ('rasp_d.php', self.data())))
        text = p.tool('long_distance_trains', **{'from': 'Москва', 'to': 'Казань', 'date': 'завтра'})
        self.assertIn('Всего 2', text)
        self.assertIn('00:20 поезд 130Х, Москва Казанская — Казань Пасс, прибытие в 13:27, в пути 13 часов 7 минут, билеты от 1917 рублей', text)
        self.assertIn('20:40 поезд 002Й «Премиум», Москва Казанская — Казань Пасс, прибытие послезавтра в 08:00, в пути 11 часов 20 минут\n', text)
        text = p.tool('long_distance_trains', **{'from': 'Москва', 'to': 'Казань', 'date': '2026-12-28'})
        self.assertIn('Всего 1', text)
        self.assertNotIn('билеты', text, 'цена относится только к своей дате')

    def test_nearest_day(self):
        p = make(Web(self.CITY, ('rasp_d.php', self.data())))
        self.assertIn('Ближайший день, когда они идут: завтра', p.tool('long_distance_trains', **{'from': 'Москва', 'to': 'Казань'}))


class Buses(unittest.TestCase):
    def offers(self):
        def offer(num, ts, days, mode='exactWeekdays'):
            at = lambda t: {'timestamp': t, 'timezoneOffset': 'UTC+0300'}
            return {'runNumber': num, 'carrierName': 'МПП', 'departureDateTime': at(ts), 'arrivalDateTime': at(ts + 10800),
                    'departurePoint': 10, 'arrivalPoint': 11, 'price': {'value': 1380}, 'activeDays': days,
                    'activeDaysData': {'mode': mode, 'params': {}}}
        base = calendar.timegm((2026, 12, 23, 5, 0, 0))  # среда, 08:00 в Москве
        stop = lambda i, n: {'id': i, 'geoPointId': 5, 'names': [{'langCode': 'ru_RU', 'name': n}, {'langCode': 'ru@translit', 'name': 'x'}]}
        acts = [{'type': 'schedule/setScheduleOffers', 'payload': [offer('1', base, 127, 'daily'), offer('2', base + 3600, 36), offer('3', base + 7200, 64), offer('4', base + 9000, 0, 'unknown')]},
                {'type': 'root/addReferences', 'payload': {'countries': [], 'busStops': [stop(9, 'Лишняя'), stop(10, 'Гостиница "Дон"'), stop(11, 'Автовокзал')]}}]
        return page(json.dumps(acts, ensure_ascii=False, separators=(',', ':')))

    def test_weekdays(self):
        web = Web(('bus.tutu.ru', self.offers()))
        text = make(web).tool('intercity_buses', **{'from': 'Москва', 'to': 'Ростов-на-Дону', 'date': 'завтра'})  # воскресенье
        self.assertIn('08:00 рейс 1, МПП, от: Гостиница "Дон", до: Автовокзал, прибытие в 11:00, в пути 3 часа, билет 1380 рублей', text)
        self.assertNotIn('рейс 2', text)
        self.assertIn('10:00 рейс 3', text)
        self.assertIn('10:30 рейс 4, МПП, от: Гостиница "Дон", до: Автовокзал, прибытие в 13:30, в пути 3 часа, билет 1380 рублей, ходит не каждый день', text)
        self.assertEqual(web.count('расписание_автобусов/Москва/Ростов-на-Дону/'), 1)

    def test_no_route(self):
        self.assertIn('не вижу', make(Web(('bus.tutu.ru', (404, b'')))).tool('intercity_buses', **{'from': 'Москва', 'to': 'Хабаровск'}))

    # Ответ 2ГИС собран по образцу из документации /public_transport/2.0.
    GIS = [{'pedestrian': True, 'movements': [], 'total_duration': 900},
           {'pedestrian': False, 'total_duration': 2778, 'schedules': [
               {'period': 4294967295, 'precise_time': '22:06', 'start_time_utc': NOW + 360, 'type': 'precise'},
               {'period': 4294967295, 'precise_time': '22:12', 'start_time_utc': NOW + 720, 'type': 'precise'}],
            'movements': [{'type': 'walkway', 'waypoint': {'name': 'Старт'}},
                          {'type': 'passage', 'waypoint': {'name': 'Покрышкина'}, 'routes': [
                              {'names': ['6'], 'subtype': 'bus', 'subtype_name': 'автобус'},
                              {'names': ['8'], 'subtype': 'trolleybus', 'subtype_name': 'троллейбус'}]}]},
           {'pedestrian': False, 'total_duration': 1528, 'schedules': [{'period': 5, 'precise_time': '', 'start_time_utc': NOW + 60, 'type': 'periodic'}],
            'movements': [{'type': 'passage', 'waypoint': {'name': 'Рынок'}, 'routes': [{'names': ['24к'], 'subtype': 'bus', 'subtype_name': 'автобус'}]}]}]
    # Чего в городе нет, 2ГИС подменяет самим городом: так на Станции получилось «Москва — Москва».
    KNOWN = {'Москва': (55.7, 37.6), 'Москва, Дом': (55.1, 82.9), 'Москва, Метро': (55.2, 82.8), 'Уваровка': (55.5, 35.61), 'Бородино': (55.54, 35.82),
             'площадь Бородина': (55.55, 35.83), 'Лесная': (55.51, 35.62)}
    TOWNS = {'площадь Бородина': 'Бородино', 'Лесная': 'Уваровка'}

    def place(url, headers, body, known=KNOWN, towns=TOWNS):
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)['q'][0]
        q = q if q in known else 'Москва' if q.startswith('Москва, ') else None
        if not q:
            return 200, {'meta': {'code': 404, 'error': {'type': 'itemNotFound'}}}
        div = [{'type': 'region', 'name': 'Московская область'}, {'type': 'settlement', 'name': towns[q]}] if q in towns else []
        return 200, {'meta': {'code': 200}, 'result': {'items': [
            {'name': q.split(', ')[-1], 'point': dict(zip(('lat', 'lon'), known[q])), 'adm_div': div}]}}

    PLACE = ('3.0/items', place)
    NO_TUTU = ('bus.tutu.ru', (404, b''))
    MINE = {'gis_key': 'g-key', 'buses': [{'name': 'до метро', 'from': 'Дом', 'to': 'Метро'}]}

    def test_city(self):
        web = Web(self.NO_TUTU, self.PLACE, ('public_transport/2.0', self.GIS))
        p = make(web, self.MINE)
        self.assertEqual(p.say('Когда ближайший автобус?'),
                         'До «Метро»: автобус 6 или троллейбус 8, остановка «Покрышкина», отправление в 22:06, 22:12, весь путь 46 минут. '
                         'автобус 24к, остановка «Рынок», ходит примерно раз в 5 минут, весь путь 25 минут.')
        method, _, _, body = next(x for x in web.seen if 'public_transport' in x[1])
        sent = json.loads(body)
        self.assertEqual((method, sent['source']['point'], sent['enable_schedule']), ('POST', {'lat': 55.1, 'lon': 82.9}, True))
        self.assertEqual(web.count('q=Москва, Дом'), 1)
        self.assertIn('автобус 24к', p.tool('city_buses', number='24К'))
        self.assertNotIn('Покрышкина', p.tool('city_buses', number='24К'))

    def test_city_errors(self):
        self.assertIn('нужен ключ 2ГИС', make(Web(self.NO_TUTU)).tool('city_buses', **{'from': 'Дом', 'to': 'Метро'}))
        self.assertIn('не принял ключ', make(Web(self.NO_TUTU, ('3.0/items', (403, {'meta': {'code': 403}}))), self.MINE).say('автобус до метро'))
        self.assertIn('не вижу', make(Web(self.NO_TUTU, self.PLACE, ('public_transport/2.0', (204, b''))), self.MINE).say('ближайший автобус'))

    # Рейсы как у Туту на странице «Уваровка — Бородино»: 10 и 11 — остановки пассажира, 12 — конец маршрута.
    def village(self, approximate=True):
        def offer(num, hour, minute, ride, end=11, late=0):
            ts = calendar.timegm((2026, 12, 23, hour, minute, 0)) - 10800
            at = lambda x: {'timestamp': x, 'timezoneOffset': 'UTC+0300'}
            stop = lambda i, x: {'busStopId': i, 'departureTime': at(x), 'arrivalTime': None}
            return {'runNumber': num, 'carrierName': 'МПП', 'departureDateTime': at(ts), 'arrivalDateTime': at(ts + ride * 60 + late),
                    'departurePoint': 10 if end == 11 else 9, 'arrivalPoint': end, 'price': {'value': 631}, 'approximatedPrice': approximate,
                    'duration': ride, 'activeDays': 127, 'activeDaysData': {'mode': 'exactWeekdays'},
                    'stops': [stop(10, ts), stop(11, ts + ride * 60)]}
        stop = lambda i, n: {'id': i, 'names': [{'langCode': 'ru_RU', 'name': n}]}
        acts = [{'type': 'schedule/setScheduleOffers', 'payload': [offer('012', 0, 6, 15, late=86400), offer('012', 22, 17, 18), offer('388', 22, 40, 13, end=12),
                                                                   offer('012', 23, 5, 17)]},
                {'type': 'root/addReferences', 'payload': {'busStops': [stop(9, 'Можайск'), stop(10, 'ст.Уваровка'), stop(11, 'Бородино'), stop(12, 'Гагарин')]}}]
        return page(json.dumps(acts, ensure_ascii=False, separators=(',', ':')))

    HOME = {'gis_key': 'g-key', 'buses': [{'name': 'в деревню', 'from': 'станция Уваровка', 'to': 'Бородино'}]}

    def tutu(self, **kw):
        return ('расписание_автобусов/Уваровка/Бородино/', self.village(**kw))

    def test_villages_without_gis(self):
        web = Web(self.tutu(), self.NO_TUTU)
        for settings in (self.HOME, {**self.HOME, 'gis_key': ''}):
            p = make(web, settings)
            self.assertEqual(p.say('Когда ближайший автобус?'), 'Ближайший автобус Уваровка — Бородино в 22:17, через 17 минут, рейс 012, '
                             'прибывает в 22:35. Потом в 22:40 и 23:05.')
        text = p.tool('city_buses', **{'from': 'Уваровка', 'to': 'Бородино'})
        self.assertIn('22:17 рейс 012, МПП, от: ст.Уваровка, до: Бородино, прибытие в 22:35, в пути 18 минут\n', text)
        self.assertIn('22:40 рейс 388, МПП, от: ст.Уваровка, до: Бородино, прибытие в 22:53, в пути 13 минут, конечная: Гагарин\n', text)
        self.assertNotIn('Можайск', text, 'начало маршрута — не остановка посадки')
        self.assertNotIn('22:17', p.tool('city_buses', number='388'))
        self.assertEqual(web.count('2gis.com'), 0)

    def test_village_after_midnight_and_price(self):
        p = make(Web(self.tutu(approximate=False)))
        text = p.tool('intercity_buses', **{'from': 'Уваровка', 'to': 'Бородино', 'date': 'завтра'})
        self.assertIn('00:06 рейс 012, МПП, от: ст.Уваровка, до: Бородино, прибытие в 00:21, в пути 15 минут, билет 631 рубль', text)
        self.assertNotIn('билет', make(Web(self.tutu())).tool('intercity_buses', **{'from': 'Уваровка', 'to': 'Бородино'}))
        late = make(Web(self.tutu()), self.HOME, now=NOW + 5400)  # 23:30, сегодня автобусов уже нет
        self.assertIn('завтра в 00:06, рейс 012, прибывает в 00:21. Потом в 22:17', late.say('ближайший автобус'))

    def test_place_outside_the_city(self):
        web = Web(self.NO_TUTU, self.PLACE, ('public_transport/2.0', self.GIS))
        store = {'places': json.dumps({'gp:москва уваровка': {'lat': 55.7, 'lon': 37.6, 'name': 'Москва'}}, ensure_ascii=False)}
        text = make(web, self.HOME, store=store).tool('city_buses', **{'from': 'Уваровка', 'to': 'Бородино'})
        self.assertIn('Городской транспорт Уваровка — Бородино', text)
        sent = json.loads(next(x for x in web.seen if 'public_transport' in x[1])[3])
        self.assertEqual((sent['source']['point']['lat'], sent['target']['point']['lat']), (55.5, 55.54))
        self.assertEqual(web.count('q=Уваровка&location=37.6,55.7'), 1, 'место за городом ищем рядом с ним')
        self.assertIn('не нашёл «Породино»', make(web, self.HOME).tool('city_buses', **{'from': 'Породино'}))

    def test_square_in_a_village(self):
        for answer in ((204, b''), (422, {'error': 'x'})):
            web = Web(self.tutu(), self.NO_TUTU, self.PLACE, ('public_transport/2.0', answer))
            text = make(web, self.HOME).tool('city_buses', **{'from': 'Лесная', 'to': 'площадь Бородина'})
            self.assertIn('Автобусы Уваровка — Бородино, сегодня. Всего 3', text)
        text = make(Web(self.NO_TUTU, self.PLACE, ('public_transport/2.0', (422, {'error': 'x'}))), self.MINE).say('ближайший автобус')
        self.assertEqual(text, '2ГИС не смог построить такой маршрут, назовите места точнее.')

    # На Станции вместо площади за городом 2ГИС подсунул московскую улицу с похожим именем.
    def test_lookalike_is_not_a_place(self):
        def known(url, headers, body):
            q = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)['q'][0]
            name, x = ('улица Бородавкина', 1) if 'Бородин' in q else ('Уваровский переулок', 2) if 'Уваровк' in q else ('Казанский вокзал', 3)
            return 200, {'result': {'items': [{'name': name, 'full_address_name': 'Москва, ' + name, 'point': {'lat': 50 + x, 'lon': 30}}]}}
        ways = [('станция Уваровка', 'площадь Бородино'), ('Уваровка первый путь', 'Бородино, площадь'), ('ст.Уваровка', 'площадь Бородина'),
                ('Уваровка', 'деревня Бородино'), ('Станция Уваровка · перрон 1', 'пл. Бородино'), ('ст. Уваровка 1 путь', 'Бородино'),
                ('Уваровка, 1-й путь', 'Бородино'), ('платформа 2 Уваровка', 'Бородино')]
        for a, b in ways:
            for key in ('g-key', ''):
                web = Web(self.tutu(), self.NO_TUTU, ('3.0/items', known), ('public_transport/2.0', self.GIS))
                p = make(web, {'gis_key': key, 'buses': [{'name': '', 'from': a, 'to': b}]})
                self.assertIn('Бородино в 22:17', p.say('Когда ближайший автобус?'), (a, b, key))
                self.assertEqual(web.count('public_transport'), 0)
        web = Web(self.NO_TUTU, ('3.0/items', known), ('public_transport/2.0', self.GIS))
        p = make(web, self.MINE)
        self.assertEqual(p.tool('city_buses', **{'from': 'Казанский вокзал', 'to': 'площадь Бородина'}),
                         '2ГИС не нашёл «площадь Бородина», ближе всего «улица Бородавкина». Назовите место точнее.')

    def test_town_from_gis_when_the_other_place_is_missing(self):
        web = Web(self.tutu(), self.NO_TUTU, self.PLACE)
        p = make(web, {'gis_key': 'g-key', 'buses': [{'name': '', 'from': 'Лесная', 'to': 'Бородина'}]})
        self.assertIn('Уваровка — Бородино в 22:17', p.say('Когда ближайший автобус?'))

    def test_silent_tutu_is_not_asked_again(self):
        for wait, tries in ((7.5, 1), (0.3, 2)):  # молчит до предела — одна попытка, оборвал сразу — две
            clock = [NOW * 1000]
            def silent(*args):
                clock[0] += int(wait * 1000)
                return RuntimeError('таймаут')
            web = Web(('bus.tutu.ru', silent), self.PLACE, ('public_transport/2.0', self.GIS))
            for key, to, reply in (('', 'Бородино', 'Туту: нет связи.'), ('g-key', 'Нигдеево', 'Туту: нет связи.'), ('g-key', 'Бородино', 'автобус 24к')):
                web.seen.clear()
                p = Plugin({'gis_key': key, 'buses': [{'name': '', 'from': 'Уваровка', 'to': to}]}, web=web, clock=lambda: clock[0])
                self.assertIn(reply, p.say('Когда ближайший автобус?'), (wait, key, to))
                self.assertEqual(web.count('bus.tutu.ru'), tries, (wait, key, to))

    def test_address_is_not_a_village(self):
        web = Web(self.NO_TUTU, self.PLACE, ('public_transport/2.0', self.GIS))
        make(web, self.MINE).tool('city_buses', **{'from': 'Ленина 5', 'to': 'Метро'})
        self.assertEqual(web.count('bus.tutu.ru'), 0)

    def test_place_names_are_compared_by_stems(self):
        def answer(name, **more):
            def items(url, headers, body):
                first = 'q=Москва, Дом' in url
                return 200, {'result': {'items': [{'name': 'Дом' if first else name, 'point': {'lat': 55 if first else 56, 'lon': 37}, **more}]}}
            return make(Web(self.NO_TUTU, ('3.0/items', items), ('public_transport/2.0', self.GIS)), self.MINE)
        for ask, name, more in (('МЦД Лобня', 'Лобня', {}), ('больница', 'ГКБ № 1', {'rubrics': [{'name': 'Больницы'}]}), ('Парка Победы', 'Парк Победы', {}),
                                ('Ленина 5', 'Ленина, 5', {}), ('Тула, вокзал', 'Московский вокзал', {'full_address_name': 'Тула, Путейская, 5'}),
                                ('улица Тверская', 'Тверская улица', {}), ('ТЦ Мега Химки', 'МЕГА', {'full_address_name': 'Химки, 8-й микрорайон'})):
            self.assertIn('Дом — ' + name, answer(name, **more).tool('city_buses', **{'from': 'Дом', 'to': ask}), ask)
        for ask, name in (('станция', 'Москва'), ('Тула, театр', 'Тула')):
            self.assertIn('не нашёл', answer(name).tool('city_buses', **{'from': 'Дом', 'to': ask}), ask)

    def test_way_back(self):
        web = Web(self.NO_TUTU, self.PLACE, ('public_transport/2.0', self.GIS))
        self.assertIn('Метро — Дом', make(web, self.MINE).tool('city_buses', **{'from': 'Метро'}))
        self.assertIn('одно место: Дом', make(web, self.MINE).tool('city_buses', **{'from': 'Дом', 'to': 'Дом'}))


def aero(ident, out, est, tz='Europe/Istanbul', **extra):
    return {'ident': 'THY' + ident, 'ident_iata': 'TK' + ident, 'cancelled': False, 'diverted': False, 'scheduled_out': out, 'estimated_out': est,
            'actual_out': None, 'scheduled_off': out, 'actual_off': None, 'scheduled_in': '2026-12-26T23:00:00Z', 'estimated_in': '2026-12-26T23:40:00Z',
            'actual_in': None, 'terminal_origin': None, 'gate_origin': 'F5', 'gate_destination': None, 'terminal_destination': '4', 'baggage_claim': '7',
            'origin': {'code_iata': 'IST', 'city': 'Istanbul', 'timezone': tz}, 'destination': {'code_iata': 'LHR', 'city': 'London', 'timezone': 'Europe/London'}, **extra}


PLACES = ('places2', lambda u, h, b: [
    x for x in ({'type': 'city', 'code': 'LON', 'name': 'Лондон'}, {'type': 'airport', 'code': 'LHR', 'name': 'Хитроу', 'city_name': 'Лондон', 'city_code': 'LON'},
                {'type': 'airport', 'code': 'LGW', 'name': 'Гатвик', 'city_name': 'Лондон', 'city_code': 'LON'},
                {'type': 'airport', 'code': 'IST', 'name': 'Новый', 'city_name': 'Стамбул', 'city_code': 'IST'},
                {'type': 'airport', 'code': 'SVO', 'name': 'Шереметьево', 'city_name': 'Москва', 'city_code': 'MOW'},
                {'type': 'city', 'code': 'KZN', 'name': 'Казань'})
    if any(norm(v).startswith(norm(u.split('term=')[1])) for v in (x['name'], x['code'], x.get('city_name', '')))])


class Air(unittest.TestCase):
    def test_world_board(self):
        web = Web(PLACES, ('scheduled_departures', {'num_pages': 1, 'scheduled_departures': [
            aero('1985', '2026-12-26T19:30:00Z', '2026-12-26T20:15:00Z'), aero('7', '2026-12-26T20:00:00Z', '2026-12-26T20:00:00Z', cancelled=True)]}))
        p = make(web, {'aero_key': 'a-key'})
        text = p.tool('airport_board', airport='Стамбул', direction='departure')
        self.assertIn('Время местное для аэропорта, там сейчас 22:00', text)
        self.assertEqual(web.count('places2'), 1, 'города не переводятся по одному')
        self.assertIn('TK1985 в: London (LHR), по плану 22:30, вылет ожидается в 23:15, позже плана на 45 минут, выход F5', text)
        self.assertIn('TK7 в: London (LHR), по плану 23:00, отменён', text)
        self.assertEqual(next(x for x in web.seen if 'aeroapi' in x[1])[2]['x-apikey'], 'a-key')
        self.assertEqual(json.loads(p.store['aero']), {'month': '2026-12', 'n': 1})

    def test_voice_and_city_filter(self):
        web = Web(PLACES, ('scheduled_departures', {'num_pages': 1, 'scheduled_departures': [
            aero('1985', '2026-12-26T19:30:00Z', '2026-12-26T19:30:00Z'),
            aero('9', '2026-12-26T19:40:00Z', '2026-12-26T19:40:00Z', destination={'code_iata': 'KZN', 'city': 'Kazan', 'timezone': 'Europe/Moscow'})]}))
        p = make(web, {'aero_key': 'k'})
        self.assertIn('TK1985 в: Лондон, по плану 22:30', p.say('табло новый'))
        text = p.tool('airport_board', airport='IST', direction='departure', city='Лондон')
        self.assertIn('TK1985', text)
        self.assertNotIn('TK9', text)

    def test_local_clock_abroad(self):
        web = Web(PLACES, ('scheduled_departures', {'num_pages': 1, 'scheduled_departures': [
            aero('1', '2026-12-26T19:30:00Z', '2026-12-26T19:30:00Z', tz='America/New_York')]}))
        self.assertIn('там сейчас 14:00', make(web, {'aero_key': 'k'}).tool('airport_board', airport='IST', direction='departure'))

    def test_rejected_key_keeps_official_boards(self):
        svo = ('svo.su', {'pagination': {'totalItems': 1}, 'items': [
            {'co': {'code': 'SU'}, 'flt': '10', 't_st': '2026-12-26T22:30:00+03:00', 'vip_status_rus': 'Регистрация идет', 'mar2': {'city': 'Казань'}}]})
        for code, words in ((401, 'не принял ключ'), (403, 'закрыл доступ')):
            web = Web(PLACES, svo, ('aeroapi', (code, {'title': 'x', 'status': code})))
            p = make(web, {'aero_key': 'k'})
            text = p.tool('airport_board', airport='SVO', direction='departure')
            self.assertIn('SU 10 в: Казань', text)
            self.assertIn(words, text)
            self.assertIn('SU 10', p.tool('flight_status', flight='SU10'))
            self.assertIn(words, p.tool('airport_board', airport='IST', direction='departure'))
            self.assertEqual(web.count('aeroapi'), 1, 'после отказа служба не спрашивается заново')
            self.assertEqual(json.loads(p.store['aero'])['n'], 0)
            p.exports['configure'](p.table({}))
            p.tool('airport_board', airport='IST', direction='departure')
            self.assertEqual(web.count('aeroapi'), 2, 'новые настройки — новая попытка')

    def test_copied_key_is_cleaned(self):
        web = Web(PLACES, ('scheduled_departures', {'num_pages': 1, 'scheduled_departures': []}))
        make(web, {'aero_key': ' «aB3-x_9»\u200b\u00a0\n'}).tool('airport_board', airport='IST', direction='departure')
        self.assertEqual(next(x for x in web.seen if 'aeroapi' in x[1])[2]['x-apikey'], 'aB3-x_9')

    def test_one_live_source_only(self):
        # Лицензия FlightAware не даёт смешивать их данные с другими табло.
        web = Web(PLACES, ('scheduled_departures', {'num_pages': 1, 'scheduled_departures': []}))
        make(web, {'aero_key': 'k'}).say('табло шереметьево')
        self.assertEqual((web.count('svo.su'), web.count('/airports/SVO/')), (0, 1))

    def test_monthly_cap(self):
        web = Web(PLACES)
        p = make(web, {'aero_key': 'k', 'aero_limit': 5}, store={'aero': json.dumps({'month': '2026-12', 'n': 5})})
        self.assertIn('Лимит запросов FlightAware', p.tool('airport_board', airport='IST', direction='arrival'))
        self.assertEqual(web.count('aeroapi'), 0)

    def test_flight_in_the_air(self):
        web = Web(PLACES, ('/flights/TK1985', {'num_pages': 1, 'flights': [
            aero('1985', '2026-12-27T18:00:00Z', '2026-12-27T18:00:00Z', scheduled_in='2026-12-27T22:00:00Z', estimated_in='2026-12-27T22:00:00Z'),
            aero('1985', '2026-12-26T18:00:00Z', '2026-12-26T18:05:00Z', actual_out='2026-12-26T18:05:00Z', actual_off='2026-12-26T18:20:00Z')]}))
        text = make(web, {'aero_key': 'k'}).tool('flight_status', flight='tk 1985')
        self.assertIn('вылет сегодня', text)
        self.assertIn('вылетел в 21:05', text)
        self.assertIn('из: Istanbul (IST), по плану 23:00, в полёте, прилёт ожидается в 23:40, позже плана на 40 минут, терминал 4, багажная лента 7', text)

    def test_sheremetyevo(self):
        def item(num, st, et=None, at=None, status='', main='', city='Казань'):
            t = lambda x: x and f'2026-12-26T{x}:00+03:00'
            return {'co': {'code': 'SU', 'name': 'Аэрофлот'}, 'flt': num, 't_st': t(st), 't_et': t(et), 't_at': t(at), 'vip_status_rus': status,
                    'main_flight': main, 'term': 'B', 'gate_id': '111', 'mar2': {'city': city, 'iata': 'KZN'}, 'mar1': {'city': 'Москва'}}
        items = [item('1278', '22:10', '22:55', status='Регистрация идет'), item('5001', '22:10', status='', main='77'),
                 item('1334', '21:50', at='21:58', status='В полете', city='Архангельск')]
        p = make(Web(PLACES, ('svo.su', {'pagination': {'totalItems': 3}, 'items': items})))
        self.assertEqual(p.say('Табло Шереметьево'), 'Шереметьево, вылет. SU 1278 в: Казань, по плану 22:10, регистрация идет, вылет ожидается в 22:55, '
                                                     'позже плана на 45 минут, терминал B, выход 111.')
        self.assertIn('Архангельск, по плану 21:50, в полете, вылетел в 21:58', p.tool('flight_status', flight='су 1334'))
        self.assertNotIn('Архангельск', p.tool('airport_board', airport='SVO', direction='departure', city='Казань'))

    def test_without_keys(self):
        p = make(Web(PLACES))
        self.assertIn('FlightAware', p.tool('airport_board', airport='Казань', direction='departure'))
        self.assertIn('Хитроу (LHR), Гатвик (LGW)', p.tool('airport_board', airport='Лондон', direction='departure'))


class Time(unittest.TestCase):
    def offset(self, tz, moment):
        """Сдвиг пояса видно по часу в ответе: рейс ровно в полночь по Гринвичу."""
        y, m, d = moment
        t = calendar.timegm((y, m, d, 0, 0, 0))
        web = Web(PLACES, ('scheduled_departures', {'num_pages': 1, 'scheduled_departures': [
            aero('1', f'{y}-{m:02}-{d:02}T00:00:00Z', f'{y}-{m:02}-{d:02}T00:00:00Z', tz=tz)]}))
        text = make(web, {'aero_key': 'k'}, now=t - 600).tool('airport_board', airport='IST', direction='departure')
        return text.split('по плану ')[1].split(', ')[0]

    def test_zones_match_reference(self):
        import datetime
        import zoneinfo
        days = [(2026, 1, 15), (2026, 3, 8), (2026, 3, 9), (2026, 3, 29), (2026, 3, 30), (2026, 4, 5), (2026, 4, 25), (2026, 7, 1),
                (2026, 10, 4), (2026, 10, 5), (2026, 10, 25), (2026, 10, 26), (2026, 10, 31), (2026, 11, 1), (2026, 11, 2), (2027, 3, 28)]
        for tz in ('Europe/Moscow', 'Europe/London', 'Europe/Berlin', 'Europe/Helsinki', 'America/New_York', 'America/Los_Angeles', 'Africa/Cairo',
                   'Asia/Jerusalem', 'Asia/Dubai', 'Asia/Bangkok', 'Asia/Almaty', 'Asia/Kolkata', 'Asia/Tokyo', 'Australia/Sydney', 'Pacific/Auckland',
                   'America/Mexico_City', 'Asia/Kamchatka'):
            for day in days:
                want = datetime.datetime(*day, tzinfo=datetime.timezone.utc).astimezone(zoneinfo.ZoneInfo(tz)).strftime('%H:%M')
                self.assertEqual(self.offset(tz, day), want, (tz, day))

    def test_unknown_zone_is_named_honestly(self):
        self.assertIn('по Гринвичу', self.offset('Antarctica/Troll', (2026, 7, 1)))


class Manifest(unittest.TestCase):
    def test_contract(self):
        p = make(Web())
        core = {'smart_home', 'play_music', 'music_control', 'alice_command', 'recall_conversation', 'edit_memory', 'switch_profile',
                'review_current_wake', 'home_assistant', 'xiaomi_home', 'smart_life'}
        self.assertFalse(core & set(p.tools))
        self.assertEqual(len(p.tools), 7)
        for t in p.tools.values():
            self.assertEqual(t['parameters']['type'], 'object')
        self.assertLess((sys.modules['stand'].ROOT / 'main.lua').stat().st_size, 512 * 1024)
        self.assertTrue(set(MANIFEST['permissions']) >= {'tools', 'commands', 'network', 'storage'})
        self.assertEqual(MANIFEST['name'], 'Джарвис.Расписания')

    def test_panel_button(self):
        p = make(Web(STATIONS, ('rasp.php', suburban_page(TRIPS))))
        self.assertIn('в 22:12', p.exports['panel_action'](p.table({'action': 'check'}))['message'])
        self.assertTrue(any('Яндекс: без ключа' in x for x in (p.exports['configure'](p.table({})), p.log)[1]))


if __name__ == '__main__':
    unittest.main()
