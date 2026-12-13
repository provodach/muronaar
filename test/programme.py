#!/usr/bin/env python3
"""Schedule regression tests. Use --integration to encode a short local HLS stream.

Example: opam exec --switch=muronaar -- python3 test/programme.py --integration
All media, logs and outputs live in a temporary directory, removed on success.
"""
import argparse
import array
import math
import datetime
import http.server
import json
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time

REPO = Path(__file__).resolve().parents[1]


def command(args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)


def unit_tests(binary, work):
    library = work / 'unit-library'
    schedule = library / 'programme' / 'programme.json'
    schedule.parent.mkdir(parents=True)
    (schedule.parent / 'demo').mkdir()
    slot = dict(id='demo', time_from='18:00:00', time_to='20:00:00',
                title='Demo', description='A daily programme')
    def encode(entries):
        return json.dumps([dict(id=e['id'], title=e['title'], description=e['description'],
            air_time=e.get('air_time', [dict(time_from=e['time_from'], time_to=e['time_to'])]) )
            if 'time_from' in e else e for e in entries])

    script = work / 'unit.liq'
    include = f'%include {json.dumps(str(REPO / "script/util/programme.liq"))}\n'

    def check(code, valid=True):
        script.write_text(include + code + '\nshutdown()\n')
        result = subprocess.run([binary, str(script)], capture_output=True, text=True, timeout=15)
        assert (result.returncode == 0) == valid, result.stdout + result.stderr

    check('''
assert(programme.seconds("00:00:00") == 0)
assert(programme.seconds("23:59:59") == 86399)
assert(programme.in_window(64800, 64800, 72000))
assert(not programme.in_window(72000, 64800, 72000))
assert(programme.in_window(82800, 82800, 3600))
assert(programme.in_window(1800, 82800, 3600))
assert(not programme.in_window(3600, 82800, 3600))
''')
    load = f'entries = programme.load({json.dumps(str(library))})\n'
    check(load + 'assert(list.is_empty(entries))\n')  # Missing schedule.
    for entries in [[], [slot], [slot, dict(slot, time_from='20:00:00', time_to='21:00:00')],
                    [dict(slot, time_from='23:00:00', time_to='01:00:00')]]:
        schedule.write_text(encode(entries))
        check(load + f'assert(list.length(entries) == {len(entries)})\n')
    for windows, expected in [([], 0), ([dict(time_from='10:00:00', time_to='11:00:00'),
        dict(time_from='12:00:00', time_to='13:00:00')], 2)]:
        schedule.write_text(encode([dict(slot, air_time=windows)]))
        check(load + f'assert(list.length(entries) == {expected})\n')
    invalid = [
        [dict(slot, air_time='invalid')],
        [dict(slot, air_time=[dict(time_from='12:00:00')])],
        [dict(slot, air_time=[dict(time_from='10:00:00', time_to='12:00:00'),
                               dict(time_from='11:00:00', time_to='13:00:00')])],
        [dict(slot, time_from='24:00:00')], [dict(slot, time_from='18:60:00')],
        [dict(slot, time_from='8:00:00')], [dict(slot, time_to='18:00:00')],
        [dict(slot, id='../bg')], [dict(slot, id='missing')],
        [dict(slot, title=123)], [dict(id='demo')],
        [slot, dict(slot, time_from='19:00:00', time_to='21:00:00')],
        [dict(slot, time_from='23:00:00', time_to='01:00:00'),
         dict(slot, time_from='00:30:00', time_to='02:00:00')],
    ]
    for entries in invalid:
        schedule.write_text(encode(entries))
        check(load + 'assert(list.is_empty(entries))\n')
    for contents in ['', '   \n\t', '{broken json', '{}', 'null', '[1]']:
        schedule.write_text(contents)
        check(load + 'assert(list.is_empty(entries))\n')
    print('PASS: schedule validation, adjacent slots, midnight and boundary predicates', flush=True)


