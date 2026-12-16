#!/usr/bin/env python3
"""Fixed, unsigned local verification. No shell strings or arbitrary tool arguments."""
import argparse
from contextlib import contextmanager
import ctypes
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
import platform
import plistlib
from pathlib import Path
import re
import signal
import shutil
import subprocess
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
STATE = Path('/private/tmp/veyra-local-verification') / hashlib.sha256(str(ROOT).encode()).hexdigest()[:16]
OUTPUT = ROOT / 'build/local-verification'
PYTHON = '/usr/bin/python3'
SELECTOR = re.compile(r'VeyraTests(?:/[A-Za-z_][A-Za-z0-9_]*){1,2}')
RUN_NAME = re.compile(r'[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}')
STAMP_NAME = re.compile(r'success-[0-9a-f]{16}\.json')
RECENT_RUN_LIMIT = 3


class VerificationInterrupted(BaseException):
    def __init__(self, signum):
        self.signum = signum


@contextmanager
def handle_interruptions():
    interrupted = False
    def interrupt(signum, frame):
        nonlocal interrupted
        if not interrupted:
            interrupted = True
            raise VerificationInterrupted(signum)
    previous = {signum: signal.signal(signum, interrupt) for signum in (signal.SIGINT, signal.SIGTERM)}
    try:
        yield
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)


@contextmanager
def finish_worker_cleanup():
    pending = None

    def defer(signum, frame):
        nonlocal pending
        if pending is None:
            pending = signum

    # Finish cleanup under the checkout lock, then deliver the first signal.
    previous = {signum: signal.signal(signum, defer) for signum in (signal.SIGINT, signal.SIGTERM)}
    try:
        yield
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
        if pending is not None:
            signal.raise_signal(pending)


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    modes = parser.add_subparsers(dest='mode', required=True)
    for mode in ('test', 'release-build', 'previews', 'launch', 'ax-read'):
        child = modes.add_parser(mode, allow_abbrev=False)
        child.add_argument('--dry-run', action='store_true', help='Print the fixed commands without running them')
        if mode in ('test', 'release-build', 'previews'):
            child.add_argument('--force', action='store_true', help='Ignore a previous successful verification')
        if mode == 'test':
            child.add_argument('--only-testing', action='append', metavar='SELECTOR',
                               help='VeyraTests/TestClass[/testMethod]; repeatable; never counts as a full suite')
        if mode == 'previews':
            child.add_argument('target', choices=('menu', 'settings'))
            child.add_argument('--language', choices=('en', 'zh', 'both'), default='both')
            child.add_argument('--native-only', action='store_true', help='Run only the six fixed fixture popover checks (menu only)')
        if mode == 'launch':
            child.add_argument('--language', choices=('en', 'zh'), default='zh')
        if mode == 'ax-read':
            child.add_argument('pid', type=int)
    result = parser.parse_args(argv)
    if any(not SELECTOR.fullmatch(selector) for selector in getattr(result, 'only_testing', None) or ()):
        parser.error('--only-testing must be VeyraTests/TestClass[/testMethod]')
    if result.mode == 'ax-read' and result.pid <= 0:
        parser.error('pid must be positive')
    if result.mode == 'previews' and result.native_only and result.target != 'menu':
        parser.error('--native-only requires previews menu')
    return result


def environment():
    # Keep toolchain selection, but do not forward command injection or account variables.
    names = ('PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG', 'LC_ALL', 'TZ', 'DEVELOPER_DIR')
    return {name: os.environ[name] for name in names if name in os.environ}


def tree_digest(paths):
    digest = hashlib.sha256()
    for path in sorted(paths):
        if path.is_symlink():
            digest.update(str(path).encode() + b'\0link\0' + os.readlink(path).encode())
        elif path.is_file():
            digest.update(str(path).encode() + b'\0' + path.read_bytes())
        else:
            raise FileNotFoundError(path)
    return digest.hexdigest()


def source_digest(root=ROOT):
    paths = []
    for folder in ('Veyra', 'VeyraTests', 'Veyra.xcodeproj', 'scripts'):
        paths.extend(path for path in (root / folder).rglob('*') if path.is_file()
                     and 'xcuserdata' not in path.parts and '__pycache__' not in path.parts)
    paths.extend(root.glob('*.xcconfig'))
    return tree_digest(paths)


def artifact_digest(paths):
    files = []
    for path in paths:
        if not path.exists():
            return None
        files.extend(path.rglob('*') if path.is_dir() else [path])
    return tree_digest([path for path in files if path.is_file() or path.is_symlink()])


