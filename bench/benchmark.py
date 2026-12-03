#!/usr/bin/env python3
"""Measure one-shot CPU including descendants across concurrent worktree callers."""
import argparse
import collections
import hashlib
import json
import multiprocessing
import os
from pathlib import Path
import platform
import re
import resource
import shlex
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def worker(connection, index, root, cwd, script, baseline):
    root = Path(root)
    sid = f'benchmark-session-{index:02d}'
    env = {**os.environ, 'AGY_STATUSLINE_CACHE_DIR': str(root / 'cache'),
           'COLUMNS': '120', 'NO_COLOR': '1'}
    data = dict(
        cwd=cwd,
        session_id=sid,
        conversation_id=sid,
        conversation_title=f'Benchmark session {index}',
        model=dict(id='Gemini 4 Argon (Medium)', display_name='Gemini 4 Argon (Medium)', effort='medium'),
        workspace=dict(current_dir=cwd, project_dir=cwd),
        context_window=dict(
            used_percentage=42,
            context_window_size=1000000,
            current_usage=dict(input_tokens=1000, cache_creation_input_tokens=400000, cache_read_input_tokens=19000),
        ),
        exceeds_200k_tokens=False,
        quota={'gemini-weekly': dict(remaining_fraction=0.94, reset_in_seconds=560580)},
        agent_state='idle',
        vcs=dict(type='git'),
        cycle_mode='plan',
        sandbox=dict(enabled=True),
        cost=dict(total_usd=12.34, subagent_usd=0, estimated=False),
        terminal_width=120,
    )
    connection.send('ready')
    while True:
        task = connection.recv()
        if task is None:
            return
        kind, iteration = task
        data['cost']['total_usd'] = 12.34 + iteration
        command = ['/bin/bash', script] if kind != 'baseline' else baseline
        if kind == 'trace':
            command = ['/bin/bash', '-x', script]
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        tick = time.perf_counter()
        p = subprocess.run(command, input=json.dumps(data), capture_output=True, text=True, errors='replace',
                           env=env, cwd=cwd, timeout=15)
        wall = (time.perf_counter() - tick) * 1000
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        plain = p.stdout.replace('\u00a0', ' ')
        valid = p.returncode == 0
        if kind != 'baseline':
            home = str(Path.home())
            display_cwd = '~' + cwd[len(home):] if cwd == home or cwd.startswith(home + '/') else cwd
            line3 = display_cwd
            if len(line3) + 3 + len(sid) <= 120:
                line3 += f' · {sid}'
            if len(line3) + 3 + len('sbx:on') <= 120:
                line3 += ' · sbx:on'
            valid = (
                valid
                and '● READY' in plain
                and f'${12.34 + iteration:.2f}' in plain
                and '420k/1.0M (42%)' in plain
                and 'quota 94% (6d11h)' in plain
                and plain.splitlines()[-1] == line3
            )
        result = dict(
            wall_ms=wall,
            cpu_ms=1000 * (after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime),
            valid=valid,
        )
        if not valid:
            result['error'] = (p.stderr + '\n' + p.stdout)[:500]
        if kind == 'trace':
            result['helpers'] = dict(collections.Counter(re.findall(
                r'^\++\s+(ps|jq|date|git|shasum|sha256sum|mkdir|mv|rm|mkfifo|stat|rmdir)\b', p.stderr, re.M)))
        connection.send(result)


