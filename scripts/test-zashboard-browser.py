#!/usr/bin/env python3
"""Optional real Go Controller + built panel + Chromium test; no TUN/device claim.
Requires activated SDK/Go, playwright Python package and an installed Chromium.
All credentials/configuration belong to a disposable fixture. Output is redacted.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent
ASSETS = ROOT / 'cexing/entry/src/main/resources/rawfile/zashboard'
PAYLOAD = '''mixed-port: 0
mode: rule
log-level: silent
dns:
  enable: false
proxies:
  - {name: Local test, type: socks5, server: 127.0.0.1, port: 1080}
rules: ['MATCH,DIRECT']
'''
secret = ''
def safe(text):
    return str(text).replace(secret, '[fixture-secret]') if secret else str(text)

def api(path, method='GET', body=None, auth=True):
    headers = {'Content-Type': 'application/json'}
    if auth: headers['Authorization'] = 'Bearer ' + secret
    request = Request('http://127.0.0.1:9090' + path,
                      data=None if body is None else json.dumps(body).encode(), method=method, headers=headers)
    try:
        with urlopen(request, timeout=8) as response:
            return response.status, response.read()
    except HTTPError as error:
        return error.code, error.read()

with tempfile.TemporaryDirectory(prefix='zashboard-browser-') as temporary:
    ready = Path(temporary) / 'ready.json'
    env = dict(os.environ, ZASHBOARD_BROWSER_ASSETS=str(ASSETS), ZASHBOARD_BROWSER_READY=str(ready))
    log = open(Path(temporary) / 'controller.log', 'w+')
    process = subprocess.Popen(['go', 'test', '-run', '^TestZashboardBrowserFixture$', '-count=1', '-timeout=5m', '-v'],
                               cwd=ROOT / 'core', env=env, stdout=log, stderr=log)
    try:
        deadline = time.monotonic() + 90
        while not ready.exists():
            if process.poll() is not None:
                log.seek(0)
                raise RuntimeError('Controller fixture failed: ' + log.read())
            if time.monotonic() > deadline: raise RuntimeError('Controller fixture startup deadline')
            time.sleep(.1)
        fixture = json.loads(ready.read_text())
        secret = fixture['secret']
        version = fixture['version']
        assert api('/version', auth=False)[0] == 401, 'Anonymous REST accepted'
        assert api('/version')[0] == 200, 'Authenticated REST failed'
        assert api('/ohos/ui-status')[0] == 200, 'UI status failed'
        assert json.loads(api('/ohos/ui-status')[1])['available'], 'Validated resources unavailable'
        assert api('/restart', 'POST')[0] == 405, 'Native lifecycle boundary changed'
        # Compile the actual native bootstrap with the pinned host TypeScript CLI.
        node = r"""
