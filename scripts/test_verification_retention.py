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
import uuid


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

    def test_menu_starts_with_native_focus_checks_and_preserves_layout_scope(self):
        def steps(*args):
            options = verifier.arguments(['previews', *args])
            return [name for name, _, _ in verifier.commands(options, self.output)]

        native = steps('menu', '--native-only')
        self.assertEqual(len(set(native)), 6)
        self.assertTrue(all(name.startswith('native-menu-') for name in native))
        self.assertEqual(steps('menu'), native + ['previews-en', 'previews-zh'])
        self.assertEqual(steps('menu', '--language', 'zh'), native + ['previews-zh'])
        self.assertEqual(steps('settings'), ['previews-en', 'previews-zh'])

    def test_prune_keeps_recent_runs_and_full_test_and_release_evidence(self):
        runs = [self.output / f'20261101T00000{index}Z-00000000' for index in range(7)]
        for path in runs:
            path.mkdir()
            (path / 'result.json').write_text('{"status": "passed"}')
        full_test = verifier.stamp_path(json.dumps({'mode': 'test', 'only_testing': None}, sort_keys=True))
        release = verifier.stamp_path('release-build')
        old_preview = verifier.stamp_path('old-preview')
        for stamp, path in ((full_test, runs[0]), (release, runs[1]), (old_preview, runs[2])):
            stamp.write_text(json.dumps({'output': str(path)}))
        manual = self.output / 'manual-evidence'
        manual.mkdir()
        lookalike = self.output / '20261102T000000Z-00000000'
        lookalike.symlink_to(manual, target_is_directory=True)

        verifier.prune_evidence(runs[-1])

        self.assertEqual(set(self.output.iterdir()), {runs[0], runs[1], *runs[4:], manual, lookalike})
        self.assertTrue(full_test.exists())
        self.assertTrue(release.exists())
        self.assertFalse(old_preview.exists())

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
    def mock_preview(self, after_preview=None):
        def execute(name, command, timeout, output, env, *, lock_fd, log_directory=None):
            (log_directory or output).joinpath(name + '.log').write_text('fixture log')
            if command == ['fake-preview']:
                (Path(env['CODEX_HOME']) / 'temporary.sqlite').touch()
                (output / 'en').mkdir()
                (output / 'en/layouts.json').write_text('[{}]')
                (output / 'en/preview.png').touch()
                if after_preview is not None:
                    after_preview(output)

        with patch.multiple(verifier, source_digest=lambda: 'source', toolchain_digest=lambda env: 'toolchain',
                            cleanup_local_apps=lambda *args, **kwargs: None, execute=execute,
                            commands=lambda options, output: [('preview', ['fake-preview'], 1)],
                            validate_preview_versions=lambda directory: {'passed': [
                                'single-page-settings', 'settings-overflow-scroll', 'return-commit',
                                'focus-loss-commit', 'close-and-reopen', 'shortcut-recording']}):
            yield verifier.arguments(['previews', 'settings', '--language', 'en'])

    def run_preview(self, failure=None, *, expected_failure=None):
        def after_preview(output):
            if failure is not None:
                raise failure

        expected_failure = expected_failure or failure
        with self.mock_preview(after_preview) as options:
            if expected_failure is not None:
                with self.assertRaises(type(expected_failure)):
                    verifier.run(options)
            else:
                self.assertEqual(verifier.run(options), 0)
                self.assertEqual(verifier.run(options), 0)

        output, = self.output.iterdir()
        status = 'passed' if expected_failure is None else 'failed'
        self.assertEqual(json.loads((output / 'result.json').read_text())['status'], status)
        self.assertTrue((output / 'en/preview.png').is_file())
        self.assertTrue((output / 'preview.log').is_file())
        self.assertFalse((output / 'fixture-codex-home').exists())
        self.assertEqual(list((self.state / 'previews').iterdir()), [])
        self.assertEqual(len(list(self.state.glob('success-*.json'))), int(expected_failure is None))

    def test_success_publishes_preview_once_and_reuses_it(self):
        self.run_preview()

    def test_failure_publishes_partial_evidence_and_removes_staging(self):
        self.run_preview(RuntimeError('failed after writing a partial preview'))

    def test_interruption_publishes_partial_evidence_and_removes_staging(self):
        self.run_preview(verifier.VerificationInterrupted(signal.SIGTERM))

    def test_sigterm_during_preview_publication_fails_after_cleanup(self):
        publish = verifier.publish_preview

        def interrupt_publication(staging, evidence):
            if staging.exists():
                os.kill(os.getpid(), signal.SIGTERM)
            publish(staging, evidence)

        with patch.object(verifier, 'publish_preview', side_effect=interrupt_publication):
            self.run_preview(expected_failure=verifier.VerificationInterrupted(signal.SIGTERM))

    def test_sigterm_during_final_cleanup_invalidates_the_pass(self):
        prune = verifier.prune_evidence

        def interrupt_cleanup(output):
            os.kill(os.getpid(), signal.SIGTERM)
            prune(output)

        with patch.object(verifier, 'prune_evidence', side_effect=interrupt_cleanup):
            self.run_preview(expected_failure=verifier.VerificationInterrupted(signal.SIGTERM))

    def test_next_invocation_cleans_staging_after_a_hard_kill(self):
        staging = self.state / 'previews/20261101T000000Z-00000000'
        pid = os.fork()
        if pid == 0:
            try:
                with verifier.lock():
                    (staging / 'fixture-codex-home').mkdir(parents=True)
                    (staging / 'fixture-codex-home/temporary.sqlite').touch()
                    os.kill(os.getpid(), signal.SIGKILL)
            finally:
                os._exit(1)
        self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), -signal.SIGKILL)
        self.assertTrue((staging / 'fixture-codex-home/temporary.sqlite').exists())

        self.run_preview()

        self.assertFalse(staging.exists())

    def test_recovery_revokes_native_and_focus_host_leases_before_deleting(self):
        staging = self.state / 'previews/20261101T000000Z-00000000'
        menu = staging / 'en/native-light'
        focus_host = menu / 'focus-host'
        focus_host.mkdir(parents=True)
        token = str(uuid.uuid4())
        (menu / 'active-lease').write_text(token)
        (focus_host / 'process.json').write_text(json.dumps({'token': token}))
        manual = staging.parent / 'manual'
        manual.mkdir()
        lookalike = staging.parent / '20261101T000001Z-00000000'
        lookalike.symlink_to(manual, target_is_directory=True)

        with patch.object(verifier, 'stop_preview_fixture') as stop:
            verifier.recover_preview_staging()

        self.assertEqual([call.args[0] for call in stop.call_args_list], [focus_host, menu])
        self.assertTrue(all(len(call.args) == 2 for call in stop.call_args_list))
        self.assertFalse(staging.exists())
        self.assertTrue(manual.is_dir())
        self.assertTrue(lookalike.is_symlink())

    def test_recovery_never_signals_a_reused_pid_with_different_arguments(self):
        staging = self.state / 'previews/20261101T000000Z-00000000'
        fixture = staging / 'en'
        fixture.mkdir(parents=True)
        token = str(uuid.uuid4())
        pid = 123
        executable = verifier.binary('Debug')
        (fixture / 'active-lease').write_text(token)
        (fixture / 'process.json').write_text(json.dumps({'token': token, 'pid': pid, 'group': pid}))
        arguments = subprocess.CompletedProcess([], 0, stdout=f'{executable} --render-previews other-directory')
        with patch.object(verifier.os, 'getpgid', return_value=pid), \
             patch.object(verifier, 'executable_path', return_value=executable), \
             patch.object(verifier.time, 'monotonic', side_effect=[0, 2]), \
             patch.object(verifier.subprocess, 'run', return_value=arguments), \
             patch.object(verifier.os, 'killpg') as kill:
            verifier.recover_preview_staging()

        kill.assert_not_called()
        self.assertFalse(staging.exists())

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

        self.run_preview_for_existing_output()
        self.assertFalse(fixture.exists())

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

    def run_preview_for_existing_output(self):
        with self.mock_preview() as options:
            self.assertEqual(verifier.run(options), 0)

    def test_empty_abandoned_lease_without_receipt_is_removed_before_verification(self):
        staging = self.state / 'previews/20261101T000000Z-00000000'
        fixture = staging / 'en'
        fixture.mkdir(parents=True)
        (fixture / 'active-lease').touch()
        (fixture / 'active-lease.tmp').write_text('partial lease')

        self.run_preview()

        self.assertFalse(staging.exists())

    def test_failed_fixture_stop_keeps_receipt_for_the_next_run(self):
        token = str(uuid.uuid4())

        def leave_receipt(staging):
            (staging / 'en/process.json').write_text(json.dumps({'token': token, 'pid': 123, 'group': 123}))
            raise RuntimeError('fixture stop failed')

        with self.mock_preview(leave_receipt) as options:
            with patch.object(verifier, 'stop_preview_fixture', side_effect=RuntimeError('fixture still unverified')):
                with self.assertRaisesRegex(RuntimeError, 'fixture still unverified'):
                    verifier.run(options)
        staging, = (self.state / 'previews').iterdir()
        self.assertTrue((staging / 'en/process.json').exists())
        evidence, = self.output.iterdir()
        self.assertEqual(json.loads((evidence / 'result.json').read_text())['status'], 'failed')

        with patch.object(verifier.os, 'getpgid', side_effect=ProcessLookupError):
            self.run_preview_for_existing_output()

        self.assertFalse(staging.exists())

    def test_hard_kill_during_pruning_leaves_no_reusable_pass(self):
        with self.mock_preview() as options:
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
