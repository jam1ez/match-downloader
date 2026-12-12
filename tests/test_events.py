import json, sys, tempfile, unittest
from pathlib import Path
from urllib.error import HTTPError
from email.message import Message
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from events import EventRateLimit, Events, label, normalize, match_format, remote
from event_streams import normalize_stream, recording_key

class EventTests(unittest.TestCase):
    def test_slugger_recordings_seed_once_and_preserve_existing_edits(self):
        sku = 'VE-V5-26-65538'
        expected = {'2026-12-06': 'youtube:z9TfPwHwjsI', '2026-12-07': 'youtube:fuyF78qDWdY'}
        with tempfile.TemporaryDirectory() as tmp:
            events = Events(tmp)
            event = {'sku': sku, 'matches': [], 'divisions': [{'id': '1', 'name': 'Division 1'}]}
            existing = normalize_stream(event, {'url': 'https://youtu.be/z9TfPwHwjsI', 'date': '2026-12-06',
                                                'divisionId': '1', 'label': 'My Sunday recording'})
            events.write(sku, dict(event, streams=[existing], autoTiming={'checked': 1}))
            with patch('events.remote', side_effect=AssertionError('cached load must stay offline')):
                loaded = events.load(sku)
                self.assertEqual({s['date']: recording_key(s['url']) for s in loaded['streams']}, expected)
                self.assertEqual(len(loaded['streams']), 2)
                self.assertEqual(loaded['streams'][0], existing)
                self.assertIsNone(loaded.get('autoTiming'))
                events.delete_stream(sku, loaded['streams'][1]['id'])
                self.assertEqual(events.load(sku)['streams'], [existing])
            payload = {'data': [{'id': 65538, 'divisions': [{'id': 1, 'name': 'Division 1'}]}]}
            with patch.object(events, 're_get', side_effect=[payload, {'data': []}] * 2):
                self.assertEqual(events.load(sku, refresh=True, schedule_only=True)['streams'], [existing])
                events.remove(sku)
                fresh = events.load(sku, schedule_only=True)
                self.assertEqual({s['date']: recording_key(s['url']) for s in fresh['streams']}, expected)
                self.assertTrue(all(s['divisionId'] == '1' and s['syncMode'] == 'none' for s in fresh['streams']))

    def test_slugger_middle_school_is_available_across_catalogue_refreshes(self):
        sku = 'VE-V5-26-65538'
        other_sku = 'RE-V5RC-25-0147'
        with tempfile.TemporaryDirectory() as tmp:
            events = Events(tmp)
            with patch('events.remote', side_effect=ValueError('offline')):
                offline = events.catalogue()
                self.assertTrue(offline['offline'])
                self.assertEqual([event['sku'] for event in offline['events']], [sku])
                events.write('catalogue', [{'sku': other_sku, 'name': 'Ignite', 'divisions': {}}])
                self.assertEqual([event['sku'] for event in events.catalogue()['events']], [other_sku, sku])
                self.assertEqual([event['sku'] for event in events.catalogue(True)['events']], [other_sku, sku])
            with patch('events.remote', return_value=[{'sku': other_sku}]):
                refreshed = events.catalogue(True)
                self.assertFalse(refreshed['offline'])
                self.assertEqual([event['sku'] for event in refreshed['events']], [other_sku, sku])
            routes = [{'sku': other_sku}, {'sku': sku, 'label': 'Slugger MS', 'divisionNames': {'1': 'Nucor'}}]
            with patch('events.remote', return_value=routes):
                online = events.catalogue(True)
                self.assertFalse(online['offline'])
                self.assertEqual([event['sku'] for event in online['events']], [other_sku, sku])
                self.assertEqual(online['events'][1]['divisions'], {'1': 'Nucor'})
                self.assertIn('Louisville', online['events'][1]['name'])

    def test_schedule_only_load_defers_recording_feed_and_preserves_calibration(self):
        with tempfile.TemporaryDirectory() as tmp:
            events = Events(tmp)
            sku = 'RE-V5RC-26-7001'
            schedule = {'data': [{'id': 1, 'name': 'Fixture', 'divisions': [{'id': 1, 'name': 'Main'}]}]}
            matches = {'data': [{'id': 1, 'name': 'Q1'}, {'id': 2, 'name': 'Q2'}]}
            with patch.object(events, 're_get', side_effect=[schedule, matches]), patch(
                'events.remote', side_effect=AssertionError('schedule should return before timing is looked up')
            ):
                loaded = events.load(sku, schedule_only=True)
            self.assertEqual(len(loaded['matches']), 2)
            self.assertTrue(loaded['recordingFeedPending'])
            events.calibrate(sku, '1:1', 'https://vimeo.com/123', 45)
            feed = [{'id': i, 'name': f'Q{i}', 'timestamp': 100 * i,
                     'livestreamLink': 'https://vimeo.com/123'} for i in (1, 2)]
            with patch.object(events, '_timing_feed', return_value=feed), patch('webcast.discover', return_value={'candidates': []}):
                checked = events.discover_streams(sku)
            self.assertFalse(checked['recordingFeedPending'])
            self.assertEqual([row['timestamp'] for row in checked['matches']], [45, 200])

    def test_saved_event_index_tracks_changes_without_reopening_match_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            events = Events(tmp)
            sku = 'RE-V5RC-26-7001'
            events.write(sku, {'sku': sku, 'name': 'First', 'matches': []})
            self.assertEqual(events.saved()[0]['name'], 'First')
            events.write(sku, {'sku': sku, 'name': 'Updated', 'matches': []})
            with patch.object(events, 'read', side_effect=AssertionError('warm catalogue should reuse the index')):
                self.assertEqual(events.saved()[0]['name'], 'Updated')
            events.remove(sku)
            self.assertEqual(events.saved(), [])
    def test_rate_limit_honors_provider_cooldown_across_requests(self):
        headers = Message()
        headers['Retry-After'] = '120'
        error = HTTPError('https://openscout.ing/api/re/events', 429, 'Limited', headers, None)
        with tempfile.TemporaryDirectory() as tmp, patch('events.urlopen', side_effect=error) as upstream:
            events = Events(tmp)
            with self.assertRaises(EventRateLimit) as first:
                events.re_get('events')
            self.assertEqual(first.exception.retry_after, 120)
            self.assertIn('VEX Events API key', str(first.exception))
            with self.assertRaises(EventRateLimit) as second:
                events.re_get('teams')
            self.assertGreater(second.exception.retry_after, 110)
            self.assertEqual(upstream.call_count, 1)

    def test_vex_key_is_sent_as_a_bearer_without_proxy_headers(self):
        url = 'https://events.vex.com/api/v2/events'
        with patch('events.urlopen', side_effect=HTTPError(url, 401, 'Unauthorized', None, None)) as upstream:
            with self.assertRaisesRegex(ValueError, 'rejected the API key'):
                remote(url, 'fixture-token')
        request = upstream.call_args.args[0]
        self.assertEqual(request.get_header('Authorization'), 'Bearer fixture-token')
        self.assertNotIn('Authorization', request.headers)
        self.assertIsNone(request.get_header('Origin'))

    def test_labels(self):
        for raw,want in [('Qualifier #67','Q67'),('Qualification #067','Q67'),('q67','Q67'),('QF #1-1','QF1-1'),('SF #2-1','SF2-1'),('Final #1-2','F1-2'),('R16 #8-1','R168-1')]:
            self.assertEqual(label(raw),want)
    def test_match_format_uses_program(self):
        self.assertEqual(match_format({'sku':'VE-V5-26-65786','program':{'code':'V5RC'}}),'two-phase')
        self.assertEqual(match_format({'sku':'VE-XX-26-1','program':{'code':'VIQRC'}}),'single-phase')
        self.assertEqual(match_format({'sku':'RE-VIQRC-25-1'}),'single-phase')
        self.assertEqual(match_format({'sku':'RE-VURC-25-1','program':{'code':'VURC'}}),'two-phase')
    def test_missing_timing(self):
        for time in (None,-1,float('nan')):
            self.assertFalse(normalize({'id':1,'name':'Q67','timestamp':time,'livestreamLink':'https://vimeo.com/1'})['available'])
        self.assertFalse(normalize({'id':1,'name':'Q67','timestamp':0,'outside':'beforeStart','livestreamLink':'https://vimeo.com/1'})['available'])
    def test_offline_schedule_and_calibration(self):
        with tempfile.TemporaryDirectory() as tmp:
            events=Events(tmp)
            routes=[{'sku':'RE-V5RC-25-0147','label':'Ignite','divisionNames':{'1':'Volcanic','2':'Glacial'}}]
            rows=[{'id':1,'name':'Qualifier #67','divisionId':1,'timestamp':100,'livestreamLink':'https://youtube.com/watch?v=abc'},{'id':2,'name':'Qualifier #67','divisionId':2,'timestamp':200,'livestreamLink':'https://youtube.com/watch?v=xyz'},{'id':3,'name':'QF #1-1','divisionId':1,'timestamp':None}]
            with patch('events.remote',side_effect=[routes,rows,ValueError('official unavailable')]):
                self.assertIn('RE-V5RC-25-0147', [event['sku'] for event in events.catalogue()['events']])
                d=events.load('https://events.vex.com/RE-V5RC-25-0147.html')
            self.assertEqual(len(d['matches']),3)
            self.assertEqual({m['division'] for m in d['matches']},{'Volcanic','Glacial'})
            with patch('events.remote',side_effect=ValueError('offline')):
                self.assertTrue(Events(tmp).load(d['sku'])['cached'])
                self.assertTrue(events.catalogue(True)['offline'])
            events.calibrate(d['sku'],'1:3','https://vimeo.com/123',600)
            self.assertTrue(next(m for m in events.load(d['sku'])['matches'] if m['key']=='1:3')['available'])
            with patch('events.remote',side_effect=[rows,ValueError('official unavailable')]):
                refreshed=events.load(d['sku'],True)
            calibrated=next(m for m in refreshed['matches'] if m['key']=='1:3')
            self.assertEqual(calibrated['timestamp'],600)
            self.assertEqual(calibrated['timing'],'Manual calibration')
    def test_recording_anchor_respects_division_and_day(self):
        with tempfile.TemporaryDirectory() as tmp:
            e=Events(tmp);sku='RE-V5RC-25-0147'
            def m(id,div,started):return {'key':str(div)+':'+str(id),'divisionId':str(div),'started':started,'scheduled':None,'available':False}
            e.write(sku,{'sku':sku,'matches':[m(1,1,'2026-11-01T10:00:00Z'),m(2,1,'2026-11-01T10:05:00Z'),m(3,2,'2026-11-01T10:05:00Z'),m(4,1,'2026-11-02T10:05:00Z')]})
            result=e.map_recording(sku,'1:1','https://vimeo.com/123',100)
            self.assertEqual(result['changed'],2)
            rows=result['event']['matches']
            self.assertEqual(rows[1]['timestamp'],400)
            self.assertFalse(rows[2]['available']);self.assertFalse(rows[3]['available'])
    def test_pagination(self):
        with tempfile.TemporaryDirectory() as tmp:
            e=Events(tmp)
            responses=[[],{'data':[{'id':99,'name':'Example','divisions':[{'id':1,'name':'Main'}]}]}, {'data':[{'id':1,'name':'Qualifier #1','round':2,'matchnum':1}],'meta':{'last_page':2}}, {'data':[{'id':2,'name':'QF #1-1'}],'meta':{'last_page':2}}]
            with patch('events.remote',side_effect=responses) as r:
                d=e.load('RE-V5RC-25-0147',token='test-token')
            self.assertEqual(len(d['matches']),2)
            self.assertIn('page=2',r.call_args[0][0])
            self.assertIn('events.vex.com',r.call_args[0][0])

class WorldsTests(unittest.TestCase):
    def test_boxcast_mapping(self):
        from worlds import timestamps
        event={'sku':'RE-V5RC-24-8909','start':'2025-05-06T00:00:00-05:00','divisions':[{'id':1,'name':'Arts'}]}
        rows=[{'id':42,'divisionId':1,'started':'2025-05-06T10:10:00-05:00'}]
        def fetch(url):return [{'id':'abc','name':'Qualification Matches (Arts)','starts_at':'2025-05-06T10:00:00-05:00','stops_at':'2025-05-06T18:00:00-05:00'}]
        result=timestamps(event,rows,fetch)
        self.assertEqual(result[0]['timestamp'],600)
        self.assertEqual(result[0]['livestreamLink'],'https://boxcast.tv/view/abc')

if __name__=='__main__':unittest.main()
