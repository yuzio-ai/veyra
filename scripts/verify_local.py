#!/usr/bin/env python3
"""Fixed, unsigned local verification. No shell strings or arbitrary tool arguments."""
import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
import platform
from pathlib import Path
import re
import signal
import shutil
import subprocess
import sys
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
    for mode in ('test', 'release-build', 'launch', 'ax-read'):
        child = modes.add_parser(mode, allow_abbrev=False)
        child.add_argument('--dry-run', action='store_true', help='Print the fixed commands without running them')
        if mode in ('test', 'release-build'):
            child.add_argument('--force', action='store_true', help='Ignore a previous successful verification')
        if mode == 'test':
            child.add_argument('--only-testing', action='append', metavar='SELECTOR',
                               help='VeyraTests/TestClass[/testMethod]; repeatable; never counts as a full suite')
        if mode == 'launch':
            child.add_argument('--language', choices=('en', 'zh'), default='zh')
        if mode == 'ax-read':
            child.add_argument('pid', type=int)
    result = parser.parse_args(argv)
    if any(not SELECTOR.fullmatch(selector) for selector in getattr(result, 'only_testing', None) or ()):
        parser.error('--only-testing must be VeyraTests/TestClass[/testMethod]')
    if result.mode == 'ax-read' and result.pid <= 0:
        parser.error('pid must be positive')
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


def language(locale):
    return ['-AppleLanguages', '(en)' if locale == 'en' else '("zh-Hans")',
            '-AppleLocale', 'en_US' if locale == 'en' else 'zh_CN']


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
    if options.mode == 'launch':
        return [('launch', ['/usr/bin/open', '-n', str(app('Release')), '--args'] + language(options.language), 30)]
    helper = STATE / 'accessibility-snapshot'
    return [('compile-ax-reader', ['/usr/bin/xcrun', 'swiftc', '-swift-version', '6', str(ROOT / 'scripts/accessibility_snapshot.swift'), '-o', str(helper)], 120),
            ('ax-read', [str(helper), str(options.pid), str(output / 'accessibility.json'),
                         str(app('Debug')), str(app('Release'))], 60)]


def execute(name, command, timeout, output, env, *, lock_fd, log_directory=None):
    log = (log_directory or output) / (name + '.log')
    print(f'RUN {name}: {log}', flush=True)
    with log.open('wb') as handle:
        code = run_worker(command, timeout, lock_fd, env=env, stdout=handle, stderr=subprocess.STDOUT)
    if code:
        raise RuntimeError(f'{name} exited {code}; see {log}')
    # xcodebuild can return zero with an empty filtered suite. Do not cache that as a pass.
    if name == 'tests-diagnostics-configuration':
        text = log.read_text(errors='replace')
        if '** TEST SUCCEEDED **' not in text or not re.search(r'Executed [1-9][0-9]* tests?, with 0 failures', text):
            raise RuntimeError(f'No successful nonempty XCTest run found; see {log}')
    print(f'PASS {name}', flush=True)


def cleanup_local_apps(lock_fd, remove_debug=True):
    # Remove temporary test .app bundles so Spotlight never re-registers them,
    # while retiring any Release cache registration without touching installed copies.
    with finish_worker_cleanup():
        if remove_debug:
            run_worker([PYTHON, '-I', '-B', str(ROOT / 'scripts/cleanup_app_copies.py'), 'remove',
                        str(app('Debug'))], 60, lock_fd, check=True)
        run_worker([PYTHON, '-I', '-B', str(ROOT / 'scripts/cleanup_app_copies.py'), 'unregister',
                    str(app('Release'))], 60, lock_fd, check=True)


def recover_run_output():
    tests = STATE / 'tests'
    if tests.resolve() != tests:
        raise RuntimeError('Verification test directory must not use a symbolic link')
    if tests.exists():
        for directory in tests.iterdir():
            if RUN_NAME.fullmatch(directory.name) and directory.is_dir() and not directory.is_symlink():
                shutil.rmtree(directory)
    for directory in evidence_runs():
        (directory / 'result.tmp').unlink(missing_ok=True)
    for path in STATE.glob('success-*.tmp'):
        if STAMP_NAME.fullmatch(path.with_suffix('.json').name):
            path.unlink(missing_ok=True)


@contextmanager
def retire_run_output(options, output, fixture_home, lock_fd):
    try:
        yield
    finally:
        with finish_worker_cleanup():
            try:
                if options.mode == 'test' and fixture_home.exists():
                    shutil.rmtree(fixture_home)
            finally:
                if options.mode in ('test', 'release-build'):
                    cleanup_local_apps(lock_fd, remove_debug=options.mode != 'release-build')
            prune_evidence(output)


def run(options):
    output = OUTPUT / (datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex[:8])
    plan = commands(options, output)
    if options.dry_run:
        print(json.dumps({'state': str(STATE), 'output': str(output), 'commands': [command for _, command, _ in plan]}, indent=2))
        return 0
    if STATE.resolve() != STATE:
        raise RuntimeError('Verification state directory must not use a symbolic link')
    with handle_interruptions(), lock() as lock_fd:
        if OUTPUT.resolve() != OUTPUT:
            raise RuntimeError('Verification evidence directory must not use a symbolic link')
        with finish_worker_cleanup():
            if options.mode == 'test':
                # Authorize recovery of incomplete bundles at our fixed scratch path.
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
        if options.mode in ('test', 'release-build') and not options.force and artifacts:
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
        fixture_home = STATE / 'tests' / output.name
        result_file = output / 'result.json'
        try:
            with retire_run_output(options, output, fixture_home, lock_fd):
                stamp.unlink(missing_ok=True)
                if options.mode == 'test':
                    fixture_home.mkdir(parents=True)
                    env['CODEX_HOME'] = str(fixture_home)
                    env['VEYRA_DIAGNOSTICS_ROOT'] = str(fixture_home)
                elif options.mode == 'launch' and 'CODEX_HOME' in os.environ:
                    # Preserve the user's explicit home without forwarding other account variables.
                    env['CODEX_HOME'] = os.environ['CODEX_HOME']
                for name, command, timeout in plan:
                    execute(name, command, timeout, output, env, lock_fd=lock_fd, log_directory=output)
                if source_digest() != source or toolchain_digest(environment()) != toolchain:
                    raise RuntimeError('Inputs changed during verification; result is inconclusive and will not be reused')
            with finish_worker_cleanup():
                if options.mode == 'release-build':
                    release_stamp = stamp_path('release-build')
                    save_stamp(release_stamp, release_fingerprint, [app('Release')], output)
                    written_stamps.append(release_stamp)
                if options.mode in ('test', 'release-build'):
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