def toolchain_digest(env):
    digest = hashlib.sha256(json.dumps(env, sort_keys=True).encode())
    digest.update(platform.platform().encode())
    for command in (['/usr/bin/xcodebuild', '-version'], ['/usr/bin/xcrun', 'swiftc', '--version']):
        result = subprocess.run(command, env=env, capture_output=True, check=True, timeout=30)
        digest.update(result.stdout)
    return digest.hexdigest()


def fingerprint(source, toolchain, scope):
    return hashlib.sha256(json.dumps([source, toolchain, scope], sort_keys=True).encode()).hexdigest()


def stamp_path(key):
    return STATE / ('success-' + hashlib.sha256(key.encode()).hexdigest()[:16] + '.json')


def passed_result(output):
    result = output / 'result.json'
    try:
        return not result.is_symlink() and json.loads(result.read_text())['status'] == 'passed'
    except (OSError, ValueError, TypeError, KeyError):
        return False


def cached(path, expected, artifacts):
    try:
        record = json.loads(path.read_text())
        output = Path(record['output'])
        if output.parent != OUTPUT or output.is_symlink() or not passed_result(output):
            return None
        logs = list(output.glob('*.log'))
        if not logs or record['logs'] != tree_digest(logs):
            return None
        actual = artifact_digest(artifacts)
        return record if record['fingerprint'] == expected and actual is not None and record['artifacts'] == actual else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def write_atomically(path, contents):
    temporary = path.with_suffix('.tmp')
    temporary.unlink(missing_ok=True)
    try:
        with temporary.open('x') as handle:
            handle.write(contents)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def save_stamp(path, expected, artifacts, output):
    actual = artifact_digest(artifacts)
    if actual is None:
        raise RuntimeError('Expected verification artifacts are missing')
    logs = list(output.glob('*.log'))
    if not logs:
        raise RuntimeError('Expected verification logs are missing')
    write_atomically(path, json.dumps({'fingerprint': expected, 'artifacts': actual, 'output': str(output),
                                      'logs': tree_digest(logs)}, indent=2))


def evidence_runs():
    if OUTPUT.resolve() != OUTPUT:
        raise RuntimeError('Verification evidence directory must not use a symbolic link')
    if not OUTPUT.exists():
        return []
    return sorted((path for path in OUTPUT.iterdir()
                   if RUN_NAME.fullmatch(path.name) and path.is_dir() and not path.is_symlink()), reverse=True)


def prune_evidence(current):
    runs = evidence_runs()
    recent = [path for path in runs if path != current]
    keep = {current, *recent[:RECENT_RUN_LIMIT - 1]}
    full_test = stamp_path(json.dumps({'mode': 'test', 'only_testing': None}, sort_keys=True))
    protected = {full_test, stamp_path('release-build')}
    stamps = {}
    for stamp in STATE.glob('success-*.json'):
        if not STAMP_NAME.fullmatch(stamp.name) or stamp.is_symlink():
            continue
        try:
            directory = Path(json.loads(stamp.read_text())['output'])
        except (OSError, ValueError, TypeError, KeyError):
            continue
        if directory.parent != OUTPUT or not RUN_NAME.fullmatch(directory.name):
            continue
        if directory not in runs or not passed_result(directory):
            stamp.unlink(missing_ok=True)
            continue
        stamps[stamp] = directory
        if stamp in protected:
            keep.add(directory)
    for path in runs:
        if path not in keep:
            shutil.rmtree(path)
    for stamp, directory in stamps.items():
        if directory not in keep:
            stamp.unlink(missing_ok=True)


@contextmanager
def lock(directory=None):
    directory = STATE if directory is None else directory
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / 'verification.lock').open('a') as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('Another Veyra verification or worker is running; this invocation did not run') from None
        # Close our copy on exit. A surviving worker owns the same open file description.
        yield handle.fileno()


def app(configuration):
    return STATE / configuration.lower() / 'Build/Products' / configuration / 'Veyra.app'


def binary(configuration):
    return app(configuration) / 'Contents/MacOS/Veyra'


def validate_preview_versions(directory):
    settings = json.loads((directory / 'settings-native-checks.json').read_text())
    info = plistlib.loads((app('Debug') / 'Contents/Info.plist').read_bytes())
    current = settings.get('currentVersion')
    available = settings.get('exampleAvailableVersion')
    def version(value):
        if not isinstance(value, str) or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', value):
            return None
        return tuple(map(int, value.split('.')))
    if (current != info.get('CFBundleShortVersionString') or version(current) is None
            or version(available) is None or version(available) <= version(current)):
        raise RuntimeError('Settings preview versions do not match the built app and a newer example release')
    return settings


def focus_host_app():
    return STATE / 'focus-host/Veyra Keyboard Fixture.app'


