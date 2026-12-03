import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'statusline.sh'


def proc_start(pid):
    """Process start time: /proc/<pid>/stat field 22 on Linux, ps lstart elsewhere."""
    stat = Path(f'/proc/{pid}/stat')
    if stat.exists():
        return stat.read_text().rsplit(')', 1)[1].split()[19]
    try:
        return ' '.join(subprocess.check_output(['ps', '-p', str(pid), '-o', 'lstart='], text=True,
                                                env={**os.environ, 'LC_ALL': 'C', 'TZ': 'UTC'}).split())
    except PermissionError:
        return ''


class StatusTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='agy-statusline-test-')
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.cache = self.base / 'cache'
        self.cwd = self.base / 'working dir with spaces'
        self.cwd.mkdir()
        self.sid = '12345678-abcd-ef01-2345-6789abcdef01'
        self.pid = os.getpid()
        self.start = proc_start(self.pid)
        self.env = {**os.environ, 'AGY_STATUSLINE_CACHE_DIR': str(self.cache),
                    'NO_COLOR': '1', 'COLUMNS': '120'}
        self.data = dict(
            cwd=str(self.cwd),
            session_id=self.sid,
            conversation_id=self.sid,
            conversation_title='Explain the factorial function',
            model=dict(id='Gemini 4 Argon (Medium)', display_name='Gemini 4 Argon (Medium)', effort='medium'),
            workspace=dict(current_dir=str(self.cwd), project_dir=str(self.cwd)),
            context_window=dict(used_percentage=42, context_window_size=1048576),
            exceeds_200k_tokens=False,
            agent_state='idle',
            sandbox=dict(enabled=True),
            cost=dict(total_usd=4.12, subagent_usd=0, estimated=False),
            terminal_width=120,
        )

    def run_status(self, data=None, env=None, timeout=12):
        result = subprocess.run(['/bin/bash', str(SCRIPT)], input=json.dumps(self.data if data is None else data),
                                text=True, capture_output=True, env={**self.env, **(env or {})}, timeout=timeout)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, '')
        return result.stdout

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.cwd), *args], text=True, stderr=subprocess.DEVNULL)

    def init_git(self):
        self.git('init', '-q')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        self.git('config', 'commit.gpgsign', 'false')
        (self.cwd / 'file.txt').write_text('one\ntwo\n')
        self.git('add', 'file.txt')
        self.git('commit', '-qm', 'fixture')

    def wrapper(self, name, body):
        bindir = self.base / 'bin'
        bindir.mkdir(exist_ok=True)
        path = bindir / name
        path.write_text('#!/bin/bash\n' + body + '\n')
        path.chmod(0o755)
        self.env['PATH'] = str(bindir) + os.pathsep + os.environ['PATH']
        return path
