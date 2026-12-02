"""Local scouting plans, event search, and opponent past-match discovery."""
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from collections import deque
from datetime import datetime
import copy
import hashlib
import inspect
import json
from pathlib import Path
import re
import threading
import time
import uuid

from auto_timing import auto_time as run_auto_time, canonical as canonical_video_url, probe as probe_stream, search_recordings as search_event_recordings
from event_streams import apply_streams, event_days, match_date, normalize_stream, timestamp as parse_stream_timestamp, video_url
from events import EventRateLimit, MAX_RATE_LIMIT_WAIT, match_format, normalize as normalize_match, remote as events_remote
from webcast import discover as webcast_discover
from worlds import season as worlds_season, timestamps as worlds_timestamps

SUPPORTED_PROGRAMS = ('V5RC', 'VIQRC', 'VURC', 'VAIRC')
PROGRAM_IDS = dict(zip(SUPPORTED_PROGRAMS, (1, 41, 4, 57)))
ID_TO_PROGRAM = {v: k for k, v in PROGRAM_IDS.items()}
SKU_PROGRAMS = {
    'V5': 'V5RC', 'V5RC': 'V5RC', 'VRC': 'V5RC',
    'IQ': 'VIQRC', 'VIQC': 'VIQRC', 'VIQRC': 'VIQRC',
    'U': 'VURC', 'VURC': 'VURC',
    'AI': 'VAIRC', 'VAIC': 'VAIRC', 'VAIRC': 'VAIRC',
}
ROSTER_SOURCES = ('paste', 'tsv', 'csv', 'event')
PLAN_ID_RE = re.compile(r'[a-f0-9]{8,64}')
RETRY_DELAYS = (0.5, 1.5)
RATE_LIMIT_RETRY_DELAYS = (3, 6)
SNAPSHOT_FLUSH_INTERVAL = 2.5
FINISHED_EVENT_CACHE_TTL = 14 * 86400
OVERRIDE_SEASON = '2026-2027: Override'
V5_OVERRIDE_SEASON_ID = 204
_PERMANENT_MEDIA_RE = re.compile(
    r'only works when logged-in|HTTP Error 401|Private video|Video unavailable|This video is unavailable|is not available|Sign in to confirm your age|members-only|Unsupported URL|DRM protected|Requested format is not available',
    re.I,
)


def fetch_remote(url, token=None):
    return events_remote(url, token=token)


def probe_recording(url, cache_dir=None):
    return probe_stream(url, cache_dir=cache_dir)


def search_recordings(event):
    return search_event_recordings(event)


def _clean_text(value, limit=200):
    if value is None:
        return None
    text = str(value).strip()
    return text[:limit] if text else None


def _fetch_with_retry(events, path, query, token='', cancel=None):
    for attempt in range(len(RETRY_DELAYS) + 1):
        if cancel is not None and cancel.is_set():
            raise ValueError('Scan stopped')
        try:
            return events.re_get(path, query, token)
        except ValueError as err:
            msg = str(err)
            retryable = ('HTTP 429' in msg or 'Cannot reach' in msg)
            if not retryable or attempt == len(RETRY_DELAYS):
                raise
            delay = RETRY_DELAYS[attempt]
            if 'HTTP 429' in msg:
                retry_after = err.retry_after if isinstance(err, EventRateLimit) else None
                delay = RATE_LIMIT_RETRY_DELAYS[attempt] if retry_after is None else retry_after
                if delay > MAX_RATE_LIMIT_WAIT:
                    raise
            if delay > 0:
                if cancel is None:
                    time.sleep(delay)
                elif cancel.wait(delay):
                    raise ValueError('Scan stopped') from None


def _pages(fetch, path, query):
    for page in range(1, 101):
        result = fetch(path, {**query, 'page': page, 'per_page': 250})
        if not isinstance(result, dict) or not isinstance(result.get('data'), list):
            raise ValueError('VEX Events returned an unreadable list')
        yield from result['data']
        if page >= int((result.get('meta') or {}).get('last_page', 1) or 1):
            return
    raise ValueError('VEX Events returned too many pages')


def _location(data):
    if not isinstance(data, dict):
        return None
    return ', '.join(dict.fromkeys(filter(None, (_clean_text(data.get(key)) for key in ('city', 'region', 'country'))))) or None


def _team(row):
    return {
        'number': str(row.get('number') or '').strip().upper(),
        'providerId': row.get('id'),
        'name': row.get('team_name'),
        'organization': row.get('organization'),
        'location': _location(row.get('location')),
    }


def _date_order(value):
    try:
        stamp = datetime.fromisoformat((value or '').replace('Z', '+00:00'))
        return stamp.timestamp()
    except (AttributeError, ValueError, OverflowError):
        return float('-inf')


def _snapshot_event_order(event):
    order = {'played': 0, 'registered_only': 1, 'loading': 2, 'failed': 3}
    return (order.get(event.get('status'), 9), -_date_order(event.get('start')), event.get('sku', ''))


def _program_code(row, fallback='V5RC'):
    prog = row.get('program') if isinstance(row, dict) else None
    if isinstance(prog, dict):
        pid = prog.get('id')
        if pid in ID_TO_PROGRAM:
            return ID_TO_PROGRAM[pid]
        code = str(prog.get('code') or '').strip().upper()
        if code in SUPPORTED_PROGRAMS:
            return code
    sku_parts = str((row or {}).get('sku') or '').upper().split('-')
    return SKU_PROGRAMS.get(sku_parts[1], fallback) if len(sku_parts) > 1 else fallback


def _event_url(program, sku):
    kind = {
        'VIQRC': 'vex-iq-competition',
        'VURC': 'college-competition',
        'VAIRC': 'vex-ai-competition',
    }.get(program, 'vex-robotics-competition')
    return f'https://events.vex.com/robot-competitions/{kind}/{sku}.html'


def _event_option(row, program, events):
    sku = events.sku(row['sku'])
    resolved_program = _program_code(row, program)
    season = row.get('season') or {}
    season_name = _clean_text(season.get('name')) if isinstance(season, dict) else _clean_text(season)
    return {
        'targetEvent': {
            'sku': sku,
            'name': row.get('name') or sku,
            'eventId': row.get('id'),
            'start': row.get('start'),
            'end': row.get('end'),
            'sourceUrl': _event_url(resolved_program, sku),
        },
        'program': resolved_program,
        'season': season_name or '',
        'seasonId': season.get('id') if isinstance(season, dict) else None,
        'location': _location(row.get('location')),
    }


def _extract_direct_skus(raw_query, events):
    tokens = [tok for tok in re.split(r'[\s,;]+', str(raw_query or '').strip()) if tok]
    if not tokens:
        return []
    seen = set()
    skus = []
    for tok in tokens:
        try:
            sku = events.sku(tok)
        except ValueError:
            return []
        if sku not in seen:
            seen.add(sku)
            skus.append(sku)
    if len(skus) > 100:
        raise ValueError('Paste up to 100 event codes or links at once')
    return skus


def _local_event_option(sku, local, prog_code, fallback_season='', fallback_season_id=None, name=None):
    season_obj = local.get('season') if isinstance(local, dict) else None
    season_name = _clean_text(season_obj.get('name')) if isinstance(season_obj, dict) else _clean_text(season_obj)
    season_id = season_obj.get('id') if isinstance(season_obj, dict) else (local.get('seasonId') if isinstance(local, dict) else None)
    return {
        'targetEvent': {
            'sku': sku,
            'name': (local.get('name') if isinstance(local, dict) else None) or name or sku,
            'eventId': local.get('id') if isinstance(local, dict) else None,
            'start': local.get('start') if isinstance(local, dict) else None,
            'end': local.get('end') if isinstance(local, dict) else None,
            'sourceUrl': (local.get('sourceUrl') if isinstance(local, dict) else None) or _event_url(prog_code, sku),
        },
        'program': prog_code,
        'season': season_name or fallback_season or '',
        'seasonId': season_id if isinstance(season_id, int) else fallback_season_id,
        'location': _location(local.get('location')) if isinstance(local, dict) else None,
    }


def _match_played(match_dict):
    if match_dict.get('started'):
        return True
    if isinstance(match_dict.get('scored'), bool):
        return match_dict['scored']
    for alliance in match_dict.get('alliances') or []:
        if alliance.get('score') is not None:
            return True
    return False


def _is_override_name(name):
    text = str(name or '').casefold()
    return bool(re.search(r'\b2026\s*[-–—]\s*2027\b', text) and re.search(r'\boverride\b', text))


def _is_override_event(season_id, season_name, override_id):
    if season_id is not None:
        return str(season_id) == str(override_id)
    return _is_override_name(season_name)