def run_worker(command, timeout, lock_fd, *, check=False, env=None, stdout=None, stderr=None):
    supervisor = [PYTHON, '-I', '-B', str(ROOT / 'scripts/verification_worker.py'), str(lock_fd), str(timeout), *command]
    process = None
    try:
        with finish_worker_cleanup():
            process = subprocess.Popen(supervisor, cwd=ROOT, env=env, stdout=stdout, stderr=stderr,
                                       start_new_session=True, pass_fds=(lock_fd,))
        code = process.wait()
    except BaseException:
        if process is not None:
            with finish_worker_cleanup():
                process.terminate()
                process.wait()
        raise
    if check and code:
        raise subprocess.CalledProcessError(code, command)
    return code


def prepare_focus_host_app(lock_fd):
    destination = focus_host_app()
    if destination.exists():
        shutil.rmtree(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    run_worker(['/usr/bin/ditto', str(app('Debug')), str(destination)], 60, lock_fd, check=True)
    info = destination / 'Contents/Info.plist'
    data = plistlib.loads(info.read_bytes())
    data['CFBundleIdentifier'] += '.keyboard-focus-host'
    data['CFBundleName'] = 'Veyra Keyboard Fixture'
    data['CFBundleDisplayName'] = 'Veyra Keyboard Fixture'
    data['LSUIElement'] = False
    info.write_bytes(plistlib.dumps(data))
    # A copied unsigned build retains the same linker-signed identity and CDHash
    # as the menu app. Bind this fixture's independent identity to its own copy.
    bind_focus_host_identity(destination, data['CFBundleIdentifier'], lock_fd)


def bind_focus_host_identity(destination, identifier, lock_fd):
    run_worker(['/usr/bin/codesign', '--force', '--sign', '-', '--identifier', identifier,
                '--timestamp=none', str(destination)], 60, lock_fd, check=True)
    run_worker(['/usr/bin/codesign', '--verify', '--strict', str(destination)], 60, lock_fd, check=True)


def language(locale):
    return ['-AppleLanguages', '(en)' if locale == 'en' else '("zh-Hans")',
            '-AppleLocale', 'en_US' if locale == 'en' else 'zh_CN']


def gui_preview_command(arguments, name, output):
    return ['/usr/bin/open', '-n', '-W', '-a', str(app('Debug')),
            '--stdout', str(output / (name + '.app.log')),
            '--stderr', str(output / (name + '.app.stderr.log')),
            '--env', 'CODEX_HOME=' + str(output / 'fixture-codex-home'),
            '--args'] + arguments + ['--preview-lease', str(uuid.uuid4())]


def commands(options, output):
    if options.mode == 'test':
        command = ['/bin/zsh', '-f', str(ROOT / 'scripts/test.sh'), '--unsigned']
        for selector in options.only_testing or ():
            command += ['--only-testing', selector]
        return [('tests-diagnostics-configuration', command, 900)]
    if options.mode == 'release-build':
        return [('release-build', ['/bin/zsh', '-f', str(ROOT / 'scripts/build.sh'), '--unsigned'], 900),
                ('release-configuration', [PYTHON, '-I', '-B', str(ROOT / 'scripts/verify_configuration.py'),
                                           '--derived-data', str(STATE / 'release')], 60),
                ('ax-reader-build', ['/usr/bin/xcrun', 'swiftc', '-swift-version', '6',
                                     str(ROOT / 'scripts/accessibility_snapshot.swift'), '-o', str(STATE / 'accessibility-snapshot')], 120)]
    if options.mode == 'previews':
        locales = ('en', 'zh') if options.language == 'both' else (options.language,)
        # Start the focus host before layout fixtures can hand foreground activation
        # back to another app on exit. Full and native-only runs use the same order.
        plan = []
        if options.target == 'menu':
            # Fixed fixture popovers only: no live launch, real Codex home, global hotkey, or network.
            for style in ('light', 'dark', 'light-increased', 'dark-increased', 'light-opaque', 'dark-opaque'):
                appearance = style.removesuffix('-opaque')
                command = gui_preview_command(['--preview-menu', 'multiple', '--show-menu',
                           '--preview-appearance', appearance, '--exercise-menu-to', str(output / locales[0] / ('native-' + style)),
                           '--exit-after-menu-checks'] + language(locales[0]), 'native-menu-' + style, output)
                if style.endswith('-opaque'):
                    command.append('--preview-reduce-transparency')
                plan.append(('native-menu-' + style, command, 40))
        if not options.native_only:
            extra = ['--preview-settings-only', '--exercise-settings'] if options.target == 'settings' else []
            for locale in locales:
                name = 'previews-' + locale
                arguments = ['--render-previews', str(output / locale)] + extra + language(locale)
                plan.append((name, gui_preview_command(arguments, name, output), 300))
        return plan
    if options.mode == 'launch':
        return [('launch', ['/usr/bin/open', '-n', str(app('Release')), '--args'] + language(options.language), 30)]
    helper = STATE / 'accessibility-snapshot'
    return [('compile-ax-reader', ['/usr/bin/xcrun', 'swiftc', '-swift-version', '6', str(ROOT / 'scripts/accessibility_snapshot.swift'), '-o', str(helper)], 120),
            ('ax-read', [str(helper), str(options.pid), str(output / 'accessibility.json'),
                         str(app('Debug')), str(app('Release'))], 60)]


def valid_api_cost_scroll(row):
    if not (row.get('position') == 'api-costs' and row.get('nativePopover') is True
            and row.get('appWasActive') is True and row.get('windowWasKey') is True
            and row.get('expanded') == 5 and row.get('modelCount', 0) >= 12):
        return False
    overflow = row.get('overflow', 0)
    scrolls = row.get('scrolls', [])
    if not isinstance(overflow, (int, float)) or not overflow > 0 or len(scrolls) != 3:
        return False
    height = scrolls[0].get('windowHeight')
    if not isinstance(height, (int, float)) or not height > 0:
        return False
    for sample, position, expected in zip(scrolls, ('top', 'middle', 'bottom'), (0, overflow / 2, overflow)):
        offset, sample_height = sample.get('offset'), sample.get('windowHeight')
        if (sample.get('position') != position or not isinstance(offset, (int, float))
                or not abs(offset - expected) <= 1 or not isinstance(sample_height, (int, float))
                or not abs(sample_height - height) < 1):
            return False
    return True


def preview_fixture(command):
    if command[0] != '/usr/bin/open' or '--preview-lease' not in command:
        return None
    target = ('--preview-focus-host' if '--preview-focus-host' in command else
              '--exercise-menu-to' if '--exercise-menu-to' in command else '--render-previews')
    directory = Path(command[command.index(target) + 1])
    token = command[command.index('--preview-lease') + 1]
    uuid.UUID(token)
    directory.mkdir(parents=True, exist_ok=True)
    write_atomically(directory / 'active-lease', token)
    executable = (Path(command[command.index('-a') + 1]) / 'Contents/MacOS/Veyra') if '-a' in command else binary('Debug')
    return directory, executable.resolve(), token


def executable_path(pid):
    library = ctypes.CDLL('/usr/lib/libproc.dylib')
    library.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    library.proc_pidpath.restype = ctypes.c_int
    buffer = ctypes.create_string_buffer(4096)
    if library.proc_pidpath(pid, buffer, len(buffer)) <= 0:
        return None
    return Path(os.fsdecode(buffer.value)).resolve()


def stop_preview_fixture(directory, executable, token=None, opener=None):
    # Revoke before reading the receipt. A delayed LaunchServices instance writes
    # its receipt before checking this lease, so it cannot start UI after cleanup.
    (directory / 'active-lease').unlink(missing_ok=True)
    receipt = directory / 'process.json'
    if not receipt.exists():
        return
    data = json.loads(receipt.read_text())
    recovering = token is None
    if not isinstance(data, dict):
        raise RuntimeError('Native fixture process receipt is invalid; refusing to signal it')
    if recovering:
        token = data.get('token')
        if not isinstance(token, str):
            raise RuntimeError('Native fixture process receipt has no token; refusing to signal it')
        uuid.UUID(token)
    pid = data.get('pid')
    if type(pid) is not int or pid <= 1 or data.get('group') != pid or data.get('token') != token:
        raise RuntimeError('Native fixture process receipt is invalid; refusing to signal it')
    # The runner owns the `open -W` child. A successful wait confirms the
    # LaunchServices application has exited without inspecting/signalling a PID
    # that may already have disappeared or been reused. Give the lease watcher
    # time to exit normally before falling back to identity-checked termination.
    if opener is not None:
        try:
            if opener.wait(timeout=2) == 0:
                return
        except subprocess.TimeoutExpired:
            pass
    try:
        group = os.getpgid(pid)
    except ProcessLookupError:
        return
    actual_executable = executable_path(pid)
    if recovering and actual_executable is not None and actual_executable != executable:
        return  # The old PID has been reused by a different process.
    if group != pid or actual_executable != executable:
        raise RuntimeError('Native fixture process identity changed; refusing to signal it')
    # The focus host watches its lease and exits on revocation. Let this
    # cooperative shutdown finish before attempting an unnecessary kill.
    deadline = time.monotonic() + 1
    while time.monotonic() < deadline:
        try:
            os.getpgid(pid)
        except ProcessLookupError:
            return
        time.sleep(0.02)
    # Recheck after waiting: never signal a reused PID or changed executable.
    try:
        group = os.getpgid(pid)
    except ProcessLookupError:
        return
    if group != pid or executable_path(pid) != executable:
        raise RuntimeError('Native fixture process identity changed; refusing to signal it')
    # `ps` is the last identity witness. Restricted automation sandboxes can
    # refuse to execute it (EPERM); the lease was already revoked, and the
    # receipt token, leader group and executable path above already tie this PID
    # to our fixture, so degrade to those checks instead of stranding a live
    # menu-bar app (and masking the original failure with a cleanup exception).
    try:
        arguments = subprocess.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'args='],
                                   capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        arguments = None
    if recovering and arguments is None:
        raise RuntimeError('Unable to confirm abandoned preview process identity')
    if arguments is not None:
        words = arguments.split()
        if '--preview-lease' not in words or words[words.index('--preview-lease') + 1:][:1] != [token]:
            # Revoking a lease can make the app exit between identity lookup and ps.
            # Accept only a proven exit; a live process with different arguments is
            # still refused, including a PID reused during this check.
            try:
                os.getpgid(pid)
            except ProcessLookupError:
                return
            if recovering and words:
                return  # The PID was reused by a different invocation.
            raise RuntimeError('Native fixture launch token changed; refusing to signal it')
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError as error:
        raise RuntimeError('Unable to stop verified preview fixture process group after lease revocation') from error
    # LaunchServices owns this process, so waitpid cannot reap it here.
    deadline = time.monotonic() + 5
    while executable_path(pid) == executable:
        if time.monotonic() >= deadline:
            raise RuntimeError('Native fixture did not terminate after cleanup')
        time.sleep(0.02)


