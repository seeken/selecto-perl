#!/usr/bin/env python3
"""Bounded, credential-free summaries of real verifier commands."""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

LIMIT = 20 * 1024 * 1024
SUMMARY = re.compile(r'Files=(\d+),\s*Tests=(\d+)')
SKIP = re.compile(r'^.*(?:\b[0-9]+\.\.0\s+#\s*SKIP\b|^\s*(?:ok|not ok)\s+\d+.*#\s*skip\b)', re.I)
FILE_SKIP = re.compile(r'^\s*[A-Za-z0-9_./-]+\.t\s+\.+\s+skipped:\s*(.*)$', re.I)

FILE_FAILURE = re.compile(r'^\s*(t/[A-Za-z0-9_./-]{1,240}\.t)\s+\(Wstat:\s*([0-9]{1,10})(?:\s+\(exited\s+([0-9]{1,10})\))?\s+Tests:\s*([0-9]{1,10})\s+Failed:\s*([0-9]{1,10})\)\s*$')
FAILED_INDEXES = re.compile(r'^\s*Failed tests?:\s*([0-9, \-]+)\s*$')
CONTINUED_INDEXES = re.compile(r'^\s+([0-9, \-]+)\s*$')

def failed_tap_files(output):
    """Expose only bounded numeric Harness failure identities, never assertions."""
    records = []
    current = None
    collecting_indexes = False
    in_summary = False
    index_count = 0
    for line in output.splitlines():
        if line.strip() == 'Test Summary Report':
            in_summary = True
            continue
        if not in_summary:
            continue
        match = FILE_FAILURE.fullmatch(line)
        if match:
            path, wait_status, exit_status, tests, failed = match.groups()
            current = None
            collecting_indexes = False
            if '..' in Path(path).parts or len(path) > 240 or len(records) >= 64:
                continue
            current = {'file': path, 'wait_status': int(wait_status),
                       'exit_status': int(exit_status or 0), 'tests': int(tests),
                       'failed': int(failed), 'failed_test_indexes': [],
                       'index_parse_status': 'not_reported'}
            records.append(current)
            continue
        match = FAILED_INDEXES.fullmatch(line)
        if not match and collecting_indexes:
            match = CONTINUED_INDEXES.fullmatch(line)
        if not match or current is None:
            collecting_indexes = False
            continue
        collecting_indexes = True
        indexes = []
        for token in match.group(1).replace(',', ' ').split():
            parts = token.split('-')
            if len(parts) not in (1, 2) or any(not part.isdigit() or len(part) > 10 for part in parts):
                current['index_parse_status'] = 'malformed'
                break
            first, last = int(parts[0]), int(parts[-1])
            if first < 1 or last < first or last > current['tests']:
                current['index_parse_status'] = 'malformed'
                break
            if last - first + 1 + len(indexes) + index_count > 4096:
                current['index_parse_status'] = 'bounded'
                break
            indexes.extend(range(first, last + 1))
        else:
            new_indexes = set(indexes) - set(current['failed_test_indexes'])
            index_count += len(new_indexes)
            current['failed_test_indexes'] = sorted(set(current['failed_test_indexes']) | new_indexes)
            current['index_parse_status'] = 'reported'
    return records

# Only exact, source-authored boundary checks may escape the raw stage log.
# Never print arbitrary exception text from a dependency build.
BUILD_CHECK_MESSAGES = (
    'dependency build user cannot execute mise Perl; make the SDK path traversable and executable',
    'expected guest credential boundary absent',
)

def build_check_failures(output):
    lines = set(output.splitlines())
    return [message for message in BUILD_CHECK_MESSAGES
            if any(kind + ': ' + message in lines for kind in ('RuntimeError', 'ValueError'))]

def skip_reason(line):
    match = FILE_SKIP.match(line)
    if match:
        return match.group(1).strip()
    if SKIP.search(line):
        return line.partition('#')[2].strip()[4:].strip()
    return None