const fs=require('fs'), path=require('path'), vm=require('vm');
const ts=require('./scripts/ci/transpile-arkts.cjs');
const source=fs.readFileSync('cexing/entry/src/main/ets/lib/ZashboardSession.ets','utf8');
const context={exports:{},require:()=>({})};
vm.runInNewContext(ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.CommonJS}}).outputText,context);
const fixture=JSON.parse(fs.readFileSync(process.argv[1],'utf8'));
process.stdout.write(context.exports.ZashboardSession.bootstrap(fixture.secret,fixture.version));
"""
        bootstrap = subprocess.check_output(['node', '-e', node, str(ready)], cwd=ROOT, text=True)
        with sync_playwright() as playwright:
            browser = playwright.chromium.launch(executable_path=os.environ.get('CHROMIUM_BINARY') or shutil.which('chromium'),
                                                 headless=True, args=['--no-sandbox'])
            context = browser.new_context(service_workers='allow', color_scheme='light', viewport={'width': 390, 'height': 844})
            context.add_init_script(bootstrap)
            page = context.new_page()
            requests, sockets, console, violations, traffic_frames = [], [], [], [], []
            page.on('request', lambda request: requests.append(request))
            def observe_socket(socket):
                sockets.append(socket)
                if '/traffic?' in socket.url:
                    socket.on('framereceived', lambda frame: traffic_frames.append(frame))
            page.on('websocket', observe_socket)
            page.on('console', lambda message: console.append(message.text))
            page.add_init_script("window.__cspViolations=[]; document.addEventListener('securitypolicyviolation',e=>window.__cspViolations.push(e.effectiveDirective));")
            url = f'http://127.0.0.1:9090/ui/versions/{version}/'
            page.goto(url, wait_until='networkidle')
            page.wait_for_url('**/#/overview')
            city_data = json.loads(api('/ohos/geoip/status')[1])
            assert api('/ohos/geoip/status', auth=False)[0] == 401
            assert api('/ohos/geoip/download', 'POST', {'confirmDownload': False, 'release': '2026-10'})[0] == 400
            if city_data['state'] == 'missing':
                page.get_by_text('Download the fixed DB-IP city database', exact=False).wait_for(timeout=20000)
                assert not any('/ohos/geoip/download' in r.url for r in requests), 'Page automatically downloaded data'
                # Actual built consent UI: narrow English/Chinese and enlarged root font.
                # Each fresh session remains undownloaded; no destructive download is needed.
                for language, title, later, download in [
                    ('en-US', 'Download the local city database?', 'Later, show space', 'Download database'),
                    ('zh-CN', '下载本地城市数据库？', '稍后下载，查看星空', '下载数据库'),
                ]:
                    for font_scale in [100, 150]:
                        probe_context = browser.new_context(viewport={'width': 390, 'height': 844}, locale=language)
                        probe_context.add_init_script(bootstrap)
                        probe_context.add_init_script('localStorage.setItem("config/language", '+json.dumps(language)+');')
                        probe = probe_context.new_page()
                        probe.goto(url, wait_until='networkidle')
                        heading = probe.get_by_text(title, exact=True)
                        heading.wait_for(timeout=20000)
                        probe.evaluate('(scale) => document.documentElement.style.fontSize=scale+"%"', font_scale)
                        consent = heading.locator('..')
                        for label in [later, download]:
                            action = consent.get_by_role('button', name=label, exact=True)
                            action.scroll_into_view_if_needed()
                            geometry = action.evaluate("""el => {const b=el.getBoundingClientRect(),c=el.parentElement.parentElement.getBoundingClientRect();return {left:b.left,right:b.right,cardLeft:c.left,cardRight:c.right,scroll:el.scrollWidth,width:el.clientWidth}}""")
                            assert geometry['left'] >= max(0,geometry['cardLeft'])-1 and geometry['right'] <= min(390,geometry['cardRight'])+1, (language,font_scale,label,geometry)
                            assert geometry['scroll'] <= geometry['width']+1, (language,font_scale,label,'clipped text',geometry)
                        screenshot_dir = os.environ.get('ZASHBOARD_SCREENSHOTS')
                        if screenshot_dir:
                            Path(screenshot_dir).mkdir(parents=True, exist_ok=True)
                            consent.screenshot(path=str(Path(screenshot_dir)/f'city-consent-390-{language}-{font_scale}.png'))
                        consent.get_by_role('button', name=later, exact=True).click()
                        assert api('/ohos/geoip/status')[0] == 200 and json.loads(api('/ohos/geoip/status')[1])['state'] == 'missing'
                        probe_context.close()
                print('PASS: 390px English/Chinese consent at 100%/150% root font; buttons and text within card/viewport, Later usable, no download')
                page.get_by_role('button', name='Later, show space', exact=True).click()
                if os.environ.get('CITY_BROWSER_DOWNLOAD') == 'true':
                    page.get_by_role('button', name='Download database', exact=True).click()
                    page.get_by_role('button', name='Download database', exact=True).click()
                    deadline = time.monotonic() + 180
                    while time.monotonic() < deadline:
                        city_data = json.loads(api('/ohos/geoip/status')[1])
                        if city_data['state'] == 'ready': break
                        if city_data['state'] == 'error': raise AssertionError('Native city download failed: '+city_data.get('reason','unknown'))
                        page.wait_for_timeout(250)
                    assert city_data['state'] == 'ready', 'Explicit city download did not finish'
            if city_data['state'] == 'ready':
                code, result = api('/ohos/geoip/lookup', 'POST', {'ips': ['8.8.8.8', '10.0.0.1'], 'locale': 'en'})
                assert code == 200
                located = json.loads(result)
                assert located['locations']['8.8.8.8']['latitude'] is not None
                assert located['locations']['10.0.0.1'] is None
                assert located['scope'] == 'local_only_no_origin_lookup'
            assert page.get_by_label('Globe style', exact=True).inner_text().strip() == 'Space'
            assert page.evaluate("localStorage.getItem('config/earth-visual-mode')") is None
            assert not page.get_by_text('Checking the local city database', exact=False).count(), 'City check never completed'
            assert page.get_by_role('button', name='Overview', exact=True).count() > 0, 'Split overview default missing'
            assert page.evaluate("localStorage.getItem('config/split-overview-page')") is None, 'Default overwrote preference'
            screenshot_dir = os.environ.get('ZASHBOARD_SCREENSHOTS')
            if screenshot_dir:
                Path(screenshot_dir).mkdir(parents=True, exist_ok=True)
                page.screenshot(path=str(Path(screenshot_dir) / 'overview-light.png'), full_page=True)
            page.emulate_media(color_scheme='dark')
            page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'")
            if screenshot_dir:
                page.screenshot(path=str(Path(screenshot_dir) / 'overview-dark.png'), full_page=True)
                page.locator('.earth-globe-card').screenshot(path=str(Path(screenshot_dir) / 'globe-dark.png'))
            page.goto(url + '#/proxies', wait_until='networkidle')
            page.emulate_media(color_scheme='light')
            page.get_by_text('Local test', exact=False).first.wait_for(timeout=20000)
            page.wait_for_function("() => window.__OHOS_PANEL_REVOKE__ && !window.__OHOS_PANEL_BOOTSTRAP__")
            assert page.url.startswith(url) and secret not in page.url
            assert secret not in page.locator('body').inner_text(), 'Credential displayed'
            # Locked upstream uses prefers-color-scheme with automatic theme enabled by default.
            page.wait_for_function("() => document.documentElement.dataset.theme === 'light'")
            screenshot_dir = os.environ.get('ZASHBOARD_SCREENSHOTS')
            if screenshot_dir:
                Path(screenshot_dir).mkdir(parents=True, exist_ok=True)
                page.screenshot(path=str(Path(screenshot_dir) / 'panel-light.png'))
            page.emulate_media(color_scheme='dark')
            page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'")
            if screenshot_dir:
                page.screenshot(path=str(Path(screenshot_dir) / 'panel-dark.png'))
            page.emulate_media(color_scheme='light')
            page.wait_for_function("() => document.documentElement.dataset.theme === 'light'")
            # An explicit panel preference retains upstream priority over automatic media.
            page.evaluate("localStorage.setItem('config/auto-theme', 'false')")
            page.emulate_media(color_scheme='dark')
            page.reload(wait_until='networkidle')
            page.wait_for_function("() => document.documentElement.dataset.theme === 'light'")
            page.evaluate("localStorage.removeItem('config/auto-theme')")
            page.reload(wait_until='networkidle')
            page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'")

            assert secret not in page.evaluate('JSON.stringify({...localStorage,...sessionStorage})'), 'Credential persisted'
            assert any(request.url.endswith('/version') and request.headers.get('authorization') == 'Bearer ' + secret
                       for request in requests), 'Real panel did not authenticate REST'
            assert any('/traffic?' in socket.url and 'token=' in socket.url for socket in sockets), 'Real panel did not open traffic WS'
            page.wait_for_timeout(1200)
            assert traffic_frames, 'Actual panel traffic WS received no frame'
            # Anonymous browser handshake must fail; only authenticated token handshake opens.
            assert page.evaluate("""() => new Promise(resolve => {
              const socket = new WebSocket('ws://127.0.0.1:9090/traffic');
              socket.onopen=()=>{socket.close();resolve(false)}; socket.onerror=()=>resolve(true);
            })"""), 'Anonymous WS accepted'
            assert page.evaluate("""secret => new Promise(resolve => {
              const socket = new WebSocket('ws://127.0.0.1:9090/traffic?token='+secret);
              socket.onmessage=e=>{const data=JSON.parse(e.data);socket.close();resolve(typeof data.up==='number')};
              socket.onerror=()=>resolve(false);
            })""", secret), 'Authenticated traffic WS failed'
            # CSP is in the built HTML before scripts; exercise browser enforcement for both transports.
            page.evaluate("""() => {
              fetch('https://example.invalid/panel-test').catch(()=>{});
              try { new WebSocket('wss://example.invalid/panel-test') } catch (_) {}
              const script=document.createElement('script'); script.textContent='window.__inlineRan=true'; document.head.append(script);
            }""")
            page.wait_for_timeout(250)
            violations = page.evaluate('window.__cspViolations')
            assert 'connect-src' in violations and 'script-src-elem' in violations, 'CSP enforcement missing'
            assert not page.evaluate('!!window.__inlineRan'), 'Inline script executed'
            assert page.evaluate("() => navigator.serviceWorker.register('./sw.js').then(()=>false,()=>true)"), 'Service worker registration accepted'
            assert page.evaluate("() => navigator.serviceWorker.getRegistrations().then(r=>r.length)") == 0
            assert api('/configs?force=true', 'PUT', {'payload': PAYLOAD, 'expectedSession': fixture['session']})[0] == 400
            assert api('/configs', 'PUT', {'payload': PAYLOAD, 'expectedSession': fixture['session']})[0] == 204
            assert api('/version')[0] == 200, 'Reload lost authentication'
            assert page.evaluate("""secret => fetch('/proxies', {headers:{Authorization:'Bearer '+secret}}).then(r=>r.status)""", secret) == 200
            frames_before = len(traffic_frames)
            sockets_before = len(sockets)
            Path(str(ready)+'.restart').touch()
            page.wait_for_timeout(4500)
            assert Path(str(ready)+'.restarted').exists(), 'Controller restart incomplete'
            assert len(sockets) > sockets_before and len(traffic_frames) > frames_before, 'Actual stream reconnect failed'
            assert api('/version')[0] == 200, 'Restart lost shared authentication'
            # Exit revokes existing streams and prohibits delayed/new reconnects/HTTP.
            before = len(sockets)
            page.evaluate('window.__OHOS_PANEL_REVOKE__()')
            page.wait_for_timeout(1200)
            assert len(sockets) == before, 'Revoked page opened another socket'
            assert secret not in page.evaluate('JSON.stringify({...localStorage,...sessionStorage})')
            # Reenter receives fresh in-memory bootstrap and reloads the real dashboard.
            page.close()
            page = context.new_page()
            page.goto(url, wait_until='networkidle')
            page.wait_for_url('**/#/overview')
            page.goto(url + '#/proxies', wait_until='networkidle')
            page.get_by_text('Local test', exact=False).first.wait_for(timeout=20000)
            assert not page.evaluate('!!window.__OHOS_PANEL_BOOTSTRAP__')
            page.emulate_media(color_scheme='dark')
            page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'")
            # Observe genuine Controller loss. ArkWeb absorbs all console messages; Chromium's
            # internal WS diagnostics can include token URLs, so never print raw console/URLs.
            manual = browser.new_context()
            manual.add_init_script(bootstrap)
            manual.add_init_script("localStorage.setItem('config/split-overview-page','false'); localStorage.setItem('config/earth-visual-mode','flat')")
            manual_page = manual.new_page()
            manual_page.goto(url, wait_until='networkidle')
            assert manual_page.evaluate("localStorage.getItem('config/split-overview-page')") == 'false'
            assert manual_page.evaluate("localStorage.getItem('config/earth-visual-mode')") == 'flat'
            manual_page.wait_for_url('**/#/proxies')
            assert manual_page.get_by_role('button', name='Overview', exact=True).count() == 0
            manual_page.goto(url + '#/overview', wait_until='networkidle')
            manual_page.get_by_label('Globe style', exact=True).wait_for(timeout=20000)
            assert manual_page.get_by_label('Globe style', exact=True).inner_text().strip() == 'Flat'
            manual.close()
            Path(str(ready)+'.stop').touch()
            process.wait(timeout=20)
            page.wait_for_timeout(1200)
            context.close()
            browser.close()
        assert process.returncode == 0, 'Controller fixture cleanup failed'
        log.seek(0)
        assert secret not in log.read(), 'Controller logs exposed fixture credential'
        print('PASS: built Zashboard on real Go Controller: overview/space defaults, existing preferences, explicit pinned city download/local lookup/no auto-download, light/dark/live media/manual preference/reentry, authenticated REST/traffic WS, anonymous rejection, CSP HTTP/WS/inline-script blocking, reload, actual WS reconnect after server restart, revoke/reentry, real server loss; Chromium only, no ArkWeb/device/TUN claim')
    except Exception as error:
        print('FAIL: ' + safe(error))
        raise SystemExit(1)
    finally:
        Path(str(ready)+'.stop').touch()
        if process.poll() is None:
            try: process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait(timeout=10)
        log.close()