def fallback_cases(binary, work, library, config, events):
    schedule = library / 'programme/programme.json'
    for name, contents in [('empty', ''), ('invalid', '{broken json'), ('array', '[]'),
                           ('invalid-reload', None)]:
        reload_at = int(time.time()) + 8
        test_config = config
        if contents is None:
            now = time.time()
            schedule.write_text(json.dumps([dict(id='demo',
                air_time=[dict(time_from=datetime.datetime.fromtimestamp(now - 3600).strftime('%H:%M:%S'),
                time_to=datetime.datetime.fromtimestamp(now + 3600).strftime('%H:%M:%S'))],
                title='Demo', description='Fallback reload test')]))
            test_config = re.sub(r'^programme_reload_time\s*=.*$',
                'programme_reload_time = ' + json.dumps(datetime.datetime.fromtimestamp(reload_at).strftime('%H:%M:%S')),
                config, flags=re.M)
        else:
            schedule.write_text(contents)
        (work / 'config.liq').write_text(test_config)
        (work / 'status.json').unlink(missing_ok=True)
        connected_before = sum(event == 'connect' for event, _ in events)
        states = []
        changed = False
        with (work / f'{name}.log').open('w') as log:
            process = subprocess.Popen([binary, str(work / 'muronaar.liq')], stdout=log, stderr=log)
            try:
                deadline = time.time() + (14 if contents is None else 9)
                while time.time() < deadline:
                    time.sleep(.1)
                    assert process.poll() is None, (work / f'{name}.log').read_text()[-5000:]
                    try:
                        status = json.loads((work / 'status.json').read_text())
                    except (FileNotFoundError, json.JSONDecodeError):
                        continue
                    states.append(status['state'])
                    if contents is None and status['state'] == 'programme' and not changed:
                        schedule.write_text('{broken json')
                        changed = True
            finally:
                process.terminate()
                process.wait(timeout=15)
        assert states and states[-1] == 'bg', (name, states)
        if contents is None:
            assert 'programme' in states and changed, states
            assert 'Programme schedule replaced' in (work / f'{name}.log').read_text()
        else:
            assert set(states) == {'bg'}, (name, states)
        assert sum(event == 'connect' for event, _ in events) > connected_before, name
        playlist = work / 'hls/verification.m3u8'
        playlist.write_text((work / 'hls/stream.m3u8').read_text() + '#EXT-X-ENDLIST\n')
        command(['ffmpeg', '-v', 'error', '-xerror', '-i', str(playlist), '-t', '4', '-f', 'null', '-'])
        print(f'PASS: {name} schedule plays bg with radio and decodable HLS', flush=True)


