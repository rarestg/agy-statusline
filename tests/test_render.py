import json
import os
import re
import subprocess
from urllib.parse import quote
from support import SCRIPT, StatusTest


class RenderTests(StatusTest):
    def test_fields_and_current_values(self):
        output = self.run_status()
        self.assertIn('● READY', output)
        self.assertIn('Gemini 4 Argon · medium', output)
        self.assertIn('Explain the factorial function', output)
        self.assertIn('$4.12', output)
        self.assertIn('42%', output)
        self.data['cost']['total_usd'] = 13.37
        self.data['context_window']['used_percentage'] = 65
        self.data['model'] = dict(display_name='Gemini 4 Neon (XHigh)', effort='xhigh')
        output = self.run_status()
        self.assertIn('$13.37', output)
        self.assertIn('65%', output)
        self.assertIn('Gemini 4 Neon · xhigh', output)
        self.assertNotIn('$4.12', output)

    def test_optional_fields(self):
        output = self.run_status({'conversation_id': self.sid})
        self.assertIn('● READY', output)
        self.assertIn('no model', output)
        self.assertNotIn('null', output)

    def test_malformed_optional_objects_are_omitted(self):
        output = self.run_status(dict(
            conversation_id=self.sid, workspace=12, model=True, cost=[],
            context_window='bad', quota=42, subagents='nope', sandbox='yes', vim=1, agent=2,
        ))
        self.assertIn('● READY', output)
        self.assertNotIn('null', output)

    def test_malformed_and_large_input(self):
        for raw in ['', '{broken', '[]', 'null', 'x' * 1048577]:
            p = subprocess.run(['/bin/bash', str(SCRIPT)], input=raw, text=True,
                               capture_output=True, env=self.env, timeout=5)
            self.assertEqual((p.returncode, p.stdout, p.stderr), (0, '', ''))

    def test_no_transcript_read(self):
        fifo = self.base / 'transcript.jsonl'
        os.mkfifo(fifo)
        self.data['transcript_path'] = str(fifo)
        self.assertIn('● READY', self.run_status(timeout=2))

    def test_control_characters_removed(self):
        self.data['conversation_title'] = 'safe\x1b]52;c;bad\x07\ntitle'
        self.data['model']['display_name'] = 'Gemini\x1b[31m'
        self.data['agent'] = dict(name='bot\x1b[1m')
        output = self.run_status()
        self.assertNotIn('\x1b', output)
        self.assertNotIn('\x07', output)
        self.assertEqual(len(output.splitlines()), 3)

    def test_agent_states_and_tool_confirmation_override(self):
        for state, expected in [
            ('idle', '● READY'), ('working', '◉ WORKING'), ('tool_use', '▸ TOOL'),
            ('reviewing', '◈ REVIEW'), ('authenticating', '◌ AUTH'),
            ('initializing', '◌ INIT'), ('error', '✖ ERROR'),
        ]:
            self.data['agent_state'] = state
            self.assertTrue(self.run_status().startswith(expected))
        self.data['tool_confirmation_pending'] = True
        self.assertTrue(self.run_status().startswith('▲ CONFIRM'))

    def test_modes_vim_and_custom_agent(self):
        self.data['cycle_mode'] = 'plan'
        self.data['vim'] = dict(mode='NORMAL')
        self.data['agent'] = dict(name='debugger')
        line1 = self.run_status().splitlines()[0]
        self.assertIn('NOR · PLAN · @debugger', line1)
        for vm, badge in [('INSERT', 'INS'), ('VISUAL', 'VIS'), ('VISUAL LINE', 'V-L')]:
            self.data['vim'] = dict(mode=vm)
            self.assertIn(badge, self.run_status().splitlines()[0])
        for cm, badge in [('auto', 'AUTO'), ('accept-edits', 'ACCEPT')]:
            self.data['cycle_mode'] = cm
            self.assertIn(badge, self.run_status().splitlines()[0])

    def test_model_effort_deduplication(self):
        self.data['model'] = dict(display_name='Gemini 4 Argon (Medium)', effort='medium')
        line1 = self.run_status().splitlines()[0]
        self.assertIn('Gemini 4 Argon · medium', line1)
        self.assertNotIn('(Medium)', line1)
        self.data['model'] = dict(display_name='Claude Opus 4', effort='high')
        self.assertIn('Claude Opus 4 · high', self.run_status().splitlines()[0])

    def test_context_percentage_fallback(self):
        self.data['context_window'] = dict(
            context_window_size=1000,
            current_usage=dict(input_tokens=100, cache_read_input_tokens=200),
        )
        self.assertIn('30%', self.run_status())

    def test_context_tokens_use_current_input_and_caches(self):
        self.data['context_window'] = dict(
            context_window_size=1000000, used_percentage=58,
            total_input_tokens=9000000, total_output_tokens=100000,
            current_usage=dict(input_tokens=2, output_tokens=117,
                               cache_creation_input_tokens=573787, cache_read_input_tokens=10670),
        )
        self.assertIn('[██████░░░░] 584k/1.0M (58%)', self.run_status())
        self.data['context_window'].update(
            used_percentage=46,
            current_usage=dict(input_tokens=6000, cache_read_input_tokens=450000),
        )
        output = self.run_status()
        self.assertIn('456k/1.0M (46%)', output)
        self.assertNotIn('584k', output)

    def test_context_capacity_and_percentage_fallback(self):
        for limit, used, expected in [
            (200000, 46000, '46k/200k (23%)'),
            (1000000, 0, '0/1.0M (0%)'),
            (1000, 300, '300/1k (30%)'),
        ]:
            self.data['context_window'] = dict(context_window_size=limit, current_usage=dict(input_tokens=used))
            self.assertIn(expected, self.run_status())

    def test_missing_current_usage_does_not_show_cumulative_tokens(self):
        self.data['context_window'] = dict(
            context_window_size=1000000, used_percentage=58,
            total_input_tokens=9000000, current_usage=None,
        )
        output = self.run_status()
        self.assertIn('58%', output)
        self.assertNotIn('/1.0M', output)
        self.assertNotIn('9.0M', output)

    def test_invalid_context_counts_degrade_to_percentage(self):
        for usage in [True, [], 'broken', dict(input_tokens=-1), dict(input_tokens=1e20)]:
            self.data['context_window'] = dict(context_window_size=1000000, used_percentage=58, current_usage=usage)
            self.assertIn('] 58%', self.run_status())

    def test_context_bar_and_200k_warning(self):
        for percentage, expected in [(0, '[░░░░░░░░░░] 0%'), (1.24, '[░░░░░░░░░░] 1.2%'),
                                     (58, '[██████░░░░] 58%'), (100, '[██████████] 100%')]:
            self.data['context_window'] = dict(context_window_size=1000000, used_percentage=percentage)
            self.assertIn(expected, self.run_status())
        self.data['exceeds_200k_tokens'] = True
        self.assertIn('>200k', self.run_status())

    def test_quota_picks_tightest_active_bucket_and_skips_disabled(self):
        self.data['quota'] = {
            'gemini-weekly': dict(remaining_fraction=0.9378, reset_in_seconds=560580),
        }
        self.assertIn('quota 94% (6d11h)', self.run_status())
        self.data['quota']['claude-5h'] = dict(remaining_fraction=0.14, reset_in_seconds=7500)
        self.data['quota']['disabled-bucket'] = dict(remaining_fraction=0.0, disabled=True)
        out = self.run_status()
        self.assertIn('quota 5h 14% (2h5m)', out)
        self.assertNotIn('0%', out)
        self.data['quota'] = {'credits': dict(remaining_amount=250)}
        self.assertIn('Q:250', self.run_status())

    def test_activity_counters_and_sandbox(self):
        self.data['subagents'] = [
            dict(name='s1', role='Researcher', status='running'),
            dict(name='s2', role='Reviewer', status='completed'),
        ]
        self.data['task_count'] = 2
        self.data['artifact_count'] = 3
        self.data['pending_input_count'] = 1
        self.data['sandbox'] = dict(enabled=False)
        line1 = self.run_status().splitlines()[0]
        self.assertIn('sub 1▶/2 · queued 1 · tasks 2 · art 3 · sbx:off', line1)
        self.data['subagents'][0]['status'] = 'completed'
        self.data['sandbox'] = dict(enabled=True)
        lines = self.run_status().splitlines()
        self.assertIn('sub 2✓', lines[0])
        self.assertNotIn('sbx:off', lines[0])
        self.assertIn('sbx:on', lines[-1])

    def test_cost_formatting(self):
        self.data['cost'] = dict(total_usd=0.0042, estimated=False)
        self.assertIn('$0.004', self.run_status())
        self.data['cost'] = dict(total_usd=1.05, estimated=True)
        self.assertIn('~$1.05', self.run_status())
        self.data['cost'] = dict(total_usd=0, estimated=False)
        self.assertNotIn('$', self.run_status())

    def test_narrow_metrics_do_not_wrap(self):
        self.init_git()
        self.data['context_window'] = dict(
            context_window_size=1000000, used_percentage=46,
            current_usage=dict(input_tokens=456000),
        )
        self.data['quota'] = {'gemini-weekly': dict(remaining_fraction=0.94, reset_in_seconds=560580)}
        for width in [20, 30, 40, 60, 80, 120]:
            self.data['terminal_width'] = width
            lines = self.run_status().splitlines()
            self.assertLessEqual(len(lines[0]), width)
            self.assertLessEqual(len(lines[1]), width)
            self.assertIn('46%', lines[1])

    def test_columns_fallback_when_terminal_width_missing(self):
        self.data.pop('terminal_width')
        self.init_git()
        lines = self.run_status(env={'COLUMNS': '40'}).splitlines()
        self.assertLessEqual(len(lines[0]), 40)
        self.assertLessEqual(len(lines[1]), 40)

    def test_unicode_branch_truncation_remains_valid(self):
        self.init_git()
        self.git('checkout', '-qb', '日本語' * 15)
        self.data['terminal_width'] = 70
        output = self.run_status()
        self.assertNotIn('\ufffd', output)

    def test_branch_with_c1_controls_is_hidden(self):
        self.init_git()
        head = self.cwd / '.git' / 'HEAD'
        head.write_bytes(b'ref: refs/heads/osc\xc2\x9d52;c;aGVsbG8=\xc2\x9c\n')
        output = self.run_status()
        self.assertNotIn('\u009d', output)
        self.assertNotIn('osc', output)
        head.write_text('ref: refs/heads/für\xa0日本\n', encoding='utf-8')
        self.assertIn('für\xa0日本', self.run_status())

    def test_directory_link_uses_file_url_and_home_abbreviation(self):
        self.data['workspace']['current_dir'] = str(self.cwd / 'folder #?% ü')
        env = {k: v for k, v in self.env.items() if k != 'NO_COLOR'}
        env['HOME'] = str(self.base)
        p = subprocess.run(['/bin/bash', str(SCRIPT)], input=json.dumps(self.data), text=True,
                           capture_output=True, env=env)
        self.assertEqual((p.returncode, p.stderr), (0, ''))
        links = re.findall(r'\x1b\]8;;([^\x1b]+)\x1b\\(.*?)\x1b\]8;;\x1b\\', p.stdout)
        path = self.data['workspace']['current_dir']
        self.assertEqual(links, [('file://' + quote(path, safe='/'),
                                  '~/working dir with spaces/folder #?% ü')])
        env['AGY_STATUSLINE_LINKS'] = '0'
        p2 = subprocess.run(['/bin/bash', str(SCRIPT)], input=json.dumps(self.data), text=True,
                            capture_output=True, env=env)
        self.assertNotIn('\x1b]8;', p2.stdout)

    def test_home_abbreviation_respects_path_boundaries(self):
        self.data.pop('sandbox')
        for path, expected in [('/Users/fixture', '~'),
                               ('/Users/fixture/folder', '~/folder'),
                               ('/Users/fixture-other/folder', '/Users/fixture-other/folder')]:
            self.data['workspace']['current_dir'] = path
            self.assertEqual(
                self.run_status(env={'HOME': '/Users/fixture'}).splitlines()[-1],
                expected + ' · ' + self.sid,
            )

    def test_directory_falls_back_to_cwd_and_is_optional(self):
        self.data.pop('workspace')
        self.data.pop('sandbox')
        self.data['cwd'] = '/tmp/example'
        self.assertEqual(self.run_status().splitlines()[-1], '/tmp/example · ' + self.sid)
        self.data.pop('cwd')
        self.data.pop('conversation_id')
        self.data.pop('session_id')
        self.assertEqual(len(self.run_status().splitlines()), 2)

    def test_conversation_id_follows_directory_only_when_it_fits(self):
        self.data.pop('sandbox')
        self.data['workspace']['current_dir'] = '/tmp/example'
        line = '/tmp/example · ' + self.sid
        self.data['terminal_width'] = len(line)
        self.assertEqual(self.run_status().splitlines()[-1], line)
        self.data['terminal_width'] = len(line) - 1
        self.assertEqual(self.run_status().splitlines()[-1], '/tmp/example')

    def test_conversation_id_is_colored_and_outside_the_directory_link(self):
        self.data.pop('sandbox')
        self.data['workspace']['current_dir'] = '/tmp/example'
        env = {k: v for k, v in self.env.items() if k != 'NO_COLOR'}
        p = subprocess.run(['/bin/bash', str(SCRIPT)], input=json.dumps(self.data), text=True,
                           capture_output=True, env=env)
        self.assertEqual((p.returncode, p.stderr), (0, ''))
        self.assertTrue(p.stdout.splitlines()[-1].endswith(
            '\x1b]8;;\x1b\\\x1b[0m\x1b[38;5;244m · \x1b[0m\x1b[38;5;67m' + self.sid + '\x1b[0m'
        ))
