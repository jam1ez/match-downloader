import json, os, sys, tempfile, threading, time, unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
if 'jobs' not in sys.modules:
    _TMP = tempfile.TemporaryDirectory()
    os.environ.setdefault('MATCH_DOWNLOADER_DATA', _TMP.name + '/library')
import jobs, server
from scouting import Scouting


class ScoutingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(('127.0.0.1', 0), server.Handler)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = 'http://127.0.0.1:' + str(cls.server.server_port)

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        p1 = patch('scouting.fetch_remote', return_value={})
        p2 = patch('scouting.probe_recording', side_effect=ValueError('No recording probe fixture'))
        p3 = patch('scouting.search_recordings', return_value=[])
        p1.start()
        p2.start()
        p3.start()
        self.addCleanup(p1.stop)
        self.addCleanup(p2.stop)
        self.addCleanup(p3.stop)

    def post(self, path, data, token=None):
        headers = {'Content-Type': 'application/json'}
        headers['X-Scout-Token'] = jobs.TOKEN if token is None else token
        req = Request(self.base + path, data=json.dumps(data).encode(), headers=headers)
        with urlopen(req) as r:
            return json.load(r)

    def test_events_key_is_used_by_scouting_and_can_be_cleared(self):
        with patch.object(server, 'configured_vex_key', ''), patch.object(server, 'EVENT_API_KEY', ''), patch.object(server, 'LEGACY_EVENT_API_KEY', 'fixture-legacy'):
            with self.assertRaises(HTTPError) as denied:
                self.post('/api/events/api-key', {'key': 'fixture-key'}, token='wrong')
            self.assertEqual(denied.exception.code, 403)
            self.assertEqual(self.post('/api/events/api-key', {'key': 'fixture-key'}), {'ok': True})
            with patch.object(server.SCOUTING, 'team_events', return_value={}) as lookup:
                self.post('/api/scouting/team-events', {'number': '10F', 'program': 'V5RC'})
                self.assertEqual(lookup.call_args.args[-1], 'fixture-key')
                self.post('/api/events/api-key', {'key': ''})
                self.post('/api/scouting/team-events', {'number': '10F', 'program': 'V5RC'})
                self.assertEqual(lookup.call_args.args[-1], 'fixture-legacy')

    def test_quick_scout_scopes_teams_and_bounds_schedule_requests(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            plan = store.save_plan({'name': 'Quick scope', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F', 'providerId': 11}, {'number': '222A', 'providerId': 22}],
                                    'starredTeams': ['10F'], 'viewingBudgetMinutes': 3})
            candidates = [
                {'sku': f'RE-V5RC-26-{id}', 'id': id, 'name': f'Event {id}', 'start': f'2026-10-{id - 9300:02}T09:00:00Z',
                 'program': {'id': 1}, 'season': {'id': 204}, 'divisions': [{'id': 1, 'name': 'Main'}]}
                for id in range(9301, 9311)
            ]
            calls = []
            def lookup(path, query, token=''):
                if path == 'events':
                    self.assertEqual(query['team[]'], [11])
                    return {'data': candidates}
                self.assertTrue(path.endswith('/matches'))
                calls.append(path)
                return {'data': [{'id': 5, 'name': 'Q1', 'scored': True, 'timestamp': 30,
                                  'livestreamLink': 'https://vimeo.com/123',
                                  'alliances': [{'color': 'red', 'score': 50, 'teams': [{'team': {'name': '10F'}}]}]}]}
            with patch.object(events, 're_get', side_effect=lookup):
                snap = store.start_discovery(plan['id'], events, mode='starred', synchronous=True)
            self.assertEqual(snap['status'], 'complete')
            self.assertEqual(snap['scanTeamCount'], 1)
            self.assertGreaterEqual(len(calls), 1)
            self.assertLessEqual(len(calls), 4)
            with patch.object(events, 're_get', side_effect=AssertionError('all gaps have footage')):
                next_snap = store.start_discovery(plan['id'], events, mode='gaps', saved_teams=['222A'], synchronous=True)
            self.assertEqual(next_snap['scanTeamCount'], 0)
            self.assertEqual(next_snap['events'], snap['events'])

    def test_incremental_keeps_recent_results_and_fetches_a_new_event(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            plan = store.save_plan({'name': 'Incremental', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F', 'providerId': 11}]})
            rows = [{'sku': f'RE-V5RC-26-{id}', 'id': id, 'name': f'Fixture {id}',
                     'start': '2026-10-16T09:00:00Z', 'end': '2026-10-16T16:00:00Z',
                     'program': {'id': 1}, 'season': {'id': 204}, 'divisions': [{'id': 1, 'name': 'Main'}]}
                    for id in (9320, 9321)]
            calls = []
            new_event = False
            def lookup(path, query, token=''):
                if path == 'events':
                    return {'data': rows if new_event else rows[:1]}
                calls.append(path)
                return {'data': [{'id': 5, 'name': 'Q1', 'scored': True, 'timestamp': 30,
                                  'livestreamLink': 'https://vimeo.com/123',
                                  'alliances': [{'color': 'red', 'score': 50, 'teams': [{'team': {'name': '10F'}}]}]}]}
            with patch.object(events, 're_get', side_effect=lookup):
                initial = store.start_discovery(plan['id'], events, synchronous=True)
                new_event = True
                calls.clear()
                refreshed = store.start_discovery(plan['id'], events, mode='incremental', synchronous=True)
            self.assertEqual(calls, ['events/9321/divisions/1/matches'])
            self.assertEqual(refreshed['events'][0], initial['events'][0])
            self.assertEqual(len(refreshed['events']), 2)

    def test_finished_replay_evidence_is_reused_for_different_rosters(self):
        from events import Events, normalize
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            sku = 'RE-V5RC-26-9330'
            meta = {'name': 'Fixture', 'start': '2026-10-16T09:00:00Z', 'end': '2026-10-16T16:00:00Z'}
            raw = [normalize({'id': i, 'name': f'Q{i}', 'scored': True, 'timestamp': 30,
                              'livestreamLink': 'https://vimeo.com/123',
                              'alliances': [{'color': 'red', 'score': 50, 'teams': [{'team': {'name': team}}]}]})
                   for i, team in enumerate(('10F', '222A'), 1)]
            first = store._build_event_entry(sku, meta, raw, {'10F'}, 'remote', False, events)
            with patch('scouting.run_auto_time', side_effect=AssertionError('reuse successful replay evidence')):
                second = store._build_event_entry(sku, meta, raw, {'222A'}, 'cache', False, events)
            self.assertEqual(first['replayChecked'], second['replayChecked'])
            self.assertEqual(second['playedOpponents'], ['222A'])
            self.assertEqual(second['readyMatchCount'], 1)

    def test_scouting_can_add_a_recording_to_a_locally_saved_event(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            sku = 'RE-V5RC-26-9111'
            plan = store.save_plan({'name': 'Local recording', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F'}]})
            events.write(sku, {
                'sku': sku, 'divisions': [{'id': '1', 'name': 'Main'}],
                'matches': [{'key': '1:1', 'divisionId': '1', 'label': 'Q1', 'scored': True,
                             'started': '2026-11-22T10:00:00Z', 'teams': ['10F']}],
            })
            snapshot = store.save_scouting_recording(plan['id'], sku, {
                'url': 'https://vimeo.com/123', 'date': '2026-11-22', 'divisionId': '1',
                'syncMode': 'anchor', 'anchorKey': '1:1', 'anchorPosition': 70,
            }, events)
            saved_stream = events.read(sku)['streams'][0]
            self.assertEqual(store._read_override(sku)['streams'][0]['id'], saved_stream['id'])
            self.assertEqual(snapshot['events'][0]['matches'][0]['timestamp'], 70)
            self.assertEqual(store.discovery_status(plan['id'], snapshot['updatedAt']), {'unchanged': True})
            self.assertEqual(store.discovery_status(plan['id'], snapshot['updatedAt'] - 1)['planId'], plan['id'])

    def test_cancelled_scan_keeps_published_schedule_and_cannot_overwrite_new_scan(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            sku = 'RE-V5RC-26-9112'
            plan = store.save_plan({'name': 'Cancel replay scan', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F', 'providerId': 11}]})
            self._override_setup(events,
                [{'id': 9112, 'sku': sku, 'name': 'Fixture', 'start': '2026-11-22T00:00:00Z',
                  'divisions': [{'id': 1, 'name': 'Main'}]}],
                {9112: [{'id': 1, 'name': 'Qualifier 1', 'scored': True,
                         'alliances': [{'color': 'red', 'score': 30, 'teams': [{'team': {'name': '10F'}}]}]}]})
            entered_replay = threading.Event()
            unblock_replay = threading.Event()

            def slow_webcast(*_):
                entered_replay.set()
                unblock_replay.wait(5)
                return {'candidates': []}

            pid = plan['id']
            with patch('scouting.webcast_discover', side_effect=slow_webcast):
                first = store.start_discovery(pid, events)
                worker = store._jobs[pid]['thread']
                try:
                    self.assertTrue(entered_replay.wait(5))
                    running = store.discovery_status(pid)
                    self.assertEqual(running['events'][0]['playedMatchCount'], 1)
                    self.assertEqual(running['events'][0]['replayStatus'], 'not_checked')
                    delta = store.discovery_status(pid, first['updatedAt'], delta=True)['delta']
                    self.assertEqual(delta['eventOrder'], [sku])
                    self.assertEqual(delta['snapshot']['events'], running['events'])
                    stopped = store.cancel_discovery(pid)
                    self.assertEqual(stopped['status'], 'partial')
                    progress = store.discovery_status(pid, running['updatedAt'], delta=True)['delta']
                    self.assertIsNone(progress['eventOrder'])
                    self.assertEqual(progress['snapshot']['events'], [])
                    self.assertEqual(store.discovery_status(pid), stopped)
                    restarted = store.start_discovery(pid, events)
                    replacement_worker = store._jobs[pid]['thread']
                    self.assertNotEqual(first['startedAt'], restarted['startedAt'])
                finally:
                    unblock_replay.set()
                    worker.join(5)
                replacement_worker.join(5)
            self.assertEqual(store.discovery_status(pid)['startedAt'], restarted['startedAt'])
            self.assertEqual(store.discovery_status(pid)['status'], 'complete')

    def test_first_replay_checks_while_other_schedules_are_still_loading(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            plan = store.save_plan({'name': 'Early replay', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F', 'providerId': 11}]})
            program = {'id': 1}
            season = {'id': 204, 'name': '2026-2027: Override'}
            fixtures = [
                {'id': i, 'sku': f'RE-V5RC-26-{i}', 'name': f'Fixture {i}', 'start': f'2026-10-{i - 9000:02}T00:00:00Z',
                 'program': program, 'season': season, 'divisions': [{'id': 1, 'name': 'Main'}]}
                for i in (9013, 9012, 9011)
            ]
            release_remaining = threading.Event()
            first_replay = threading.Event()

            def lookup(path, query, token=''):
                if path == 'events':
                    return {'data': fixtures}
                if path == 'events/9013/divisions/1/matches':
                    return {'data': [{'id': 1, 'name': 'Qualifier 1', 'scored': True,
                                      'alliances': [{'color': 'red', 'score': 30, 'teams': [{'team': {'name': '10F'}}]}]}]}
                if path.endswith('/matches'):
                    release_remaining.wait(5)
                return {'data': []}

            def webcast(event, *_):
                if event['sku'] == 'RE-V5RC-26-9013':
                    first_replay.set()
                return {'candidates': [], 'checked': time.time()}

            with patch.object(events, 're_get', side_effect=lookup), patch('scouting.webcast_discover', side_effect=webcast):
                store.start_discovery(plan['id'], events)
                worker = store._jobs[plan['id']]['thread']
                try:
                    self.assertTrue(first_replay.wait(3))
                    active = store.discovery_status(plan['id'])
                    self.assertEqual(active['status'], 'running')
                    self.assertTrue(any(e['status'] == 'loading' for e in active['events']))
                finally:
                    release_remaining.set()
                    worker.join(5)
            self.assertEqual(store.discovery_status(plan['id'])['status'], 'complete')

    def test_save_reload_and_isolate_from_saved_events(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Scouting(tmp)
            self.assertEqual(store.list_plans()['plans'], [])
            saved = store.save_plan({
                'name': 'Offline Test Plan',
                'program': 'v5rc',
                'season': '2025-2026',
                'rosterSource': 'tsv',
                'teams': [
                    {'number': '0042b', 'name': 'Zero'},
                    {'number': '50881a', 'name': 'Mine'},
                    {'number': '0042B', 'name': 'Dup'},
                ],
                'myTeam': '50881a',
                'starredTeams': ['0042b', 'MISSING'],
                'viewingBudgetMinutes': 25,
            })
            self.assertEqual([t['number'] for t in saved['teams']], ['0042B', '50881A'])
            self.assertEqual(saved['starredTeams'], ['0042B'])
            self.assertEqual(saved['myTeam'], '50881A')
            self.assertEqual(saved['rosterRevision'], 1)

            # Priority-only update keeps rosterRevision at 1
            saved_again = store.save_plan(dict(saved, viewingBudgetMinutes=35))
            self.assertEqual(saved_again['rosterRevision'], 1)

            # Roster change increments rosterRevision
            edited = dict(saved_again, teams=[{'number': '0042B'}, {'number': '50881A'}, {'number': '10F'}])
            bumped = store.save_plan(edited)
            self.assertEqual(bumped['rosterRevision'], 2)

            # Fresh instance simulates offline relaunch
            reopened = Scouting(tmp).list_plans()['plans']
            self.assertEqual(len(reopened), 1)
            self.assertEqual(reopened[0]['viewingBudgetMinutes'], 35)
            self.assertEqual(reopened[0]['starredTeams'], ['0042B'])

            # Saved scouting plans never leak into library/events
            from events import Events
            self.assertEqual(Events(tmp).saved(), [])

    def test_http_endpoints_auth_and_validation(self):
        with self.assertRaises(HTTPError) as unauth:
            self.post('/api/scouting/plans', {}, token='wrong')
        self.assertEqual(unauth.exception.code, 403)

        initial = self.post('/api/scouting/plans', {})
        self.assertIn('defaults', initial)
        self.assertEqual(initial['defaults']['budgetMinutes'], 20)

        with self.assertRaises(HTTPError) as empty_teams:
            self.post('/api/scouting/plans/save', {'name': 'Empty', 'program': 'V5RC', 'season': '2025-2026', 'teams': []})
        self.assertEqual(empty_teams.exception.code, 400)

        saved_events_before = {e['sku'] for e in jobs.EVENTS.saved()}
        created = self.post('/api/scouting/plans/save', {
            'name': 'HTTP Plan',
            'program': 'V5RC',
            'season': '2025-2026',
            'teams': [{'number': '10F'}, {'number': '50881A'}],
            'starredTeams': ['10F'],
            'myTeam': '50881A',
        })
        listed = self.post('/api/scouting/plans', {})
        self.assertTrue(any(p['id'] == created['id'] for p in listed['plans']))

        # Must not alter saved events
        self.assertEqual({e['sku'] for e in jobs.EVENTS.saved()}, saved_events_before)

        deleted = self.post('/api/scouting/plans/delete', {'id': created['id']})
        self.assertTrue(deleted['ok'])
        after_delete = self.post('/api/scouting/plans', {})
        self.assertFalse(any(p['id'] == created['id'] for p in after_delete['plans']))

    def test_team_events_to_saved_plan(self):
        vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
        team = {'id': 101, 'number': '96Z', 'program': vex, 'team_name': 'My Team'}
        recent = {'id': 300, 'sku': 'RE-V5RC-26-4355', 'name': 'Upcoming Tournament',
                  'start': '2027-02-12T00:00:00-07:00', 'program': vex,
                  'season': {'id': 204, 'name': 'Override'}}
        past = dict(recent, id=301, sku='RE-V5RC-26-5084', name='Past Tournament',
                    start='2026-10-31T00:00:00-07:00')
        roster = [team, {'id': 102, 'number': '123A', 'program': vex,
                        'location': {'city': 'Vancouver', 'region': 'BC', 'country': 'Canada'}}]

        def upstream(path, query, token):
            if path == 'teams':
                self.assertEqual(query['program[]'], 1)
                self.assertEqual(query['number[]'], '96Z')
                return {'data': [dict(team, id=999, program={'id': 41}), team]}
            if path == 'teams/101/events':
                return {'data': [past] if query['page'] == 1 else [recent, past], 'meta': {'last_page': 2}}
            if path == 'events/300/teams':
                return {'data': roster}
            self.fail(f'Unexpected upstream request {path}')

        saved_events = jobs.EVENTS.saved()
        with patch.object(jobs.EVENTS, 're_get', side_effect=upstream):
            result = self.post('/api/scouting/team-events', {'number': ' 96z ', 'program': 'V5RC'})
            self.assertEqual(result['team']['providerId'], 101)
            self.assertEqual([e['targetEvent']['sku'] for e in result['events']], [recent['sku'], past['sku']])
            event = result['events'][0]
            teams = self.post('/api/scouting/event-roster', {'eventId': event['targetEvent']['eventId']})['teams']
        self.assertEqual(teams[-1]['location'], 'Vancouver, BC, Canada')

        saved = self.post('/api/scouting/plans/save', dict(event, name=recent['name'],
                          teams=teams, rosterSource='event', myTeam=result['team']['number']))
        try:
            loaded = next(p for p in self.post('/api/scouting/plans', {})['plans'] if p['id'] == saved['id'])
            self.assertEqual((loaded['myTeam'], loaded['rosterSource'], loaded['seasonId']), ('96Z', 'event', 204))
            self.assertEqual(loaded['targetEvent']['eventId'], 300)
            self.assertEqual(loaded['teams'][-1]['providerId'], 102)
            self.assertEqual(jobs.EVENTS.saved(), saved_events)
        finally:
            self.post('/api/scouting/plans/delete', {'id': saved['id']})

    def test_unpublished_roster_distinct_from_provider_error(self):
        with patch.object(jobs.EVENTS, 're_get', return_value={'data': []}):
            self.assertEqual(self.post('/api/scouting/event-roster', {'eventId': 300}), {'teams': []})
        with patch.object(jobs.EVENTS, 're_get', side_effect=ValueError('Event service unavailable')):
            with self.assertRaises(HTTPError) as unavailable:
                self.post('/api/scouting/event-roster', {'eventId': 300})
            self.assertEqual(json.load(unavailable.exception)['error'], 'Event service unavailable')

    def test_event_search_by_sku_link_and_name_and_roster_by_sku(self):
        import scouting as scouting_mod
        vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
        season = {'id': 204, 'name': 'VEX V5 Robotics Competition 2026-2027: Override'}
        ev1 = {
            'id': 65084, 'sku': 'RE-V5RC-26-5084', 'name': 'PYRS Seaquam Spooktacular',
            'start': '2026-10-31T00:00:00-07:00', 'end': '2026-10-31T00:00:00-07:00',
            'program': vex, 'season': season,
            'location': {'city': 'Delta', 'region': 'BC', 'country': 'Canada'},
        }
        ev2 = {
            'id': 64355, 'sku': 'RE-V5RC-26-4355', 'name': 'Mecha Mayhem Signature',
            'start': '2027-02-12T00:00:00-07:00', 'end': '2027-02-14T00:00:00-07:00',
            'program': vex, 'season': season,
            'location': {'city': 'Calgary', 'region': 'AB', 'country': 'Canada'},
        }

        def upstream(path, query, token):
            if path == 'events' and query.get('sku[]') == 'RE-V5RC-26-5084':
                return {'data': [ev1]}
            if path == 'seasons':
                return {'data': [season], 'meta': {'last_page': 1}}
            if path == 'events' and query.get('season[]') == 204:
                return {'data': [ev1, ev2], 'meta': {'last_page': 1}}
            if path == 'events/65084/teams':
                return {'data': [{'id': 10, 'number': '96Z', 'team_name': 'Ctrl Z'}], 'meta': {'last_page': 1}}
            self.fail(f'Unexpected upstream request {path} {query}')

        saved_before = jobs.EVENTS.saved()
        old_delays = scouting_mod.RETRY_DELAYS
        scouting_mod.RETRY_DELAYS = (0, 0)
        try:
            with patch.object(jobs.EVENTS, 're_get', side_effect=upstream):
                by_sku = self.post('/api/scouting/events/search', {'query': 're-v5rc-26-5084', 'program': 'V5RC'})
                self.assertEqual(by_sku['mode'], 'sku')
                self.assertEqual([e['targetEvent']['sku'] for e in by_sku['events']], ['RE-V5RC-26-5084'])

                by_url = self.post('/api/scouting/events/search', {
                    'query': 'https://events.vex.com/robot-competitions/vex-robotics-competition/RE-V5RC-26-5084.html',
                    'program': 'V5RC',
                })
                self.assertEqual(by_url['events'][0]['targetEvent']['eventId'], 65084)

                by_name = self.post('/api/scouting/events/search', {'query': 'Mecha Calgary', 'program': 'V5RC', 'season': '2026-2027'})
                self.assertEqual([e['targetEvent']['sku'] for e in by_name['events']], ['RE-V5RC-26-4355'])

                roster = self.post('/api/scouting/event-roster', {'sku': 'RE-V5RC-26-5084'})
                self.assertEqual([t['number'] for t in roster['teams']], ['96Z'])
        finally:
            scouting_mod.RETRY_DELAYS = old_delays
        self.assertEqual(jobs.EVENTS.saved(), saved_before)

    def test_add_events_cross_season_and_multi_sku_search(self):
        import scouting as scouting_mod
        vex = {'id': 1, 'name': 'VEX V5 Robotics Competition', 'code': 'V5RC'}
        s26 = {'id': 204, 'name': 'VEX V5 Robotics Competition 2026-2027: Override'}
        s25 = {'id': 197, 'name': 'VEX V5 Robotics Competition 2025-2026: Push Back'}
        ev26 = {
            'id': 64355, 'sku': 'RE-V5RC-26-4355', 'name': 'Mecha Mayhem 2027 Signature',
            'start': '2027-02-12T00:00:00-07:00', 'end': '2027-02-14T00:00:00-07:00',
            'program': vex, 'season': s26,
            'location': {'city': 'Calgary', 'region': 'AB', 'country': 'Canada'},
        }
        ev25 = {
            'id': 55091, 'sku': 'RE-V5RC-25-0091', 'name': 'Mecha Mayhem 2026 Signature',
            'start': '2026-02-06T00:00:00-07:00', 'end': '2026-02-08T00:00:00-07:00',
            'program': vex, 'season': s25,
            'location': {'city': 'Calgary', 'region': 'AB', 'country': 'Canada'},
        }

        def upstream(path, query, token):
            if path == 'seasons':
                return {'data': [s26, s25], 'meta': {'last_page': 1}}
            if path == 'events' and query.get('season[]') == 204:
                return {'data': [ev26], 'meta': {'last_page': 1}}
            if path == 'events' and query.get('season[]') == 197:
                return {'data': [ev25], 'meta': {'last_page': 1}}
            if path == 'events' and query.get('sku[]') == ['RE-V5RC-26-4355', 'RE-V5RC-25-0091', 'RE-V5RC-24-9999']:
                return {'data': [ev25, ev26]}
            self.fail(f'Unexpected upstream request {path} {query}')

        saved_before = jobs.EVENTS.saved()
        old_delays = scouting_mod.RETRY_DELAYS
        scouting_mod.RETRY_DELAYS = (0, 0)
        try:
            with patch.object(jobs.EVENTS, 're_get', side_effect=upstream):
                across = self.post('/api/events/search', {'query': 'Mecha Mayhem', 'program': 'V5RC', 'allSeasons': True})
                self.assertEqual(across['mode'], 'search')
                self.assertEqual(
                    [e['targetEvent']['sku'] for e in across['events']],
                    ['RE-V5RC-26-4355', 'RE-V5RC-25-0091'],
                )

                multi = self.post('/api/events/search', {
                    'query': 're-v5rc-26-4355, https://events.vex.com/robot-competitions/vex-robotics-competition/RE-V5RC-25-0091.html RE-V5RC-24-9999',
                    'program': 'V5RC',
                })
                self.assertEqual(multi['mode'], 'skus')
                self.assertEqual(
                    [e['targetEvent']['sku'] for e in multi['events']],
                    ['RE-V5RC-26-4355', 'RE-V5RC-25-0091'],
                )
                self.assertEqual(multi['unresolvedSkus'], ['RE-V5RC-24-9999'])
                self.assertIn('RE-V5RC-24-9999', multi['warning'])
        finally:
            scouting_mod.RETRY_DELAYS = old_delays
        self.assertEqual(jobs.EVENTS.saved(), saved_before)

    def test_discovery_94_teams_deduplicates_events_and_respects_my_team(self):
        import scouting as scouting_mod
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store = Scouting(tmp)
            ev_store = Events(tmp)
            teams = [{'number': '96Z'}] + [{'number': f'{1000 + i}A'} for i in range(1, 94)]
            self.assertEqual(len(teams), 94)
            plan = store.save_plan({
                'name': '94 Team Test',
                'program': 'V5RC',
                'season': '2026-2027',
                'teams': teams,
                'myTeam': '96Z',
                'excludeMyTeamFromCoverage': True,
            })

            vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
            season = {'id': 204, 'name': '2026-2027: Override'}
            cand_a = {
                'id': 701, 'sku': 'RE-V5RC-26-7001', 'name': 'Qualifier A',
                'start': '2026-11-10T00:00:00Z', 'program': vex, 'season': season,
                'divisions': [{'id': 1, 'name': 'Science'}, {'id': 2, 'name': 'Math'}],
            }
            cand_b = {
                'id': 702, 'sku': 'RE-V5RC-26-7002', 'name': 'Qualifier B',
                'start': '2026-11-20T00:00:00Z', 'program': vex, 'season': season,
                'divisions': [{'id': 1, 'name': 'Default'}],
            }

            fetch_counts = {}
            def fake_re_get(path, query, token=''):
                fetch_counts[path] = fetch_counts.get(path, 0) + 1
                if path == 'seasons':
                    return {'data': [season], 'meta': {'last_page': 1}}
                if path == 'teams':
                    nums = query.get('number[]') or []
                    self.assertNotIn('96Z', nums)
                    return {
                        'data': [{'id': 2000 + int(n[:-1]), 'number': n, 'program': vex} for n in nums],
                        'meta': {'last_page': 1},
                    }
                if path == 'events':
                    # Return both candidates across every team batch to test deduplication
                    return {'data': [cand_a, cand_b], 'meta': {'last_page': 1}}
                if path == 'events/701/divisions/1/matches':
                    return {'data': [{
                        'id': 11, 'name': 'Qualifier #12', 'started': '2026-11-10T10:00:00Z',
                        'alliances': [
                            {'color': 'red', 'score': 40, 'teams': [{'team': {'name': '1001A'}}]},
                            {'color': 'blue', 'score': 20, 'teams': [{'team': {'name': '96Z'}}]},
                        ],
                    }], 'meta': {'last_page': 1}}
                if path == 'events/701/divisions/2/matches':
                    return {'data': [{
                        'id': 12, 'name': 'Qualifier #12', 'started': '2026-11-10T10:05:00Z',
                        'alliances': [
                            {'color': 'red', 'score': 30, 'teams': [{'team': {'name': '1002A'}}]},
                            {'color': 'blue', 'score': 35, 'teams': [{'team': {'name': '1003A'}}]},
                        ],
                    }], 'meta': {'last_page': 1}}
                if path == 'events/702/divisions/1/matches':
                    return {'data': [{
                        'id': 21, 'name': 'Qualifier #12', 'started': '2026-11-20T11:00:00Z',
                        'alliances': [
                            {'color': 'red', 'score': 50, 'teams': [{'team': {'name': '1001A'}}]},
                            {'color': 'blue', 'score': 10, 'teams': [{'team': {'name': '1004A'}}]},
                        ],
                    }], 'meta': {'last_page': 1}}
                self.fail(f'Unexpected call: {path}')

            ev_store.re_get = fake_re_get
            old_delays = scouting_mod.RETRY_DELAYS
            scouting_mod.RETRY_DELAYS = (0, 0)
            try:
                snap = store.start_discovery(plan['id'], ev_store, synchronous=True)
            finally:
                scouting_mod.RETRY_DELAYS = old_delays

            self.assertEqual(snap['status'], 'complete')
            self.assertEqual(snap['opponentCount'], 93)
            self.assertEqual(snap['resolvedTeamCount'], 93)
            # Each candidate division fetched once despite 93 teams across multiple batches
            self.assertEqual(fetch_counts['events/701/divisions/1/matches'], 1)
            self.assertEqual(fetch_counts['events/701/divisions/2/matches'], 1)
            self.assertEqual(fetch_counts['events/702/divisions/1/matches'], 1)
            # All 3 Q12 matches remain distinct via sku + key
            all_ids = [m['id'] for ev in snap['events'] for m in ev['matches']]
            self.assertEqual(all_ids, ['RE-V5RC-26-7002#1:21', 'RE-V5RC-26-7001#1:11', 'RE-V5RC-26-7001#2:12'])
            # 96Z excluded from opponentTeams attribution
            q_a_div1 = next(m for ev in snap['events'] if ev['sku'] == 'RE-V5RC-26-7001' for m in ev['matches'] if m['divisionId'] == '1')
            self.assertEqual(q_a_div1['opponentTeams'], ['1001A'])
            # Nothing written to On This Mac (DATA/events)
            self.assertEqual(ev_store.saved(), [])

    def test_discovery_older_plan_library_merge_and_past_target_exclusion(self):
        from datetime import datetime, timedelta, timezone
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store = Scouting(tmp)
            ev_store = Events(tmp)
            # Pre-existing saved library event (should appear without hitting remote for its schedule)
            ev_store.write('RE-V5RC-26-8001', {
                'sku': 'RE-V5RC-26-8001',
                'id': 801,
                'name': 'Saved Library Event',
                'start': '2026-10-15T00:00:00Z',
                'program': {'id': 1, 'code': 'V5RC'},
                'season': {'id': 204, 'name': '2026-2027: Override'},
                'divisions': [{'id': '1', 'name': 'Main'}],
                'matches': [{
                    'key': '1:500', 'id': 500, 'name': 'Qualifier #5', 'label': 'Q5',
                    'divisionId': '1', 'division': 'Main', 'started': '2026-10-15T12:00:00Z',
                    'teams': ['10F', '2222A'],
                    'alliances': [{'color': 'red', 'teams': ['10F'], 'score': 44}, {'color': 'blue', 'teams': ['2222A'], 'score': 12}],
                }],
            })

            # Older roster-only plan with no targetEvent and no seasonId, plus a separate past-target plan
            older_plan = store.save_plan({
                'name': 'Older Roster Only',
                'program': 'V5RC',
                'season': '2026-2027',
                'teams': [{'number': '10F'}, {'number': '3333B'}],
            })
            past_target_plan = store.save_plan({
                'name': 'Seaquam Spooktacular',
                'program': 'V5RC',
                'season': '2026-2027',
                'seasonId': 204,
                'rosterSource': 'event',
                'targetEvent': {'sku': 'RE-V5RC-26-5084', 'eventId': 65084, 'name': 'Seaquam Spooktacular', 'start': '2026-10-31T00:00:00Z'},
                'teams': [{'number': '10F'}, {'number': '3333B'}],
            })

            vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
            season = {'id': 204, 'name': '2026-2027: Override'}
            uncached_played = {
                'id': 802, 'sku': 'RE-V5RC-26-8002', 'name': 'Uncached Outside Event',
                'start': '2026-11-05T00:00:00Z', 'program': vex, 'season': season,
                'divisions': [{'id': 1, 'name': 'Main'}],
            }
            reg_only_ev = {
                'id': 803, 'sku': 'RE-V5RC-26-8003', 'name': 'Future Registered Only',
                'start': (datetime.now(timezone.utc) + timedelta(days=45)).isoformat(), 'program': vex, 'season': season,
                'divisions': [{'id': 1, 'name': 'Main'}],
            }
            past_target_ev = {
                'id': 65084, 'sku': 'RE-V5RC-26-5084', 'name': 'Seaquam Spooktacular',
                'start': '2026-10-31T00:00:00Z', 'program': vex, 'season': season,
                'divisions': [{'id': 1, 'name': 'Main'}],
            }

            def fake_re_get(path, query, token=''):
                if path == 'seasons':
                    return {'data': [season], 'meta': {'last_page': 1}}
                if path == 'teams':
                    return {'data': [{'id': 11, 'number': '10F', 'program': vex}, {'id': 12, 'number': '3333B', 'program': vex}], 'meta': {'last_page': 1}}
                if path == 'events':
                    return {'data': [uncached_played, reg_only_ev, past_target_ev], 'meta': {'last_page': 1}}
                if path == 'events/802/divisions/1/matches':
                    return {'data': [{
                        'id': 900, 'name': 'Qualifier #8', 'started': '2026-11-05T14:00:00Z',
                        'alliances': [{'color': 'red', 'score': 60, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 30, 'teams': []}],
                    }], 'meta': {'last_page': 1}}
                if path == 'events/803/divisions/1/matches':
                    self.fail('Upcoming competitions should use registrations without fetching match schedules')
                if path == 'events/803/teams':
                    return {'data': [{'id': 11, 'number': '10F', 'program': vex},
                                     {'id': 12, 'number': '3333B', 'program': vex}], 'meta': {'last_page': 1}}
                if path == 'events/65084/divisions/1/matches':
                    return {'data': [], 'meta': {'last_page': 1}}
                if path == 'events/65084/teams':
                    return {'data': [{'id': 11, 'number': '10F', 'program': vex}], 'meta': {'last_page': 1}}
                self.fail(f'Unexpected {path}')

            ev_store.re_get = fake_re_get
            snap_old = store.start_discovery(older_plan['id'], ev_store, synchronous=True)
            self.assertEqual(snap_old['status'], 'complete')
            self.assertEqual(snap_old['seasonId'], 204)
            by_sku = {e['sku']: e for e in snap_old['events']}
            self.assertEqual(by_sku['RE-V5RC-26-8001']['inLibrary'], True)
            self.assertEqual(by_sku['RE-V5RC-26-8001']['status'], 'played')
            self.assertEqual(by_sku['RE-V5RC-26-8002']['inLibrary'], False)
            self.assertEqual(by_sku['RE-V5RC-26-8002']['status'], 'played')
            self.assertEqual(by_sku['RE-V5RC-26-8003']['status'], 'registered_only')
            self.assertEqual(by_sku['RE-V5RC-26-8003']['playedMatchCount'], 0)
            self.assertEqual(by_sku['RE-V5RC-26-8003']['registeredOpponents'], ['10F', '3333B'])
            cached = store.start_discovery(older_plan['id'], ev_store, synchronous=True)
            cached_event = next(e for e in cached['events'] if e['sku'] == 'RE-V5RC-26-8003')
            self.assertEqual(cached_event['registeredOpponents'], ['10F', '3333B'])

            # Past target event excludes itself from candidates
            snap_past = store.start_discovery(past_target_plan['id'], ev_store, synchronous=True)
            self.assertNotIn('RE-V5RC-26-5084', {e['sku'] for e in snap_past['events']})
            self.assertIn('RE-V5RC-26-8002', {e['sku'] for e in snap_past['events']})
            # Only the pre-existing saved library event remains in DATA/events
            self.assertEqual([e['sku'] for e in ev_store.saved()], ['RE-V5RC-26-8001'])

    def test_discovery_partial_timeout_preserves_results_and_retry_recovers(self):
        import scouting as scouting_mod
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store = Scouting(tmp)
            ev_store = Events(tmp)
            plan = store.save_plan({
                'name': 'Partial Failure Plan',
                'program': 'V5RC',
                'season': '2026-2027',
                'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
            season = {'id': 204, 'name': '2026-2027'}
            good_ev = {'id': 811, 'sku': 'RE-V5RC-26-8111', 'name': 'Good Event', 'start': '2026-11-01T00:00:00Z', 'program': vex, 'season': season, 'divisions': [{'id': 1, 'name': 'Main'}]}
            flaky_ev = {'id': 812, 'sku': 'RE-V5RC-26-8112', 'name': 'Timeout Event', 'start': '2026-11-12T00:00:00Z', 'program': vex, 'season': season, 'divisions': [{'id': 1, 'name': 'Main'}]}

            state = {'fail_812': True}
            def fake_re_get(path, query, token=''):
                if path == 'events':
                    return {'data': [good_ev, flaky_ev], 'meta': {'last_page': 1}}
                if path == 'events/811/divisions/1/matches':
                    return {'data': [{'id': 1, 'name': 'Q1', 'started': '2026-11-01T10:00:00Z', 'alliances': [{'color': 'red', 'score': 10, 'teams': [{'team': {'name': '10F'}}]}]}], 'meta': {'last_page': 1}}
                if path == 'events/812/divisions/1/matches':
                    if state['fail_812']:
                        raise ValueError('Cannot reach the event service. Saved events remain available offline.')
                    return {'data': [{'id': 2, 'name': 'Q2', 'started': '2026-11-12T10:00:00Z', 'alliances': [{'color': 'blue', 'score': 22, 'teams': [{'team': {'name': '10F'}}]}]}], 'meta': {'last_page': 1}}
                self.fail(f'Unexpected {path}')

            ev_store.re_get = fake_re_get
            old_delays = scouting_mod.RETRY_DELAYS
            scouting_mod.RETRY_DELAYS = (0, 0)
            try:
                partial = store.start_discovery(plan['id'], ev_store, synchronous=True)
                self.assertEqual(partial['status'], 'partial')
                reloaded = Scouting(tmp).discovery_status(plan['id'])
                self.assertEqual(reloaded['status'], 'partial')
                by_sku = {e['sku']: e for e in reloaded['events']}
                self.assertEqual(by_sku['RE-V5RC-26-8111']['status'], 'played')
                self.assertEqual(by_sku['RE-V5RC-26-8112']['status'], 'failed')
                self.assertEqual(len(reloaded['issues']), 1)

                # Retry failed only recovers the flaky event while preserving Good Event
                state['fail_812'] = False
                recovered = store.start_discovery(plan['id'], ev_store, retry_failed_only=True, synchronous=True)
                self.assertEqual(recovered['status'], 'complete')
                self.assertEqual(sum(e['playedMatchCount'] for e in recovered['events']), 2)
            finally:
                scouting_mod.RETRY_DELAYS = old_delays


    def test_discovery_can_retry_after_engine_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Scouting(tmp)
            plan = store.save_plan({'name': 'Restart', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F'}]})
            snap = store._idle_snapshot(plan['id'], plan)
            snap.update(status='running', phase='Checking schedules', events=[{'sku':'RE-V5RC-26-8001','status':'played'}])
            store._write_json(store._snapshot_path(plan['id']), snap)
            recovered = Scouting(tmp).discovery_status(plan['id'])
            self.assertEqual(recovered['status'], 'partial')
            self.assertEqual(recovered['events'], snap['events'])
            self.assertTrue(recovered['issues'][0]['retryable'])

    def test_discovery_revision_changes_when_opponent_scope_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Scouting(tmp)
            plan = store.save_plan({'name': 'Scope', 'program': 'V5RC', 'season': '2026-2027',
                                    'teams': [{'number': '10F'}, {'number': '96Z'}], 'myTeam': '96Z'})
            updated = store.save_plan(dict(plan, excludeMyTeamFromCoverage=False))
            self.assertEqual(updated['rosterRevision'], plan['rosterRevision'] + 1)

    def test_override_discovery_excludes_previous_and_unverified_seasons(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            program = {'id': 1}
            old = {'id': 190, 'name': '2025-2026: Push Back'}
            current = {'id': 204, 'name': '2026-2027: Override'}
            plan = store.save_plan({'name': 'Older roster', 'program': 'V5RC', 'season': old['name'],
                                    'seasonId': old['id'], 'teams': [{'number': '96Z', 'providerId': 10}]})
            legacy = store._idle_snapshot(plan['id'], plan)
            legacy.pop('discoverySeason')
            legacy.update(status='complete', season=old['name'], seasonId=old['id'],
                          events=[{'sku': 'RE-V5RC-26-1234', 'status': 'played'}])
            store._write_json(store._snapshot_path(plan['id']), legacy)
            self.assertEqual(store.discovery_status(plan['id'])['events'], [])
            for sku, season in [('RE-V5RC-26-1234', old), ('RE-V5RC-26-1235', None)]:
                events.write(sku, {'sku': sku, 'program': program, 'season': season, 'divisions': [],
                                   'start': '2026-04-23T00:00:00Z',
                                   'matches': [{'key': '1:1', 'teams': ['96Z'], 'scored': True}]})
            events.write('RE-V5RC-26-1236', {'sku': 'RE-V5RC-26-1236', 'program': program, 'divisions': [],
                                             'matches': []})
            verified = {'sku': 'RE-V5RC-26-1236', 'id': 11, 'name': 'Override event', 'program': program,
                        'season': current, 'divisions': [{'id': 1, 'name': 'Main'}]}
            def upstream(path, query, token):
                if path == 'events':
                    self.assertEqual(query['season[]'], 204)
                    return {'data': [verified, dict(verified, sku='RE-V5RC-26-1234', season=old),
                                     dict(verified, sku='RE-V5RC-26-1235', season=None)]}
                self.assertEqual(path, 'events/11/divisions/1/matches')
                return {'data': [{'id': 55, 'name': 'Qualification 1', 'scored': True,
                                  'alliances': [{'color': 'red', 'score': 0, 'teams': [{'team': {'name': '96Z'}}]}]}]}
            with patch.object(events, 're_get', side_effect=upstream):
                result = store.start_discovery(plan['id'], events, retry_failed_only=True, synchronous=True)
            self.assertEqual(result['status'], 'complete')
            self.assertEqual(result['seasonId'], 204)
            self.assertEqual([event['sku'] for event in result['events']], ['RE-V5RC-26-1236'])
            self.assertTrue(result['events'][0]['inLibrary'])
            self.assertEqual(store.list_plans()['plans'][0]['seasonId'], old['id'])

    def test_partial_event_search_is_retried_instead_of_cached_as_complete(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, events = Scouting(tmp), Events(tmp)
            program, season = {'id': 1}, {'id': 204, 'name': '2026-2027'}
            first = {'id': 1, 'sku': 'RE-V5RC-26-5000', 'name': 'Seaquam A', 'program': program, 'season': season}
            second = dict(first, id=2, sku='RE-V5RC-26-5001', name='Seaquam B')
            with patch.object(events, 're_get', side_effect=[
                {'data': [first], 'meta': {'last_page': 2}}, ValueError('Provider interrupted the search'),
                {'data': [first], 'meta': {'last_page': 2}}, {'data': [second], 'meta': {'last_page': 2}},
            ]):
                partial = store.search_events('Seaquam', 'V5RC', '2026-2027', 204, events)
                self.assertEqual(len(partial['events']), 1)
                self.assertIn('Partial', partial['warning'])
                retry = store.search_events('Seaquam', 'V5RC', '2026-2027', 204, events)
            self.assertEqual({e['targetEvent']['sku'] for e in retry['events']}, {first['sku'], second['sku']})
            self.assertIsNone(retry['warning'])

    def _override_setup(self, ev_store, events_payload, matches_by_event_id):
        vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
        season = {'id': 204, 'name': '2026-2027: Override'}

        def fake_re_get(path, query, token=''):
            if path == 'seasons':
                return {'data': [season], 'meta': {'last_page': 1}}
            if path == 'events':
                return {'data': [dict(e, program=vex, season=season) for e in events_payload], 'meta': {'last_page': 1}}
            for eid, rows in matches_by_event_id.items():
                if path == f'events/{eid}/divisions/1/matches':
                    return {'data': rows, 'meta': {'last_page': 1}}
            if path.endswith('/teams'):
                return {'data': [], 'meta': {'last_page': 1}}
            self.fail(f'Unexpected RobotEvents path: {path}')

        ev_store.re_get = fake_re_get

    def test_phase3_no_replay_fixture_classifies_played_matches_without_library_mutation(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Collingwood Prep', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            self._override_setup(
                ev_store,
                [{'id': 9101, 'sku': 'RE-V5RC-26-5084', 'name': 'Seaquam Spooktacular', 'start': '2026-10-31T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]}],
                {9101: [{'id': 1, 'name': 'Qualification 1', 'started': '2026-10-31T10:00:00Z', 'scored': True,
                         'alliances': [{'color': 'red', 'score': 42, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 18, 'teams': []}]}]},
            )
            snap = store.start_discovery(plan['id'], ev_store, synchronous=True)
            self.assertEqual(snap['status'], 'complete')
            ev = snap['events'][0]
            self.assertEqual(ev['replayStatus'], 'none')
            self.assertEqual(ev['readyMatchCount'], 0)
            self.assertEqual(ev['matches'][0]['readiness'], 'no_replay')
            self.assertFalse(ev['matches'][0]['eligible'])
            self.assertEqual(ev_store.saved(), [])

    def test_phase3_partial_provider_failure_and_recheck_event_recovery(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Retry Replay Plan', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            self._override_setup(
                ev_store,
                [{'id': 9102, 'sku': 'RE-V5RC-26-9102', 'name': 'Flaky Stream Event', 'start': '2026-11-10T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]}],
                {9102: [{'id': 2, 'name': 'Qualification 4', 'started': '2026-11-10T11:00:00Z', 'scored': True,
                         'alliances': [{'color': 'red', 'score': 55, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 40, 'teams': []}]}]},
            )

            state = {'jumper_down': True}
            def fake_fetch(url, token=None):
                if 'openscout.ing' in url:
                    return {'webcast': {'links': []}}
                if 'jumper.robostem.org' in url:
                    if state['jumper_down']:
                        raise ValueError('Jumper timed out')
                    return {'streams': [{'url': 'https://www.youtube.com/watch?v=Recov123456', 'label': 'Stream A', 'divisionId': '*'}]}
                return {}

            def fake_probe(url, cache_dir=None):
                return {'title': 'Stream A', 'duration': 7200, 'wasLive': True, 'startEstimate': '2026-11-10T10:00:00Z', 'recordings': []}

            with patch('scouting.fetch_remote', side_effect=fake_fetch), patch('scouting.probe_recording', side_effect=fake_probe):
                partial = store.start_discovery(plan['id'], ev_store, synchronous=True)
                self.assertEqual(partial['status'], 'partial')
                ev = partial['events'][0]
                self.assertEqual(ev['replayStatus'], 'error')
                self.assertEqual(ev['matches'][0]['readiness'], 'could_not_check')
                self.assertFalse(ev['matches'][0]['eligible'])
                self.assertTrue(any(i['scope'] == 'replay_check' and i['retryable'] for i in partial['issues']))

                state['jumper_down'] = False
                recovered = store.recheck_event(plan['id'], 'RE-V5RC-26-9102', ev_store)
                self.assertEqual(recovered['status'], 'complete')
                ev_after = recovered['events'][0]
                self.assertEqual(ev_after['replayStatus'], 'ready')
                self.assertEqual(ev_after['readyMatchCount'], 1)
                self.assertEqual(ev_after['matches'][0]['readiness'], 'ready')
                self.assertTrue(ev_after['matches'][0]['eligible'])
                self.assertEqual(int(ev_after['matches'][0]['timestamp']), 3600)
                self.assertEqual(recovered['issues'], [])

    def test_phase3_wrong_day_produces_needs_timing(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Two Day Event Plan', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            self._override_setup(
                ev_store,
                [{'id': 9103, 'sku': 'RE-V5RC-26-9103', 'name': 'Two Day Classic', 'start': '2026-10-10T00:00:00Z', 'end': '2026-10-11T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]}],
                {9103: [
                    {'id': 10, 'name': 'Qualifier 1', 'started': '2026-10-10T10:30:00Z', 'scored': True,
                     'alliances': [{'color': 'red', 'score': 30, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 10, 'teams': []}]},
                    {'id': 11, 'name': 'Qualifier 2', 'started': '2026-10-11T10:30:00Z', 'scored': True,
                     'alliances': [{'color': 'red', 'score': 32, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 12, 'teams': []}]},
                ]},
            )

            def fake_fetch(url, token=None):
                if 'openscout.ing' in url:
                    return {'webcast': {'links': [{'url': 'https://www.youtube.com/watch?v=DayOne12345', 'label': 'Day 1 Stream'}]}}
                return {'streams': []}

            def fake_probe(url, cache_dir=None):
                return {'title': 'Day 1 Stream', 'duration': 7200, 'wasLive': True, 'startEstimate': '2026-10-10T10:00:00Z', 'recordings': []}

            with patch('scouting.fetch_remote', side_effect=fake_fetch), patch('scouting.probe_recording', side_effect=fake_probe):
                snap = store.start_discovery(plan['id'], ev_store, synchronous=True)

            self.assertEqual(snap['status'], 'complete')
            ev = snap['events'][0]
            self.assertEqual(ev['replayStatus'], 'partial')
            self.assertEqual(ev['readyMatchCount'], 1)
            self.assertEqual(ev['needsTimingCount'], 1)
            by_key = {m['matchKey']: m for m in ev['matches']}
            self.assertEqual(by_key['1:10']['readiness'], 'ready')
            self.assertEqual(by_key['1:11']['readiness'], 'needs_timing')

    def test_phase3_untimed_replay_recovery_and_calibration_preservation(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Untimed Replay Plan', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            self._override_setup(
                ev_store,
                [{'id': 9104, 'sku': 'RE-V5RC-26-9104', 'name': 'Untimed VOD Event', 'start': '2026-11-20T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]}],
                {9104: [
                    {'id': 20, 'name': 'Qualifier 1', 'started': '2026-11-20T10:00:00Z', 'scored': True,
                     'alliances': [{'color': 'red', 'score': 40, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 20, 'teams': []}]},
                    {'id': 21, 'name': 'Qualifier 2', 'started': '2026-11-20T10:15:00Z', 'scored': True,
                     'alliances': [{'color': 'red', 'score': 45, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 25, 'teams': []}]},
                ]},
            )
            vod_url = 'https://www.youtube.com/watch?v=Untimed1234'

            def fake_fetch(url, token=None):
                if 'openscout.ing' in url:
                    return {'webcast': {'links': [{'url': vod_url, 'label': 'VOD Archive'}]}}
                return {'streams': []}

            def fake_probe(url, cache_dir=None):
                return {'title': 'VOD Archive', 'duration': 7200, 'wasLive': False, 'startEstimate': None, 'recordings': []}

            with patch('scouting.fetch_remote', side_effect=fake_fetch), patch('scouting.probe_recording', side_effect=fake_probe):
                snap = store.start_discovery(plan['id'], ev_store, synchronous=True)
                ev = snap['events'][0]
                self.assertEqual(ev['replayStatus'], 'needs_timing')
                self.assertEqual(ev['needsTimingCount'], 2)
                self.assertEqual(ev['matches'][0]['readiness'], 'needs_timing')
                self.assertEqual(ev['replayCandidates'][0]['url'], vod_url)

                # Recover via wallclock recording override without creating DATA/events entry
                after_stream = store.save_scouting_recording(plan['id'], 'RE-V5RC-26-9104', {
                    'label': 'VOD Archive',
                    'url': vod_url,
                    'date': '2026-11-20',
                    'divisionId': '1',
                    'syncMode': 'wallclock',
                    'wallStart': '2026-11-20T09:50:00Z',
                }, ev_store)
                self.assertEqual(after_stream['events'][0]['readyMatchCount'], 2)
                self.assertEqual(ev_store.saved(), [])

                # Calibrate Q1 and map to recording -> preserved across refresh discovery
                after_cal = store.calibrate_scouting_match(
                    plan['id'], 'RE-V5RC-26-9104', '1:20', vod_url, 120.0, True, ev_store
                )
                by_key = {m['matchKey']: m for m in after_cal['events'][0]['matches']}
                self.assertEqual(by_key['1:20']['timing'], 'Recording calibration')
                self.assertEqual(int(by_key['1:20']['timestamp']), 120)
                self.assertEqual(int(by_key['1:21']['timestamp']), 120 + 900)

                refreshed = store.start_discovery(plan['id'], ev_store, refresh=True, synchronous=True)
                by_key_after = {m['matchKey']: m for m in refreshed['events'][0]['matches']}
                self.assertEqual(by_key_after['1:20']['timing'], 'Recording calibration')
                self.assertEqual(int(by_key_after['1:21']['timestamp']), 1020)
                self.assertEqual(ev_store.saved(), [])

    def test_phase3_login_gated_recording_marks_unavailable_and_keeps_reason(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Gated Vimeo Plan', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            self._override_setup(
                ev_store,
                [{'id': 9105, 'sku': 'RE-V5RC-26-9105', 'name': 'Private Vimeo Event', 'start': '2026-11-21T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]}],
                {9105: [{'id': 30, 'name': 'Qualifier 3', 'started': '2026-11-21T10:00:00Z', 'scored': True,
                         'alliances': [{'color': 'red', 'score': 50, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 10, 'teams': []}]}]},
            )
            vimeo_url = 'https://vimeo.com/123456789'

            def fake_fetch(url, token=None):
                if 'openscout.ing' in url:
                    return {'webcast': {'links': [{'url': vimeo_url, 'label': 'Private Stream'}]}}
                return {'streams': []}

            def fake_probe(url, cache_dir=None):
                raise ValueError('This recording only works when logged-in on Vimeo (HTTP Error 401)')

            with patch('scouting.fetch_remote', side_effect=fake_fetch), patch('scouting.probe_recording', side_effect=fake_probe):
                snap = store.start_discovery(plan['id'], ev_store, synchronous=True)

            self.assertEqual(snap['status'], 'complete')
            ev = snap['events'][0]
            self.assertEqual(ev['replayStatus'], 'unavailable')
            m = ev['matches'][0]
            self.assertEqual(m['readiness'], 'unavailable')
            self.assertFalse(m['eligible'])
            self.assertEqual(m['url'], vimeo_url)
            self.assertIn('logged-in', m['readinessReason'])

    def test_phase3_shared_replay_probed_once_across_events(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Shared Stream Plan', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'teams': [{'number': '10F', 'providerId': 11}],
            })
            self._override_setup(
                ev_store,
                [
                    {'id': 9106, 'sku': 'RE-V5RC-26-9106', 'name': 'Shared Morning', 'start': '2026-11-22T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]},
                    {'id': 9107, 'sku': 'RE-V5RC-26-9107', 'name': 'Shared Afternoon', 'start': '2026-11-22T00:00:00Z', 'divisions': [{'id': 1, 'name': 'Main'}]},
                ],
                {
                    9106: [{'id': 40, 'name': 'Qualifier 1', 'started': '2026-11-22T10:00:00Z', 'scored': True,
                            'alliances': [{'color': 'red', 'score': 30, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 10, 'teams': []}]}],
                    9107: [{'id': 41, 'name': 'Qualifier 2', 'started': '2026-11-22T11:00:00Z', 'scored': True,
                            'alliances': [{'color': 'red', 'score': 35, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 15, 'teams': []}]}],
                },
            )
            shared_url = 'https://www.youtube.com/watch?v=Shared12345'
            probe_calls = []

            def fake_fetch(url, token=None):
                if 'openscout.ing' in url:
                    return {'webcast': {'links': [{'url': shared_url, 'label': 'Shared Feed'}]}}
                return {'streams': []}

            def fake_probe(url, cache_dir=None):
                probe_calls.append(url)
                return {'title': 'Shared Feed', 'duration': 14400, 'wasLive': True, 'startEstimate': '2026-11-22T09:00:00Z', 'recordings': []}

            with patch('scouting.fetch_remote', side_effect=fake_fetch), patch('scouting.probe_recording', side_effect=fake_probe), \
                    patch('scouting.search_recordings') as title_search:
                first = store.start_discovery(plan['id'], ev_store, synchronous=True)
                self.assertEqual(len(probe_calls), 1)
                self.assertEqual({e['replayStatus'] for e in first['events']}, {'ready', 'not_checked'})
                self.assertEqual(sum(e['playedMatchCount'] for e in first['events']), 2)
                self.assertEqual(sum(e['readyMatchCount'] for e in first['events']), 1)

                probe_calls.clear()
                with patch.object(ev_store, 're_get', side_effect=AssertionError('Remaining replays should reuse the scan schedule')):
                    full = store.start_discovery(plan['id'], ev_store, synchronous=True, check_remaining=True)
                self.assertEqual(len(probe_calls), 1)
                self.assertEqual(sum(e['readyMatchCount'] for e in full['events']), 2)

                probe_calls.clear()
                full = store.start_discovery(plan['id'], ev_store, synchronous=True, check_remaining=True, refresh=True)
                self.assertEqual(len(probe_calls), 1)
                self.assertEqual(sum(e['readyMatchCount'] for e in full['events']), 2)
                title_search.assert_not_called()

    def test_phase3_find_team_appearances_keeps_plan_and_snapshot_intact(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            plan = store.save_plan({
                'name': 'Missing Footage Lookup', 'program': 'V5RC', 'season': '2026-2027', 'seasonId': 204,
                'targetEvent': {'sku': 'RE-V5RC-26-5084', 'eventId': 65084, 'name': 'Target Event'},
                'teams': [{'number': '777A', 'providerId': 77}],
            })
            snap = store._idle_snapshot(plan['id'], plan)
            snap.update(status='complete', events=[{'sku': 'RE-V5RC-26-8001', 'name': 'Existing Event', 'status': 'played', 'playedMatchCount': 1, 'matches': []}])
            store._write_json(store._snapshot_path(plan['id']), snap)

            vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
            season = {'id': 204, 'name': '2026-2027: Override'}
            def fake_re_get(path, query, token=''):
                self.assertEqual(path, 'events')
                return {'data': [
                    {'id': 65084, 'sku': 'RE-V5RC-26-5084', 'name': 'Target Event', 'start': '2026-12-01T00:00:00Z', 'program': vex, 'season': season},
                    {'id': 9200, 'sku': 'RE-V5RC-26-9200', 'name': 'Earlier Override Qualifier', 'start': '2026-10-18T00:00:00Z', 'program': vex, 'season': season},
                ], 'meta': {'last_page': 1}}

            ev_store.re_get = fake_re_get
            res = store.find_team_appearances(plan['id'], '777a', ev_store)
            self.assertEqual(res['team'], '777A')
            self.assertEqual([e['sku'] for e in res['events']], ['RE-V5RC-26-9200'])
            self.assertFalse(res['events'][0]['alreadyInPlan'])
            # Existing discovery snapshot and plan were not modified or reset
            self.assertEqual(store.discovery_status(plan['id'])['events'][0]['sku'], 'RE-V5RC-26-8001')

    def test_phase5_scouting_queue_multi_event_dedupe_partial_rejection_and_offline_clip(self):
        import shutil, subprocess
        from http.server import BaseHTTPRequestHandler
        if not shutil.which('ffmpeg'):
            self.skipTest('ffmpeg required for Phase 5 offline clip check')

        with tempfile.TemporaryDirectory() as media_dir:
            src_mp4 = Path(media_dir) / 'feed.mp4'
            subprocess.run([
                'ffmpeg', '-y', '-loglevel', 'error',
                '-f', 'lavfi', '-i', 'testsrc=size=320x180:rate=15',
                '-f', 'lavfi', '-i', 'sine',
                '-t', '12', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac',
                str(src_mp4),
            ], check=True)
            mp4_bytes = src_mp4.read_bytes()

            class MediaHandler(BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_GET(self):
                    self.send_response(200)
                    self.send_header('Content-Type', 'video/mp4')
                    self.send_header('Content-Length', str(len(mp4_bytes)))
                    self.end_headers()
                    self.wfile.write(mp4_bytes)

            media_srv = ThreadingHTTPServer(('127.0.0.1', 0), MediaHandler)
            threading.Thread(target=media_srv.serve_forever, daemon=True).start()
            video_link = f'http://127.0.0.1:{media_srv.server_port}/feed.mp4'
            plan = None
            saved_events_before = {e['sku'] for e in jobs.EVENTS.saved()}
            try:
                plan = self.post('/api/scouting/plans/save', {
                    'name': 'Phase 5 Multi Event Queue',
                    'program': 'V5RC',
                    'season': '2026-2027',
                    'seasonId': 204,
                    'teams': [{'number': '10F'}, {'number': '20G'}],
                })
                sku_a = 'RE-V5RC-26-9501'
                sku_b = 'RE-V5RC-26-9502'
                for s, k, lbl, url in [
                    (sku_a, '1:1', 'Q1', video_link),
                    (sku_b, '1:2', 'Q2', video_link),
                ]:
                    jobs.SCOUTING._write_cache(f'events/{s}.json', {
                        'schema': 2,
                        'sku': s,
                        'eventId': 9501,
                        'name': f'Event {s}',
                        'divisions': [{'id': '1', 'name': 'Main'}],
                        'matches': [{
                            'key': k, 'id': 1, 'label': lbl, 'name': lbl, 'divisionId': '1', 'division': 'Main',
                            'started': '2026-11-22T10:00:00Z', 'scored': True,
                            'teams': ['10F', '20G'],
                            'alliances': [{'color': 'red', 'teams': ['10F'], 'score': 40}, {'color': 'blue', 'teams': ['20G'], 'score': 20}],
                        }, {
                            'key': '1:99', 'id': 99, 'label': 'Q99', 'name': 'Q99', 'divisionId': '1', 'division': 'Main',
                            'started': '2026-11-22T11:00:00Z', 'scored': True,
                            'teams': ['10F'],
                            'alliances': [{'color': 'red', 'teams': ['10F'], 'score': 10}],
                        }],
                    })
                jobs.SCOUTING.calibrate_scouting_match(plan['id'], sku_a, '1:1', video_link, 1.0, False, jobs.EVENTS)
                jobs.SCOUTING.calibrate_scouting_match(plan['id'], sku_b, '1:2', video_link, 2.0, False, jobs.EVENTS)

                # Unauthenticated /api/scouting/queue must fail with 403
                with self.assertRaises(HTTPError) as auth_err:
                    self.post('/api/scouting/queue', {'planId': plan['id'], 'sku': sku_a, 'keys': ['1:1']}, token='bad')
                self.assertEqual(auth_err.exception.code, 403)

                # Enqueue Event A with valid + duplicate + stale/unready key -> accepts 1:1 once, rejects 1:99 & 1:missing
                res_a = self.post('/api/scouting/queue', {
                    'planId': plan['id'], 'sku': sku_a,
                    'keys': ['1:1', '1:1', '1:99', '1:missing'],
                    'mode': 'fixed', 'duration': 6, 'before': 0,
                })
                self.assertEqual(len(res_a['added']), 1)
                self.assertEqual(res_a['acceptedKeys'], ['1:1'])
                self.assertEqual([r['key'] for r in res_a['rejected']], ['1:99', '1:missing'])
                clip_id_a = res_a['added'][0]

                # Rapid duplicate enqueue for same match does NOT create a second job
                res_dup = self.post('/api/scouting/queue', {
                    'planId': plan['id'], 'sku': sku_a, 'keys': ['1:1'], 'mode': 'fixed', 'duration': 6, 'before': 0,
                })
                self.assertEqual(res_dup['added'], [])
                self.assertEqual(res_dup['skipped'], ['1:1'])
                self.assertEqual(res_dup['existing']['1:1']['id'], clip_id_a)

                # Enqueue Event B across second outside-library event
                res_b = self.post('/api/scouting/queue', {
                    'planId': plan['id'], 'sku': sku_b, 'keys': ['1:2'], 'mode': 'fixed', 'duration': 6, 'before': 0,
                })
                self.assertEqual(res_b['acceptedKeys'], ['1:2'])

                # Verify DATA/events (On This Mac) stayed clean
                self.assertEqual({e['sku'] for e in jobs.EVENTS.saved()}, saved_events_before)

                # Run real jobs.process_clip on clip_id_a (copy fixture source on yt_dlp download, run real ffmpeg encode)
                def run_fixture(job, args):
                    if 'yt_dlp' in args:
                        shutil.copy(src_mp4, jobs.DATA / job / 'source.mp4')
                    else:
                        subprocess.run(args, check=True, capture_output=True)

                with patch.object(jobs, 'shared_recording', return_value=None), patch.object(jobs, 'run', side_effect=run_fixture):
                    jobs.process_clip(clip_id_a)
                with jobs.db() as c:
                    row = dict(c.execute('SELECT * FROM clips WHERE id=?', (clip_id_a,)).fetchone())
                self.assertEqual(row['status'], 'ready', row['detail'])
                self.assertEqual(row['event_ref'], sku_a)
                self.assertEqual(row['match_ref'], '1:1')
                clip_file = jobs.DATA / clip_id_a / 'clip.mp4'
                self.assertTrue(clip_file.exists() and clip_file.stat().st_size > 0)
                with urlopen(f'{self.base}/video/{clip_id_a}') as r:
                    self.assertEqual(r.status, 200)
                    self.assertGreater(len(r.read()), 0)

                # Clean up queued clip rows so subsequent tests stay isolated
                with jobs.db() as c:
                    c.execute('DELETE FROM clips WHERE event_ref IN (?, ?)', (sku_a, sku_b))
            finally:
                if plan:
                    self.post('/api/scouting/plans/delete', {'id': plan['id']})
                media_srv.shutdown()
                media_srv.server_close()

    def test_phase6_full_scouting_lifecycle_fixture(self):
        from events import Events
        with tempfile.TemporaryDirectory() as tmp:
            store, ev_store = Scouting(tmp), Events(tmp)
            # 1. Link an upcoming event plan with pasted/official roster & My Team + star
            plan = store.save_plan({
                'name': 'Phase 6 Acceptance Event',
                'program': 'V5RC',
                'season': '2026-2027',
                'seasonId': 204,
                'rosterSource': 'event',
                'targetEvent': {'sku': 'RE-V5RC-26-4355', 'eventId': 4355, 'name': 'Mecha Mayhem'},
                'teams': [
                    {'number': '96Z', 'providerId': 1},
                    {'number': '10F', 'providerId': 2},
                    {'number': '20G', 'providerId': 3},
                    {'number': '30H', 'providerId': 4},
                ],
                'myTeam': '96Z',
                'starredTeams': ['10F'],
            })

            # 2. Roster refresh adds 40J and drops 30H while preserving 10F star
            plan = store.save_plan(dict(plan, teams=[
                {'number': '96Z', 'providerId': 1},
                {'number': '10F', 'providerId': 2},
                {'number': '20G', 'providerId': 3},
                {'number': '40J', 'providerId': 5},
            ]))
            self.assertEqual(plan['starredTeams'], ['10F'])
            self.assertEqual(plan['rosterRevision'], 2)

            vex = {'id': 1, 'name': 'VEX V5 Robotics Competition'}
            season = {'id': 204, 'name': '2026-2027: Override'}
            ev_good = {'id': 9601, 'sku': 'RE-V5RC-26-9601', 'name': 'West Coast Qualifier', 'start': '2026-11-10T00:00:00Z', 'program': vex, 'season': season, 'divisions': [{'id': 1, 'name': 'Main'}]}
            ev_gap = {'id': 9602, 'sku': 'RE-V5RC-26-9602', 'name': 'Collingwood No Stream', 'start': '2026-11-12T00:00:00Z', 'program': vex, 'season': season, 'divisions': [{'id': 1, 'name': 'Main'}]}

            def fake_re_get(path, query, token=''):
                if path == 'events':
                    return {'data': [ev_good, ev_gap], 'meta': {'last_page': 1}}
                if path == 'events/9601/divisions/1/matches':
                    return {'data': [
                        {'id': 1, 'name': 'Qualifier 1', 'started': '2026-11-10T10:30:00Z', 'scored': True,
                         'alliances': [{'color': 'red', 'score': 50, 'teams': [{'team': {'name': '10F'}}]}, {'color': 'blue', 'score': 20, 'teams': []}]},
                    ], 'meta': {'last_page': 1}}
                if path == 'events/9602/divisions/1/matches':
                    return {'data': [
                        {'id': 2, 'name': 'Qualifier 2', 'started': '2026-11-12T10:30:00Z', 'scored': True,
                         'alliances': [{'color': 'red', 'score': 30, 'teams': [{'team': {'name': '20G'}}]}, {'color': 'blue', 'score': 15, 'teams': []}]},
                    ], 'meta': {'last_page': 1}}
                if path.endswith('/teams'):
                    return {'data': [], 'meta': {'last_page': 1}}
                self.fail(f'Unexpected {path}')

            def fake_fetch(url, token=None):
                if 'openscout.ing' in url and '9601' in url:
                    return {'webcast': {'links': [{'url': 'https://www.youtube.com/watch?v=Accept12345', 'label': 'Stream'}]}}
                return {'webcast': {'links': []}, 'streams': []}

            def fake_probe(url, cache_dir=None):
                return {'title': 'Stream', 'duration': 7200, 'wasLive': True, 'startEstimate': '2026-11-10T10:00:00Z', 'recordings': []}

            ev_store.re_get = fake_re_get
            with patch('scouting.fetch_remote', side_effect=fake_fetch), patch('scouting.probe_recording', side_effect=fake_probe):
                snap = store.start_discovery(plan['id'], ev_store, synchronous=True)

            self.assertEqual(snap['status'], 'complete')
            by_sku = {e['sku']: e for e in snap['events']}
            self.assertEqual(by_sku['RE-V5RC-26-9601']['matches'][0]['readiness'], 'ready')
            self.assertEqual(by_sku['RE-V5RC-26-9602']['matches'][0]['readiness'], 'no_replay')

            # 3. Recover 9602 gap via manual calibration, then simulate offline relaunch with fresh Scouting(tmp)
            recovered = store.calibrate_scouting_match(
                plan['id'], 'RE-V5RC-26-9602', '1:2', 'https://www.youtube.com/watch?v=GapFix12345', 300.0, False, ev_store
            )
            self.assertEqual(sum(e['readyMatchCount'] for e in recovered['events']), 2)
            self.assertEqual(ev_store.saved(), [])

            # Offline relaunch loads plan and snapshot intact from disk without network
            reloaded_store = Scouting(tmp)
            self.assertEqual(len(reloaded_store.list_plans()['plans']), 1)
            offline_snap = reloaded_store.discovery_status(plan['id'])
            self.assertEqual(sum(e['readyMatchCount'] for e in offline_snap['events']), 2)


if __name__ == '__main__':
    unittest.main()
