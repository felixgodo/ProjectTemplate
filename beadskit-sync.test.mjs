// node --test beadskit-sync.test.mjs
// Verteilt ein kleines Kit aus einem Wegwerf-Template in Wegwerf-Projekte.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const dir = realpathSync(mkdtempSync(join(tmpdir(), 'beadskit-sync-')));
after(() => rmSync(dir, { recursive: true, force: true }));
const git = (cwd, ...a) => execFileSync('git', ['-C', cwd, '-c', 'user.name=t', '-c', 'user.email=t@t', ...a], { encoding: 'utf8' });

test('--apply fasst nur Projekte an, die sauber auf dem Ziel-Branch stehen', () => {
  const tpl = join(dir, 'tpl');
  mkdirSync(join(tpl, 'scripts/beadskit'), { recursive: true });
  cpSync(join(here, 'scripts/devkit'), join(tpl, 'scripts/devkit'), { recursive: true });
  copyFileSync(join(here, 'beadskit-sync.sh'), join(tpl, 'beadskit-sync.sh'));
  writeFileSync(join(tpl, 'scripts/beadskit/VERSION'), '2.0.0\n'); // andere Länge: rsync vergleicht Größe und Zeit
  const names = { gut: 'main', fremd: 'main', schmutzig: 'main', dev: 'develop' };
  for (const [name, base] of Object.entries(names)) {
    const p = join(dir, name);
    mkdirSync(join(p, 'scripts/beadskit'), { recursive: true });
    writeFileSync(join(p, 'scripts/beadskit/VERSION'), '1\n');
    writeFileSync(join(p, 'beads.project.sh'), base === 'main' ? 'BK_NAME=x\n' : `BK_BASE=${base}\n`);
    execFileSync('git', ['init', '-q', '-b', base, p]);
    git(p, 'add', '.');
    git(p, 'commit', '-qm', 'init');
  }
  git(join(dir, 'fremd'), 'switch', '-qc', 'fix/anderes');
  writeFileSync(join(dir, 'schmutzig/beads.project.sh'), 'BK_NAME=y\n');
  writeFileSync(join(dir, 'gut/notiz.txt'), 'nicht versioniert, stört nicht\n');
  writeFileSync(join(tpl, 'devkit-projects.txt'), Object.keys(names).map((n) => `../${n}\n`).join(''));

  const r = spawnSync(join(tpl, 'beadskit-sync.sh'), ['--apply'], { encoding: 'utf8' });
  const version = (n) => readFileSync(join(dir, n, 'scripts/beadskit/VERSION'), 'utf8').trim();
  assert.deepEqual(Object.keys(names).map(version), ['2.0.0', '1', '1', '2.0.0'], r.stdout + r.stderr);
  assert.equal(r.status, 1, 'übersprungene Projekte melden sich im Exit-Status');
  assert.match(r.stdout, /fremd .*steht auf fix\/anderes statt main/);
  assert.match(r.stdout, /schmutzig .*nicht committete Änderungen/);
  assert.doesNotMatch(r.stdout, /Übernehmen mit/);
  assert.ok(existsSync(join(dir, 'gut/notiz.txt')));
});
