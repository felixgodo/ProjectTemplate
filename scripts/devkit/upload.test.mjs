// dk_remote_upload gegen Attrappen von ssh und sftp: Der "Server" ist ein lokales Verzeichnis,
// die sftp-Attrappe überträgt je Aufruf höchstens CHUNK Bytes und meldet dann einen Abbruch.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const LIB = join(dirname(fileURLToPath(import.meta.url)), 'lib');

const SSH = `#!/usr/bin/env bash
# Optionen überspringen, danach Host und Befehl
while [ $# -gt 0 ]; do
  case "$1" in -o|-p) shift 2 ;; -O) exit 0 ;; -*) shift ;; *) break ;; esac
done
shift
[ ! -f "$STATE/offline" ] || { echo 'ssh: connect: Network is unreachable' >&2; exit 255; }
sh -c "$*"
`;
const SFTP = `#!/usr/bin/env bash
read -r line
echo "$line" >>"$STATE/calls"
[ "$MODE" != offline ] || { touch "$STATE/offline"; exit 255; }
[ "$MODE" != denied ] || { echo 'dest open: Permission denied' >&2; exit 0; }
eval "set -- $line"
have=0
[ "$1" = put ] && : >"$3" || have=$(wc -c <"$3")
tail -c +$((have + 1)) "$2" | head -c "$CHUNK" >>"$3"
[ "$MODE" != corrupt ] || printf 'XXXX' | dd of="$3" bs=1 conv=notrunc 2>/dev/null
[ "$(wc -c <"$3")" -ge "$(wc -c <"$2")" ] || exit 255
`;
const SHA = `#!/usr/bin/env bash
exec shasum -a 256 "$@"
`;

function run({ chunk = 1e9, mode = 'ok', remote, size = 1000 } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'dk-upload-'));
  try {
    for (const d of ['bin', 'state', 'ctl', 'ziel ordner']) mkdirSync(join(dir, d));
    for (const [name, body] of Object.entries({ ssh: SSH, sftp: SFTP, sha256sum: SHA })) {
      writeFileSync(join(dir, 'bin', name), body);
      chmodSync(join(dir, 'bin', name), 0o755);
    }
    const data = Buffer.from(Array.from({ length: size }, (_, i) => (i * 7 + (i >> 8)) % 256));
    const file = join(dir, 'paket 1.zip');
    const target = join(dir, 'ziel ordner', 'paket 1.zip');
    writeFileSync(file, data);
    if (remote) writeFileSync(target, remote(data));
    const r = spawnSync('bash', ['-c', `set -euo pipefail
      . "$LIB/log.sh"; . "$LIB/pack.sh"; . "$LIB/remote.sh"
      DK_SSH_HOST=testhost; DK_SSH_CTL="$DIR/ctl"
      DK_SSH_OPTS=(-o ConnectTimeout=1); DK_SCP_OPTS=(-o ConnectTimeout=1)
      dk_remote_upload "$DIR/paket 1.zip" "$DIR/ziel ordner"
      echo FERTIG`], {
      encoding: 'utf8',
      timeout: 60_000,
      env: {
        ...process.env, PATH: `${join(dir, 'bin')}:${process.env.PATH}`, LIB, DIR: dir,
        STATE: join(dir, 'state'), CHUNK: String(chunk), MODE: mode, DK_UPLOAD_WAIT: '0', DK_UPLOAD_TRIES: '3',
      },
    });
    const calls = join(dir, 'state', 'calls');
    return {
      ...r,
      same: existsSync(target) && readFileSync(target).equals(data),
      calls: existsSync(calls) ? readFileSync(calls, 'utf8').trim().split('\n').map((l) => l.split(' ')[0]) : [],
    };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('lädt ohne Abbruch in einem Zug hoch', () => {
  const r = run();
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /FERTIG/);
  assert.ok(r.same);
  assert.deepEqual(r.calls, ['put']);
});

test('setzt nach Abbrüchen fort, auch öfter als DK_UPLOAD_TRIES, solange es vorangeht', () => {
  const r = run({ chunk: 200 });
  assert.equal(r.status, 0, r.stderr);
  assert.ok(r.same);
  assert.deepEqual(r.calls, ['put', 'reput', 'reput', 'reput', 'reput']);
});

test('setzt den passenden Rest eines früheren Laufs fort', () => {
  const r = run({ remote: (d) => d.subarray(0, 400) });
  assert.equal(r.status, 0, r.stderr);
  assert.ok(r.same);
  assert.deepEqual(r.calls, ['reput']);
});

test('fremder Rest und gleich große fremde Datei werden ersetzt', () => {
  for (const n of [400, 1000, 1500]) {
    const r = run({ remote: () => Buffer.alloc(n, 1) });
    assert.equal(r.status, 0, r.stderr);
    assert.ok(r.same);
    assert.deepEqual(r.calls, ['put']);
  }
});

test('schon vollständig: kein erneuter Upload', () => {
  const r = run({ remote: (d) => d });
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(r.calls, []);
});

test('falsche Prüfsumme: ein Neuanfang, dann Abbruch', () => {
  const r = run({ mode: 'corrupt' });
  assert.equal(r.status, 1);
  assert.match(r.stderr, /Prüfsumme stimmt nicht/);
  assert.deepEqual(r.calls, ['put', 'put']);
});

test('ohne Netz: gibt nach DK_UPLOAD_TRIES auf', () => {
  const r = run({ mode: 'offline' });
  assert.equal(r.status, 1);
  assert.match(r.stderr, /3 Versuche ohne Fortschritt/);
  assert.doesNotMatch(r.stdout, /FERTIG/);
});

test('Server lehnt die Datei ab: sofort Abbruch statt Wiederholung', () => {
  const r = run({ mode: 'denied' });
  assert.equal(r.status, 1);
  assert.match(r.stderr, /nimmt die Datei nicht an/);
  assert.deepEqual(r.calls, ['put']);
});
