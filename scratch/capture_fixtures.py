#!/usr/bin/env python3
"""Capture real-format Seafile objects from the SCRATCH instance into test fixtures.

Never point this at a server with real data: it creates a library, writes files, and deletes the library at the end.
Content is synthetic (seeded pseudo-random bytes and fixed text). Reads SEAFILE_TEST_URL/USER/PASSWORD
(scratch.sh env). Writes Tests/SeafileCoreTests/Fixtures/: commits/<id>.json, fs/<id> (raw, zlib as
stored), pack-<n>.bin, block-maps/<fileid>.json, manifest.json.
"""
import hashlib, io, json, os, random, sys, urllib.parse, urllib.request, uuid

BASE = os.environ['SEAFILE_TEST_URL'].rstrip('/')
_u = urllib.parse.urlsplit(BASE)
if _u.scheme != 'http' or _u.hostname != '127.0.0.1' or _u.username or _u.password or not _u.port:
    sys.exit('refusing: fixtures are captured from the local scratch instance only')
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'Tests', 'SeafileCoreTests', 'Fixtures')


def req(method, url, data=None, headers=None, raw=False):
    r = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    with urllib.request.urlopen(r, timeout=120) as resp:
        body = resp.read()
    return body if raw else json.loads(body)


def form(fields):
    return urllib.parse.urlencode(fields).encode()


def multipart(fields, filename, content):
    b = uuid.uuid4().hex
    out = io.BytesIO()
    for k, v in fields.items():
        out.write(f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    out.write(f'--{b}\r\nContent-Disposition: form-data; name="file"; filename="{filename}"\r\n'
              'Content-Type: application/octet-stream\r\n\r\n'.encode())
    out.write(content)
    out.write(f'\r\n--{b}--\r\n'.encode())
    return out.getvalue(), f'multipart/form-data; boundary={b}'


tok = req('POST', f'{BASE}/api2/auth-token/', form({'username': os.environ['SEAFILE_TEST_USER'],
                                                     'password': os.environ['SEAFILE_TEST_PASSWORD']}))['token']
A = {'Authorization': f'Token {tok}'}
repo = req('POST', f'{BASE}/api2/repos/', form({'name': 'fixture-capture'}), A)['repo_id']
try:
    sync = req('GET', f'{BASE}/api2/repos/{repo}/download-info/', headers=A)['token']
    S = {'Seafile-Repo-Token': sync}

    def upload(parent, name, content, relative=''):
        link = req('GET', f'{BASE}/api2/repos/{repo}/upload-link/?p=/', headers=A)
        fields = {'parent_dir': parent}
        if relative:
            fields['relative_path'] = relative
        body, ct = multipart(fields, name, content)
        return req('POST', link + '?ret-json=1', body, {'Content-Type': ct})

    def update(path, content):
        link = req('GET', f'{BASE}/api2/repos/{repo}/update-link/?p=/', headers=A)
        body, ct = multipart({'target_file': path}, os.path.basename(path), content)
        return req('POST', link, body, {'Content-Type': ct}, raw=True)

    def head():
        return req('GET', f'{BASE}/seafhttp/repo/{repo}/commit/HEAD', headers=S)['head_commit_id']

    rnd = random.Random(20261217)
    big = bytes(rnd.getrandbits(8) for _ in range(20 * 1024 * 1024 + 12345))  # 3 blocks at 8 MiB
    upload('/', 'hello.txt', b'hello, seafile\n')
    upload('/', 'Café notes.txt', b'decomposed name on purpose (NFD in, server stores NFC)\n')
    upload('/', 'empty.txt', b'')
    upload('/', 'a.bin', big, relative='Photos/2026')
    req('POST', f'{BASE}/api2/repos/{repo}/dir/?p=/Empty', form({'operation': 'mkdir'}), A, raw=True)
    upload('/', 'same1.txt', b'same content\n', relative='Dups')
    upload('/', 'same2.txt', b'same content\n', relative='Dups')
    c1 = head()
    # second state: rename, move, modify, delete, add, folder rename
    req('POST', f'{BASE}/api2/repos/{repo}/file/?p=/hello.txt', form({'operation': 'rename', 'newname': 'greeting.txt'}), A, raw=True)
    req('POST', f'{BASE}/api2/repos/{repo}/file/?p=/Photos/2026/a.bin', form({'operation': 'move', 'dst_repo': repo, 'dst_dir': '/Photos'}), A, raw=True)
    update('/Café notes.txt', b'edited\n')
    req('DELETE', f'{BASE}/api2/repos/{repo}/file/?p=/empty.txt', headers=A, raw=True)
    upload('/', 'new.txt', b'brand new\n')
    req('POST', f'{BASE}/api2/repos/{repo}/dir/?p=/Dups', form({'operation': 'rename', 'newname': 'Duplicates'}), A, raw=True)
    c2 = head()

    os.makedirs(f'{OUT}/commits', exist_ok=True)
    os.makedirs(f'{OUT}/fs', exist_ok=True)
    os.makedirs(f'{OUT}/block-maps', exist_ok=True)
    manifest = {'repo_id': repo, 'commits': {}, 'big_file_sha1': hashlib.sha1(big).hexdigest(), 'big_file_size': len(big)}
    for label, cid in (('c1', c1), ('c2', c2)):
        commit = req('GET', f'{BASE}/seafhttp/repo/{repo}/commit/{cid}', headers=S, raw=True)
        open(f'{OUT}/commits/{cid}.json', 'wb').write(commit)
        ids = req('GET', f'{BASE}/seafhttp/repo/{repo}/fs-id-list/?server-head={cid}', headers=S)
        pack = req('POST', f'{BASE}/seafhttp/repo/{repo}/pack-fs/', json.dumps(ids).encode(), S, raw=True)
        open(f'{OUT}/pack-{label}.bin', 'wb').write(pack)
        i = 0
        while i < len(pack):
            oid = pack[i:i + 40].decode(); n = int.from_bytes(pack[i + 40:i + 44], 'big')
            open(f'{OUT}/fs/{oid}', 'wb').write(pack[i + 44:i + 44 + n]); i += 44 + n
        manifest['commits'][label] = {'id': cid, 'fs_ids': ids}
    files = req('GET', f'{BASE}/api/v2.1/repos/{repo}/dir/?p=/Photos', headers=A)['dirent_list']
    fid = [d['id'] for d in files if d['name'] == 'a.bin'][0]
    bm = req('GET', f'{BASE}/seafhttp/repo/{repo}/block-map/{fid}', headers=S, raw=True)
    open(f'{OUT}/block-maps/{fid}.json', 'wb').write(bm)
    manifest['big_file_id'] = fid
    json.dump(manifest, open(f'{OUT}/manifest.json', 'w'), indent=1, sort_keys=True)
    print(json.dumps({'c1': c1, 'c2': c2, 'big': fid}))
finally:
    req('DELETE', f'{BASE}/api2/repos/{repo}/', headers=A, raw=True)