def summarize(output):
    counts = [{'files': int(a), 'tests': int(b)} for a, b in SUMMARY.findall(output)]
    skips = [line for line in output.splitlines() if skip_reason(line) is not None]
    classes = {}
    for line in skips:
        category = next((name for name in ('duckdb', 'mysql', 'mariadb', 'mssql', 'postgres', 'sqlite', 'northwind') if name in line.lower()), 'other')
        classes[category] = classes.get(category, 0) + 1
    return counts, classes

def main():
    if len(sys.argv) < 4 or sys.argv[2] != '--' or not re.fullmatch(r'[a-z0-9][a-z0-9:_-]{0,80}', sys.argv[1]):
        raise SystemExit('usage: run.py STAGE -- COMMAND...')
    stage = sys.argv[1]
    config = json.loads(Path('ci/beep.json').read_text())
    if stage not in config.get('stages', {}):
        raise SystemExit('undeclared verification stage')
    rule = config['stages'][stage]
    evidence = Path(os.environ['SELECTO_CI_EVIDENCE_DIR']).resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    start = time.monotonic()
    status, output, code = 'passed', '', 1
    # Raw command output is temporary, bounded, and never an artifact or log.
    with tempfile.TemporaryFile() as log:
        env = os.environ.copy()
        env['HARNESS_VERBOSE'] = '1'
        timeout = int(rule.get('timeout_seconds', 3600))
        proc = subprocess.Popen(sys.argv[3:], stdout=log, stderr=subprocess.STDOUT, start_new_session=True, env=env)
        try:
            while proc.poll() is None:
                if time.monotonic() - start > timeout or os.fstat(log.fileno()).st_size > LIMIT:
                    status = 'timeout' if time.monotonic() - start > timeout else 'output_limit'
                    break
                time.sleep(0.2)
        finally:
            # A successful parent may leave children with the log open. Kill the
            # entire stage group on every exit, including exceptions and failure.
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
        code = proc.returncode
        if os.fstat(log.fileno()).st_size > LIMIT:
            status = 'output_limit'
        log.seek(0)
        output = log.read(LIMIT).decode('utf-8', errors='replace')
    counts, skips = summarize(output)
    if code != 0 and status == 'passed':
        status = 'command_failed'
    floor = int(rule.get('minimum_tests', 0))
    if status == 'passed' and floor and (not counts or any(item['tests'] < floor for item in counts)):
        status = 'coverage_floor_failed'
    skip_lines = [line for line in output.splitlines() if skip_reason(line) is not None]
    allowed = rule.get('allowed_skip_reasons', [])
    required_lines = [line for line in skip_lines
                      if not any(skip_reason(line).lower() == reason.lower() for reason in allowed)]
    required_skips = len(required_lines)
    # Skip reasons are test-authored strings, not assertion output: report the
    # distinct ones (bounded) so a coverage failure says what was skipped.
    reason_counts = {}
    for line in required_lines:
        reason = skip_reason(line)[:160]
        reason_counts[reason] = reason_counts.get(reason, 0) + 1
    required_reasons = [{'reason': reason, 'count': count}
                        for reason, count in sorted(reason_counts.items(), key=lambda item: (-item[1], item[0]))[:40]]
    if status == 'passed' and rule.get('require_no_skips') and required_skips:
        status = 'required_coverage_skipped'
    report = {'stage': stage, 'status': status, 'exit_code': code,
              'elapsed_seconds': round(time.monotonic() - start, 3), 'tap_summaries': counts,
              'tap_skip_directives': sum(bool(SKIP.search(line)) for line in skip_lines),
              'harness_file_skips': sum(bool(FILE_SKIP.match(line)) for line in skip_lines),
              'skip_categories': skips,
              'required_skip_directives': required_skips,
              'required_skip_reasons': required_reasons,
              'failed_tap_files': failed_tap_files(output),
              'failed_build_checks': build_check_failures(output) if stage == 'dependencies' else [],
              'minimum_tests': floor, 'require_no_skips': bool(rule.get('require_no_skips'))}
    (evidence / (stage.replace(':', '-') + '.json')).write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report))
    return 0 if status == 'passed' else (code if code > 0 else 1)

if __name__ == '__main__':
    raise SystemExit(main())
