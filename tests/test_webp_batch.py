'''tools/webp-batch.sh 批处理行为测试。'''

import os
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'tools' / 'webp-batch.sh'
SYSTEM_PATH = '/usr/bin:/bin:/usr/sbin:/sbin'

# 假引擎：不依赖 cwebp / ImageMagick，也能验证参数拼装、进度与失败处理。
# 这里刻意不使用反斜杠转义，避免外层字符串字面量把转义符吃掉。
FAKE_ENGINE = '''#!__PYTHON__
import os
import sys
import time
from pathlib import Path

args = sys.argv[1:]
name = os.path.basename(sys.argv[0])
if name == 'vips':
    out = args[2] if args and args[0] in ('thumbnail', 'copy') else args[-1]
    out = out.split('[')[0]
else:
    out = args[args.index('-o') + 1] if '-o' in args else args[-1]
log = os.environ.get('FAKE_ENGINE_LOG')
if log:
    with open(log, 'a', encoding='utf-8') as handle:
        print(name + ' ' + ' '.join(args), file=handle)
delay = float(os.environ.get('FAKE_ENGINE_DELAY') or 0)
if delay:
    time.sleep(delay)
marker = os.environ.get('FAKE_ENGINE_FAIL')
if marker and marker in ' '.join(args):
    sys.stderr.write('fake engine failure')
    sys.exit(1)
if os.environ.get('FAKE_' + name.upper() + '_FAIL'):
    sys.stderr.write('fake ' + name + ' failure')
    sys.exit(1)
size = int(os.environ.get('FAKE_' + name.upper() + '_BYTES') or 32)
head = b'RIFF' + bytes([32, 0, 0, 0]) + b'WEBPVP8 ' + bytes(16)
Path(out).write_bytes(head + bytes(max(0, size - len(head))))
'''

# 假 vipsheader：所有文件都报告同一个宽度，让 auto 路由在测试里完全可控。
FAKE_VIPSHEADER = '''#!__PYTHON__
import os
import sys

width = os.environ.get('FAKE_IMAGE_WIDTH') or '40'
width_list = os.environ.get('FAKE_WIDTHS')
width_map = os.environ.get('FAKE_WIDTH_MAP')
files = []
skip = 0
for item in sys.argv[1:]:
    if skip:
        skip = 0
        continue
    if item in ('-f', '--field'):
        skip = 1
        continue
    if item.startswith('-'):
        continue
    files.append(item)
if width_map:
    mapping = {}
    for item in width_map.split(','):
        name, _, value = item.partition(':')
        mapping[name] = value
    for path in files:
        print(mapping.get(os.path.basename(path), width))
elif width_list:
    values = width_list.split(',')
    for index in range(len(files)):
        print(values[index] if index < len(values) else values[-1])
else:
    for _ in files:
        print(width)
'''

# 假 dwebp：默认解码成功；FAKE_DECODER_FAIL=1 时模拟损坏输出。
FAKE_DECODER = '''#!__PYTHON__
import os
import sys
sys.exit(1 if os.environ.get('FAKE_DECODER_FAIL') else 0)
'''

def make_png(path, width, height, color=(200, 32, 48)):
    '''写出一张纯净色 PNG，避免测试依赖 Pillow。'''
    raw = (b'\x00' + bytes(color) * width) * height

    def chunk(tag, payload):
        body = tag + payload
        return (struct.pack('>I', len(payload)) + body
                + struct.pack('>I', zlib.crc32(body) & 0xffffffff))

    header = struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header)
                     + chunk(b'IDAT', zlib.compress(raw, 1)) + chunk(b'IEND', b''))


def write_fake_engines(bin_dir):
    for name in ('cwebp', 'magick', 'vips'):
        path = bin_dir / name
        path.write_text(FAKE_ENGINE.replace('__PYTHON__', sys.executable),
                        encoding='utf-8')
        path.chmod(0o755)
    for name, body in (('vipsheader', FAKE_VIPSHEADER), ('dwebp', FAKE_DECODER)):
        path = bin_dir / name
        path.write_text(body.replace('__PYTHON__', sys.executable),
                        encoding='utf-8')
        path.chmod(0o755)

