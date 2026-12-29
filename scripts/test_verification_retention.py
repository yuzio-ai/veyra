#!/usr/bin/env python3
"""Regression tests for disposable local verification output."""
from contextlib import contextmanager
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location('verify_local', Path(__file__).with_name('verify_local.py'))
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)


class VerificationRetentionTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.output = root / 'build/local-verification'
        self.state = root / 'state'
        self.output.mkdir(parents=True)
        self.state.mkdir()
        directories = patch.multiple(verifier, OUTPUT=self.output, STATE=self.state)
        directories.start()
        self.addCleanup(directories.stop)

    def test_prune_keeps_recent_runs_and_full_test_and_release_evidence(self):
        runs = [self.output / f'20261101T00000{index}Z-00000000' for index in range(7)]
        for path in runs:
            path.mkdir()
            (path / 'result.json').write_text('{"status": "passed"}')
        full_test = verifier.stamp_path(json.dumps({'mode': 'test', 'only_testing': None}, sort_keys=True))
        release = verifier.stamp_path('release-build')
        old_run = verifier.stamp_path('old-run')
        for stamp, path in ((full_test, runs[0]), (release, runs[1]), (old_run, runs[2])):
            stamp.write_text(json.dumps({'output': str(path)}))
        manual = self.output / 'manual-evidence'
        manual.mkdir()
        lookalike = self.output / '20261102T000000Z-00000000'
        lookalike.symlink_to(manual, target_is_directory=True)

        verifier.prune_evidence(runs[-1])

        self.assertEqual(set(self.output.iterdir()), {runs[0], runs[1], *runs[4:], manual, lookalike})
        self.assertTrue(full_test.exists())
        self.assertTrue(release.exists())
        self.assertFalse(old_run.exists())

    def test_prune_does_not_protect_uncommitted_or_failed_results(self):
        runs = [self.output / f'20261101T00000{index}Z-00000000' for index in range(5)]
        for path in runs:
            path.mkdir()
        (runs[1] / 'result.json').write_text('{"status": "failed"}')
        release = verifier.stamp_path('release-build')
        full_test = verifier.stamp_path(json.dumps({'mode': 'test', 'only_testing': None}, sort_keys=True))
        for stamp, path in ((release, runs[0]), (full_test, runs[1])):
            stamp.write_text(json.dumps({'output': str(path)}))

        verifier.prune_evidence(runs[-1])

        self.assertEqual(set(self.output.iterdir()), set(runs[2:]))
        self.assertFalse(release.exists())
        self.assertFalse(full_test.exists())

    @contextmanager
    def mock_test_run(self, after_run=None):
        artifact = self.state / 'debug/Build/Products/Debug/VeyraTests.xctest'
        artifact.parent.mkdir(parents=True, exist_ok=True)
        artifact.write_text('xctest')

        def execute(name, command, timeout, output, env, *, lock_fd):
            output.joinpath(name + '.log').write_text('fixture log')
            if command == ['fake-test']:
                (Path(env['CODEX_HOME']) / 'temporary.sqlite').touch()
                if after_run is not None:
                    after_run(output)

        with patch.multiple(verifier, source_digest=lambda: 'source', toolchain_digest=lambda env: 'toolchain',
                            cleanup_local_apps=lambda *args, **kwargs: None, execute=execute,
                            commands=lambda options, output: [('test', ['fake-test'], 1)]):
            yield verifier.arguments(['test'])

    def run_test_flow(self, failure=None, *, expected_failure=None):
        def after_run(output):
            if failure is not None:
                raise failure

        expected_failure = expected_failure or failure
        with self.mock_test_run(after_run) as options:
            if expected_failure is not None:
                with self.assertRaises(type(expected_failure)):
                    verifier.run(options)
            else:
                self.assertEqual(verifier.run(options), 0)
                self.assertEqual(verifier.run(options), 0)

        output, = self.output.iterdir()
        status = 'passed' if expected_failure is None else 'failed'
        self.assertEqual(json.loads((output / 'result.json').read_text())['status'], status)
        self.assertTrue((output / 'test.log').is_file())
        self.assertEqual(list((self.state / 'tests').iterdir()), [])
        self.assertEqual(len(list(self.state.glob('success-*.json'))), int(expected_failure is None))

    def test_success_caches_test_once_and_reuses_it(self):
        self.run_test_flow()

    def test_app_cleanup_on_success_cache_hit_and_failure(self):
        tests = self.state / 'debug/Build/Products/Debug/VeyraTests.xctest'
        release = verifier.app('Release')
        for artifact in (tests, release):
            artifact.parent.mkdir(parents=True, exist_ok=True)
            artifact.write_text('fixture')

        remove = ['remove', str(verifier.app('Debug'))]
        unregister = ['unregister', str(release)]
        for mode, expected in [('test', [remove, unregister]), ('release-build', [unregister])]:
            with self.subTest(mode=mode), patch.multiple(
                verifier, source_digest=lambda: 'source', toolchain_digest=lambda env: 'toolchain',
                commands=lambda options, output: [('fixture', ['build'], 1)]
            ), patch.object(verifier, 'run_worker', return_value=0) as worker:
                options = verifier.arguments([mode])
                self.assertEqual(verifier.run(options), 0)
                self.assertEqual(verifier.run(options), 0)
                self.assertEqual([call.args[0][-2:] for call in worker.call_args_list],
                                 [['build'], *expected, *expected])

                worker.reset_mock()
                worker.side_effect = lambda command, *args, **kwargs: 1 if command == ['build'] else 0
                with self.assertRaisesRegex(RuntimeError, 'fixture exited 1'):
                    verifier.run(verifier.arguments([mode, '--force']))
                self.assertEqual([call.args[0][-2:] for call in worker.call_args_list], [['build'], *expected])

    def test_failure_records_failed_result_and_cleans_fixture_home(self):
        self.run_test_flow(RuntimeError('failed test run'))

    def test_interruption_records_failed_result_and_cleans_fixture_home(self):
        self.run_test_flow(verifier.VerificationInterrupted(signal.SIGTERM))

    def test_sigterm_during_final_cleanup_invalidates_the_pass(self):
        prune = verifier.prune_evidence

        def interrupt_cleanup(output):
            os.kill(os.getpid(), signal.SIGTERM)
            prune(output)

        with patch.object(verifier, 'prune_evidence', side_effect=interrupt_cleanup):
            self.run_test_flow(expected_failure=verifier.VerificationInterrupted(signal.SIGTERM))

    def test_next_invocation_cleans_test_fixtures_after_a_hard_kill(self):
        abandoned = self.state / 'tests/20261101T000000Z-00000000'
        pid = os.fork()
        if pid == 0:
            try:
                with verifier.lock():
                    abandoned.mkdir(parents=True)
                    (abandoned / 'temporary.sqlite').touch()
                    os.kill(os.getpid(), signal.SIGKILL)
            finally:
                os._exit(1)
        self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), -signal.SIGKILL)
        self.assertTrue((abandoned / 'temporary.sqlite').exists())

        self.run_test_flow()

        self.assertFalse(abandoned.exists())

    def test_worker_keeps_lock_and_obeys_timeout_after_runner_hard_kill(self):
        output = self.output / '20261101T000000Z-00000000'
        fixture = output / 'fixture-codex-home'
        fixture.mkdir(parents=True)
        ready = fixture / 'worker-ready'
        release = self.state / 'release-worker'
        worker = ['/bin/zsh', '-f', '-c',
                  'trap : EXIT; print $$ > "$1"; '
                  'for index in {1..250}; do [[ -e "$2" ]] && exit 0; /bin/sleep 0.02; done; exit 1',
                  'worker', str(ready), str(release)]
        runner = os.fork()
        if runner == 0:
            try:
                with verifier.lock() as lock_fd:
                    verifier.execute('worker', worker, 1.5, output, os.environ.copy(), lock_fd=lock_fd)
            finally:
                os._exit(1)
        reaped = False
        try:
            deadline = time.monotonic() + 3
            while (not ready.exists() or not ready.read_text()) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(ready.exists(), 'The synthetic worker did not start')
            worker_pid = int(ready.read_text())
            os.kill(runner, signal.SIGKILL)
            status = os.waitpid(runner, 0)[1]
            reaped = True
            self.assertEqual(os.waitstatus_to_exitcode(status), -signal.SIGKILL)
            with self.assertRaisesRegex(RuntimeError, 'verification or worker is running'):
                with verifier.lock():
                    self.fail('The previous worker still owns the lock')
            deadline = time.monotonic() + 3
            while True:
                try:
                    with verifier.lock():
                        break
                except RuntimeError:
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(0.02)
            self.assertIn('exceeded its 1.5s timeout', (output / 'worker.log').read_text())
            with self.assertRaises(ProcessLookupError):
                os.kill(worker_pid, 0)
        finally:
            release.touch()
            if not reaped:
                os.kill(runner, signal.SIGKILL)
                os.waitpid(runner, 0)

        with self.mock_test_run() as options:
            self.assertEqual(verifier.run(options), 0)

    def test_supervisor_reaps_worker_when_asked_to_stop(self):
        ready = self.state / 'worker-ready'
        worker = ['/bin/zsh', '-f', '-c', 'print $$ > "$1"; exec /bin/sleep 10', 'worker', str(ready)]
        with verifier.lock() as fd:
            supervisor = [verifier.PYTHON, '-I', '-B', str(verifier.ROOT / 'scripts/verification_worker.py'),
                          str(fd), '5', *worker]
            with subprocess.Popen(supervisor, pass_fds=(fd,)) as process:
                try:
                    deadline = time.monotonic() + 3
                    while (not ready.exists() or not ready.read_text()) and time.monotonic() < deadline:
                        time.sleep(0.02)
                    self.assertTrue(ready.exists(), 'The synthetic worker did not start')
                    worker_pid = int(ready.read_text())
                finally:
                    process.terminate()
                self.assertEqual(process.wait(timeout=3), 128 + signal.SIGTERM)
                with self.assertRaises(ProcessLookupError):
                    os.kill(worker_pid, 0)

    def test_timed_out_diagnostics_stop_and_the_next_run_recovers_the_database(self):
        ready = self.state / 'diagnostic-ready'
        fake_app = self.state / 'fake-diagnostic-app'
        fake_app.write_text(
            f'#!{verifier.PYTHON}\n'
            'import json, os, time\n'
            'from pathlib import Path\n'
            f'Path({str(ready)!r}).write_text(json.dumps([os.getpid(), os.getpgrp(), os.environ["CODEX_HOME"]]))\n'
            'time.sleep(8)\n')
        fake_app.chmod(0o700)
        script = verifier.ROOT / 'scripts/test_diagnostics.py'
        diagnostic = ("import runpy, sys; from pathlib import Path; "
                      "runpy.run_path(sys.argv[1])['run_case'](Path(sys.argv[2]), 'success', None, network=False)")
        command = ['/bin/zsh', '-f', '-c', 'VEYRA_DIAGNOSTICS_GROUP=$$ "$@"; exit $?',
                   'test-worker', verifier.PYTHON, '-I', '-B', '-c', diagnostic, str(script), str(fake_app)]
        runner = os.fork()
        if runner == 0:
            try:
                with patch.multiple(verifier, source_digest=lambda: 'source', toolchain_digest=lambda env: 'tools',
                                    commands=lambda options, output: [('diagnostic', command, 2)],
                                    cleanup_local_apps=lambda *args, **kwargs: None):
                    verifier.run(verifier.arguments(['test']))
            finally:
                os._exit(1)
        reaped = False
        try:
            deadline = time.monotonic() + 3
            while (not ready.exists() or not ready.read_text()) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(ready.exists(), 'The synthetic diagnostic app did not start')
            pid, group, home = json.loads(ready.read_text())
            self.assertNotEqual(pid, group, 'The diagnostic app must stay in the test worker group')
            fixture = Path(home)
            self.assertEqual(fixture.parent.parent, self.state / 'tests')
            self.assertTrue((fixture / 'state_5.sqlite').is_file())
            os.kill(runner, signal.SIGKILL)
            status = os.waitpid(runner, 0)[1]
            reaped = True
            self.assertEqual(os.waitstatus_to_exitcode(status), -signal.SIGKILL)
            deadline = time.monotonic() + 4
            while True:
                try:
                    with verifier.lock():
                        self.assertTrue(fixture.exists())
                        verifier.recover_run_output()
                        break
                except RuntimeError as error:
                    if 'worker is running' not in str(error) or time.monotonic() >= deadline:
                        raise
                    time.sleep(0.02)
            while True:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                if time.monotonic() >= deadline:
                    self.fail('The diagnostic app survived the supervised worker timeout')
                time.sleep(0.02)
            self.assertFalse(fixture.parent.exists())
            run, = self.output.iterdir()
            self.assertIn('exceeded its 2s timeout', (run / 'diagnostic.log').read_text())
        finally:
            if not reaped:
                os.kill(runner, signal.SIGKILL)
                os.waitpid(runner, 0)

    def test_hard_kill_during_pruning_leaves_no_reusable_pass(self):
        with self.mock_test_run() as options:
            runner = os.fork()
            if runner == 0:
                try:
                    with patch.object(verifier, 'prune_evidence',
                                      side_effect=lambda output: os.kill(os.getpid(), signal.SIGKILL)):
                        verifier.run(options)
                finally:
                    os._exit(1)
            self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(runner, 0)[1]), -signal.SIGKILL)
            interrupted, = self.output.iterdir()
            self.assertFalse((interrupted / 'result.json').exists())
            self.assertEqual(list(self.state.glob('success-*.json')), [])
            with patch.object(verifier, 'execute', wraps=verifier.execute) as execute:
                self.assertEqual(verifier.run(options), 0)
            self.assertTrue(execute.called, 'The interrupted verification must run again')


if __name__ == '__main__':
    unittest.main()