class Scouting:
    def __init__(self, root):
        self.root = Path(root) / 'scouting'
        self.plans_dir = self.root / 'plans'
        self.cache_dir = self.root / 'cache'
        self.plans_dir.mkdir(parents=True, exist_ok=True)
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        (self.cache_dir / 'events').mkdir(parents=True, exist_ok=True)
        (self.cache_dir / 'overrides').mkdir(parents=True, exist_ok=True)
        (self.cache_dir / 'stream-metadata').mkdir(parents=True, exist_ok=True)
        self.lock = threading.RLock()
        self._jobs = {}

    def defaults(self):
        today = datetime.now()
        year = today.year + (today.month >= 6)
        season_info = worlds_season()
        if isinstance(season_info, dict):
            raw_year = str(season_info.get('year') or '').strip()
            if re.fullmatch(r'\d{4}', raw_year):
                year = max(year, int(raw_year))
        season = f'{year - 1}-{year}'
        return {'program': 'V5RC', 'season': season, 'budgetMinutes': 20}

    def _read_cache(self, rel_path, ttl_seconds):
        path = self.cache_dir / rel_path
        if not path.exists():
            return None
        try:
            data = json.loads(path.read_text(encoding='utf-8'))
            if ttl_seconds is not None and time.time() - float(data.get('checked') or 0) > ttl_seconds:
                return None
            return data
        except (OSError, ValueError, TypeError):
            return None

    def _write_cache(self, rel_path, payload):
        path = self.cache_dir / rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        data = dict(payload, checked=time.time())
        tmp = path.with_suffix(f'.{uuid.uuid4().hex[:8]}.tmp')
        tmp.write_text(json.dumps(data), encoding='utf-8')
        tmp.replace(path)

    def _override_path(self, sku):
        return self.cache_dir / 'overrides' / f'{sku}.json'

    def _read_override(self, sku):
        path = self._override_path(sku)
        if not path.exists():
            return {}
        try:
            data = json.loads(path.read_text(encoding='utf-8'))
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError, TypeError):
            return {}

    def _write_override(self, sku, payload):
        path = self._override_path(sku)
        path.parent.mkdir(parents=True, exist_ok=True)
        data = dict(payload, updatedAt=time.time())
        tmp = path.with_suffix(f'.{uuid.uuid4().hex[:8]}.tmp')
        tmp.write_text(json.dumps(data), encoding='utf-8')
        tmp.replace(path)

    def _call_probe(self, url):
        cache_dir = self.cache_dir / 'stream-metadata'
        try:
            sig = inspect.signature(probe_recording)
            accepts_cache = 'cache_dir' in sig.parameters or len(sig.parameters) >= 2
        except (ValueError, TypeError):
            accepts_cache = False
        if accepts_cache:
            return probe_recording(url, cache_dir=cache_dir)
        return probe_recording(url)

    def _evaluate_event_replays(
        self,
        sku,
        meta,
        raw_matches,
        events,
        opponent_set=None,
        source='remote',
        program=None,
        scan_probe_cache=None,
        probe_lock=None,
        scan_inflight=None,
        force_recheck=False,
        run_webcast=True,
        run_probe=True,
        search_titles=True,
        schedule_only=False,
    ):
        local_event = events.read(sku)
        override = self._read_override(sku)

        raw_divs = meta.get('divisions') or (local_event or {}).get('divisions') or []
        div_names = {}
        for d in raw_divs:
            if isinstance(d, dict) and d.get('id') is not None:
                did = str(d['id'])
                div_names[did] = str(d.get('name') or f'Division {did}')

        working_matches = []
        for idx, m in enumerate(raw_matches or []):
            mc = copy.deepcopy(m)
            did = str(mc.get('divisionId') or '1')
            mc['divisionId'] = did
            mc['division'] = mc.get('division') or div_names.get(did) or f'Division {did}'
            div_names.setdefault(did, mc['division'])
            if 'id' not in mc or mc['id'] is None:
                mc['id'] = idx + 1
            working_matches.append(mc)

        divisions = [{'id': did, 'name': name} for did, name in sorted(div_names.items())]
        if not divisions:
            divisions = [{'id': '1', 'name': 'Main'}]

        # Merge streams: library streams first, then scouting override streams by id
        stream_by_id = {}
        stream_order = []
        for src_list in ((local_event or {}).get('streams') or [], override.get('streams') or []):
            for s in src_list:
                if not isinstance(s, dict):
                    continue
                sc = copy.deepcopy(s)
                sid = str(sc.get('id') or uuid.uuid4().hex)
                sc['id'] = sid
                sc['divisionId'] = str(sc.get('divisionId') or '*')
                if sid not in stream_by_id:
                    stream_order.append(sid)
                stream_by_id[sid] = sc
        merged_streams = [stream_by_id[sid] for sid in stream_order]

        # Apply explicit manual calibrations (library first, scouting override second)
        lib_calibrations = {}
        if isinstance(local_event, dict):
            for lm in local_event.get('matches') or []:
                lkey = str(lm.get('key') or '')
                if not lkey:
                    continue
                if isinstance(lm.get('_manualVideo'), dict):
                    lib_calibrations[lkey] = dict(lm['_manualVideo'])
                elif lm.get('timing') in ('Manual calibration', 'Recording calibration') and lm.get('url'):
                    lib_calibrations[lkey] = {
                        'timestamp': lm.get('timestamp'),
                        'url': lm.get('url'),
                        'available': bool(lm.get('available', True)),
                        'timing': lm.get('timing'),
                    }
        override_calibrations = override.get('manualCalibrations') if isinstance(override.get('manualCalibrations'), dict) else {}
        for m in working_matches:
            mkey = str(m.get('key') or '')
            cal = override_calibrations.get(mkey) or lib_calibrations.get(mkey)
            if isinstance(cal, dict) and cal.get('url') and cal.get('timestamp') is not None:
                manual = {
                    'timestamp': cal.get('timestamp'),
                    'url': cal.get('url'),
                    'available': True,
                    'timing': cal.get('timing') or 'Manual calibration',
                }
                m.update(manual)
                m['_manualVideo'] = dict(manual)

        prog_code = program or meta.get('program') or ((local_event or {}).get('program') or {}).get('code') or ''
        working_event = {
            'sku': sku,
            'id': meta.get('eventId') or (local_event or {}).get('id'),
            'name': meta.get('name') or (local_event or {}).get('name') or sku,
            'start': meta.get('start') or (local_event or {}).get('start'),
            'end': meta.get('end') or (local_event or {}).get('end'),
            'level': meta.get('level') or (local_event or {}).get('level'),
            'program': {'code': prog_code} if prog_code else (local_event or {}).get('program'),
            'season': {'id': meta.get('seasonId'), 'name': meta.get('season')},
            'divisions': divisions,
            'matches': working_matches,
            'streams': merged_streams,
            'discovery': override.get('discovery') or (local_event or {}).get('discovery'),
            'recordingDurations': dict(override.get('recordingDurations') or (local_event or {}).get('recordingDurations') or {}),
            'timingOffset': override.get('timingOffset') if override.get('timingOffset') is not None else ((local_event or {}).get('timingOffset') or 0),
        }

        days = event_days(working_event)
        played_matches = [m for m in working_matches if _match_played(m)]
        relevant_played = [
            m for m in played_matches
            if not opponent_set or any(str(t).upper() in opponent_set for t in (m.get('teams') or []))
        ]
        if not relevant_played and not force_recheck:
            apply_streams(working_event)
            return {
                'matches': working_matches,
                'replayStatus': 'none',
                'replayChecked': None,
                'replayErrors': [],
                'readyMatchCount': 0,
                'needsTimingCount': 0,
                'replayCandidates': [],
                'recordings': [self._public_stream(s) for s in working_event.get('streams') or []],
                'days': days,
                'divisions': divisions,
            }

        finished = 0 < _date_order(working_event.get('end')) < time.time() - 86400
        replay_cache_name = f'replays/{sku}.json'
        cache_key = None
        if finished and run_webcast and run_probe:
            inputs = {k: v for k, v in working_event.items() if k != 'discovery'}
            cache_key = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
            if force_recheck:
                (self.cache_dir / replay_cache_name).unlink(missing_ok=True)
            elif (cached := self._read_cache(replay_cache_name, FINISHED_EVENT_CACHE_TTL)) and cached.get('key') == cache_key:
                result = cached['result']
                teams = opponent_set or set()
                readiness = [
                    m.get('readiness') for m in result['matches']
                    if _match_played(m) and (not teams or teams.intersection(str(t).upper() for t in m.get('teams') or []))
                ]
                ready = readiness.count('ready')
                untimed = readiness.count('needs_timing')
                status = ('partial' if untimed or 'unavailable' in readiness else 'ready') if ready else (
                    'needs_timing' if untimed else 'unavailable' if 'unavailable' in readiness else 'none')
                return dict(result, replayStatus=status, readyMatchCount=ready, needsTimingCount=untimed)

        discovery_errors = []
        cached_disc = working_event.get('discovery')
        fresh_disc = (
            isinstance(cached_disc, dict)
            and time.time() - float(cached_disc.get('checked') or 0) <= 3600
            and not force_recheck
        )
        if run_webcast and not fresh_disc:
            try:
                disc = webcast_discover(working_event, lambda u: fetch_remote(u))
                working_event['discovery'] = disc
                discovery_errors.extend(disc.get('errors') or [])
                if not disc.get('errors'):
                    with self.lock:
                        latest = self._read_override(sku)
                        self._write_override(sku, dict(latest, discovery=disc))
            except (ValueError, TypeError, AttributeError) as err:
                discovery_errors.append(str(err))
                working_event['discovery'] = {'candidates': [], 'description': '', 'checked': time.time(), 'errors': list(discovery_errors)}
        elif isinstance(cached_disc, dict):
            discovery_errors.extend(cached_disc.get('errors') or [])

        # Worlds BoxCast timestamps if applicable (no-op for non-Worlds)
        if run_webcast:
            try:
                w_rows = worlds_timestamps(working_event, working_matches, lambda u: fetch_remote(u))
            except ValueError:
                w_rows = []
            if w_rows:
                by_mid = {str(r['id']): r for r in w_rows if isinstance(r, dict) and r.get('id') is not None}
                for m in working_matches:
                    wr = by_mid.get(str(m.get('id')))
                    if wr and not m.get('_manualVideo'):
                        base = {
                            'timestamp': wr['timestamp'],
                            'url': wr['livestreamLink'],
                            'available': True,
                            'timing': wr.get('timing') or 'BoxCast estimate',
                        }
                        m['_baseVideo'] = dict(base)
                        m.update(base)

        local_cache = {} if scan_probe_cache is None else scan_probe_cache
        lock = probe_lock or threading.RLock()
        inflight = {} if scan_inflight is None else scan_inflight
        probe_errors = {}
        probe_infos = {}

        def canon_url(u):
            try:
                return canonical_video_url(u)
            except ValueError:
                return str(u or '').strip()

        def tracked_probe(url):
            ck = canon_url(url)
            if not run_probe:
                raise ValueError('Probe skipped')
            wait_event = None
            creator = False
            with lock:
                if ck in local_cache:
                    cached_item = local_cache[ck]
                    if 'error' in cached_item:
                        probe_errors[ck] = {'error': cached_item['error'], 'permanent': cached_item['permanent'], 'url': url}
                        raise ValueError(cached_item['error'])
                    info_copy = copy.deepcopy(cached_item['info'])
                    probe_infos[ck] = info_copy
                    return info_copy
                if ck in inflight:
                    wait_event = inflight[ck]
                else:
                    wait_event = threading.Event()
                    inflight[ck] = wait_event
                    creator = True

            if not creator:
                wait_event.wait(timeout=30)
                with lock:
                    cached_item = local_cache.get(ck)
                if cached_item and 'error' in cached_item:
                    probe_errors[ck] = {'error': cached_item['error'], 'permanent': cached_item['permanent'], 'url': url}
                    raise ValueError(cached_item['error'])
                if cached_item and 'info' in cached_item:
                    info_copy = copy.deepcopy(cached_item['info'])
                    probe_infos[ck] = info_copy
                    return info_copy
                raise ValueError('Recording inspection did not complete')

            try:
                info = self._call_probe(url)
                with lock:
                    local_cache[ck] = {'info': copy.deepcopy(info)}
                    probe_infos[ck] = copy.deepcopy(info)
                return info
            except ValueError as err:
                msg = str(err)
                perm = bool(_PERMANENT_MEDIA_RE.search(msg))
                with lock:
                    local_cache[ck] = {'error': msg, 'permanent': perm}
                    probe_errors[ck] = {'error': msg, 'permanent': perm, 'url': url}
                raise
            except Exception as err:
                msg = str(err)
                perm = bool(_PERMANENT_MEDIA_RE.search(msg))
                with lock:
                    local_cache[ck] = {'error': msg, 'permanent': perm}
                    probe_errors[ck] = {'error': msg, 'permanent': perm, 'url': url}
                raise ValueError(msg) from None
            finally:
                with lock:
                    inflight.pop(ck, None)
                wait_event.set()

        search_errors = []

        def tracked_search(ev):
            try:
                return search_recordings(ev)
            except ValueError as err:
                search_errors.append(str(err))
                raise

        if run_probe:
            run_auto_time(
                working_event,
                self.cache_dir / 'stream-metadata',
                search=run_webcast,
                search_titles=search_titles,
                probe_fn=tracked_probe,
                search_fn=tracked_search,
            )
            ov_streams = copy.deepcopy(override.get('streams'))
            if isinstance(ov_streams, list) and ov_streams:
                by_id = {s.get('id'): s for s in (working_event.get('streams') or []) if isinstance(s, dict) and s.get('id')}
                changed = False
                for idx, os_item in enumerate(ov_streams):
                    if isinstance(os_item, dict) and os_item.get('id') in by_id:
                        updated_s = by_id[os_item['id']]
                        if updated_s.get('metadata') != os_item.get('metadata') or updated_s.get('duration') != os_item.get('duration'):
                            ov_streams[idx] = copy.deepcopy(updated_s)
                            changed = True
                if changed:
                    with self.lock:
                        latest = self._read_override(sku)
                        if latest.get('streams') == override.get('streams'):
                            self._write_override(sku, dict(latest, streams=ov_streams))
        else:
            apply_streams(working_event)

        # Build candidate + stream probe classification maps
        candidates_raw = list((working_event.get('discovery') or {}).get('candidates') or [])
        streams_now = list(working_event.get('streams') or [])
        perm_entries = []
        trans_entries = []
        untimed_entries = []

        for c in candidates_raw:
            curl = c.get('url') or ''
            ck = canon_url(curl)
            cdiv = str(c.get('divisionId') or '*')
            if ck in probe_errors:
                pe = probe_errors[ck]
                entry = {'url': curl, 'divisionId': cdiv, 'message': pe['error']}
                if pe['permanent']:
                    perm_entries.append(entry)
                else:
                    trans_entries.append(entry)
            elif ck in probe_infos:
                info = probe_infos[ck]
                if info and not info.get('startEstimate') and not info.get('recordings'):
                    untimed_entries.append({
                        'url': curl,
                        'divisionId': cdiv,
                        'message': 'Recording found without broadcast start time — set video position manually.',
                    })

        for s in streams_now:
            if s.get('enabled', True) is False:
                continue
            surl = s.get('url') or ''
            ck = canon_url(surl)
            sdiv = str(s.get('divisionId') or '*')
            if ck in probe_errors:
                pe = probe_errors[ck]
                entry = {'url': surl, 'divisionId': sdiv, 'message': pe['error']}
                if pe['permanent']:
                    perm_entries.append(entry)
                else:
                    trans_entries.append(entry)
            elif s.get('syncMode') == 'none' or (s.get('syncMode') == 'auto' and not (s.get('metadata') or {}).get('startEstimate')):
                untimed_entries.append({
                    'url': surl,
                    'divisionId': sdiv,
                    'message': 'Recording needs timing or calibration.',
                })

        auto_messages = list((working_event.get('autoTiming') or {}).get('messages') or [])
        any_ready_on_event = any(_match_played(m) and m.get('available') and m.get('url') and m.get('timestamp') is not None for m in working_matches)

        ready_count = 0
        needs_timing_count = 0
        no_replay_count = 0
        unavailable_count = 0
        error_count = 0
        event_replay_errors = list(dict.fromkeys(discovery_errors + search_errors + [e['message'] for e in trans_entries]))

        def matches_div(entry, did):
            ediv = str(entry.get('divisionId') or '*')
            return ediv in ('*', did)

        for m in working_matches:
            played = _match_played(m)
            is_opp = (not opponent_set) or any(str(t).upper() in opponent_set for t in (m.get('teams') or []))
            if not played:
                m['readiness'] = None
                m['eligible'] = False
                m['readinessReason'] = None
                continue

            did = str(m.get('divisionId') or '1')
            if m.get('available') and m.get('url') and m.get('timestamp') is not None:
                m['readiness'] = 'ready'
                m['eligible'] = True
                m['readinessReason'] = None
                if is_opp:
                    ready_count += 1
                continue

            m['eligible'] = False
            if schedule_only:
                m['readiness'] = 'not_checked'
                m['readinessReason'] = 'This match has not been checked for a recording.'
                continue
            perm_match = next((e for e in perm_entries if matches_div(e, did)), None)
            untimed_match = next((e for e in untimed_entries if matches_div(e, did)), None)
            trans_match = next((e for e in trans_entries if matches_div(e, did)), None)
            stream_for_div = [s for s in streams_now if s.get('enabled', True) is not False and str(s.get('divisionId') or '*') in ('*', did)]

            if perm_match and not stream_for_div:
                m['readiness'] = 'unavailable'
                m['readinessReason'] = perm_match['message']
                m['url'] = perm_match['url']
                if is_opp:
                    unavailable_count += 1
            elif perm_match and any(canon_url(s.get('url')) == canon_url(perm_match['url']) for s in stream_for_div):
                m['readiness'] = 'unavailable'
                m['readinessReason'] = perm_match['message']
                m['url'] = perm_match['url']
                if is_opp:
                    unavailable_count += 1
            elif untimed_match or stream_for_div:
                m['readiness'] = 'needs_timing'
                reason = None
                if untimed_match:
                    reason = untimed_match['message']
                elif auto_messages:
                    reason = auto_messages[0]
                elif m.get('timing') == 'Needs timing':
                    reason = 'Recording does not cover this match day or time — set video position manually.'
                else:
                    reason = 'Recording needs timing or calibration.'
                m['readinessReason'] = reason
                if not m.get('url'):
                    fallback = untimed_match or (stream_for_div[0] if stream_for_div else None)
                    if fallback:
                        m['url'] = fallback.get('url')
                if is_opp:
                    needs_timing_count += 1
            elif trans_match or discovery_errors or search_errors:
                m['readiness'] = 'could_not_check'
                m['readinessReason'] = (trans_match['message'] if trans_match else None) or (discovery_errors[0] if discovery_errors else (search_errors[0] if search_errors else 'Replay check failed'))
                if is_opp:
                    error_count += 1
            elif any_ready_on_event:
                m['readiness'] = 'needs_timing'
                m['readinessReason'] = auto_messages[0] if auto_messages else 'Other matches on this event have timing — add or align a recording for this division or day.'
                if is_opp:
                    needs_timing_count += 1
            else:
                m['readiness'] = 'no_replay'
                m['readinessReason'] = (
                    'No recording was found from event links. Check this competition to search by title.'
                    if not search_titles else 'No livestream or recording link was found for this match.'
                )
                if is_opp:
                    no_replay_count += 1

        # Public replay candidates list (candidates + probed metadata hints)
        public_candidates = []
        seen_c = set()
        for c in candidates_raw:
            curl = c.get('url') or ''
            ck = canon_url(curl)
            if not curl or ck in seen_c:
                continue
            seen_c.add(ck)
            pe = probe_errors.get(ck)
            pi = probe_infos.get(ck)
            item = {
                'url': curl,
                'label': (pi or {}).get('title') or c.get('label') or 'Recording',
                'source': c.get('source') or 'Webcast',
                'platform': c.get('platform') or 'External',
                'divisionId': str(c.get('divisionId') or '*'),
                'duration': (pi or {}).get('duration'),
                'startEstimate': (pi or {}).get('startEstimate'),
                'error': (pe or {}).get('error'),
                'permanentError': bool((pe or {}).get('permanent')),
            }
            public_candidates.append(item)

        if schedule_only and ready_count < len(relevant_played):
            replay_status = 'not_checked'
        elif ready_count > 0 and needs_timing_count == 0 and error_count == 0 and unavailable_count == 0:
            replay_status = 'ready'
        elif ready_count > 0:
            replay_status = 'partial'
        elif error_count > 0:
            replay_status = 'error'
        elif needs_timing_count > 0:
            replay_status = 'needs_timing'
        elif unavailable_count > 0:
            replay_status = 'unavailable'
        else:
            replay_status = 'none'

        result = {
            'matches': working_matches,
            'replayStatus': replay_status,
            'replayChecked': None if schedule_only else time.time(),
            'replayErrors': event_replay_errors,
            'readyMatchCount': ready_count,
            'needsTimingCount': needs_timing_count,
            'replayCandidates': public_candidates,
            'recordings': [self._public_stream(s) for s in working_event.get('streams') or []],
            'days': days,
            'divisions': divisions,
        }
        if cache_key and ready_count and not event_replay_errors:
            self._write_cache(replay_cache_name, {'key': cache_key, 'result': result})
        return result

    def _public_stream(self, s):
        return {
            'id': s.get('id') or '',
            'label': s.get('label') or 'Recording',
            'url': s.get('url') or '',
            'divisionId': str(s.get('divisionId') or '*'),
            'date': s.get('date') or '',
            'field': s.get('field') or '',
            'syncMode': s.get('syncMode') or 'none',
            'basis': s.get('basis') or 'actual',
            'duration': s.get('duration'),
            'enabled': s.get('enabled', True) is not False,
        }

    def _build_event_entry(
        self,
        sku,
        meta,
        raw_matches,
        opponent_set,
        source,
        in_library,
        events,
        program=None,
        registered_opponents=None,
        error=None,
        scan_probe_cache=None,
        probe_lock=None,
        scan_inflight=None,
        force_recheck=False,
        run_webcast=True,
        run_probe=True,
        search_titles=True,
        schedule_only=False,
    ):
        eval_info = None
        eval_matches = raw_matches or []
        if not error:
            eval_info = self._evaluate_event_replays(
                sku,
                meta,
                raw_matches,
                events,
                opponent_set=opponent_set,
                source=source,
                program=program,
                scan_probe_cache=scan_probe_cache,
                probe_lock=probe_lock,
                scan_inflight=scan_inflight,
                force_recheck=force_recheck,
                run_webcast=run_webcast,
                run_probe=run_probe,
                search_titles=search_titles,
                schedule_only=schedule_only,
            )
            eval_matches = eval_info['matches']

        matched = []
        seen_match_ids = set()
        played_opps = set()
        scheduled_opps = set()
        played_count = 0

        for m in eval_matches:
            m_teams = [str(t).upper() for t in (m.get('teams') or [])]
            opp_in_match = [t for t in m_teams if t in opponent_set]
            if not opp_in_match:
                continue
            m_key = str(m.get('key') or '')
            global_id = f'{sku}#{m_key}'
            if global_id in seen_match_ids:
                continue
            seen_match_ids.add(global_id)
            played = _match_played(m)
            if played:
                played_count += 1
                played_opps.update(opp_in_match)
            else:
                scheduled_opps.update(opp_in_match)
            matched.append({
                'id': global_id,
                'eventSku': sku,
                'eventName': meta.get('name') or sku,
                'matchKey': m_key,
                'label': m.get('label') or m.get('name') or m_key,
                'name': m.get('name') or m.get('label') or m_key,
                'divisionId': str(m.get('divisionId') or '1'),
                'division': m.get('division') or 'Division 1',
                'field': m.get('field') or None,
                'scheduled': m.get('scheduled'),
                'started': m.get('started'),
                'alliances': m.get('alliances') or [],
                'teams': m_teams,
                'opponentTeams': sorted(set(opp_in_match)),
                'played': played,
                'readiness': m.get('readiness') if played else None,
                'eligible': bool(m.get('eligible')) if played else False,
                'readinessReason': m.get('readinessReason') if played else None,
                'url': m.get('url'),
                'timestamp': m.get('timestamp'),
                'timing': m.get('timing'),
            })

        reg_set = set(registered_opponents or []) | played_opps | scheduled_opps
        status = 'failed' if error else ('played' if played_count > 0 else 'registered_only')
        entry = {
            'sku': sku,
            'eventId': meta.get('eventId'),
            'name': meta.get('name') or sku,
            'start': meta.get('start'),
            'end': meta.get('end'),
            'location': meta.get('location'),
            'season': meta.get('season'),
            'seasonId': meta.get('seasonId'),
            'source': source,
            'inLibrary': in_library,
            'status': status,
            'registeredOpponents': sorted(reg_set),
            'playedOpponents': sorted(played_opps),
            'playedMatchCount': played_count,
            'scheduledMatchCount': len(matched) - played_count,
            'matches': matched,
            'error': error,
            'checked': time.time(),
            'replayStatus': (eval_info or {}).get('replayStatus') or ('none' if not error else 'error'),
            'replayChecked': (eval_info or {}).get('replayChecked'),
            'replayErrors': (eval_info or {}).get('replayErrors') or ([error] if error else []),
            'readyMatchCount': int((eval_info or {}).get('readyMatchCount') or 0),
            'needsTimingCount': int((eval_info or {}).get('needsTimingCount') or 0),
            'replayCandidates': (eval_info or {}).get('replayCandidates') or [],
            'recordings': (eval_info or {}).get('recordings') or [],
            'days': (eval_info or {}).get('days') or [],
            'divisions': (eval_info or {}).get('divisions') or [],
        }
        return entry

    def _seasons_for_program(self, program, events, token=''):
        program = str(program or 'V5RC').strip().upper()
        program_id = PROGRAM_IDS.get(program)
        if not program_id:
            raise ValueError('Choose a supported VEX program')

        cache_name = f'seasons-{program}.json'
        cached = self._read_cache(cache_name, 86400)
        seasons = cached.get('seasons') if isinstance(cached, dict) else None
        if not isinstance(seasons, list) or not seasons:
            def fetch(path, query):
                return _fetch_with_retry(events, path, query, token)
            seasons = list(_pages(fetch, 'seasons', {'program[]': program_id}))
            self._write_cache(cache_name, {'seasons': seasons})

        if not seasons:
            raise ValueError(f'No seasons were returned for {program}')
        return seasons

    def _resolve_season(self, program, season_text, season_id, events, token=''):
        if isinstance(season_id, int) and season_id > 0:
            return season_id, _clean_text(season_text) or ''
        seasons = self._seasons_for_program(program, events, token)

        query = str(season_text or '').strip().lower()
        if query:
            for s in seasons:
                if str(s.get('name') or '').strip().lower() == query:
                    return int(s['id']), str(s.get('name') or season_text)
            for s in seasons:
                name = str(s.get('name') or '').lower()
                if query in name:
                    return int(s['id']), str(s.get('name') or season_text)
            years = re.findall(r'20\d{2}', query)
            if years:
                # Match full year range first, then target end year
                for s in seasons:
                    name = str(s.get('name') or '')
                    if all(y in name for y in years):
                        return int(s['id']), name
                target_year = years[-1]
                for s in seasons:
                    name = str(s.get('name') or '')
                    if target_year in name:
                        return int(s['id']), name

        # Fallback: newest active season or newest season overall
        active = [s for s in seasons if s.get('active')]
        chosen = (active or seasons)[0]
        return int(chosen['id']), str(chosen.get('name') or season_text or '')

    def _fetch_season_pool(self, program, season_id, is_current_season, events, token=''):
        cache_name = f'season-events-{program}-{season_id}.json'
        ttl = 21600 if is_current_season else FINISHED_EVENT_CACHE_TTL
        cached = self._read_cache(cache_name, ttl)
        if isinstance(cached, dict) and cached.get('complete') is True and isinstance(cached.get('events'), list):
            return cached['events'], True, None

        def fetch(path, q):
            return _fetch_with_retry(events, path, q, token)

        fetched = []
        warning = None
        try:
            for page in range(1, 13):
                batch = fetch('events', {'season[]': season_id, 'page': page, 'per_page': 250})
                if not isinstance(batch, dict) or not isinstance(batch.get('data'), list):
                    raise ValueError('VEX Events returned an unreadable list')
                for row in batch['data']:
                    if row.get('event_type') == 'workshop':
                        continue
                    if (row.get('program') or {}).get('id') != PROGRAM_IDS[program]:
                        continue
                    if not row.get('sku') or not row.get('name'):
                        continue
                    try:
                        fetched.append(_event_option(row, program, events))
                    except ValueError:
                        continue
                if page >= int((batch.get('meta') or {}).get('last_page', 1) or 1):
                    break
            else:
                warning = 'Only part of the season index was checked. Search by event code to look up a specific competition.'
        except ValueError as err:
            if not fetched:
                stale = self._read_cache(cache_name, None)
                if isinstance(stale, dict) and isinstance(stale.get('events'), list):
                    return stale['events'], True, f'Showing cached search index ({err})'
                return [], False, str(err)
            warning = f'Partial event index loaded ({err})'
        if fetched and warning is None:
            self._write_cache(cache_name, {'events': fetched, 'complete': True})
        return fetched, False, warning

    def _merge_local_search_events(self, by_sku, events, program_filter, fallback_season='', fallback_season_id=None):
        def allowed(prog_code):
            return not program_filter or prog_code == program_filter

        for saved_item in events.saved():
            sku = saved_item.get('sku')
            if not sku or sku in by_sku:
                continue
            local = saved_item
            prog_code = _program_code(local, program_filter or 'V5RC')
            if not allowed(prog_code):
                continue
            by_sku[sku] = _local_event_option(
                sku,
                local,
                prog_code,
                fallback_season=fallback_season,
                fallback_season_id=fallback_season_id,
                name=saved_item.get('name'),
            )

        catalogue = events.read('catalogue')
        if isinstance(catalogue, list):
            for entry in catalogue:
                if not isinstance(entry, dict) or not entry.get('sku'):
                    continue
                try:
                    sku = events.sku(entry['sku'])
                except ValueError:
                    continue
                if sku in by_sku:
                    continue
                prog_code = _program_code({'sku': sku}, program_filter or 'V5RC')
                if not allowed(prog_code):
                    continue
                by_sku[sku] = _local_event_option(sku, None, prog_code, name=entry.get('name'))

        worlds = worlds_season()
        if isinstance(worlds, dict):
            for entry in worlds.get('events') or []:
                if not isinstance(entry, dict) or not entry.get('sku'):
                    continue
                try:
                    sku = events.sku(entry['sku'])
                except ValueError:
                    continue
                if sku in by_sku:
                    continue
                prog_code = str(entry.get('program') or '').strip().upper()
                if prog_code not in SUPPORTED_PROGRAMS:
                    prog_code = _program_code({'sku': sku}, program_filter or 'V5RC')
                if not allowed(prog_code):
                    continue
                by_sku[sku] = {
                    'targetEvent': {
                        'sku': sku,
                        'name': entry.get('label') or sku,
                        'eventId': None,
                        'start': entry.get('start'),
                        'end': entry.get('end'),
                        'sourceUrl': _event_url(prog_code, sku),
                    },
                    'program': prog_code,
                    'season': worlds.get('year') or '',
                    'seasonId': None,
                    'location': None,
                }

    def team_events(self, number, program, events, token=''):
        number = str(number or '').strip().upper()
        program_id = PROGRAM_IDS.get(program) if isinstance(program, str) else None
        if not program_id or not re.fullmatch(r'[A-Z0-9]{1,8}', number):
            raise ValueError('Enter a team number and choose its program')

        def fetch(path, query):
            return _fetch_with_retry(events, path, query, token)

        teams = {
            row['id']: row
            for row in _pages(fetch, 'teams', {'number[]': number, 'program[]': program_id})
            if _team(row)['number'] == number
            and (row.get('program') or {}).get('id') == program_id
            and type(row.get('id')) is int
            and row['id'] > 0
        }
        if not teams:
            raise ValueError(f'Team {number} was not found in {program}')
        if len(teams) != 1:
            raise ValueError(f'VEX Events returned multiple {program} teams numbered {number}')
        team_id, team = next(iter(teams.items()))
        options = {}
        for row in _pages(fetch, f'teams/{team_id}/events', {}):
            season = row.get('season') or {}
            if (row.get('program') or {}).get('id') != program_id or row.get('event_type') == 'workshop':
                continue
            if not row.get('sku') or not row.get('name') or not season.get('name'):
                continue
            sku = events.sku(row['sku'])
            options[sku] = _event_option(row, program, events)
        return {
            'team': _team(team),
            'events': sorted(options.values(), key=lambda item: _date_order(item['targetEvent']['start']), reverse=True),
        }

    def event_roster(self, event_id, events, token='', sku=None):
        def fetch(path, query):
            return _fetch_with_retry(events, path, query, token)

        resolved_id = event_id if (type(event_id) is int and event_id > 0) else None
        if resolved_id is None and sku:
            normalized_sku = events.sku(sku)
            payload = fetch('events', {'sku[]': normalized_sku, 'per_page': 25})
            match = next(iter(payload.get('data') or []), None)
            if not match or type(match.get('id')) is not int:
                raise ValueError(f'Event {normalized_sku} was not found')
            resolved_id = match['id']
        if resolved_id is None:
            raise ValueError('Choose an event before loading its roster')

        teams = {}
        for row in _pages(fetch, f'events/{resolved_id}/teams', {}):
            item = _team(row)
            if item['number']:
                teams.setdefault(item['number'], item)
        return {'teams': list(teams.values())}

    def search_events(self, query, program, season, season_id, events, token='', all_seasons=False):
        raw_query = str(query or '').strip()
        if not raw_query:
            raise ValueError('Enter an event name, code, or link')
        raw_program = str(program or '').strip().upper()
        search_all_programs = raw_program in ('', 'ALL')
        normalized_program = raw_program if raw_program in PROGRAM_IDS else 'V5RC'

        # 1. Direct SKU(s) or VEX Events URL(s) lookup (supports single and multi-paste)
        direct_skus = _extract_direct_skus(raw_query, events)
        if direct_skus:
            warning = None
            upstream_by_sku = {}
            try:
                for idx in range(0, len(direct_skus), 50):
                    chunk = direct_skus[idx:idx + 50]
                    sku_param = chunk[0] if len(chunk) == 1 else chunk
                    payload = _fetch_with_retry(events, 'events', {'sku[]': sku_param, 'per_page': 250}, token)
                    for row in payload.get('data') or []:
                        if not row.get('sku') or not row.get('name'):
                            continue
                        try:
                            opt = _event_option(row, _program_code(row, normalized_program), events)
                        except ValueError:
                            continue
                        upstream_by_sku[opt['targetEvent']['sku']] = opt
            except ValueError as err:
                warning = str(err)

            local_by_sku = {}
            if len(upstream_by_sku) < len(direct_skus):
                self._merge_local_search_events(local_by_sku, events, None)

            results = []
            unresolved_skus = []
            used_local_fallback = False
            for sku in direct_skus:
                if sku in upstream_by_sku:
                    results.append(upstream_by_sku[sku])
                elif sku in local_by_sku:
                    results.append(local_by_sku[sku])
                    used_local_fallback = True
                else:
                    unresolved_skus.append(sku)

            if not results and warning:
                raise ValueError(warning)
            if warning and used_local_fallback:
                warning = 'Showing cached event details (' + warning + ')'
            elif unresolved_skus and not warning:
                shown = ', '.join(unresolved_skus[:5])
                suffix = '…' if len(unresolved_skus) > 5 else ''
                warning = f'Could not find: {shown}{suffix}'

            return {
                'events': results,
                'mode': 'sku' if len(direct_skus) == 1 else 'skus',
                'season': results[0]['season'] if results else (season or None),
                'seasonId': results[0]['seasonId'] if results else season_id,
                'cached': False,
                'warning': warning,
                'unresolvedSkus': unresolved_skus,
            }

        # 2. Cross-season text search (Add Events unified picker)
        explicit_season = bool(str(season or '').strip()) or isinstance(season_id, int)
        if all_seasons and not explicit_season:
            target_programs = list(SUPPORTED_PROGRAMS) if search_all_programs else [normalized_program]
            by_sku = {}
            warnings = []
            all_from_cache = True
            query_years = set(re.findall(r'20\d{2}', raw_query))

            for prog in target_programs:
                try:
                    seasons = self._seasons_for_program(prog, events, token)
                except ValueError as err:
                    warnings.append(str(err))
                    all_from_cache = False
                    continue

                selected = list(seasons[:3])
                selected_ids = {s.get('id') for s in selected if s.get('id') is not None}
                if query_years:
                    year_matched = 0
                    for s in seasons[3:]:
                        sname = str(s.get('name') or '')
                        if any(y in sname for y in query_years) and s.get('id') not in selected_ids:
                            selected.append(s)
                            selected_ids.add(s.get('id'))
                            year_matched += 1
                            if year_matched >= 2:
                                break

                for idx, s in enumerate(selected):
                    sid = s.get('id')
                    if sid is None:
                        continue
                    pool, from_cache, warn = self._fetch_season_pool(prog, sid, is_current_season=(idx == 0), events=events, token=token)
                    if not from_cache:
                        all_from_cache = False
                    for item in pool:
                        sku = (item.get('targetEvent') or {}).get('sku')
                        if sku:
                            by_sku.setdefault(sku, item)
                    if warn:
                        warnings.append(warn)
                        if not pool:
                            break

                # Also check any other locally cached seasons for this program without making network calls.
                for cache_file in sorted(self.cache_dir.glob(f'season-events-{prog}-*.json'), reverse=True):
                    try:
                        cached_obj = json.loads(cache_file.read_text(encoding='utf-8'))
                    except (OSError, ValueError):
                        continue
                    for item in (cached_obj or {}).get('events') or []:
                        sku = (item.get('targetEvent') or {}).get('sku')
                        if sku:
                            by_sku.setdefault(sku, item)

            self._merge_local_search_events(by_sku, events, None if search_all_programs else normalized_program)
            tokens = [t for t in re.split(r'\s+', raw_query.lower()) if t]
            matches = []
            for item in by_sku.values():
                te = item.get('targetEvent') or {}
                haystack = ' '.join(filter(None, [
                    te.get('name'),
                    te.get('sku'),
                    item.get('location'),
                    item.get('season'),
                    item.get('program'),
                ])).lower()
                if all(tok in haystack for tok in tokens):
                    matches.append(item)

            matches.sort(key=lambda item: _date_order(item['targetEvent'].get('start')), reverse=True)
            return {
                'events': matches[:60],
                'mode': 'search',
                'season': None,
                'seasonId': None,
                'cached': all_from_cache,
                'warning': warnings[0] if warnings else None,
                'unresolvedSkus': [],
            }

        # 3. Single-season text search (Scouting picker & explicit season searches)
        resolved_season_id, resolved_season_name = self._resolve_season(
            normalized_program,
            season or self.defaults()['season'],
            season_id if isinstance(season_id, int) else None,
            events,
            token,
        )
        pool, from_cache, warning = self._fetch_season_pool(
            normalized_program,
            resolved_season_id,
            is_current_season=True,
            events=events,
            token=token,
        )

        by_sku = {}
        for item in pool:
            sku = item.get('targetEvent', {}).get('sku')
            if sku:
                by_sku[sku] = item

        self._merge_local_search_events(
            by_sku,
            events,
            normalized_program,
            fallback_season=resolved_season_name or self.defaults()['season'],
            fallback_season_id=resolved_season_id,
        )

        tokens = [t for t in re.split(r'\s+', raw_query.lower()) if t]
        matches = []
        for item in by_sku.values():
            te = item.get('targetEvent') or {}
            haystack = ' '.join(filter(None, [te.get('name'), te.get('sku'), item.get('location'), item.get('season')])).lower()
            if all(tok in haystack for tok in tokens):
                matches.append(item)

        matches.sort(key=lambda item: _date_order(item['targetEvent'].get('start')), reverse=True)
        return {
            'events': matches[:50],
            'mode': 'search',
            'season': resolved_season_name,
            'seasonId': resolved_season_id,
            'cached': from_cache,
            'warning': warning,
            'unresolvedSkus': [],
        }

    # MARK: - Opponent Past-Match Discovery

    def _snapshot_path(self, plan_id):
        return self.cache_dir / f'plan-{plan_id}.json'

    def _idle_snapshot(self, plan_id, plan=None):
        program = (plan or {}).get('program') or 'V5RC'
        opponents = []
        if isinstance(plan, dict):
            mine = str(plan.get('myTeam') or '').upper()
            exclude_mine = plan.get('excludeMyTeamFromCoverage', True) is not False
            opponents = [
                t for t in (plan.get('teams') or [])
                if not (exclude_mine and mine and str(t.get('number') or '').upper() == mine)
            ]
        return {
            'planId': plan_id,
            'rosterRevision': int((plan or {}).get('rosterRevision') or 1),
            'program': program,
            'season': OVERRIDE_SEASON,
            'seasonId': V5_OVERRIDE_SEASON_ID if program == 'V5RC' else None,
            'discoverySeason': OVERRIDE_SEASON,
            'status': 'idle',
            'phase': 'Ready to find past Override matches.',
            'completedSteps': 0,
            'totalSteps': 0,
            'opponentCount': len(opponents),
            'resolvedTeamCount': 0,
            'unresolvedTeams': [],
            'events': [],
            'issues': [],
            'startedAt': None,
            'updatedAt': None,
            'completedAt': None,
        }

    def discovery_status(self, plan_id, since_updated_at=None, delta=False):
        _, pid = self._plan_path(plan_id)
        with self.lock:
            job = self._jobs.get(pid)
            if job and job.get('snapshot'):
                data = job['snapshot']
                if since_updated_at is not None and since_updated_at == data.get('updatedAt'):
                    return {'unchanged': True}
                if delta and since_updated_at is not None:
                    prior = next((rows for stamp, rows in job['history'] if stamp == since_updated_at), None)
                    if prior is not None:
                        previous = {entry['sku']: entry for entry in prior}
                        current = {entry['sku']: entry for entry in data['events']}
                        changed = [entry for sku, entry in current.items() if previous.get(sku) is not entry]
                        return {'delta': {
                            'baseUpdatedAt': since_updated_at,
                            'snapshot': dict(data, events=changed),
                            'eventOrder': list(current) if list(current) != list(previous) else None,
                        }}
                return dict(data)
            snap_path = self._snapshot_path(pid)
            try:
                data = self._read_json(snap_path)
                if isinstance(data, dict) and data.get('planId') == pid and data.get('discoverySeason') == OVERRIDE_SEASON:
                    if data.get('status') == 'running':
                        message = 'The previous scan was interrupted. Retry to continue.'
                        issue = {'id': 'interrupted', 'scope': 'discovery', 'target': pid,
                                 'message': message, 'retryable': True}
                        data.update(status='partial' if data.get('events') else 'failed', phase=message,
                                    updatedAt=time.time(), completedAt=time.time(),
                                    events=[e for e in data.get('events') or [] if e.get('status') != 'loading'],
                                    issues=[*(data.get('issues') or []), issue])
                        self._write_json(snap_path, data)
                    if since_updated_at is not None and since_updated_at == data.get('updatedAt'):
                        return {'unchanged': True}
                    return data
            except (OSError, ValueError):
                pass
        plan_path = self.plans_dir / f'{pid}.json'
        plan = None
        if plan_path.exists():
            try:
                plan = self._read_json(plan_path)
            except (OSError, ValueError):
                plan = None
        return self._idle_snapshot(pid, plan)

    def cancel_discovery(self, plan_id):
        _, pid = self._plan_path(plan_id)
        with self.lock:
            job = self._jobs.get(pid)
            if job:
                job['cancel'].set()
                snap = dict(job['snapshot'])
                if snap.get('status') == 'running':
                    snap['events'] = [e for e in snap['events'] if e.get('status') != 'loading']
                    snap['status'] = 'partial' if snap.get('events') else 'idle'
                    snap['phase'] = 'Scan stopped — partial results kept.' if snap.get('events') else 'Scan stopped.'
                    snap['updatedAt'] = time.time()
                    snap['completedAt'] = time.time()
                    job['history'].append((job['snapshot']['updatedAt'], job['snapshot']['events']))
                    snap['resultsUpdatedAt'] = snap['updatedAt']
                    job['snapshot'] = snap
                    self._write_json(self._snapshot_path(pid), snap)
                return snap
        return self.discovery_status(pid)

    def start_discovery(self, plan_id, events, token='', refresh=False, retry_failed_only=False, synchronous=False,
                        check_remaining=False, mode='full', saved_teams=None):
        plan_path, pid = self._plan_path(plan_id)
        with self.lock:
            if not plan_path.exists():
                raise ValueError('Scouting plan was not found')
            plan = self._read_json(plan_path)
            if plan.get('program') == 'VIQRC':
                raise ValueError('Override is a VEX V5, VEX U, and VEX AI game. This plan uses VEX IQ.')
            if mode not in ('full', 'incremental', 'starred', 'gaps'):
                raise ValueError('Choose a supported scan mode')
            quick = mode in ('starred', 'gaps')
            if mode == 'starred' and not plan.get('starredTeams'):
                raise ValueError('Star at least one opponent first')

            existing_job = self._jobs.get(pid)
            if existing_job and existing_job.get('thread') and existing_job['thread'].is_alive():
                if (not refresh and not retry_failed_only and not check_remaining
                        and existing_job['snapshot'].get('scanMode', 'full') == mode
                        and not existing_job['cancel'].is_set()
                        and existing_job['revision'] == int(plan.get('rosterRevision') or 1)):
                    return dict(existing_job['snapshot'])
                existing_job['cancel'].set()

            mine = str(plan.get('myTeam') or '').upper()
            exclude_mine = plan.get('excludeMyTeamFromCoverage', True) is not False
            opponents = [
                dict(t)
                for t in (plan.get('teams') or [])
                if isinstance(t, dict)
                and str(t.get('number') or '').strip()
                and not (exclude_mine and mine and str(t.get('number') or '').upper() == mine)
            ]

            prior_events = {}
            prior_scan = None
            if (retry_failed_only or check_remaining or mode != 'full') and not refresh:
                prev = self.discovery_status(pid)
                if isinstance(prev, dict) and int(prev.get('rosterRevision') or 0) == int(plan.get('rosterRevision') or 1):
                    if (check_remaining and prev.get('status') in ('complete', 'partial')
                            and any(e.get('replayStatus') == 'not_checked' for e in prev.get('events') or [])):
                        prior_scan = prev
                    failed_checks = {i.get('id') for i in prev.get('issues') or [] if i.get('retryable')}
                    for ev in prev.get('events') or []:
                        if ev.get('status') == 'loading':
                            continue
                        if (prior_scan is not None or quick or mode == 'incremental'
                                or (ev.get('status') in ('played', 'registered_only')
                                and ev.get('replayStatus') != 'error'
                                and f'replay-{ev["sku"]}' not in failed_checks)):
                            prior_events[ev['sku']] = ev

            now = time.time()
            lookup_teams = {str(t['number']).upper() for t in opponents}
            if mode == 'starred':
                lookup_teams &= set(plan.get('starredTeams') or [])
            elif mode == 'gaps':
                covered = {
                    team for ev in prior_events.values() for m in ev.get('matches') or []
                    if m.get('eligible') for team in m.get('opponentTeams') or []
                }
                if isinstance(saved_teams, list):
                    covered.update(str(team).upper() for team in saved_teams)
                lookup_teams -= covered
            snapshot = {
                'planId': pid,
                'rosterRevision': int(plan.get('rosterRevision') or 1),
                'program': plan.get('program') or 'V5RC',
                'season': OVERRIDE_SEASON,
                'seasonId': V5_OVERRIDE_SEASON_ID if plan.get('program') == 'V5RC' else None,
                'discoverySeason': OVERRIDE_SEASON,
                'status': 'running',
                'scanMode': mode,
                'phase': 'Starting Quick Scout…' if quick else 'Starting past-match discovery…',
                'completedSteps': 0,
                'totalSteps': max(1, len(prior_events) + 2),
                'opponentCount': len(opponents),
                'scanTeamCount': len(lookup_teams),
                'resolvedTeamCount': (prior_scan or {}).get('resolvedTeamCount', 0),
                'unresolvedTeams': (prior_scan or {}).get('unresolvedTeams', []),
                'events': list(prior_events.values()),
                'issues': (prior_scan or {}).get('issues', []),
                'startedAt': now,
                'updatedAt': now,
                'resultsUpdatedAt': now,
                'completedAt': None,
            }
            cancel_event = threading.Event()
            self._write_json(self._snapshot_path(pid), snapshot)
            job_entry = {
                'snapshot': snapshot,
                'cancel': cancel_event,
                'revision': int(plan.get('rosterRevision') or 1),
                'thread': None,
                'last_flush': time.monotonic(),
                'manual_entries': {},
                'history': deque(maxlen=24),
            }
            if not synchronous:
                worker = threading.Thread(
                    target=self._run_discovery,
                    args=(pid, plan, opponents, prior_events, events, token, refresh, cancel_event, check_remaining, prior_scan, mode, lookup_teams),
                    daemon=True,
                )
                job_entry['thread'] = worker
            self._jobs[pid] = job_entry
            if not synchronous:
                worker.start()
                return dict(snapshot)
        self._run_discovery(pid, plan, opponents, prior_events, events, token, refresh, cancel_event, check_remaining, prior_scan, mode, lookup_teams)
        return self.discovery_status(pid)

    def _update_snapshot(self, pid, cancel_event, **changes):
        with self.lock:
            job = self._jobs.get(pid)
            if not job or job['cancel'] is not cancel_event or cancel_event.is_set():
                return None
            snap = dict(job['snapshot'])
            if 'events' in changes and job['manual_entries']:
                by_sku = {entry['sku']: entry for entry in changes['events']}
                by_sku.update(job['manual_entries'])
                changes['events'] = sorted(by_sku.values(), key=_snapshot_event_order)
            snap.update(changes)
            snap['updatedAt'] = time.time()
            previous = job['snapshot']
            job['history'].append((previous['updatedAt'], previous['events']))
            if snap['events'] != previous['events']:
                snap['resultsUpdatedAt'] = snap['updatedAt']
            job['snapshot'] = snap
            now = time.monotonic()
            if snap.get('status') != 'running' or now - job['last_flush'] >= SNAPSHOT_FLUSH_INTERVAL:
                self._write_json(self._snapshot_path(pid), snap)
                job['last_flush'] = now
            return snap

    def _run_discovery(self, pid, plan, opponents, prior_events, events, token, refresh, cancel_event, check_remaining,
                       prior_scan, mode, lookup_teams):
        program = str(plan.get('program') or 'V5RC').upper()
        program_id = PROGRAM_IDS.get(program, 1)
        season_text = OVERRIDE_SEASON
        season_id = V5_OVERRIDE_SEASON_ID if program == 'V5RC' else None
        target_sku = str((plan.get('targetEvent') or {}).get('sku') or '').upper() or None
        opponent_numbers = [str(t['number']).upper() for t in opponents]
        opponent_set = set(opponent_numbers)
        quick = mode in ('starred', 'gaps')
        clip_goal = max(1, (int(plan.get('viewingBudgetMinutes') or 20) + 2) // 3)
        event_limit = max(4, min(16, clip_goal * 2))

        event_map = dict(prior_events)
        replay_context = {}
        issues = list((prior_scan or {}).get('issues') or [])
        scan_probe_cache = {}
        probe_lock = threading.RLock()
        scan_inflight = {}
        enough_footage = threading.Event()

        def sorted_events():
            with self.lock:
                job = self._jobs.get(pid)
                manual_entries = dict(job['manual_entries']) if job and job['cancel'] is cancel_event else {}
            return sorted({**event_map, **manual_entries}.values(), key=_snapshot_event_order)

        def meets_quick_goal():
            ready = [
                match for entry in event_map.values() for match in entry.get('matches') or []
                if match.get('eligible') and lookup_teams.intersection(match.get('opponentTeams') or [])
            ]
            covered = {team for match in ready for team in match['opponentTeams']}
            return len({match['id'] for match in ready}) >= clip_goal or lookup_teams <= covered

        def build_event_entry(sku, meta, raw_matches, source, in_library, registered_opponents=None, error=None, probe=False):
            return self._build_event_entry(
                sku,
                meta,
                raw_matches,
                opponent_set,
                source,
                in_library,
                events,
                program=program,
                registered_opponents=registered_opponents,
                error=error,
                scan_probe_cache=scan_probe_cache,
                probe_lock=probe_lock,
                scan_inflight=scan_inflight,
                force_recheck=bool(refresh),
                run_webcast=probe,
                run_probe=probe,
                search_titles=False,
                schedule_only=not probe,
            )

        def apply_replay(previous, entry=None, error=None):
            sku = previous['sku']
            if entry is not None:
                event_map[sku] = entry
                error = next(iter(entry.get('replayErrors') or []), None)
            issues[:] = [i for i in issues if i.get('id') != f'replay-{sku}']
            if error:
                issues.append({
                    'id': f'replay-{sku}', 'scope': 'replay_check', 'target': previous['name'],
                    'message': str(error), 'retryable': True,
                })

        def check_replays(schedule_steps):
            # Publish played results before any remote replay checks. Start with events
            # that cover the most teams still missing ready footage.
            pending = {
                e['sku']: e for e in sorted_events()
                if e.get('replayStatus') == 'not_checked'
                and (not quick or lookup_teams.intersection(e['playedOpponents']))
                and (mode != 'incremental' or e['sku'] in replay_context)
            }
            teams_with_candidates = {team for entry in pending.values() for team in entry['playedOpponents']}
            covered = {
                team for e in sorted_events() for match in e.get('matches') or []
                if match.get('eligible') for team in match.get('opponentTeams') or []
            }
            starred = set(plan.get('starredTeams') or [])
            replay_steps = 0
            total_steps = max(1, schedule_steps + len(pending))
            ready_for_scope = {
                match['id'] for e in sorted_events() for match in e.get('matches') or []
                if match.get('eligible') and lookup_teams.intersection(match.get('opponentTeams') or [])
            }
            wanted = teams_with_candidates & lookup_teams
            while (pending and not cancel_event.is_set() and (check_remaining or wanted - covered)
                   and (not quick or len(ready_for_scope) < clip_goal)):
                def priority(entry):
                    missing = (set(entry['playedOpponents']) & lookup_teams) - covered
                    return (-len(missing & starred), -len(missing), -_date_order(entry.get('start')), entry['sku'])

                previous = min(pending.values(), key=priority)
                sku = previous['sku']
                del pending[sku]
                self._update_snapshot(pid, cancel_event, phase=f'Checking replays for {previous["name"]}…',
                                      completedSteps=schedule_steps + replay_steps, totalSteps=total_steps)
                try:
                    context = replay_context.get(sku)
                    if context is None:
                        _, _, source, in_library, meta, raw_matches, registered = self._load_event_context_for_update(
                            pid, sku, events, token=token
                        )
                        context = (meta, raw_matches, source, in_library, registered)
                    entry = build_event_entry(sku, *context, probe=True)
                    apply_replay(previous, entry)
                    covered.update(team for match in entry['matches'] if match.get('eligible') for team in match['opponentTeams'])
                    ready_for_scope.update(match['id'] for match in entry['matches'] if match.get('eligible')
                                           and lookup_teams.intersection(match.get('opponentTeams') or []))
                except ValueError as err:
                    apply_replay(previous, error=err)
                replay_steps += 1
                self._update_snapshot(pid, cancel_event, completedSteps=schedule_steps + replay_steps,
                                      events=sorted_events(), issues=list(issues))

            final_events = sorted_events()
            played_events = sum(1 for e in final_events if e.get('status') == 'played')
            played_matches = sum(int(e.get('playedMatchCount') or 0) for e in final_events)
            ready_matches = sum(int(e.get('readyMatchCount') or 0) for e in final_events)
            has_retryable = any(i.get('retryable') for i in issues) or any(
                e.get('status') == 'failed' or e.get('replayStatus') == 'error' for e in final_events
            )

            if cancel_event.is_set():
                final_status = 'partial'
                final_phase = f'Scan stopped — {played_events} competitions ({played_matches} played matches) kept.'
            elif has_retryable:
                final_status = 'partial'
                final_phase = f'Found {played_events} competitions ({played_matches} played matches, {ready_matches} ready) with {len(issues)} issue(s).'
            else:
                final_status = 'complete'
                if quick:
                    final_phase = f'Quick Scout found {len(ready_for_scope)} ready replays for the selected opponents.'
                else:
                    final_phase = f'Found {played_events} competitions and {played_matches} played matches ({ready_matches} ready to preview).'

            self._update_snapshot(
                pid,
                cancel_event,
                status=final_status,
                phase=final_phase,
                completedSteps=total_steps,
                totalSteps=total_steps,
                events=final_events,
                issues=list(issues),
                completedAt=time.time(),
            )

        try:
            if prior_scan is not None:
                self._update_snapshot(pid, cancel_event, seasonId=prior_scan.get('seasonId'))
                check_replays(schedule_steps=0)
                return

            if season_id is None:
                season_id, season_name = self._resolve_season(program, OVERRIDE_SEASON, None, events, token)
                if not _is_override_name(season_name):
                    raise ValueError(f'The Override season could not be verified for {program}')
                self._update_snapshot(pid, cancel_event, seasonId=season_id)

            # Only merge local schedules with confirmed season metadata. Older schedules can
            # still be discovered through the upstream event list and keep their library status.
            saved_skus = {event['sku'] for event in events.saved() if event.get('sku')}
            for sku in sorted(saved_skus):
                if cancel_event.is_set():
                    break
                if sku == target_sku or sku in event_map:
                    continue
                local = events.read(sku)
                if not isinstance(local, dict):
                    continue
                local_prog = _program_code(local, '')
                if local_prog and local_prog != program:
                    continue
                local_season_meta = {
                    'season': (local.get('season') or {}).get('name') if isinstance(local.get('season'), dict) else local.get('season'),
                    'seasonId': (local.get('season') or {}).get('id') if isinstance(local.get('season'), dict) else local.get('seasonId'),
                    'start': local.get('start'),
                }
                if not _is_override_event(local_season_meta['seasonId'], local_season_meta['season'], season_id):
                    continue
                meta = {
                    'eventId': local.get('id'),
                    'name': local.get('name') or sku,
                    'start': local.get('start'),
                    'end': local.get('end'),
                    'location': _location(local.get('location')),
                    'season': local_season_meta.get('season') or season_text,
                    'seasonId': local_season_meta.get('seasonId') or season_id,
                }
                entry = build_event_entry(sku, meta, local.get('matches') or [], 'library', True)
                if quick and not lookup_teams.intersection(entry['registeredOpponents']):
                    continue
                if entry['playedMatchCount'] > 0 or entry['scheduledMatchCount'] > 0:
                    event_map[sku] = entry
                    replay_context[sku] = (meta, local.get('matches') or [], 'library', True, None)

            self._update_snapshot(
                pid,
                cancel_event,
                phase='Checking the library for Override matches…',
                events=sorted_events(),
            )

            if not lookup_teams:
                self._update_snapshot(
                    pid,
                    cancel_event,
                    status='complete',
                    phase='Coverage is ready for all opponents.' if quick else 'No opponent teams to look up.',
                    completedSteps=1,
                    totalSteps=1,
                    events=sorted_events(),
                    completedAt=time.time(),
                )
                return
            if quick and meets_quick_goal():
                self._update_snapshot(
                    pid, cancel_event, status='complete', phase='Quick Scout has enough footage for this scope.',
                    completedSteps=1, totalSteps=1, completedAt=time.time(), events=sorted_events(),
                )
                return

            # 3. Resolve opponent providerIds in chunks
            team_cache_name = f'teams-{program}.json'
            team_cache = (self._read_cache(team_cache_name, 86400) or {}).get('teams') or {}
            if not isinstance(team_cache, dict):
                team_cache = {}

            resolved_ids = {}
            unresolved = []
            need_lookup = []
            for t in opponents:
                num = str(t['number']).upper()
                if num not in lookup_teams:
                    continue
                pid_val = t.get('providerId')
                if isinstance(pid_val, int) and pid_val > 0:
                    resolved_ids[num] = pid_val
                    team_cache[num] = pid_val
                elif isinstance(team_cache.get(num), int) and team_cache[num] > 0:
                    resolved_ids[num] = team_cache[num]
                else:
                    need_lookup.append(num)

            def fetch(path, q):
                return _fetch_with_retry(events, path, q, token, cancel=cancel_event)

            chunks = [need_lookup[i:i + 25] for i in range(0, len(need_lookup), 25)]
            self._update_snapshot(
                pid,
                cancel_event,
                phase=f'Resolving {len(lookup_teams)} opponent teams…',
                resolvedTeamCount=len(resolved_ids),
                totalSteps=max(1, len(chunks) + 2),
            )

            for idx, chunk in enumerate(chunks):
                if cancel_event.is_set():
                    break
                try:
                    by_num = {}
                    for row in _pages(fetch, 'teams', {'number[]': chunk, 'program[]': program_id}):
                        if (row.get('program') or {}).get('id') != program_id:
                            continue
                        num = _team(row)['number']
                        tid = row.get('id')
                        if num and isinstance(tid, int) and tid > 0:
                            by_num.setdefault(num, set()).add(tid)
                    for num in chunk:
                        ids = sorted(by_num.get(num) or ())
                        if len(ids) == 1:
                            resolved_ids[num] = ids[0]
                            team_cache[num] = ids[0]
                        elif len(ids) > 1:
                            unresolved.append(num)
                            issues.append({
                                'id': f'team-ambig-{num}',
                                'scope': 'team_lookup',
                                'target': num,
                                'message': f'Multiple {program} teams matched {num}.',
                                'retryable': False,
                            })
                        else:
                            unresolved.append(num)
                            issues.append({
                                'id': f'team-missing-{num}',
                                'scope': 'team_lookup',
                                'target': num,
                                'message': f'Team {num} was not found in {program}.',
                                'retryable': False,
                            })
                except ValueError as err:
                    unresolved.extend(chunk)
                    issues.append({
                        'id': f'team-batch-{idx}',
                        'scope': 'team_lookup',
                        'target': ', '.join(chunk[:4]) + ('…' if len(chunk) > 4 else ''),
                        'message': str(err),
                        'retryable': True,
                    })
                self._update_snapshot(
                    pid,
                    cancel_event,
                    completedSteps=idx + 1,
                    resolvedTeamCount=len(resolved_ids),
                    unresolvedTeams=sorted(set(unresolved)),
                    issues=list(issues),
                )

            if need_lookup:
                self._write_cache(team_cache_name, {'teams': team_cache})

            # 4. Find candidate same-season events across resolved opponent IDs
            candidate_meta = {}
            id_list = list(dict.fromkeys(resolved_ids.values()))
            team_batches = [id_list[i:i + 20] for i in range(0, len(id_list), 20)]
            self._update_snapshot(
                pid,
                cancel_event,
                phase=f'Finding {season_text} competitions for {len(resolved_ids)} opponents…',
                totalSteps=max(1, len(chunks) + len(team_batches) + 1),
            )

            for b_idx, batch_ids in enumerate(team_batches):
                if cancel_event.is_set():
                    break
                try:
                    for row in _pages(fetch, 'events', {'season[]': season_id, 'team[]': batch_ids}):
                        if (row.get('program') or {}).get('id') != program_id or row.get('event_type') == 'workshop':
                            continue
                        season = row.get('season') or {}
                        if not _is_override_event(season.get('id'), season.get('name'), season_id):
                            continue
                        if not row.get('sku') or not row.get('name'):
                            continue
                        try:
                            sku = events.sku(row['sku'])
                        except ValueError:
                            continue
                        if sku == target_sku:
                            continue
                        if sku not in candidate_meta:
                            candidate_meta[sku] = {
                                'sku': sku,
                                'eventId': row.get('id'),
                                'name': row.get('name') or sku,
                                'start': row.get('start'),
                                'end': row.get('end'),
                                'location': _location(row.get('location')),
                                'season': season.get('name') or season_text,
                                'seasonId': season_id,
                                'divisions': row.get('divisions') or [],
                            }
                except ValueError as err:
                    issues.append({
                        'id': f'events-batch-{b_idx}',
                        'scope': 'team_events',
                        'target': f'Team batch {b_idx + 1}',
                        'message': str(err),
                        'retryable': True,
                    })

            # Keep library-matched events unless refresh=True, and queue remaining candidates
            now = time.time()
            eligible_meta = sorted(candidate_meta.values(), key=lambda row: (
                _date_order(row.get('start')) > now, -_date_order(row.get('start')), row['sku'],
            ))
            to_fetch = []
            for meta in eligible_meta:
                sku = meta['sku']
                if quick and (len(to_fetch) >= event_limit or _date_order(meta.get('start')) > now):
                    break
                previous = event_map.get(sku)
                if previous and (not refresh or previous.get('source') == 'library'):
                    if mode == 'incremental':
                        end = _date_order(meta.get('end'))
                        finished = 0 < end < now - 86400
                        ttl = (FINISHED_EVENT_CACHE_TTL if previous.get('readyMatchCount') else 21600) if finished else 900
                        fresh = now - (previous.get('checked') or 0) <= ttl
                        if (fresh and previous.get('status') in ('played', 'registered_only')
                                and not previous.get('replayErrors') and previous.get('replayStatus') != 'error'):
                            continue
                    elif not quick or (previous.get('status') != 'failed' and not previous.get('replayErrors')):
                        continue
                if sku not in event_map:
                    event_map[sku] = {
                        'sku': sku,
                        'eventId': meta.get('eventId'),
                        'name': meta.get('name') or sku,
                        'start': meta.get('start'),
                        'end': meta.get('end'),
                        'location': meta.get('location'),
                        'season': meta.get('season'),
                        'seasonId': meta.get('seasonId'),
                        'source': 'remote',
                        'inLibrary': sku in saved_skus,
                        'status': 'loading',
                        'registeredOpponents': [],
                        'playedOpponents': [],
                        'playedMatchCount': 0,
                        'scheduledMatchCount': 0,
                        'matches': [],
                        'error': None,
                        'checked': None,
                    }
                to_fetch.append(meta)

            base_steps = len(chunks) + len(team_batches)
            total_steps = max(1, base_steps + len(to_fetch))
            self._update_snapshot(
                pid,
                cancel_event,
                phase=f'Checking matches across {len(to_fetch)} competitions…' if to_fetch else 'Finalizing discovered matches…',
                completedSteps=base_steps,
                totalSteps=total_steps,
                events=sorted_events(),
                issues=list(issues),
            )

            # 5. Fetch each candidate event's divisions/matches ONCE per scan with bounded concurrency
            def load_one(meta):
                if cancel_event.is_set() or enough_footage.is_set():
                    return meta['sku'], None, None
                sku = meta['sku']
                event_id = meta.get('eventId')
                end = _date_order(meta.get('end'))
                ttl = FINISHED_EVENT_CACHE_TTL if 0 < end < time.time() - 7 * 86400 else 900
                cached_ev = None if refresh else self._read_cache(f'events/{sku}.json', ttl)

                def registered_opponents(matches):
                    if any(_match_played(m) and (set(t.upper() for t in m.get('teams') or []) & opponent_set) for m in matches):
                        return None
                    cache_name = f'event-teams-{sku}.json'
                    teams_cache = None if refresh else self._read_cache(cache_name, ttl)
                    reg_numbers = (teams_cache or {}).get('numbers')
                    if not isinstance(reg_numbers, list):
                        reg_numbers = [_team(row)['number'] for row in _pages(fetch, f'events/{event_id}/teams', {})]
                        self._write_cache(cache_name, {'numbers': reg_numbers})
                    return [number for number in reg_numbers if number in opponent_set]

                if _date_order(meta.get('start')) > now and isinstance(event_id, int) and event_id > 0:
                    return sku, build_event_entry(sku, meta, [], 'remote', sku in saved_skus,
                                                  registered_opponents=registered_opponents([])), None

                if isinstance(cached_ev, dict) and cached_ev.get('schema') == 2 and isinstance(cached_ev.get('matches'), list):
                    event_id = cached_ev.get('eventId') or event_id
                    cache_meta = dict(meta, eventId=event_id, divisions=meta.get('divisions') or cached_ev.get('divisions'))
                    context = (cache_meta, cached_ev['matches'], 'cache', sku in saved_skus, registered_opponents(cached_ev['matches']))
                    return sku, build_event_entry(sku, *context), context

                if not isinstance(event_id, int) or event_id < 1:
                    ev_payload = fetch('events', {'sku[]': sku, 'per_page': 10})
                    ev_row = next(iter(ev_payload.get('data') or []), None)
                    if not ev_row or type(ev_row.get('id')) is not int:
                        raise ValueError(f'Event {sku} details were unavailable')
                    event_id = ev_row['id']
                    meta['eventId'] = event_id
                    if not meta.get('divisions'):
                        meta['divisions'] = ev_row.get('divisions') or []

                divisions = meta.get('divisions') or []
                if not divisions:
                    ev_payload = fetch('events', {'sku[]': sku, 'per_page': 10})
                    ev_row = next(iter(ev_payload.get('data') or []), None)
                    divisions = (ev_row or {}).get('divisions') or [{'id': 1, 'name': 'Main'}]

                div_names = {str(d['id']): d.get('name', f"Division {d['id']}") for d in divisions if d.get('id') is not None}
                meta['divisions'] = divisions
                normalized_matches = []
                for div in divisions:
                    if cancel_event.is_set() or enough_footage.is_set():
                        return sku, None, None
                    div_id = div.get('id')
                    if div_id is None:
                        continue
                    for row in _pages(fetch, f'events/{event_id}/divisions/{div_id}/matches', {}):
                        normalized_matches.append(normalize_match(dict(row, divisionId=div_id), div_names))

                self._write_cache(f'events/{sku}.json', {
                    'schema': 2,
                    'sku': sku,
                    'eventId': event_id,
                    'name': meta.get('name'),
                    'divisions': divisions,
                    'matches': normalized_matches,
                })
                context = (meta, normalized_matches, 'remote', sku in saved_skus, registered_opponents(normalized_matches))
                return sku, build_event_entry(sku, *context), context

            completed_events = 0
            early_replay_steps = 0
            if to_fetch and not cancel_event.is_set():
                with ThreadPoolExecutor(max_workers=2) as pool, ThreadPoolExecutor(max_workers=1) as replay_pool:
                    futures = {pool.submit(load_one, meta): meta for meta in to_fetch}
                    pending = set(futures)
                    early_replay = None
                    early_event = None
                    while pending and not cancel_event.is_set():
                        completed, pending = wait(pending, return_when=FIRST_COMPLETED)
                        for fut in completed:
                            if fut is early_replay:
                                try:
                                    apply_replay(early_event, fut.result())
                                except ValueError as err:
                                    apply_replay(early_event, error=err)
                                early_replay_steps = 1
                                continue
                            meta = futures[fut]
                            sku = meta['sku']
                            completed_events += 1
                            try:
                                _, entry, context = fut.result()
                                if entry is not None:
                                    event_map[sku] = entry
                                    replay_context[sku] = context
                            except ValueError as err:
                                prior_cached = self._read_cache(f'events/{sku}.json', None)
                                cached_matches = (prior_cached or {}).get('matches') or []
                                event_map[sku] = build_event_entry(sku, meta, cached_matches, 'cache' if cached_matches else 'remote', sku in saved_skus, error=str(err))
                                issues.append({
                                    'id': f'event-{sku}',
                                    'scope': 'event_matches',
                                    'target': meta.get('name') or sku,
                                    'message': str(err),
                                    'retryable': True,
                                })
                        self._update_snapshot(
                            pid, cancel_event, completedSteps=base_steps + completed_events + early_replay_steps,
                            totalSteps=total_steps + early_replay_steps, events=sorted_events(), issues=list(issues),
                        )
                        if quick and meets_quick_goal():
                            enough_footage.set()
                            for fut in pending:
                                fut.cancel()
                            break
                        # Overlap one high-value replay with a long schedule scan. The
                        # remaining replay checks still use full-roster coverage.
                        if early_replay is None and len(pending) >= 2 and not cancel_event.is_set():
                            entries = sorted_events()
                            covered = {team for entry in entries for match in entry['matches']
                                       if match.get('eligible') for team in match['opponentTeams']}
                            starred = set(plan.get('starredTeams') or [])
                            candidates = [e for e in entries if e.get('replayStatus') == 'not_checked'
                                          and e['sku'] in replay_context and (set(e['playedOpponents']) & lookup_teams) - covered]
                            if candidates:
                                early_event = min(candidates, key=lambda e: (
                                    -len((set(e['playedOpponents']) - covered) & starred),
                                    -len(set(e['playedOpponents']) - covered), -_date_order(e.get('start')), e['sku'],
                                ))
                                sku = early_event['sku']
                                early_replay = replay_pool.submit(build_event_entry, sku, *replay_context[sku], probe=True)
                                pending.add(early_replay)
                    if cancel_event.is_set():
                        for fut in pending:
                            fut.cancel()

            if enough_footage.is_set():
                event_map = {sku: entry for sku, entry in event_map.items() if entry.get('status') != 'loading'}
            check_replays(schedule_steps=base_steps + completed_events + early_replay_steps)
        except Exception as exc:
            issues.append({
                'id': 'discovery-fatal',
                'scope': 'discovery',
                'target': pid,
                'message': str(exc),
                'retryable': True,
            })
            self._update_snapshot(
                pid,
                cancel_event,
                status='partial' if event_map else 'failed',
                phase=f'Discovery interrupted: {exc}',
                events=sorted_events(),
                issues=list(issues),
                completedAt=time.time(),
            )

    def _load_event_context_for_update(self, pid, sku, events, token='', fetch_if_missing=False):
        plan_path, pid = self._plan_path(pid)
        with self.lock:
            if not plan_path.exists():
                raise ValueError('Scouting plan was not found')
            plan = self._read_json(plan_path)
            snap = self.discovery_status(pid)

        program = str(plan.get('program') or 'V5RC').upper()
        mine = str(plan.get('myTeam') or '').upper()
        exclude_mine = plan.get('excludeMyTeamFromCoverage', True) is not False
        opponent_set = {
            str(t.get('number') or '').upper()
            for t in (plan.get('teams') or [])
            if isinstance(t, dict)
            and str(t.get('number') or '').strip()
            and not (exclude_mine and mine and str(t.get('number') or '').upper() == mine)
        }
        prev_ev = next((e for e in (snap.get('events') or []) if e.get('sku') == sku), None)
        local_event = events.read(sku)
        cached_ev = self._read_cache(f'events/{sku}.json', None)
        in_library = local_event is not None

        if isinstance(local_event, dict) and isinstance(local_event.get('matches'), list):
            source = 'library'
            raw_matches = list(local_event['matches'])
        elif isinstance(cached_ev, dict) and isinstance(cached_ev.get('matches'), list) and (
            cached_ev['matches'] or (prev_ev and prev_ev.get('status') != 'failed')
        ):
            source = 'cache'
            raw_matches = list(cached_ev['matches'])
        elif prev_ev and prev_ev.get('matches'):
            source = prev_ev.get('source') or 'cache'
            raw_matches = [
                {
                    'id': idx + 1,
                    'key': m.get('matchKey') or '',
                    'label': m.get('label'),
                    'name': m.get('name'),
                    'divisionId': str(m.get('divisionId') or '1'),
                    'division': m.get('division') or 'Division 1',
                    'field': m.get('field'),
                    'scheduled': m.get('scheduled'),
                    'started': m.get('started'),
                    'teams': m.get('teams') or [],
                    'alliances': m.get('alliances') or [],
                    'scored': bool(m.get('played')),
                }
                for idx, m in enumerate(prev_ev.get('matches') or [])
            ]
        else:
            raw_matches = []
            source = (prev_ev or {}).get('source') or 'remote'

        meta = {
            'sku': sku,
            'eventId': (prev_ev or {}).get('eventId') or (local_event or {}).get('id') or (cached_ev or {}).get('eventId'),
            'name': (prev_ev or {}).get('name') or (local_event or {}).get('name') or (cached_ev or {}).get('name') or sku,
            'start': (prev_ev or {}).get('start') or (local_event or {}).get('start'),
            'end': (prev_ev or {}).get('end') or (local_event or {}).get('end'),
            'location': (prev_ev or {}).get('location') or _location((local_event or {}).get('location')),
            'season': (prev_ev or {}).get('season') or OVERRIDE_SEASON,
            'seasonId': (prev_ev or {}).get('seasonId') or (V5_OVERRIDE_SEASON_ID if program == 'V5RC' else None),
            'divisions': (prev_ev or {}).get('divisions') or (local_event or {}).get('divisions') or (cached_ev or {}).get('divisions') or [],
            'program': program,
        }

        if not raw_matches and fetch_if_missing:
            def fetch(path, q):
                return _fetch_with_retry(events, path, q, token)

            event_id = meta.get('eventId')
            divisions = meta.get('divisions') or []
            if not isinstance(event_id, int) or event_id < 1 or not divisions:
                ev_payload = fetch('events', {'sku[]': sku, 'per_page': 10})
                ev_row = next(iter(ev_payload.get('data') or []), None)
                if not ev_row or type(ev_row.get('id')) is not int:
                    raise ValueError(f'Event {sku} details were unavailable')
                event_id = ev_row['id']
                meta['eventId'] = event_id
                meta['name'] = meta.get('name') or ev_row.get('name') or sku
                meta['start'] = meta.get('start') or ev_row.get('start')
                meta['end'] = meta.get('end') or ev_row.get('end')
                divisions = divisions or ev_row.get('divisions') or [{'id': 1, 'name': 'Main'}]
                meta['divisions'] = divisions

            div_names = {str(d['id']): d.get('name', f"Division {d['id']}") for d in divisions if d.get('id') is not None}
            raw_matches = []
            for div in divisions:
                div_id = div.get('id')
                if div_id is None:
                    continue
                for row in _pages(fetch, f'events/{event_id}/divisions/{div_id}/matches', {}):
                    raw_matches.append(normalize_match(dict(row, divisionId=div_id), div_names))
            source = 'remote'
            self._write_cache(f'events/{sku}.json', {
                'schema': 2,
                'sku': sku,
                'eventId': event_id,
                'name': meta.get('name'),
                'divisions': divisions,
                'matches': raw_matches,
            })

        reg_opps = (prev_ev or {}).get('registeredOpponents')
        return plan, opponent_set, source, in_library, meta, raw_matches, reg_opps

    def _commit_event_entry_to_snapshot(self, pid, sku, entry):
        with self.lock:
            snap = self.discovery_status(pid)
            if not (self.plans_dir / f'{pid}.json').exists():
                raise ValueError('Scouting plan was not found')
            ev_map = {e['sku']: e for e in (snap.get('events') or []) if isinstance(e, dict) and e.get('sku')}
            ev_map[sku] = entry
            final_events = sorted(ev_map.values(), key=_snapshot_event_order)
            stale_ids = {f'replay-{sku}', f'event-{sku}'}
            issues = [i for i in (snap.get('issues') or []) if i.get('id') not in stale_ids]
            if entry.get('status') == 'failed' and entry.get('error'):
                issues.append({
                    'id': f'event-{sku}',
                    'scope': 'event_matches',
                    'target': entry.get('name') or sku,
                    'message': entry['error'],
                    'retryable': True,
                })
            elif entry.get('replayStatus') == 'error':
                issues.append({
                    'id': f'replay-{sku}',
                    'scope': 'replay_check',
                    'target': entry.get('name') or sku,
                    'message': (entry.get('replayErrors') or ['Could not check replays'])[0],
                    'retryable': True,
                })

            played_events = sum(1 for e in final_events if e.get('status') == 'played')
            played_matches = sum(int(e.get('playedMatchCount') or 0) for e in final_events)
            ready_matches = sum(int(e.get('readyMatchCount') or 0) for e in final_events)
            has_retryable = any(i.get('retryable') for i in issues) or any(
                e.get('status') == 'failed' or e.get('replayStatus') == 'error' for e in final_events
            )
            was_running = snap.get('status') == 'running'
            new_status = 'running' if was_running else ('partial' if has_retryable else 'complete')
            if new_status == 'complete':
                new_phase = f'Found {played_events} competitions and {played_matches} played matches ({ready_matches} ready to preview).'
            elif new_status == 'partial':
                new_phase = f'Found {played_events} competitions ({played_matches} played matches, {ready_matches} ready) with {len(issues)} issue(s).'
            else:
                new_phase = snap.get('phase') or 'Checking replays…'

            snap = dict(snap)
            snap['events'] = final_events
            snap['issues'] = issues
            snap['status'] = new_status
            snap['phase'] = new_phase
            snap['updatedAt'] = time.time()
            if not was_running and snap.get('completedAt') is None:
                snap['completedAt'] = time.time()
            snap['resultsUpdatedAt'] = snap['updatedAt']
            self._write_json(self._snapshot_path(pid), snap)
            if pid in self._jobs:
                job = self._jobs[pid]
                previous = job['snapshot']
                job['history'].append((previous['updatedAt'], previous['events']))
                job['snapshot'] = snap
                if was_running:
                    job['manual_entries'][sku] = entry
            return snap

    def recheck_event(self, plan_id, sku, events, token=''):
        _, pid = self._plan_path(plan_id)
        clean_sku = events.sku(sku)
        plan, opponent_set, source, in_library, meta, raw_matches, reg_opps = self._load_event_context_for_update(
            pid, clean_sku, events, token=token, fetch_if_missing=True
        )
        entry = self._build_event_entry(
            clean_sku,
            meta,
            raw_matches,
            opponent_set,
            source,
            in_library,
            events,
            program=plan.get('program'),
            registered_opponents=reg_opps,
            force_recheck=True,
            run_webcast=True,
            run_probe=True,
        )
        return self._commit_event_entry_to_snapshot(pid, clean_sku, entry)

    def save_scouting_recording(self, plan_id, sku, body, events):
        if not isinstance(body, dict):
            raise ValueError('Send a recording link payload')
        _, pid = self._plan_path(plan_id)
        clean_sku = events.sku(sku)
        plan, opponent_set, source, in_library, meta, raw_matches, reg_opps = self._load_event_context_for_update(
            pid, clean_sku, events
        )
        local_event = events.read(clean_sku)
        raw_divs = meta.get('divisions') or [{'id': '1', 'name': 'Main'}]
        divisions = [{'id': str(d['id']), 'name': d.get('name') or f"Division {d['id']}"} for d in raw_divs if isinstance(d, dict) and d.get('id') is not None]
        if not divisions:
            divisions = [{'id': '1', 'name': 'Main'}]
        working_matches = [dict(m, divisionId=str(m.get('divisionId') or '1')) for m in raw_matches]
        working_event = {
            'sku': clean_sku,
            'start': meta.get('start'),
            'end': meta.get('end'),
            'divisions': divisions,
            'matches': working_matches,
        }
        if local_event is not None:
            # An ID means “edit an existing recording” in Events.save_stream.
            local_ids = {item['id'] for item in local_event.get('streams') or []}
            requested_id = body.get('id')
            local_body = dict(body, id=requested_id if requested_id in local_ids else None)
            updated_event = events.save_stream(clean_sku, local_body)
            stream = updated_event['streams'][-1]
        else:
            stream = normalize_stream(working_event, body)

        with self.lock:
            override = self._read_override(clean_sku)
            streams = [item for item in override.get('streams') or [] if item.get('id') not in (body.get('id'), stream['id'])]
            self._write_override(clean_sku, dict(override, streams=[*streams, stream]))

        entry = self._build_event_entry(
            clean_sku,
            meta,
            raw_matches,
            opponent_set,
            source,
            in_library,
            events,
            program=plan.get('program'),
            registered_opponents=reg_opps,
            force_recheck=False,
            run_webcast=False,
            run_probe=True,
        )
        return self._commit_event_entry_to_snapshot(pid, clean_sku, entry)

    def calibrate_scouting_match(self, plan_id, sku, match_key, url, timestamp, map_to_recording, events):
        _, pid = self._plan_path(plan_id)
        clean_sku = events.sku(sku)
        clean_url = video_url(url)
        try:
            pos = float(timestamp)
        except (ValueError, TypeError):
            raise ValueError('Enter a valid video position') from None
        if not (0 <= pos < 604800):
            raise ValueError('Video position must be between 0 seconds and 7 days')

        plan, opponent_set, source, in_library, meta, raw_matches, reg_opps = self._load_event_context_for_update(
            pid, clean_sku, events
        )
        target_match = next((m for m in raw_matches if str(m.get('key') or '') == str(match_key or '')), None)
        if not target_match:
            raise ValueError('Match not found')

        manual_calibrations = {}

        if bool(map_to_recording):
            def match_time_str(m):
                started = m.get('started')
                scheduled = m.get('scheduled')
                if started and scheduled:
                    ds = parse_stream_timestamp(started)
                    dc = parse_stream_timestamp(scheduled)
                    if ds and dc and abs((ds - dc).total_seconds()) > 1800:
                        return scheduled
                return started or scheduled

            when = match_time_str(target_match)
            origin = parse_stream_timestamp(when)
            if not when or not origin:
                raise ValueError('Choose a match with an official start or scheduled time')

            target_div = str(target_match.get('divisionId') or '1')
            for m in raw_matches:
                moment = match_time_str(m)
                moment_dt = parse_stream_timestamp(moment)
                if str(m.get('divisionId') or '1') != target_div or not moment or not moment_dt or moment[:10] != when[:10]:
                    continue
                shifted = pos + (moment_dt - origin).total_seconds()
                if not (0 <= shifted < 604800):
                    continue
                manual_calibrations[str(m.get('key') or '')] = {
                    'timestamp': shifted,
                    'url': clean_url,
                    'available': True,
                    'timing': 'Recording calibration',
                }
            if events.read(clean_sku) is not None:
                events.map_recording(clean_sku, str(match_key), clean_url, pos)
        else:
            manual_calibrations[str(target_match.get('key') or '')] = {
                'timestamp': pos,
                'url': clean_url,
                'available': True,
                'timing': 'Manual calibration',
            }
            if events.read(clean_sku) is not None:
                events.calibrate(clean_sku, str(match_key), clean_url, pos)

        with self.lock:
            override = self._read_override(clean_sku)
            previous = override.get('manualCalibrations') or {}
            self._write_override(clean_sku, dict(override, manualCalibrations={**previous, **manual_calibrations}))

        entry = self._build_event_entry(
            clean_sku,
            meta,
            raw_matches,
            opponent_set,
            source,
            in_library,
            events,
            program=plan.get('program'),
            registered_opponents=reg_opps,
            force_recheck=False,
            run_webcast=False,
            run_probe=False,
        )
        return self._commit_event_entry_to_snapshot(pid, clean_sku, entry)

    def find_team_appearances(self, plan_id, team_number, events, token=''):
        plan_path, pid = self._plan_path(plan_id)
        team_num = str(team_number or '').strip().upper()
        if not team_num:
            raise ValueError('Enter a team number')
        with self.lock:
            if not plan_path.exists():
                raise ValueError('Scouting plan was not found')
            plan = self._read_json(plan_path)
            snap = self.discovery_status(pid)

        program = str(plan.get('program') or 'V5RC').strip().upper()
        if program == 'VIQRC':
            raise ValueError('Override is a VEX V5, VEX U, and VEX AI game. This plan uses VEX IQ.')
        program_id = PROGRAM_IDS.get(program)
        if not program_id:
            raise ValueError('Choose a supported VEX program')

        def fetch(path, q):
            return _fetch_with_retry(events, path, q, token)

        season_id = V5_OVERRIDE_SEASON_ID if program == 'V5RC' else None
        if season_id is None:
            season_id, season_name = self._resolve_season(program, OVERRIDE_SEASON, None, events, token)
            if not _is_override_name(season_name):
                raise ValueError(f'The Override season could not be verified for {program}')

        target_sku = str((plan.get('targetEvent') or {}).get('sku') or '').upper() or None
        provider_id = next(
            (t.get('providerId') for t in (plan.get('teams') or [])
             if isinstance(t, dict) and str(t.get('number') or '').upper() == team_num and isinstance(t.get('providerId'), int)),
            None,
        )
        if not provider_id:
            team_rows = [
                r for r in _pages(fetch, 'teams', {'number[]': [team_num], 'program[]': program_id})
                if (r.get('program') or {}).get('id') == program_id and _team(r)['number'] == team_num and isinstance(r.get('id'), int)
            ]
            if not team_rows:
                raise ValueError(f'Team {team_num} was not found in {program}')
            provider_id = team_rows[0]['id']

        saved_skus = {e['sku'] for e in events.saved() if e.get('sku')}
        snap_by_sku = {e.get('sku'): e for e in (snap.get('events') or []) if isinstance(e, dict) and e.get('sku')}
        appearances = []
        seen_skus = set()
        for row in _pages(fetch, 'events', {'season[]': season_id, 'team[]': [provider_id]}):
            if (row.get('program') or {}).get('id') != program_id or row.get('event_type') == 'workshop':
                continue
            season = row.get('season') or {}
            if not _is_override_event(season.get('id'), season.get('name'), season_id):
                continue
            try:
                ev_sku = events.sku(row.get('sku') or '')
            except ValueError:
                continue
            if ev_sku == target_sku or ev_sku in seen_skus:
                continue
            seen_skus.add(ev_sku)
            existing = snap_by_sku.get(ev_sku)
            appearances.append({
                'sku': ev_sku,
                'eventId': row.get('id'),
                'name': row.get('name') or ev_sku,
                'start': row.get('start'),
                'end': row.get('end'),
                'location': _location(row.get('location')),
                'season': season.get('name') or OVERRIDE_SEASON,
                'seasonId': season_id,
                'inLibrary': ev_sku in saved_skus,
                'alreadyInPlan': existing is not None,
                'status': (existing or {}).get('status'),
                'replayStatus': (existing or {}).get('replayStatus'),
                'playedMatchCount': int((existing or {}).get('playedMatchCount') or 0),
                'readyMatchCount': int((existing or {}).get('readyMatchCount') or 0),
            })

        appearances.sort(key=lambda e: (-_date_order(e.get('start')), e.get('sku', '')))
        return {
            'team': team_num,
            'program': program,
            'season': OVERRIDE_SEASON,
            'seasonId': season_id,
            'events': appearances,
        }

    def prepare_queue(self, plan_id, sku, keys, events, params):
        _, pid = self._plan_path(plan_id)
        clean_sku = events.sku(sku)
        if not isinstance(keys, list) or not keys or len(keys) > 500:
            raise ValueError('Select between 1 and 500 matches')
        ordered_keys = list(dict.fromkeys(str(k or '').strip() for k in keys if str(k or '').strip()))
        if not ordered_keys:
            raise ValueError('Select between 1 and 500 matches')

        def parse_sec(value):
            parts = str(value if value is not None else '0').split(':')
            if len(parts) > 3:
                raise ValueError('Use seconds or HH:MM:SS')
            total = 0.0
            try:
                for p in parts:
                    total = total * 60.0 + float(p)
            except (ValueError, TypeError):
                raise ValueError('Use seconds or HH:MM:SS') from None
            if not (0 <= total < 604800):
                raise ValueError('Time is outside the supported range')
            return total

        if not isinstance(params, dict):
            params = {}
        duration = parse_sec(params.get('duration', 180))
        before = parse_sec(params.get('before', 5))
        mode = str(params.get('mode') or 'fixed').strip()
        if mode not in ('fixed', 'dynamic'):
            raise ValueError('Invalid clip mode')
        window = parse_sec(params.get('window', 480))
        tail = parse_sec(params.get('tail', 5))
        if not (180 <= window <= 1200) or tail > 60:
            raise ValueError('Use a search window of 3–20 minutes and up to 60 seconds after the match')
        try:
            offset = float(params.get('offset', 0) or 0)
        except (ValueError, TypeError):
            raise ValueError('Invalid timing adjustment') from None
        if not (-3600 <= offset <= 3600) or not (1 <= duration <= 3600) or before > 60:
            raise ValueError('Use a 1–3600 second clip, up to 60 seconds before, and adjustment within one hour')

        adjust_start = adjust_end = 0.0
        if mode == 'fixed':
            try:
                adjust_start = float(params.get('startAdjust', 0) or 0)
                adjust_end = float(params.get('endAdjust', 0) or 0)
            except (ValueError, TypeError):
                raise ValueError('Invalid start or end adjustment') from None
            if not (-60 <= adjust_start <= 60 and -60 <= adjust_end <= 120):
                raise ValueError('Move the start by up to a minute and the end by up to two minutes')

        plan, _, source, _, meta, raw_matches, _ = self._load_event_context_for_update(
            pid, clean_sku, events, fetch_if_missing=False
        )
        if not raw_matches:
            raise ValueError(f'Event {clean_sku} was not found in this scouting plan or library')

        eval_result = self._evaluate_event_replays(
            clean_sku,
            meta,
            raw_matches,
            events,
            opponent_set=None,
            source=source,
            program=plan.get('program'),
            force_recheck=False,
            run_webcast=False,
            run_probe=False,
        )
        by_key = {str(m.get('key') or ''): m for m in eval_result['matches'] if m.get('key')}
        event_name = meta.get('name') or clean_sku
        fmt = match_format({'program': {'code': plan.get('program') or 'V5RC'}})

        prepared = []
        rejected = []
        now = time.time()
        for key in ordered_keys:
            m = by_key.get(key)
            if not m:
                rejected.append({
                    'key': key,
                    'id': f'{clean_sku}#{key}',
                    'label': key,
                    'reason': 'Match is no longer present on this event.',
                })
                continue
            label = m.get('label') or m.get('name') or key
            if m.get('readiness') != 'ready' or not m.get('eligible') or m.get('timestamp') is None or not m.get('url'):
                rejected.append({
                    'key': key,
                    'id': f'{clean_sku}#{key}',
                    'label': label,
                    'reason': m.get('readinessReason') or (label + ' needs a recording timestamp before downloading.'),
                })
                continue
            try:
                clean_url = video_url(m['url'])
                ts = parse_sec(m['timestamp'])
            except ValueError as err:
                rejected.append({
                    'key': key,
                    'id': f'{clean_sku}#{key}',
                    'label': label,
                    'reason': str(err),
                })
                continue

            base = max(0.0, ts + offset - before)
            start = max(0.0, base + adjust_start)
            end = base + duration + adjust_end
            if end - start < 5:
                rejected.append({
                    'key': key,
                    'id': f'{clean_sku}#{key}',
                    'label': label,
                    'reason': f'{label}: with these start and end adjustments the clip would be under 5 seconds.',
                })
                continue

            teams_list = [str(t) for t in (m.get('teams') or [])]
            division = m.get('division') or 'Division 1'
            timing_label = m.get('timing') or ''
            notes_parts = [p for p in (clean_sku, division, ('Teams: ' + ', '.join(teams_list)) if teams_list else '', timing_label) if p]
            notes = ' · '.join(notes_parts)
            scores = ' / '.join(
                f"{a.get('color')}: {a.get('score')}"
                for a in (m.get('alliances') or [])
                if isinstance(a, dict) and a.get('score') is not None
            )
            if scores:
                notes += ' · ' + scores

            detect_json = json.dumps({
                'anchor': max(0.0, ts + offset),
                'lead': before,
                'tail': tail,
                'window': window,
                'label': label,
                'format': fmt,
            })
            row = (
                uuid.uuid4().hex,
                f'{event_name} · {division} · {label}',
                clean_url,
                start,
                end,
                notes,
                'queued',
                'Waiting in queue',
                now,
                clean_sku,
                key,
                mode,
                detect_json,
            )
            prepared.append((key, row))

        return clean_sku, prepared, rejected

    # MARK: - Plans CRUD

    def _plan_path(self, plan_id):
        pid = str(plan_id or '').strip().lower()
        if not PLAN_ID_RE.fullmatch(pid):
            raise ValueError('Invalid scouting plan id')
        return self.plans_dir / f'{pid}.json', pid

    def _write_json(self, path, value):
        tmp = path.with_suffix('.tmp')
        tmp.write_text(json.dumps(value), encoding='utf-8')
        tmp.replace(path)

    def _read_json(self, path):
        return json.loads(path.read_text(encoding='utf-8'))

    def list_plans(self):
        with self.lock:
            plans = []
            for p in self.plans_dir.glob('*.json'):
                try:
                    data = self._read_json(p)
                    if isinstance(data, dict) and data.get('id'):
                        plans.append(data)
                except (OSError, ValueError):
                    continue
            plans.sort(key=lambda d: float(d.get('updated') or 0), reverse=True)
            return {'plans': plans, 'defaults': self.defaults()}

    def save_plan(self, body):
        if not isinstance(body, dict):
            raise ValueError('Send a scouting plan JSON object')
        raw_id = str(body.get('id') or '').strip().lower()
        if raw_id:
            path, plan_id = self._plan_path(raw_id)
        else:
            plan_id = uuid.uuid4().hex
            path = self.plans_dir / f'{plan_id}.json'

        name = _clean_text(body.get('name'), limit=160)
        if not name:
            raise ValueError('Enter a scouting plan name')

        program = str(body.get('program') or '').strip().upper()
        if program not in SUPPORTED_PROGRAMS:
            raise ValueError('Choose a supported VEX program')

        season = _clean_text(body.get('season'), limit=80)
        if not season:
            raise ValueError('Enter a season')

        season_id = body.get('seasonId')
        if season_id is not None:
            try:
                season_id = int(season_id)
            except (ValueError, TypeError):
                raise ValueError('Invalid season id') from None

        raw_budget = body.get('viewingBudgetMinutes', 20)
        try:
            budget = int(raw_budget)
        except (ValueError, TypeError):
            raise ValueError('Viewing budget must be a whole number of minutes') from None
        if not 1 <= budget <= 480:
            raise ValueError('Viewing budget must be between 1 and 480 minutes')

        roster_source = str(body.get('rosterSource') or 'paste').strip().lower()
        if roster_source not in ROSTER_SOURCES:
            roster_source = 'paste'

        raw_teams = body.get('teams')
        if not isinstance(raw_teams, list) or not raw_teams:
            raise ValueError('Add at least one valid team to the roster')
        if len(raw_teams) > 500:
            raise ValueError('A scouting plan supports up to 500 teams')

        teams = []
        seen_numbers = set()
        for entry in raw_teams:
            if not isinstance(entry, dict):
                raise ValueError('Each roster entry must be an object')
            number = _clean_text(entry.get('number'), limit=24)
            if not number:
                continue
            canonical = number.upper()
            if canonical in seen_numbers:
                continue
            seen_numbers.add(canonical)
            team = {'number': canonical}
            raw_number = _clean_text(entry.get('rawNumber'), limit=24)
            if raw_number:
                team['rawNumber'] = raw_number
            for field, limit in (('name', 160), ('organization', 160), ('location', 160)):
                val = _clean_text(entry.get(field), limit=limit)
                if val:
                    team[field] = val
            pid = entry.get('providerId')
            if pid is not None:
                try:
                    team['providerId'] = int(pid)
                except (ValueError, TypeError):
                    pass
            teams.append(team)

        if not teams:
            raise ValueError('Add at least one valid team to the roster')

        my_team = _clean_text(body.get('myTeam'), limit=24)
        my_team = my_team.upper() if my_team else None

        exclude_my_team = body.get('excludeMyTeamFromCoverage', True) is not False

        raw_stars = body.get('starredTeams') or []
        if not isinstance(raw_stars, list):
            raise ValueError('starredTeams must be a list')
        starred = []
        seen_stars = set()
        for s in raw_stars:
            val = _clean_text(s, limit=24)
            if not val:
                continue
            up = val.upper()
            if up in seen_numbers and up not in seen_stars:
                seen_stars.add(up)
                starred.append(up)

        target_event = None
        if isinstance(body.get('targetEvent'), dict):
            te = body['targetEvent']
            sku = _clean_text(te.get('sku'), limit=64)
            if sku:
                target_event = {'sku': sku.upper()}
                for field, limit in (('name', 200), ('start', 64), ('end', 64), ('sourceUrl', 400)):
                    val = _clean_text(te.get(field), limit=limit)
                    if val:
                        target_event[field] = val
                eid = te.get('eventId')
                if eid is not None:
                    try:
                        target_event['eventId'] = int(eid)
                    except (ValueError, TypeError):
                        pass

        def dedupe_keys(raw_list):
            if not isinstance(raw_list, list):
                return []
            out = []
            seen = set()
            for item in raw_list:
                k = _clean_text(item, limit=120)
                if k and k not in seen:
                    seen.add(k)
                    out.append(k)
            return out

        selected_keys = dedupe_keys(body.get('selectedMatchKeys') or [])
        excluded_keys = dedupe_keys(body.get('excludedMatchKeys') or [])

        try:
            incoming_rev = max(1, int(body.get('rosterRevision') or 1))
        except (ValueError, TypeError):
            incoming_rev = 1

        now = time.time()
        with self.lock:
            existing = None
            if path.exists():
                try:
                    existing = self._read_json(path)
                except (OSError, ValueError):
                    existing = None
            if isinstance(existing, dict):
                old_numbers = [str(t.get('number', '')).upper() for t in existing.get('teams') or [] if isinstance(t, dict)]
                new_numbers = [t['number'] for t in teams]
                old_rev = int(existing.get('rosterRevision') or 1)
                old_scope = (existing.get('program'), existing.get('season'), existing.get('seasonId'),
                             (existing.get('targetEvent') or {}).get('sku'),
                             existing.get('myTeam'), existing.get('excludeMyTeamFromCoverage', True))
                new_scope = (program, season, season_id, (target_event or {}).get('sku'),
                             my_team, exclude_my_team)
                changed = old_numbers != new_numbers or old_scope != new_scope
                roster_rev = (old_rev + 1) if changed else max(old_rev, incoming_rev)
                created = float(existing.get('created') or now)
            else:
                roster_rev = 1
                created = now

            plan = {
                'id': plan_id,
                'name': name,
                'program': program,
                'season': season,
                'seasonId': season_id,
                'targetEvent': target_event,
                'rosterSource': roster_source,
                'rosterRevision': roster_rev,
                'teams': teams,
                'myTeam': my_team,
                'excludeMyTeamFromCoverage': exclude_my_team,
                'starredTeams': starred,
                'viewingBudgetMinutes': budget,
                'selectedMatchKeys': selected_keys,
                'excludedMatchKeys': excluded_keys,
                'created': created,
                'updated': now,
            }
            self._write_json(path, plan)
            return plan

    def delete_plan(self, plan_id):
        path, pid = self._plan_path(plan_id)
        with self.lock:
            if not path.exists():
                raise ValueError('Scouting plan was not found')
            path.unlink()
            snap = self._snapshot_path(pid)
            if snap.exists():
                snap.unlink()
            job = self._jobs.pop(pid, None)
            if job:
                job['cancel'].set()
            return {'ok': True, 'id': pid}