def find_real_engine():
    '''返回 (名称, 路径)；本机没有可用引擎时返回 None。'''
    for name in ('cwebp', 'magick'):
        found = shutil.which(name)
        if found:
            return name, found
        for prefix in ('/opt/homebrew/bin', '/usr/local/bin'):
            candidate = Path(prefix) / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return name, str(candidate)
    return None


def find_real_vips():
    '''返回真实 vips 路径；本机没有时返回 None。'''
    found = shutil.which('vips')
    if found:
        return found
    for prefix in ('/opt/homebrew/bin', '/usr/local/bin'):
        candidate = Path(prefix) / 'vips'
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None



def process_nice(pid):
    '''读取进程 nice 值（getpriority 系统调用，不依赖 ps）。'''
    if not hasattr(os, 'getpriority'):
        return None
    try:
        return os.getpriority(os.PRIO_PROCESS, pid)
    except OSError:
        return None


def webp_width(data):
    '''读取 VP8 / VP8X 画布宽度；看不懂的结构返回 None。'''
    if data[12:16] == b'VP8X' and len(data) >= 30:
        return int.from_bytes(data[24:27], 'little') + 1
    if data[12:16] != b'VP8 ' or len(data) < 28:
        return None
    return struct.unpack('<H', data[26:28])[0] & 0x3fff


class WebpBatchTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin_dir = self.root / 'fakebin'
        self.bin_dir.mkdir()
        write_fake_engines(self.bin_dir)
        self.images = self.root / 'images'
        self.images.mkdir()

    def run_script(self, *args, extra_env=None, timeout=90):
        env = dict(os.environ)
        env['PATH'] = str(self.bin_dir) + ':' + SYSTEM_PATH
        for name in ('FAKE_ENGINE_LOG', 'FAKE_ENGINE_FAIL', 'FAKE_ENGINE_DELAY',
                     'FAKE_IMAGE_WIDTH', 'FAKE_WIDTHS', 'FAKE_WIDTH_MAP', 'FAKE_CWEBP_BYTES',
                     'FAKE_VIPS_BYTES', 'FAKE_MAGICK_BYTES', 'FAKE_CWEBP_FAIL',
                     'FAKE_VIPS_FAIL', 'FAKE_MAGICK_FAIL', 'FAKE_DECODER_FAIL',
                     'WEBP_BATCH_NICE', 'WEBP_BATCH_VIPS_MAX_RATIO_PCT'):
            env.pop(name, None)
        env.update(extra_env or {})
        return subprocess.run(['/bin/bash', str(SCRIPT), *args],
                              capture_output=True, text=True, env=env,
                              cwd=str(self.root), timeout=timeout, check=False)

    def test_help_documents_settings(self):
        result = self.run_script('--help')
        self.assertEqual(result.returncode, 0)
        for token in ('--dir', '--out', '--engine', '--quality', '--max-width',
                      '--effort', '--lossless', '--metadata', '--verify',
                      '--delete-source', '--nice'):
            self.assertIn(token, result.stdout)

    def test_script_syntax_and_exec_bit(self):
        self.assertTrue(os.access(SCRIPT, os.X_OK), '脚本缺少可执行权限')
        result = subprocess.run(['/bin/bash', '-n', str(SCRIPT)],
                                capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_arguments_exit_two(self):
        cases = [('--nope',), ('--quality', '0'), ('--quality', 'abc'),
                 ('--engine', 'sips'), ('--max-width', '-5'),
                 ('--nice', '21'), ('--nice', 'abc'), ('--nice',),
                 ('--effort', '7'), ('--effort', 'abc'), ('--effort',),
                 ('--verify', '-1'), ('--metadata', 'foo'),
                 ('--dir', '/definitely/missing'), ('--dir',)]
        for case in cases:
            with self.subTest(case=case):
                result = self.run_script(*case)
                self.assertEqual(result.returncode, 2,
                                 result.stdout + result.stderr)
                self.assertIn('错误', result.stderr)

    def test_empty_directory_is_success(self):
        result = self.run_script('--dir', str(self.images))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('未找到任何图片', result.stdout)

    def test_default_layout_progress_and_source_kept(self):
        make_png(self.images / 'a.png', 40, 30)
        make_png(self.images / 'sub' / 'b.png', 40, 30)
        result = self.run_script('--dir', str(self.images))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.images / 'webp' / 'a.webp').is_file())
        self.assertTrue((self.images / 'sub' / 'webp' / 'b.webp').is_file())
        self.assertTrue((self.images / 'a.png').is_file())
        self.assertIn('[1/2]', result.stdout)
        self.assertIn('[2/2]', result.stdout)
        self.assertIn('100%', result.stdout)
        self.assertIn('成功 2', result.stdout)

    def test_out_directory_mirrors_paths(self):
        make_png(self.images / 'a.png', 20, 20)
        make_png(self.images / 'sub' / 'b.png', 20, 20)
        out = self.root / 'out'
        result = self.run_script('--dir', str(self.images), '--out', str(out))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((out / 'a.webp').is_file())
        self.assertTrue((out / 'sub' / 'b.webp').is_file())
        self.assertFalse((self.images / 'webp').exists())

    def test_quality_and_max_width_reach_engine(self):
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--engine', 'cwebp',
                                 '--quality', '70', '--max-width', '1600',
                                 extra_env={'FAKE_ENGINE_LOG': str(log)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        argv = log.read_text(encoding='utf-8')
        self.assertIn('-q 70', argv)
        self.assertIn('-resize 1600 0 -resize_mode down_only', argv)

    def test_max_width_zero_disables_resize(self):
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--max-width', '0',
                                 extra_env={'FAKE_ENGINE_LOG': str(log)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('-resize', log.read_text(encoding='utf-8'))

    def test_magick_engine_arguments(self):
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--engine', 'magick',
                                 '--quality', '60', '--max-width', '1600',
                                 extra_env={'FAKE_ENGINE_LOG': str(log)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        argv = log.read_text(encoding='utf-8')
        self.assertIn('-quality 60', argv)
        self.assertIn('-resize 1600x>', argv)

    def test_delete_source_removes_only_converted(self):
        make_png(self.images / 'good.png', 20, 20)
        make_png(self.images / 'broken.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--delete-source',
                                 extra_env={'FAKE_ENGINE_FAIL': 'broken'})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse((self.images / 'good.png').exists())
        self.assertTrue((self.images / 'webp' / 'good.webp').is_file())
        self.assertTrue((self.images / 'broken.png').is_file())
        self.assertFalse((self.images / 'webp' / 'broken.webp').exists())
        self.assertIn('源文件已删除', result.stdout)

    def test_failure_does_not_stop_batch(self):
        make_png(self.images / 'broken.png', 20, 20)
        make_png(self.images / 'good.png', 20, 20)
        result = self.run_script('--dir', str(self.images),
                                 extra_env={'FAKE_ENGINE_FAIL': 'broken'})
        self.assertEqual(result.returncode, 1)
        self.assertTrue((self.images / 'webp' / 'good.webp').is_file())
        self.assertIn('成功 1', result.stdout)
        self.assertIn('失败 1', result.stdout)
        self.assertIn('fake engine failure', result.stdout)

    def test_dry_run_writes_nothing(self):
        make_png(self.images / 'a.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--dry-run')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.images / 'webp').exists())
        self.assertIn('--dry-run', result.stdout)
        self.assertIn('/webp/a.webp', result.stdout)
        self.assertIn('（cwebp）', result.stdout)

    def test_sigterm_exits_130(self):
        for index in range(40):
            make_png(self.images / ('img%02d.png' % index), 20, 20)
        env = dict(os.environ)
        env['PATH'] = str(self.bin_dir) + ':' + SYSTEM_PATH
        env['FAKE_ENGINE_DELAY'] = '0.2'
        proc = subprocess.Popen(['/bin/bash', str(SCRIPT), '--dir', str(self.images)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, env=env)
        self.addCleanup(proc.wait)
        time.sleep(0.7)
        proc.send_signal(signal.SIGTERM)
        stdout, stderr = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 130, stdout + stderr)
        self.assertIn('已取消', stderr)

    def test_nice_reexec_keeps_arguments(self):
        '''回归：exec 重新拉起后所有选项必须保留（曾因 $@ 被 shift 清空而丢参数）。'''
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--quality', '70',
                                 '--delete-source', '--nice', '19',
                                 extra_env={'FAKE_ENGINE_LOG': str(log)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('调度优先级: nice 19', result.stdout)
        self.assertIn('-q 70', log.read_text(encoding='utf-8'))
        self.assertTrue((self.images / 'webp' / 'a.webp').is_file())
        self.assertFalse((self.images / 'a.png').exists(), '--delete-source 应仍然生效')
        self.assertFalse((self.root / 'webp').exists(),
                         '参数丢失会让脚本回落到当前目录，这里必须没有输出')

    def test_nice_option_forms_are_equivalent(self):
        make_png(self.images / 'a.png', 20, 20)
        result = self.run_script('--dir=' + str(self.images), '--nice=19')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('调度优先级: nice 19', result.stdout)
        self.assertTrue((self.images / 'webp' / 'a.webp').is_file())

    def test_default_priority_is_nice_19(self):
        make_png(self.images / 'a.png', 20, 20)
        env = dict(os.environ)
        env['PATH'] = str(self.bin_dir) + ':' + SYSTEM_PATH
        env['FAKE_ENGINE_DELAY'] = '3'
        proc = subprocess.Popen(['/bin/bash', str(SCRIPT), '--dir', str(self.images)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, env=env, cwd=str(self.root))
        self.addCleanup(proc.wait)
        seen = None
        deadline = time.time() + 30
        while time.time() < deadline:
            seen = process_nice(proc.pid)
            if seen == 19:
                break
            time.sleep(0.2)
        if seen is None:
            proc.kill()
            proc.communicate(timeout=60)
            self.skipTest('本机不支持 getpriority，无法读取 nice 值')
        self.assertEqual(seen, 19)
        # exec nice 会重新拉起脚本，nice 在 exec 瞬间就生效；头部摘要还要等
        # 参数校验与引擎探测结束才打印。这里等到「调度优先级」出现再结束进程，
        # 否则会读到空 stdout（早期版本没有引擎探测，刚好赶在 kill 前打印完）。
        stdout = ''
        head_deadline = time.time() + 10
        while '调度优先级' not in stdout and time.time() < head_deadline:
            ready, _, _ = select.select([proc.stdout.fileno()], [], [], 0.2)
            if not ready:
                continue
            line = proc.stdout.readline()
            if not line:
                break
            stdout += line
        proc.kill()
        rest, stderr = proc.communicate(timeout=60)
        stdout += rest
        self.assertIn('调度优先级: nice 19', stdout)

    def test_nice_zero_keeps_inherited_priority(self):
        base = process_nice(os.getpid())
        if base is None:
            self.skipTest('本机不支持 getpriority，无法读取 nice 值')
        make_png(self.images / 'a.png', 20, 20)
        env = dict(os.environ)
        env['PATH'] = str(self.bin_dir) + ':' + SYSTEM_PATH
        env['FAKE_ENGINE_DELAY'] = '2'
        proc = subprocess.Popen(['/bin/bash', str(SCRIPT), '--dir', str(self.images),
                                 '--nice', '0'],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, env=env, cwd=str(self.root))
        self.addCleanup(proc.wait)
        self.assertEqual(process_nice(proc.pid), base)
        time.sleep(1.0)  # 等脚本输出头部摘要后再结束进程
        proc.kill()
        stdout, stderr = proc.communicate(timeout=60)
        self.assertIn('未调整（--nice 0）', stdout)

    def test_auto_uses_cwebp_when_resize_not_needed(self):
        '''auto：宽度本来就不超限时走 cwebp（纯转码更快、输出更小）。'''
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 extra_env={'FAKE_ENGINE_LOG': str(log),
                                            'FAKE_IMAGE_WIDTH': '800'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        argv = log.read_text(encoding='utf-8')
        self.assertIn('-q 82', argv, '默认质量应为 82')
        self.assertNotIn('thumbnail', argv)
        self.assertIn('引擎使用: cwebp 1，vips 0', result.stdout)

    def test_auto_uses_vips_for_oversized_images(self):
        '''auto：宽度超限时走 vips thumbnail，并把等价参数映射过去。'''
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 extra_env={'FAKE_ENGINE_LOG': str(log),
                                            'FAKE_IMAGE_WIDTH': '4000'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        argv = log.read_text(encoding='utf-8')
        self.assertIn('thumbnail', argv)
        self.assertIn('[Q=82,effort=4,keep=none]', argv)
        self.assertIn(' 1600 ', argv + ' ')
        self.assertIn('--height 1000000', argv)
        self.assertIn('--size down', argv)
        self.assertIn('--no-rotate', argv)
        self.assertIn('引擎使用: cwebp 0，vips 1', result.stdout)
        self.assertIn('vips 抽样: 通过 1', result.stdout)

    def test_vips_engine_arguments(self):
        make_png(self.images / 'a.png', 20, 20)
        log = self.root / 'argv.log'
        result = self.run_script('--dir', str(self.images), '--engine', 'vips',
                                 '--quality', '70', '--effort', '5',
                                 '--metadata', 'all', '--max-width', '1600',
                                 extra_env={'FAKE_ENGINE_LOG': str(log)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        argv = log.read_text(encoding='utf-8')
        self.assertIn('thumbnail', argv)
        self.assertIn('[Q=70,effort=5,keep=all]', argv)
        self.assertIn('--size down', argv)
        self.assertIn('转换引擎:   vips', result.stdout)

    def test_lossless_flags_reach_engines(self):
        make_png(self.images / 'a.png', 20, 20)
        cases = (('cwebp', '-lossless'), ('vips', 'lossless'),
                 ('magick', 'webp:lossless=true'))
        for engine, token in cases:
            with self.subTest(engine=engine):
                log = self.root / ('argv-%s.log' % engine)
                result = self.run_script('--dir', str(self.images), '--engine', engine,
                                         '--lossless', '--max-width', '1600',
                                         extra_env={'FAKE_ENGINE_LOG': str(log)})
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(token, log.read_text(encoding='utf-8'))

    def test_vips_size_anomaly_falls_back_to_cwebp(self):
        '''vips 输出体积明显偏大时，抽样验证应换回同参数 cwebp 的结果。'''
        make_png(self.images / 'a.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 extra_env={'FAKE_IMAGE_WIDTH': '4000',
                                            'FAKE_VIPS_BYTES': '1000',
                                            'FAKE_CWEBP_BYTES': '100'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.images / 'webp' / 'a.webp').stat().st_size, 100)
        self.assertIn('回退 cwebp', result.stdout)
        self.assertIn('异常回退 1', result.stdout)

    def test_verify_zero_keeps_vips_output(self):
        make_png(self.images / 'a.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 '--verify', '0',
                                 extra_env={'FAKE_IMAGE_WIDTH': '4000',
                                            'FAKE_VIPS_BYTES': '1000',
                                            'FAKE_CWEBP_BYTES': '100'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.images / 'webp' / 'a.webp').stat().st_size, 1000)
        self.assertNotIn('异常回退', result.stdout)

    def test_vips_decode_failure_falls_back_to_cwebp(self):
        '''vips 输出解码失败时，抽样验证应换用 cwebp 的基准文件。'''
        make_png(self.images / 'a.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 extra_env={'FAKE_IMAGE_WIDTH': '4000',
                                            'FAKE_DECODER_FAIL': '1',
                                            'FAKE_VIPS_BYTES': '900',
                                            'FAKE_CWEBP_BYTES': '90'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.images / 'webp' / 'a.webp').stat().st_size, 90)
        self.assertIn('异常回退 1', result.stdout)

    def test_auto_falls_back_when_vips_fails(self):
        '''主引擎 vips 失败时按链回退 cwebp，并记录回退次数。'''
        make_png(self.images / 'a.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 extra_env={'FAKE_IMAGE_WIDTH': '4000',
                                            'FAKE_VIPS_FAIL': '1'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.images / 'webp' / 'a.webp').is_file())
        self.assertIn('已回退 cwebp', result.stdout)
        self.assertIn('引擎使用: cwebp 1，vips 0', result.stdout)
        self.assertIn('引擎回退: 1', result.stdout)

    def test_mixed_batch_samples_only_vips_files(self):
        '''混合批次：抽样只应落在计划走 vips 的文件上，cwebp 文件不占名额。'''
        make_png(self.images / 'one.png', 20, 20)
        make_png(self.images / 'two.png', 20, 20)
        result = self.run_script('--dir', str(self.images), '--max-width', '1600',
                                 extra_env={'FAKE_WIDTH_MAP': 'one.png:4000,two.png:40',
                                            'FAKE_VIPS_BYTES': '120',
                                            'FAKE_CWEBP_BYTES': '90'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.images / 'webp' / 'one.webp').stat().st_size, 120)
        self.assertEqual((self.images / 'webp' / 'two.webp').stat().st_size, 90)
        self.assertIn('vips 抽样: 通过 1，异常回退 0', result.stdout)
        self.assertNotIn('跳过', result.stdout)

    def test_duplicate_output_target_is_rejected(self):
        '''a.png 与 a.jpg 都会写成 a.webp，必须拒绝而不是静默覆盖。'''
        make_png(self.images / 'a.png', 10, 10)
        (self.images / 'a.jpg').write_bytes(b'not really a jpeg')
        result = self.run_script('--dir', str(self.images))
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn('同一个输出', result.stderr)
        self.assertFalse((self.images / 'webp').exists())

    def test_dry_run_shows_planned_engine_and_creates_no_dir(self):
        '''--dry-run 应标出计划引擎，且不创建 --out 目录。'''
        make_png(self.images / 'a.png', 20, 20)
        out_dir = self.root / 'newout'
        result = self.run_script('--dir', str(self.images), '--dry-run',
                                 '--out', str(out_dir),
                                 extra_env={'FAKE_IMAGE_WIDTH': '4000'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(out_dir.exists(), '--dry-run 不应创建输出目录')
        self.assertIn('（vips）', result.stdout)
        self.assertIn('未执行转换', result.stdout)

    @unittest.skipUnless(find_real_engine(), '本机没有 cwebp / ImageMagick')
    def test_real_engine_outputs_valid_webp(self):
        engine, _ = find_real_engine()
        make_png(self.images / 'big.png', 3200, 40)
        make_png(self.images / 'small.png', 120, 40)
        env = dict(os.environ)
        for name in ('FAKE_ENGINE_LOG', 'FAKE_ENGINE_FAIL', 'FAKE_ENGINE_DELAY'):
            env.pop(name, None)
        result = subprocess.run(['/bin/bash', str(SCRIPT), '--dir', str(self.images),
                                 '--engine', engine, '--quality', '80'],
                                capture_output=True, text=True, env=env,
                                timeout=120, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        big = (self.images / 'webp' / 'big.webp').read_bytes()
        small = (self.images / 'webp' / 'small.webp').read_bytes()
        self.assertEqual(big[:4], b'RIFF')
        self.assertEqual(big[8:12], b'WEBP')
        self.assertEqual(small[8:12], b'WEBP')
        width = webp_width(big)
        if width is not None:
            self.assertEqual(width, 2560, '大图应缩小到最大宽度')
            self.assertEqual(webp_width(small), 120, '小图不应被放大')


    @unittest.skipUnless(find_real_vips(), '本机没有 vips')
    def test_real_vips_outputs_valid_webp(self):
        make_png(self.images / 'big.png', 3200, 40)
        make_png(self.images / 'small.png', 120, 40)
        env = dict(os.environ)
        for name in ('FAKE_ENGINE_LOG', 'FAKE_ENGINE_FAIL', 'FAKE_ENGINE_DELAY'):
            env.pop(name, None)
        result = subprocess.run(['/bin/bash', str(SCRIPT), '--dir', str(self.images),
                                 '--engine', 'vips', '--quality', '80',
                                 '--max-width', '1600'],
                                capture_output=True, text=True, env=env,
                                timeout=120, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        big = (self.images / 'webp' / 'big.webp').read_bytes()
        small = (self.images / 'webp' / 'small.webp').read_bytes()
        self.assertEqual(big[8:12], b'WEBP')
        self.assertEqual(webp_width(big), 1600, 'vips 应把大图缩到最大宽度')
        self.assertEqual(webp_width(small), 120, 'vips 不应放大小图')


if __name__ == '__main__':
    unittest.main()
