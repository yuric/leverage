"""On-device checks used by verify_mac_rehearsal.sh. A receipt means every check passed."""
import ctypes
import datetime
import fcntl
import hashlib
import json
import os
import plistlib
import re
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

TEAM = 'G5Y92AUZTW'
DOCKER = '/Applications/Docker.app/Contents/Resources/bin/docker'
ASSET = 'Leverage-macOS-arm64.dmg'


def require(condition, explanation):
    if not condition:
        raise RuntimeError(explanation)


def output(*args, timeout=60):
    return subprocess.check_output(args, text=True, timeout=timeout).strip()


def run(*args, timeout=300):
    subprocess.run(args, check=True, stdout=sys.stderr, timeout=timeout)


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def public(tag, expected):
    require(re.fullmatch(r'v\d+\.\d+\.\d+(?:-beta\.[1-9]\d*)?', tag), 'Invalid release tag.')
    urls = ['https://ageoflever.com/download/mac', 'https://www.ageoflever.com/download/mac',
            f'https://github.com/yuric/leverage/releases/download/{tag}/{ASSET}']
    with tempfile.TemporaryDirectory(prefix='leverage-public-') as scratch:
        path = Path(scratch) / 'download'
        for url in urls:
            # --disable keeps the operator's curl settings/credentials out of a public read.
            run('/usr/bin/curl', '--disable', '--fail', '--silent', '--show-error', '--location',
                '--proto', '=https', '--proto-redir', '=https', '--max-time', '600',
                '--output', path, url, timeout=620)
            require(sha256(path) == expected, f'Public bytes differ from the rehearsed DMG at {url}.')
    return {'stage': 'public-downloads', 'tag': tag, 'urls': urls}


def quarantine(path):
    # scp/SSH does not carry Finder's downloaded-file quarantine. Request the
    # normal online Gatekeeper path on both the DMG and the installed app.
    key = 'com.apple.quarantine'
    if key not in output('/usr/bin/xattr', path).splitlines():
        value = f'0083;{int(time.time()):x};Leverage release verification;{uuid.uuid4()}'
        run('/usr/bin/xattr', '-w', key, value, path)
    require(output('/usr/bin/xattr', '-p', key, path), 'Download quarantine is missing.')


@contextmanager
def mount(dmg):
    with tempfile.TemporaryDirectory(prefix='leverage-mount-') as folder:
        run('hdiutil', 'attach', '-readonly', '-nobrowse', '-mountpoint', folder, dmg)
        try:
            yield Path(folder) / 'Leverage.app'
        finally:
            run('hdiutil', 'detach', folder)


def process_path(pid):
    buf = ctypes.create_string_buffer(4096)
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
    if 1 < pid < 2**31 and libproc.proc_pidpath(pid, buf, len(buf)) > 0:
        return Path(os.fsdecode(buf.value)).resolve()
    return None


def lock_process(support):
    try:
        pid = int((support / 'app.lock').read_text().strip())
    except (ValueError, FileNotFoundError):
        return None, None
    return pid, process_path(pid)


def translocated_copy(pid, observed, expected, support):
    # App Translocation runs a read-only shadow under a unique mount. Never
    # signal a process on its name, bundle identifier, or a PID file alone.
    if (not observed or 'AppTranslocation' not in observed.parts
            or observed.parts[-4:] != ('Leverage.app', 'Contents', 'MacOS', 'LeverageApp')):
        return False
    lock = (support / 'app.lock').resolve()
    held = subprocess.run(['/usr/sbin/lsof', '-nP', '-w', '-a', '-p', str(pid), '-F', 'pn', '--', lock],
                          capture_output=True, text=True, timeout=15)
    if held.returncode or not {f'p{pid}', f'n{lock}'} <= set(held.stdout.splitlines()):
        return False
    try:
        if (sha256(observed) != sha256(expected)
                or (observed.parents[1] / 'Info.plist').read_bytes() != (expected.parents[1] / 'Info.plist').read_bytes()):
            return False
    except FileNotFoundError:
        return False
    # The expected Mach-O includes the original CodeDirectory and its sealed
    # resources digest. Verify the shadow's seal against those same bytes.
    seal = subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', observed.parents[2]],
                          stdout=sys.stderr, timeout=90)
    return seal.returncode == 0 and process_path(pid) == observed


def stop_own_app(support, executable):
    pid, path = lock_process(support)
    if path is None or (path != executable and not translocated_copy(pid, path, executable, support)):
        return
    if process_path(pid) != path:
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    for _ in range(40):
        if process_path(pid) != path:
            return
        time.sleep(.25)
    raise RuntimeError('Rehearsal app is still running.')