def integration_test(binary, work, media_dir, runtime=False, fallback=False):
    library = work / 'media'
    (library / 'bg').mkdir(parents=True)
    shows = library / 'programme' / 'demo'
    shows.mkdir(parents=True)
    if media_dir:
        # Exercise the user's actual files without editing their library/schedule.
        background = next((media_dir / 'bg').glob('*.mp4'))
        show = next((media_dir / 'programme').glob('*/*.mp4'))
        command(['ffmpeg', '-v', 'error', '-i', str(background), '-t', '30',
                 '-map', '0:v:0', '-c', 'copy', str(library / 'bg' / 'background.mp4')])
        command(['ffmpeg', '-v', 'error', '-i', str(show), '-t', '6',
                 '-map', '0:v:0', '-map', '0:a:0', '-c', 'copy', str(shows / 'one.mp4')])
        shutil.copy(shows / 'one.mp4', shows / 'two.mp4')
    else:
        for path, color, frequency, duration in [
            (library / 'bg' / 'background.mp4', 'red', 550, 30),
            (shows / 'one.mp4', 'green', 880, 6),
            (shows / 'two.mp4', 'blue', 1320, 6),
        ]:
            command(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'color={color}:s=640x360:r=30',
                     '-f', 'lavfi', '-i', f'sine=frequency={frequency}:sample_rate=48000',
                     '-t', str(duration), '-c:v', 'libx264', '-preset', 'ultrafast',
                     '-threads', '1', '-c:a', 'aac', '-ac', '2', str(path)])
    command(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000',
             '-t', '8', '-c:a', 'aac', '-b:a', '128k', '-ac', '2', '-f', 'adts', str(work / 'radio.aac')])
    data = (work / 'radio.aac').read_bytes()
    events = []

    class Radio(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            events.append(('connect', time.time()))
            self.send_response(200)
            self.send_header('Content-Type', 'audio/aac')
            self.end_headers()
            try:
                while True:
                    for i in range(0, len(data), 2048):
                        self.wfile.write(data[i:i + 2048])
                        self.wfile.flush()
                        time.sleep(2048 / (len(data) / 8))
            except (BrokenPipeError, ConnectionResetError):
                events.append(('disconnect', time.time()))

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Radio)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        ingest_port = sock.getsockname()[1]
    (work / 'util').mkdir()
    for name in ['muronaar.liq', 'util/programme.liq']:
        shutil.copy(REPO / 'script' / name, work / name)
    (work / 'assets').symlink_to(REPO / 'assets')
    config = (REPO / 'script/config.example.liq').read_text()
    for key, value in dict(stream_dir=str(library), stream_port=ingest_port,
                           stream_bgsound=f'http://127.0.0.1:{server.server_port}/radio',
                           stream_radio_tag_file=str(work / 'radio.tag'),
                           output_hls_dir=str(work / 'hls'), stream_status_file=str(work / 'status.json'), stream_main_size=240,
                           video_encoder='software', software_preset='ultrafast').items():
        config = re.sub('^' + key + r'\s*=.*$', key + ' = ' + json.dumps(value), config, flags=re.M)
    (work / 'config.liq').write_text(config)
    if fallback:
        try:
            fallback_cases(binary, work, library, config, events)
        finally:
            server.shutdown()
        return
    start = int(time.time()) + 12
    stop = start + 8
    def slot(identity, begin, end):
        return dict(id=identity,
                    air_time=[dict(time_from=datetime.datetime.fromtimestamp(begin).strftime('%H:%M:%S'),
                    time_to=datetime.datetime.fromtimestamp(end).strftime('%H:%M:%S'))],
                    title='Demo', description='Integration test')
    schedule = library / 'programme/programme.json'
    schedule.write_text(json.dumps([slot('demo', start, stop)]))
    origin = start - 12
    if runtime:
        other = library / 'programme/other'
        other.mkdir()
        shutil.copy(shows / 'one.mp4', other / 'replacement.эпизод.mp4')
        # Reload while live is on air. The replacement slot is already active
        # at live's EOF; a second publisher then outlives that replacement slot.
        config = re.sub(r'^programme_reload_time\s*=.*$', 'programme_reload_time = ' +
                        json.dumps(datetime.datetime.fromtimestamp(origin + 19).strftime('%H:%M:%S')),
                        config, flags=re.M)
        (work / 'config.liq').write_text(config)
        schedule.write_text(json.dumps([slot('demo', start, origin + 18)]))
    publishers = []
    publisher_logs = []
    changed = False
    process = None
    radio_tag = work / 'radio.tag'
    radio_tag.write_text('Radio «one» — \"track\"\n')
    tag_phase = 0
    statuses = []
    try:
        with (work / 'run.log').open('w') as log:
            process = subprocess.Popen([binary, str(work / 'muronaar.liq')], stdout=log, stderr=log)
            status_samples = []
            deadline = time.time() + (46 if runtime else 36)
            while time.time() < deadline:
                time.sleep(0.1 if runtime else 1)
                now = time.time()
                if not runtime:
                    if tag_phase == 0 and now >= start - 5:
                        radio_tag.write_text('Radio two\n')
                        tag_phase = 1
                    elif tag_phase == 1 and now >= stop + 10:
                        radio_tag.unlink()
                        tag_phase = 2
                    elif tag_phase == 2 and now >= stop + 12:
                        radio_tag.write_text('Radio recovered\n')
                        tag_phase = 3
                if runtime:
                    if not changed and now >= origin + 16:
                        schedule.write_text(json.dumps([slot('other', origin + 21, origin + 35)]))
                        changed = True
                    for index, (at, duration) in enumerate([(14, 10), (29, 10)]):
                        if len(publishers) == index and now >= origin + at:
                            publisher_log = (work / f'publisher-{index}.log').open('w')
                            publisher_logs.append(publisher_log)
                            publishers.append(subprocess.Popen([
                                'ffmpeg', '-v', 'error', '-re', '-f', 'lavfi', '-i',
                                'color=white:s=426x240:r=30', '-re', '-f', 'lavfi', '-i',
                                'sine=frequency=1760:sample_rate=48000', '-t', str(duration),
                                '-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency',
                                '-threads', '1', '-pix_fmt', 'yuv420p', '-g', '30',
                                '-c:a', 'aac', '-ac', '2', '-f', 'flv',
                                f'rtmp://127.0.0.1:{ingest_port}/live/muronaar'],
                                stdout=publisher_log, stderr=publisher_log))
                assert process.poll() is None, (work / 'run.log').read_text()[-5000:]
                if (work / 'status.json').exists():
                    raw = (work / 'status.json').read_text()
                    if raw:
                        try:
                            status = json.loads(raw)
                        except json.JSONDecodeError:
                            continue  # An in-place /run write can overlap a read.
                        statuses.append(status)
                        status_samples.append((now, status))
    finally:
        for publisher in publishers:
            if publisher.poll() is None:
                publisher.terminate()
            publisher.wait(timeout=10)
        for publisher_log in publisher_logs:
            publisher_log.close()
        if process and process.poll() is None:
            process.terminate()
            process.wait(timeout=15)
        server.shutdown()
    if runtime:
        assert len(publishers) == 2 and all(p.returncode == 0 for p in publishers)
        text = (work / 'run.log').read_text()
        assert 'Programme schedule replaced' in text, text[-5000:]
        expected = ['bg', 'programme', 'live', 'programme', 'live', 'bg']
        transitions = []
        for timestamp, status in status_samples:
            if not transitions or status['state'] != transitions[-1][1]['state']:
                transitions.append((timestamp, status))
        assert [status['state'] for _, status in transitions] == expected, transitions
        assert transitions[3][1]['media'] == 'replacement.эпизод.mp4', transitions
        assert all(status['media'] == '' and status['title'] == 'прямое вещание'
                   and status['description'] == '' for _, status in status_samples
                   if status['state'] == 'live'), status_samples
        assert all(status['title'] == 'Demo' and status['description'] == 'Integration test'
                   for _, status in status_samples if status['state'] == 'programme'), status_samples
        assert transitions[3][0] > origin + 21 and transitions[5][0] > origin + 35, transitions
        # No radio connection while either live or a programme is selected.
        assert not any(event == 'connect' and start + 3 < timestamp < transitions[5][0] - 1
                       for event, timestamp in events), events
        playlist = work / 'hls/verification.m3u8'
        playlist.write_text((work / 'hls/stream.m3u8').read_text() + '#EXT-X-ENDLIST\n')
        command(['ffmpeg', '-v', 'error', '-xerror', '-i', str(playlist), '-f', 'null', '-'])
        print('PASS: daily schedule replacement during RTMP, live priority, fresh schedule selection on return and JSON status', flush=True)
        return
    assert {s['state'] for s in statuses} == {'bg', 'programme'}, statuses
    assert {s['media'] for s in statuses if s['state'] == 'programme'} == {'one.mp4', 'two.mp4'}, statuses
    assert all(s['title'] == 'Demo' and s['description'] == 'Integration test'
               for s in statuses if s['state'] == 'programme'), statuses
    background_statuses = [s for s in statuses if s['state'] == 'bg']
    assert all(s['title'] == 'Радио «Проводач»' and s['description'] == ''
               for s in background_statuses), background_statuses
    assert {s['media'] for s in background_statuses} == {
        'Radio «one» — \"track\"', 'Radio two', '', 'Radio recovered'}, background_statuses
    text = (work / 'run.log').read_text()
    def stamp(line):
        return datetime.datetime.strptime(line[:19], '%Y/%m/%d %H:%M:%S').timestamp()
    tracks = [stamp(line) for line in text.splitlines() if 'Programme demo:' in line]
    assert len(tracks) == 2, tracks
    assert abs(tracks[0] - start) <= 1, (tracks, start)
    assert tracks[1] < stop, (tracks, stop)
    switches = [stamp(line) for line in text.splitlines()
                if '[automation:3] Switch to metadata_map' in line]
    assert switches and stop + 2 <= switches[-1] <= stop + 6, (switches, stop)
    assert any(event == 'disconnect' and start <= timestamp <= start + 3
               for event, timestamp in events), events
    assert any(event == 'connect' and timestamp > stop
               for event, timestamp in events), events
    # Decode the entire output: timestamp discontinuities and codec failures must
    # fail this check, even when the playlist itself looks healthy.
    playlist = work / 'hls/verification.m3u8'
    playlist.write_text((work / 'hls/stream.m3u8').read_text() + '#EXT-X-ENDLIST\n')
    command(['ffmpeg', '-v', 'error', '-xerror', '-i', str(playlist),
             '-t', '30', '-f', 'null', '-'])
    if not media_dir:
        frames = command(['ffmpeg', '-v', 'error', '-i', str(playlist), '-t', '30',
                          '-vf', 'fps=1,scale=1:1', '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-']).stdout
        colors = [max(range(3), key=lambda channel: frames[i + channel])
                  for i in range(0, len(frames), 3)]
        samples = array.array('f', command([
            'ffmpeg', '-v', 'error', '-i', str(playlist), '-t', '30', '-vn',
            '-ar', '8000', '-ac', '1', '-f', 'f32le', '-']).stdout)
        checked = set()
        for i in range(3, len(colors) - 2):
            color = colors[i]
            if any(c != color for c in colors[i - 2:i + 3]):
                continue  # Exclude transition frames and startup buffering.
            sample = samples[i * 8000:i * 8000 + 4000]
            energies = {frequency: abs(sum(
                value * complex(math.cos(2 * math.pi * frequency * n / 8000),
                                math.sin(2 * math.pi * frequency * n / 8000))
                for n, value in enumerate(sample))) for frequency in [440, 550, 880, 1320]}
            expected = [440, 880, 1320][color]
            assert max(energies, key=energies.get) == expected, (i, color, energies)
            checked.add(color)
        assert checked == {0, 1, 2}, checked
    print('PASS: immediate start, shuffled tracks, final EOF, radio disconnect/reconnect and HLS audio/video', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--liquidsoap', default=shutil.which('liquidsoap'))
    parser.add_argument('--integration', action='store_true')
    parser.add_argument('--fallback', action='store_true', help='Check empty/invalid/[] schedules and invalid daily reload')
    parser.add_argument('--runtime', action='store_true', help='Test RTMP interruptions and daily reload (~1 minute)')
    parser.add_argument('--media-dir', type=Path, help='Use clips from an existing bg/programme library')
    args = parser.parse_args()
    assert args.liquidsoap, 'Liquidsoap executable is required'
    work = Path(tempfile.mkdtemp(prefix='muronaar-programme-test-'))
    try:
        unit_tests(args.liquidsoap, work)
        if args.integration or args.runtime or args.fallback:
            integration_test(args.liquidsoap, work, args.media_dir, runtime=args.runtime, fallback=args.fallback)
    except BaseException:
        print(f'Test files retained for diagnosis: {work}', flush=True)
        raise
    else:
        shutil.rmtree(work)


if __name__ == '__main__':
    main()