def execute(name, command, timeout, output, env, *, lock_fd, log_directory=None):
    log = (log_directory or output) / (name + '.log')
    print(f'RUN {name}: {log}', flush=True)
    fixture = preview_fixture(command)
    host_fixture = None
    host_process = None
    process = None
    with log.open('wb') as handle:
        try:
            if fixture and '--exercise-menu-to' in command and '-a' in command:
                directory, _, token = fixture
                host_command = ['/usr/bin/open', '-n', '-W', '-a', str(focus_host_app()),
                    '--stdout', str(output / (name + '.focus-host.log')),
                    '--stderr', str(output / (name + '.focus-host.stderr.log')),
                    '--args', '--preview-focus-host', str(directory / 'focus-host'), '--preview-lease', token]
                host_fixture = preview_fixture(host_command)
                with finish_worker_cleanup():
                    host_process = subprocess.Popen(host_command, cwd=ROOT, env=env, stdout=handle, stderr=subprocess.STDOUT,
                                                    start_new_session=True)
                # Serialize LaunchServices activation. Starting both apps at once
                # can leave neither active and isn't a valid background-open test.
                deadline = time.monotonic() + 5
                ready = directory / 'focus-host/host-ready'
                while not ready.exists() or ready.read_text() != token:
                    if host_process.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError('Keyboard focus host did not become active')
                    time.sleep(0.02)
            if fixture:
                # A GUI opener may wait for a lease to be revoked by the next run.
                try:
                    with finish_worker_cleanup():
                        process = subprocess.Popen(command, cwd=ROOT, env=env, stdout=handle, stderr=subprocess.STDOUT,
                                                   start_new_session=True)
                    code = process.wait(timeout=timeout)
                except BaseException as error:
                    if process is not None:
                        with finish_worker_cleanup():
                            try:
                                os.killpg(process.pid, signal.SIGKILL)
                            except ProcessLookupError:
                                pass
                            process.wait(timeout=5)
                    if isinstance(error, subprocess.TimeoutExpired):
                        raise RuntimeError(f'{name} interrupted or exceeded {timeout}s; see {log}') from None
                    raise
            else:
                code = run_worker(command, timeout, lock_fd, env=env, stdout=handle, stderr=subprocess.STDOUT)
        finally:
            if fixture:
                with finish_worker_cleanup():
                    try:
                        stop_preview_fixture(*fixture, opener=process)
                    finally:
                        if host_fixture:
                            stop_preview_fixture(*host_fixture, opener=host_process)
                        if host_process and host_process.poll() is None:
                            try:
                                os.killpg(host_process.pid, signal.SIGKILL)
                            except ProcessLookupError:
                                pass
                            host_process.wait(timeout=5)
                for suffix in ('.app.log', '.app.stderr.log'):
                    app_log = output / (name + suffix)
                    if app_log.exists():
                        handle.write(app_log.read_bytes())
    if code:
        raise RuntimeError(f'{name} exited {code}; see {log}')
    result_name = 'menu-check.json' if '--exercise-menu-to' in command else 'layouts.json'
    if fixture and not (fixture[0] / result_name).exists():
        # open -W returns its own status, not the app's exit status.
        raise RuntimeError(f'{name} produced no successful GUI preview result; see {log}')
    # xcodebuild can return zero with an empty filtered suite. Do not cache that as a pass.
    if name == 'tests-diagnostics-configuration':
        text = log.read_text(errors='replace')
        if '** TEST SUCCEEDED **' not in text or not re.search(r'Executed [1-9][0-9]* tests?, with 0 failures', text):
            raise RuntimeError(f'No successful nonempty XCTest run found; see {log}')
    print(f'PASS {name}', flush=True)