def summarize(rows):
    walls = sorted(r['wall_ms'] for r in rows)
    return dict(
        calls=len(rows),
        mean_cpu_ms=round(statistics.mean(r['cpu_ms'] for r in rows), 3),
        median_wall_ms=round(statistics.median(walls), 3),
        p95_wall_ms=round(walls[min(len(walls) - 1, int(len(walls) * 0.95))], 3),
        all_outputs_valid=all(r['valid'] for r in rows),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--script', default=str(ROOT / 'statusline.sh'))
    parser.add_argument('--clients', type=int, default=22)
    parser.add_argument('--rounds', type=int, default=5)
    parser.add_argument('--baseline', default='', help='Optional baseline status line command to compare against')
    parser.add_argument('--output', default=str(ROOT / 'bench/results.json'))
    args = parser.parse_args()
    if not 1 <= args.clients <= 64 or not 1 <= args.rounds <= 100:
        parser.error('clients must be 1..64 and rounds 1..100')
    context = multiprocessing.get_context('fork')
    runtime_hash = hashlib.sha256(Path(args.script).read_bytes()).hexdigest()
    baseline = shlex.split(args.baseline) if args.baseline else None
    with tempfile.TemporaryDirectory(prefix='agy-statusline-bench-') as temp:
        root = Path(temp)
        repo = root / 'repo'
        repo.mkdir()

        def git(*command):
            subprocess.run(['git', '-C', str(repo), *command], check=True, capture_output=True)

        git('init', '-q')
        git('config', 'user.name', 'Fixture')
        git('config', 'user.email', 'fixture@example.invalid')
        git('config', 'commit.gpgsign', 'false')
        (repo / 'file.txt').write_text('base\n')
        git('add', 'file.txt')
        git('commit', '-qm', 'fixture')
        cwds = [str(repo)]
        for i in range(3):
            path = root / f'worktree-{i}'
            git('worktree', 'add', '-qb', f'fixture-{i}', str(path))
            cwds.append(str(path))

        children = []
        for i in range(args.clients):
            parent, child = context.Pipe()
            process = context.Process(
                target=worker,
                args=(child, i, temp, cwds[i % len(cwds)], str(Path(args.script).resolve()), baseline),
            )
            process.start()
            child.close()
            children.append((process, parent))
        try:
            for _, connection in children:
                assert connection.recv() == 'ready'
            phases = collections.defaultdict(list)
            batches = collections.defaultdict(list)

            def batch(kind, iteration):
                tick = time.perf_counter()
                for _, connection in children:
                    connection.send((kind, iteration))
                rows = [connection.recv() for _, connection in children]
                batches[kind].append((time.perf_counter() - tick) * 1000)
                phases[kind].extend(rows)
                for row in rows:
                    if not row['valid']:
                        raise RuntimeError(row)

            batch('cold', 0)
            for i in range(args.rounds):
                batch('warm', i + 1)
            if baseline:
                for i in range(min(args.rounds, 3)):
                    batch('baseline', i + 1)
            # Force a shared expired-cache round without sleeping ten seconds.
            for path in (root / 'cache/worktrees').rglob('counts'):
                lines = path.read_text().splitlines()
                lines[2] = '0'
                path.write_text('\n'.join(lines) + '\n')
            batch('expired', 1)
            batch('trace', 1)

            report = dict(
                platform=platform.platform(),
                clients=args.clients,
                worktrees=len(set(cwds)),
                inputs='Synthetic Antigravity CLI status JSON; no transcript.',
                phases={k: summarize(v) for k, v in phases.items() if k != 'trace'},
                batch_wall_ms={k: [round(x, 2) for x in v] for k, v in batches.items() if k != 'trace'},
                warm_helper_calls_per_request=phases['trace'][0]['helpers'],
                runtime_sha256=runtime_hash,
                runtime_unchanged_during_measurement=runtime_hash == hashlib.sha256(Path(args.script).read_bytes()).hexdigest(),
            )
            if baseline:
                baseline_cpu = report['phases']['baseline']['mean_cpu_ms']
                for phase in ['warm', 'expired']:
                    if phase in report['phases'] and baseline_cpu > 0:
                        report[phase + '_cpu_reduction_percent'] = round(
                            100 * (1 - report['phases'][phase]['mean_cpu_ms'] / baseline_cpu), 2
                        )
            Path(args.output).parent.mkdir(parents=True, exist_ok=True)
            Path(args.output).write_text(json.dumps(report, indent=2) + '\n')
            print(json.dumps(report, indent=2), flush=True)
        finally:
            for process, connection in children:
                try:
                    connection.send(None)
                except (BrokenPipeError, EOFError):
                    pass
            for process, connection in children:
                process.join(5)
                if process.is_alive():
                    process.terminate()
                    process.join(5)
                connection.close()


if __name__ == '__main__':
    main()
