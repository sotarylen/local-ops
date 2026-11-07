'''tools/webp-batch.sh 批处理行为测试。'''

import os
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
out = args[args.index('-o') + 1] if '-o' in args else args[-1]
log = os.environ.get('FAKE_ENGINE_LOG')
if log:
    with open(log, 'a', encoding='utf-8') as handle:
        print(' '.join(args), file=handle)
delay = float(os.environ.get('FAKE_ENGINE_DELAY') or 0)
if delay:
    time.sleep(delay)
marker = os.environ.get('FAKE_ENGINE_FAIL')
if marker and marker in ' '.join(args):
    sys.stderr.write('fake engine failure')
    sys.exit(1)
Path(out).write_bytes(b'RIFF' + bytes([32, 0, 0, 0]) + b'WEBPVP8 ' + bytes(16))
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
    for name in ('cwebp', 'magick'):
        path = bin_dir / name
        path.write_text(FAKE_ENGINE.replace('__PYTHON__', sys.executable),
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


def process_nice(pid):
    '''读取进程 nice 值（getpriority 系统调用，不依赖 ps）。'''
    if not hasattr(os, 'getpriority'):
        return None
    try:
        return os.getpriority(os.PRIO_PROCESS, pid)
    except OSError:
        return None


def webp_width(data):
    '''从简单 VP8 码流读取宽度；看不懂的结构返回 None。'''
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
        for name in ('FAKE_ENGINE_LOG', 'FAKE_ENGINE_FAIL', 'FAKE_ENGINE_DELAY'):
            env.pop(name, None)
        env.update(extra_env or {})
        return subprocess.run(['/bin/bash', str(SCRIPT), *args],
                              capture_output=True, text=True, env=env,
                              cwd=str(self.root), timeout=timeout, check=False)

    def test_help_documents_settings(self):
        result = self.run_script('--help')
        self.assertEqual(result.returncode, 0)
        for token in ('--dir', '--out', '--engine', '--quality', '--delete-source', '--nice'):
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
        proc.kill()
        stdout, stderr = proc.communicate(timeout=60)
        if seen is None:
            self.skipTest('本机不支持 getpriority，无法读取 nice 值')
        self.assertEqual(seen, 19, stdout + stderr)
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


if __name__ == '__main__':
    unittest.main()