def cleanup_local_apps(lock_fd, remove_debug=True):
    # Remove temporary test/preview .app bundles so Spotlight never re-registers them,
    # while retiring any Release cache registration without touching installed copies.
    with finish_worker_cleanup():
        if remove_debug:
            run_worker([PYTHON, '-I', '-B', str(ROOT / 'scripts/cleanup_app_copies.py'), 'remove',
                        str(app('Debug')), str(focus_host_app())], 60, lock_fd, check=True)
        run_worker([PYTHON, '-I', '-B', str(ROOT / 'scripts/cleanup_app_copies.py'), 'unregister',
                    str(app('Release'))], 60, lock_fd, check=True)


def publish_preview(staging, evidence):
    if staging.exists():
        try:
            shutil.copytree(staging, evidence, dirs_exist_ok=True,
                            ignore=shutil.ignore_patterns('fixture-codex-home'))
        finally:
            shutil.rmtree(staging)


def stop_staged_preview(staging):
    locales = [path for path in (staging / 'en', staging / 'zh') if not path.is_symlink()]
    fixtures = {marker.parent for locale in locales for pattern in ('active-lease', 'process.json')
                for marker in locale.rglob(pattern)}
    for fixture in sorted(fixtures, key=lambda path: len(path.parts), reverse=True):
        if fixture.resolve() != fixture:
            continue
        if any((fixture / name).is_symlink() for name in ('active-lease', 'process.json')):
            raise RuntimeError(f'Abandoned preview uses a symbolic link: {fixture}')
        executable = (focus_host_app() / 'Contents/MacOS/Veyra'
                      if fixture.name == 'focus-host' else binary('Debug'))
        stop_preview_fixture(fixture, executable.resolve())


