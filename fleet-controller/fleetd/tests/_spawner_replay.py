"""Runs the shared cases of `fixtures/spawner/` against a spawner
(`docs/spawner-protocol.md`, "Fixtures"). Stdlib only and free of this
plugin, so the image that ships the spawner can vendor it with the cases.
"""

import json
import os
import socket
import time


def load(folder):
    with open(os.path.join(folder, 'setup.json')) as f:
        setup = json.load(f)
    with open(os.path.join(folder, 'cases.json')) as f:
        return setup, json.load(f)


def fill(value, names):
    """`@ROOT@`, `@BIN@` and `@WORKSPACE@` replaced in every string."""
    if isinstance(value, str):
        for name, text in names.items():
            value = value.replace(name, text)
        return value
    if isinstance(value, list):
        return [fill(v, names) for v in value]
    if isinstance(value, dict):
        return {fill(k, names): fill(v, names) for k, v in value.items()}
    return value


def build(setup, root):
    """Make the folders, files, links and executables of `setup.json` below
    `root`. Returns the names for `fill`."""
    root = os.path.realpath(root)
    names = {'@BIN@': os.path.join(root, 'bin')}
    names['@WORKSPACE@'] = os.path.join(root, setup['workspace'])
    names['@ROOT@'] = root
    os.makedirs(names['@BIN@'])
    for folder in setup['folders']:
        os.makedirs(os.path.join(root, folder), exist_ok=True)
    for name, text in setup['files'].items():
        with open(os.path.join(root, name), 'w') as f:
            f.write(text)
    for name, target in setup['links'].items():
        os.symlink(fill(target, names), os.path.join(root, name))
    for name, text in setup['executables'].items():
        path = os.path.join(names['@BIN@'], name)
        with open(path, 'w') as f:
            f.write(text)
        os.chmod(path, 0o755)
    return names


def exchange(sock, data):
    """Send `data`; return the reply object, or 'closed'."""
    sock.settimeout(20)
    try:
        sock.sendall(data)
    except (BrokenPipeError, ConnectionResetError):
        pass
    got = b''
    while b'\n' not in got:
        try:
            chunk = sock.recv(65536)
        except ConnectionResetError:
            break
        if not chunk:
            break
        got += chunk
    if not got:
        return 'closed'
    assert got.endswith(b'\n') and got.count(b'\n') == 1, 'one line'
    assert len(got) <= 65536, 'line too long'
    return json.loads(got)


def match(want, got, bound, where=''):
    """'' when `got` matches, else what differs."""
    if isinstance(want, str) and want.startswith('@bind:'):
        bound[want[6:]] = got
        return ''
    if isinstance(want, str) and want.startswith('$'):
        want = bound[want[1:]]
    kinds = {'@int': int, '@bool': bool, '@str': str}
    if isinstance(want, str) and want in kinds:
        good = isinstance(got, kinds[want]) and (
            want != '@int' or not isinstance(got, bool))
        return '' if good else f'{where}: {got!r} is not {want}'
    if isinstance(want, dict) and isinstance(got, dict):
        free = {k for k, v in want.items() if v == '@detail'}
        if set(want) - free != set(got) - free:
            return f'{where}: keys {sorted(got)}, not {sorted(want)}'
        for key in set(want) - free:
            bad = match(want[key], got[key], bound, f'{where}.{key}')
            if bad:
                return bad
        return ''
    if isinstance(want, list) and isinstance(got, list):
        if len(want) != len(got):
            return f'{where}: {len(got)} items, not {len(want)}'
        for i, (a, b) in enumerate(zip(want, got)):
            bad = match(a, b, bound, f'{where}[{i}]')
            if bad:
                return bad
        return ''
    same = type(want) is type(got) and want == got
    return '' if same else f'{where}: {got!r}, not {want!r}'


def _bound(value, bound):
    if isinstance(value, str) and value.startswith('$'):
        return bound[value[1:]]
    if isinstance(value, dict):
        return {k: _bound(v, bound) for k, v in value.items()}
    return value


def _together(step, data, bound, connect):
    """One request on many connections, all sent before a reply is read."""
    socks = []
    try:
        for _ in range(step['together']):
            socks.append(connect(step.get('peer', 'control')))
        for sock in socks:
            sock.sendall(data)
        want = step['expect']
        for number, sock in enumerate(socks, 1):
            bad = match(want, exchange(sock, b''), bound, f'reply {number}')
            if bad:
                return bad
            if number == 1:
                want = {k: '$' + v[6:] if str(v).startswith('@bind:') else v
                        for k, v in want.items()}
    finally:
        for sock in socks:
            sock.close()
    return ''


def run_case(case, names, connect, capture_dir):
    """Run one case. `connect(peer)` returns a connected socket. Returns ''
    or what went wrong, with the step's number."""
    case = fill(case, names)
    bound = {}
    for number, step in enumerate(case['steps'], 1):
        end = time.monotonic() + 15
        if 'capture' in step:
            path = os.path.join(capture_dir, step['capture']['name'])
            while True:
                text = None
                if os.path.exists(path):
                    with open(path) as f:
                        text = f.read()
                if text == step['capture']['text']:
                    break
                if not step.get('until') or time.monotonic() > end:
                    return f'step {number}: capture {text!r}'
                time.sleep(0.05)
            continue
        if 'send_raw' in step:
            data = (step['send_raw'] * step.get('repeat', 1)).encode()
        else:
            data = (json.dumps(_bound(step['send'], bound)) + '\n').encode()
        for _ in range(step.get('drop', 0)):
            with connect(step.get('peer', 'control')) as sock:
                sock.sendall(data)
        if 'drop' in step:
            continue
        if 'together' in step:
            bad = _together(step, data, bound, connect)
            if bad:
                return f'step {number}: {bad}'
            continue
        while True:
            with connect(step.get('peer', 'control')) as sock:
                if step['expect'] == 'closed':
                    sock.settimeout(20)
                    sock.sendall(data)
                    sock.shutdown(socket.SHUT_WR)
                    data = b''
                got = exchange(sock, data)
            bad = match(step['expect'], got, bound, 'reply')
            if not bad:
                break
            if not step.get('until') or time.monotonic() > end:
                return f'step {number}: {bad}'
            time.sleep(0.05)
    return ''
