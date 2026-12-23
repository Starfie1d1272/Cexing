#!/usr/bin/env python3
"""Run both production entry scripts with tool boundaries mocked, count required clean."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix='hap-clean-') as temporary:
    host = Path(temporary)
    scripts = host / 'scripts'
    ci = scripts / 'ci'
    ci.mkdir(parents=True)
    for name in ['build-hap.sh', 'ci/full.sh', 'ci/timed.py']:
        shutil.copyfile(ROOT / 'scripts' / name, scripts / name)
    project = host / 'cexing'
    (project / 'entry/src/main/resources/rawfile/geodata').mkdir(parents=True)
    (project / 'entry/src/main/resources/rawfile/geodata/geoip.metadb').touch()
    (host / 'core').mkdir()
    shutil.copytree(ROOT / 'third_party/routing-rules', host / 'third_party/routing-rules')
    (host / 'third_party/geodata-candidate/inputs').mkdir(parents=True)
    shutil.copyfile(ROOT / 'third_party/geodata-candidate/inputs/gaoyifan-LICENSE', host / 'third_party/geodata-candidate/inputs/gaoyifan-LICENSE')
    (host / 'third_party/zashboard').mkdir(parents=True)
    (host / 'third_party/zashboard/source.json').write_text('{}')
    (host / 'tests/smart').mkdir(parents=True)
    tools = host / 'tools'
    tools.mkdir()
    (scripts / 'env.sh').write_text('''export REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_ROOT="$REPO_ROOT/cexing" CLT_ROOT="$REPO_ROOT/tools"
export PATH="$REPO_ROOT/tools:$PATH"
''')
    (ci / 'prepare-zashboard.sh').write_text('''echo prepare >> "$REPO_ROOT/events"
[ ! -f "$REPO_ROOT/reject-prepare" ]
''')
    (ci / 'go-download-cache.sh').write_text('ci_seed_go_download_cache() { :; }; ci_save_go_download_cache() { :; }\n')
    for name in ['test-smart.sh', 'build-core.sh', 'prepare-geodata.sh']:
        (scripts / name).write_text(':\n')
    for name in ['update-routing-rules.py', 'zashboard-assets.py', 'ci/check-toolchain.py',
                 'ci/test-private-stderr.py', 'ci/test-release.py', '../tests/smart/hap_gate.py', '../tests/smart/source_gate.py']:
        (scripts / name).write_text('')
    (ci / 'toolchain.json').write_text('{"pnpm": "synthetic"}')
    (ci / 'hvigor-wrapper').mkdir()
    (ci / 'hvigor-wrapper/package.json').write_text('{}')
    (ci / 'license-inventory.py').write_text('import pathlib,sys\npathlib.Path(sys.argv[1]).write_text("synthetic notice")\nprint("{}")\n')
    (ci / 'verify-hap.py').write_text("""import hashlib, json, pathlib, sys
hap, report = map(pathlib.Path, sys.argv[1:3])
report.mkdir(parents=True, exist_ok=True)
(report / 'build-identity.json').write_text(json.dumps({
 'hapVariant': sys.argv[3] if len(sys.argv) > 3 else 'default',
 'hapSha256': hashlib.sha256(hap.read_bytes()).hexdigest(), 'entries': [],
}))
""")
    for name in ['git', 'node', 'go', 'npm']:
        path = tools / name
        path.write_text('#!/bin/bash\nexit 0\n')
        path.chmod(0o755)
    (tools / 'ohpm/bin').mkdir(parents=True)
    ohpm = tools / 'ohpm/bin/ohpm'
    ohpm.write_text('#!/bin/bash\nexit 0\n')
    ohpm.chmod(0o755)
    hvigor = tools / 'hvigorw'
    hvigor.write_text('''#!/bin/bash
set -eu
echo "$1" >> "$REPO_ROOT/events"
if [ "$1" = assembleHap ]; then
  mkdir -p entry/build/default/outputs/default
  printf "%s" "$VARIANT" > entry/build/default/outputs/default/entry-default-unsigned.hap
fi
''')
    hvigor.chmod(0o755)
    env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ['PATH'])
    for entry in ['build-hap.sh', 'ci/full.sh']:
        result = subprocess.run(['bash', str(scripts / entry)], cwd=host, env=env, text=True, capture_output=True)
        assert result.returncode == 0, result.stdout + result.stderr
        events = (host / 'events').read_text().splitlines()
        variants = 2 if entry == 'ci/full.sh' else 1
        assert [e for e in events if e in {'prepare', 'clean', 'assembleHap'}][-3 * variants:] == [
            'prepare', 'clean', 'assembleHap',
        ] * variants, (entry, events)
        if variants == 2:
            report = project / 'dist/ci'
            for variant in ['default', 'no-acl']:
                assert (report / f'entry-{variant}-unsigned.hap').read_text() == variant
        assert '"phase": "hvigor-clean"' in result.stdout, result.stdout
        assert (project / 'entry/src/main/resources/rawfile/geodata-notices/NOTICE.md').read_bytes() == (host / 'third_party/routing-rules/NOTICE.md').read_bytes()
        assert not (project / 'entry/src/main/resources/rawfile/geodata/geoip.metadb').exists()
        (host / 'events').unlink()
    (host / 'reject-prepare').touch()
    result = subprocess.run(['bash', str(scripts / 'build-hap.sh')], cwd=host, env=env, capture_output=True)
    assert result.returncode != 0
    assert (host / 'events').read_text().splitlines() == ['prepare']
print('PASS: real direct build-hap and Full each clean exactly once per variant after prepare, timed logging and prepare failure stops packaging')