def recover_preview_staging():
    previews = STATE / 'previews'
    if previews.resolve() != previews:
        raise RuntimeError('Verification preview directory must not use a symbolic link')
    if not previews.exists():
        return
    for staging in previews.iterdir():
        if not RUN_NAME.fullmatch(staging.name) or staging.is_symlink() or not staging.is_dir():
            continue
        stop_staged_preview(staging)
        shutil.rmtree(staging)
        print(f'Removed abandoned preview staging: {staging}', flush=True)


def recover_run_output():
    recover_preview_staging()
    tests = STATE / 'tests'
    if tests.resolve() != tests:
        raise RuntimeError('Verification test directory must not use a symbolic link')
    if tests.exists():
        for directory in tests.iterdir():
            if RUN_NAME.fullmatch(directory.name) and directory.is_dir() and not directory.is_symlink():
                shutil.rmtree(directory)
    for directory in evidence_runs():
        fixture_home = directory / 'fixture-codex-home'
        if fixture_home.is_dir() and not fixture_home.is_symlink():
            shutil.rmtree(fixture_home)
        (directory / 'result.tmp').unlink(missing_ok=True)
    for path in STATE.glob('success-*.tmp'):
        if STAMP_NAME.fullmatch(path.with_suffix('.json').name):
            path.unlink(missing_ok=True)


@contextmanager
def retire_run_output(options, runtime_output, output, fixture_home, lock_fd):
    try:
        yield
    finally:
        with finish_worker_cleanup():
            try:
                if runtime_output != output and runtime_output.exists():
                    # Preserve the staged receipts if the fixture cannot be retired yet.
                    stop_staged_preview(runtime_output)
                    publish_preview(runtime_output, output)
                elif options.mode == 'test' and fixture_home.exists():
                    shutil.rmtree(fixture_home)
            finally:
                if options.mode in ('test', 'release-build', 'previews'):
                    cleanup_local_apps(lock_fd, remove_debug=options.mode != 'release-build')
            prune_evidence(output)