def launch(app, support, project, build):
    executable = (app / 'Contents/MacOS/LeverageApp').resolve()
    image = f'leverage-api:release-{build}-arm64'
    require(not output(DOCKER, 'image', 'ls', '-q', image), 'The candidate server image is already on CAIO.')
    compose = support / 'server/compose.yaml'
    commands = [DOCKER, 'compose', '--project-directory', compose.parent, '-f', compose, '-p', project]
    try:
        run('/usr/bin/open', '-n', '-a', app, '--env', f'LEVERAGE_SUPPORT_DIR={support}',
            '--env', f'LEVERAGE_COMPOSE_PROJECT={project}', timeout=180)
        # The app writes this notice when its hosted SwiftUI form actually
        # appears, after its release gate and local Docker startup succeed.
        mark = support / 'logs/app.log'
        deadline = time.monotonic() + 390
        # A quarantined first launch runs from an App Translocation shadow.
        # Accept it only once it is proven to be this installed candidate.
        accepted = executable
        while time.monotonic() < deadline:
            pid, path = lock_process(support)
            if path and path not in (executable, accepted):
                if not translocated_copy(pid, path, executable, support):
                    raise RuntimeError('The running app uses a different path from the installed bundle. Check App Translocation on CAIO.')
                accepted = path
            if (path and path in (executable, accepted) and mark.is_file()
                    and 'app info: Hosted sign-in screen appeared\n' in mark.read_text()):
                actual = output(*commands, 'exec', '-T', 'api', 'cat', '/etc/leverage-release-build', '/etc/leverage-owner-auth')
                require(actual.splitlines() == [build, 'hosted'], 'The running server does not match the hosted candidate.')
                return
            time.sleep(2)
        raise RuntimeError('CAIO did not show hosted sign-in. Check the CAIO GUI, ordinary Apple Open prompt, candidate record, and Docker Desktop.')
    finally:
        stop_own_app(support, executable)
        if compose.exists():
            run(*commands, 'down', '--volumes', '--timeout', '15')
        require(not output(DOCKER, 'ps', '-aq', '--filter', f'label=com.docker.compose.project={project}'),
                'Rehearsal containers are still present.')
        if output(DOCKER, 'image', 'ls', '-q', image) and not output(DOCKER, 'ps', '-aq', '--filter', f'ancestor={image}'):
            run(DOCKER, 'image', 'rm', image)


def stage(path, build, source, expected):
    dmg = Path(path)
    require(sha256(dmg) == expected, 'Staged bytes differ from the expected DMG.')
    require(output('stat', '-f', '%u', '/dev/console') == str(os.getuid()), 'Log in to the CAIO GUI under the SSH account.')
    require(output('/usr/sbin/spctl', '--status') == 'assessments enabled', 'Enable normal Gatekeeper assessments.')
    require(subprocess.run(['pgrep', '-x', 'LeverageApp'], stdout=subprocess.DEVNULL).returncode == 1,
            'Another Leverage instance is running. Leave that session untouched.')
    with open('/Applications/Docker.app/Contents/Info.plist', 'rb') as info:
        docker_desktop = plistlib.load(info)['CFBundleShortVersionString']
    engine = output(DOCKER, 'version', '--format', '{{.Server.Version}}')
    quarantine(dmg)
    run('hdiutil', 'verify', dmg)
    requirement = (f'=anchor apple generic and certificate leaf[subject.OU] = "{TEAM}"'
                   ' and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
                   ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
    run('codesign', '--verify', '--strict', '-R', requirement, dmg)
    run('xcrun', 'stapler', 'validate', dmg)
    run('/usr/sbin/spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature', dmg)
    with tempfile.TemporaryDirectory(prefix='Leverage-Rehearsal-', dir='/Applications') as install, \
         tempfile.TemporaryDirectory(prefix='leverage-support-') as support:
        app = Path(install) / 'Leverage.app'
        with mount(dmg) as mounted:
            run('ditto', '--rsrc', '--extattr', '--qtn', mounted, app)
        quarantine(app)
        run('codesign', '--verify', '--deep', '--strict', '-R', requirement, app)
        run('/usr/sbin/spctl', '--assess', '--type', 'execute', app)
        with (app / 'Contents/Info.plist').open('rb') as info:
            props = plistlib.load(info)
        require(props.get('CFBundleIdentifier') == 'local.leverage.app' and props.get('LeverageBuildID') == build
                and props.get('LeverageSourceCommit') == source and props.get('LeverageAPIImageTag') == f'release-{build}-arm64',
                'Installed app identity does not match the staged release.')
        for name in ['LeverageApp', 'LeverageHelper', 'LeverageRunner', 'LeverageMCP']:
            require(output('lipo', '-archs', app / 'Contents/MacOS' / name) == 'arm64', f'{name} architecture mismatch.')
        project = f'leverage-rehearsal-{uuid.uuid4().hex}'
        launch(app, Path(support), project, build)
    return {'stage': 'hosted-sign-in', 'build_id': build, 'source_commit': source, 'gatekeeper': 'accepted',
            'notarization': 'stapled', 'macos': output('sw_vers', '-productVersion'), 'chip': output('sysctl', '-n', 'machdep.cpu.brand_string'),
            'docker_engine': engine, 'docker_desktop': docker_desktop}


@contextmanager
def stage_lock(folder):
    folder.mkdir(mode=0o700, exist_ok=True, parents=True)
    # Keep a single inode across invocations. Closing it releases the lock,
    # including on process exit, without unlink races between release hosts.
    with (folder / 'stage.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('Another release host is rehearsing an installer on CAIO.')
        yield


def interrupted(signum, _frame):
    raise InterruptedError(f'Installer verification interrupted by signal {signum}.')


def main(args):
    host = output('scutil', '--get', 'LocalHostName')
    require(host.lower() == 'caio' and output('uname', '-m') == 'arm64'
            and output('sysctl', '-n', 'kern.hv_vmm_present') == '0', 'This verification requires the physical Apple Silicon Mac CAIO.')
    require(args and re.fullmatch('[0-9a-f]{64}', args[-1]), 'Missing SHA-256.')
    if args[0] == 'stage' and len(args) == 5:
        with stage_lock(Path.home() / 'Library/Caches/local.leverage.release-rehearsal'):
            result = stage(*args[1:])
    elif args[0] == 'public' and len(args) == 3:
        result = public(*args[1:])
    else:
        raise ValueError('Expected stage or public arguments.')
    result.update(host=host, sha256=args[-1], verified_at=datetime.datetime.now(datetime.timezone.utc).isoformat())
    print(json.dumps(result))


if __name__ == '__main__':
    os.umask(0o077)
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, interrupted)
    try:
        main(sys.argv[1:])
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'CAIO verification failed: {error}')