def run(options):
    output = OUTPUT / (datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex[:8])
    # GUI fixtures must not block on Documents/Desktop privacy prompts before AppKit starts.
    runtime_output = STATE / 'previews' / output.name if options.mode == 'previews' else output
    plan = commands(options, runtime_output)
    if options.dry_run:
        # A preview may first need a Debug build; it never silently runs XCTest.
        if options.mode == 'previews':
            print('If no current Debug build exists: build.sh --unsigned --debug, then verify_configuration.py --app')
        print(json.dumps({'state': str(STATE), 'output': str(output), 'commands': [command for _, command, _ in plan]}, indent=2))
        return 0
    if STATE.resolve() != STATE:
        raise RuntimeError('Verification state directory must not use a symbolic link')
    with handle_interruptions(), lock() as lock_fd:
        if OUTPUT.resolve() != OUTPUT:
            raise RuntimeError('Verification evidence directory must not use a symbolic link')
        if runtime_output.resolve() != runtime_output:
            raise RuntimeError('Verification working directory must not use a symbolic link')
        with finish_worker_cleanup():
            if options.mode in ('test', 'previews'):
                # Authorize recovery of incomplete bundles at our two fixed scratch paths.
                write_atomically(STATE / 'manages-scratch-apps', '')
            recover_run_output()
        env = environment()
        source = source_digest()
        toolchain = toolchain_digest(env)
        release_fingerprint = fingerprint(source, toolchain, 'release-build')
        scope = vars(options).copy()
        scope.pop('force', None)
        scope.pop('dry_run', None)
        expected = fingerprint(source, toolchain, scope)
        stamp = stamp_path(json.dumps(scope, sort_keys=True))
        artifacts = ([STATE / 'debug/Build/Products/Debug/VeyraTests.xctest'] if options.mode == 'test'
                     else [app('Release')] if options.mode == 'release-build' else [])
        if options.mode == 'previews':
            # Store the output tree as preview evidence; temporary .app bundles are deleted on exit.
            try:
                previous = json.loads(stamp.read_text())
                locales = ('en', 'zh') if options.language == 'both' else (options.language,)
                artifacts = [Path(previous['output']) / locale for locale in (locales[:1] if options.native_only else locales)]
            except (OSError, ValueError, KeyError, TypeError):
                artifacts = []
        if options.mode in ('test', 'release-build', 'previews') and not options.force and artifacts:
            record = cached(stamp, expected, artifacts)
            if record:
                cleanup_local_apps(lock_fd, remove_debug=options.mode != 'release-build')
                prune_evidence(Path(record['output']))
                print(f'SKIP unchanged {options.mode}: reusing successful evidence at {record["output"]}; use --force to rerun')
                return 0
        if options.mode == 'launch' and not cached(stamp_path('release-build'), release_fingerprint, [app('Release')]):
            raise RuntimeError('Run release-build first; launch requires a current verified Release app')
        output.mkdir(parents=True)
        env['VEYRA_DERIVED_DATA_PATH'] = str(STATE / ('release' if options.mode == 'release-build' else 'debug'))
        result = {'scope': scope, 'fingerprint': expected, 'status': 'failed'}
        written_stamps = []
        fixture_home = (STATE / 'tests' / output.name if options.mode == 'test'
                        else runtime_output / 'fixture-codex-home')
        result_file = output / 'result.json'
        try:
            with retire_run_output(options, runtime_output, output, fixture_home, lock_fd):
                stamp.unlink(missing_ok=True)
                if runtime_output != output:
                    runtime_output.mkdir(parents=True)
                if options.mode in ('test', 'previews'):
                    fixture_home.mkdir(parents=True)
                    env['CODEX_HOME'] = str(fixture_home)
                    if options.mode == 'test':
                        env['VEYRA_DIAGNOSTICS_ROOT'] = str(fixture_home)
                elif options.mode == 'launch' and 'CODEX_HOME' in os.environ:
                    # Preserve the user's explicit home without forwarding other account variables.
                    env['CODEX_HOME'] = os.environ['CODEX_HOME']
                if options.mode == 'previews':
                    execute('debug-build', ['/bin/zsh', '-f', str(ROOT / 'scripts/build.sh'), '--unsigned', '--debug'],
                            900, output, env, lock_fd=lock_fd)
                    execute('debug-configuration', [PYTHON, '-I', '-B', str(ROOT / 'scripts/verify_configuration.py'),
                                                    '--app', str(binary('Debug'))], 60, output, env, lock_fd=lock_fd)
                if options.mode == 'previews' and options.target == 'menu':
                    prepare_focus_host_app(lock_fd)
                for name, command, timeout in plan:
                    execute(name, command, timeout, runtime_output, env, lock_fd=lock_fd, log_directory=output)
                if runtime_output != output:
                    with finish_worker_cleanup():
                        publish_preview(runtime_output, output)
                if source_digest() != source or toolchain_digest(environment()) != toolchain:
                    raise RuntimeError('Inputs changed during verification; result is inconclusive and will not be reused')
                if options.mode == 'previews':
                    locales = ('en', 'zh') if options.language == 'both' else (options.language,)
                    artifacts = [output / locale for locale in (locales[:1] if options.native_only else locales)]
                    for locale in (() if options.native_only else locales):
                        layouts = json.loads((output / locale / 'layouts.json').read_text())
                        if not layouts or not list((output / locale).glob('*.png')):
                            raise RuntimeError(f'Preview evidence is missing for {locale}')
                        if options.target == 'settings':
                            settings = validate_preview_versions(output / locale)
                            required = {'single-page-settings', 'settings-overflow-scroll', 'return-commit',
                                        'focus-loss-commit', 'close-and-reopen', 'shortcut-recording'}
                            if not required.issubset(settings.get('passed', [])):
                                raise RuntimeError(f'Native single-page settings evidence is missing for {locale}')
                    if options.target == 'menu':
                        for style in ('light', 'dark', 'light-increased', 'dark-increased', 'light-opaque', 'dark-opaque'):
                            records = json.loads((output / locales[0] / ('native-' + style) / 'menu-check.json').read_text())
                            expected_appearance = {
                                'light': 'NSAppearanceNameAqua', 'dark': 'NSAppearanceNameDarkAqua',
                                'light-increased': 'NSAppearanceNameAccessibilityAqua',
                                'dark-increased': 'NSAppearanceNameAccessibilityDarkAqua',
                            }[style.removesuffix('-opaque')]
                            base_appearance = 'NSAppearanceNameDarkAqua' if style.startswith('dark') else 'NSAppearanceNameAqua'
                            if not any(row.get('position') == 'appearance'
                                       and row.get('requestedAppearance') == expected_appearance
                                       and row.get('resolvedAppearance') in {expected_appearance, base_appearance}
                                       and row.get('effectiveAppearance') == row.get('resolvedAppearance')
                                       and row.get('increasedContrast') is style.endswith('-increased')
                                       and row.get('reduceTransparency') is style.endswith('-opaque') for row in records):
                                raise RuntimeError(f'Native menu appearance evidence is missing or incorrect for {style}')
                            if not any(row.get('toggleAndEscapePassed') is True and row.get('appWasActive') is True
                                       and row.get('windowWasKey') is True and row.get('openedFromBackground') is True
                                       and row.get('previousApplicationRestored') is True for row in records):
                                raise RuntimeError(f'Native menu interaction evidence is missing for {style}')
                            if not any(row.get('position') == 'tasks-only'
                                    and row.get('quotaHidden') is True
                                    and row.get('escapePassed') is True and row.get('appWasActive') is True
                                    and row.get('windowWasKey') is True and row.get('openedFromBackground') is True
                                    and row.get('previousApplicationRestored') is True for row in records):
                                raise RuntimeError(f'Native task-only interaction evidence is missing for {style}')
                            if not any(valid_api_cost_scroll(row) for row in records):
                                raise RuntimeError(f'Native API cost scroll evidence is missing or incorrect for {style}')
            with finish_worker_cleanup():
                if options.mode == 'release-build':
                    release_stamp = stamp_path('release-build')
                    save_stamp(release_stamp, release_fingerprint, [app('Release')], output)
                    written_stamps.append(release_stamp)
                if options.mode in ('test', 'release-build', 'previews'):
                    save_stamp(stamp, expected, artifacts, output)
                result['status'] = 'passed'
                # Readers require this atomic commit marker as well as a success stamp.
                write_atomically(result_file, json.dumps(result, indent=2))
        except BaseException:
            with finish_worker_cleanup():
                for invalid in [stamp, *written_stamps]:
                    invalid.unlink(missing_ok=True)
                result['status'] = 'failed'
                write_atomically(result_file, json.dumps(result, indent=2))
            raise
        print(f'PASS {options.mode}: {output}')
    return 0


def main():
    try:
        return run(arguments())
    except VerificationInterrupted as error:
        print(f'FAIL verification: interrupted by signal {error.signum}', file=sys.stderr)
        return 128 + error.signum
    except KeyboardInterrupt:
        print('FAIL verification: interrupted', file=sys.stderr)
        return 130
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f'FAIL verification: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
