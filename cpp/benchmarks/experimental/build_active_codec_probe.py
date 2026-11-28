#!/usr/bin/env python3
"""Compile the production codec selector and frozen page-statistics body in a CPU probe."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import urllib.request

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--sdk', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
repo = Path(__file__).resolve().parents[3]
a.output.mkdir(exist_ok=False)
source = repo / 'cpp/src/io/parquet/reader_impl_chunking_utils.cu'
frozen = subprocess.check_output(['git', '-C', str(repo), 'show',
    '5a2cad06ba5ef1b77a5cc3f1fc61fc0cee5bf57c:cpp/src/io/parquet/reader_impl_chunking_utils.cu'], text=True)

def body(text):
    start = text.index('void codec_stats::add_pages(')
    end = text.index('\nCUDF_HOST_DEVICE ', start)
    return text[start:end]

assert body(frozen) == body(source.read_text())
unit = a.output / 'production_add_pages.cu'
unit.write_text('#include "io/parquet/reader_impl_chunking_utils.cuh"\n'
                'namespace cudf::io::parquet::detail {\n' + body(frozen) + '\n}\n')
header = repo / 'cpp/src/io/parquet/reader_impl_chunking_utils.cuh'
mutation = a.output / 'mutation/io/parquet/reader_impl_chunking_utils.cuh'
mutation.parent.mkdir(parents=True)
text = header.read_text()
old = 'return {codecs.data(), static_cast<std::size_t>(end - codecs.begin())};'
assert text.count(old) == 1
mutation.write_text(text.replace(old, 'return codecs;'))
archive = a.output / 'thread-pool.tar.gz'
with urllib.request.urlopen('https://codeload.github.com/bshoshany/thread-pool/tar.gz/097aa718f25d44315cadb80b407144ad455ee4f9', timeout=60) as response:
    archive.write_bytes(response.read())
assert hashlib.sha256(archive.read_bytes()).hexdigest() == '8e54280b4d9af3e4d2fd3dfa3f8d1198fc1c3a572d6f22c5eaf1abe38f2db0a8'
with tarfile.open(archive) as tar:
    for entry in tar.getmembers():
        assert not entry.name.startswith('/') and '..' not in Path(entry.name).parts
    tar.extractall(a.output/'dependencies')
thread_pool, = (a.output/'dependencies').glob('thread-pool-*')
include = [thread_pool/'include', repo/'cpp/src', repo/'cpp/src/io/parquet', a.sdk/'include', repo/'cpp/include',
           a.sdk/'CCCL/libcudacxx/include', a.sdk/'CCCL/thrust', a.sdk/'CCCL/cub',
           a.sdk/'rmm/cpp/include', a.sdk/'nvtx3/c/include',
           a.sdk/'rapids_logger/include', a.sdk/'spdlog/include']
base = ['/usr/local/cuda-13.1/bin/nvcc', '-std=c++20', '-O3', '-DNDEBUG',
        '--extended-lambda', '--expt-relaxed-constexpr', '--default-stream', 'per-thread',
        '-DCUDA_API_PER_THREAD_DEFAULT_STREAM=1', '-DCUDF_USE_PER_THREAD_DEFAULT_STREAM=1',
        '-arch=sm_120', '-ccbin', 'g++-12']
commands = []
for label in ('candidate', 'mutation'):
    command = base + (['-I'+str(a.output/'mutation')] if label == 'mutation' else [])
    command += ['-I'+str(path) for path in include]
    command += [str(Path(__file__).with_name('active_codec_probe.cu')), str(unit),
                '-L'+str(a.sdk/'lib'), '-lcudf', '-Xlinker', '-rpath', '-Xlinker', str(a.sdk/'lib'),
                '-o', str(a.output/(label+'.bin'))]
    commands.append(command)
    with (a.output/(label+'-build.log')).open('w') as log:
        subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=240)
    with (a.output/(label+'-results.jsonl')).open('w') as log:
        result = subprocess.run(['numactl','--physcpubind=0',str(a.output/(label+'.bin'))],
                                stdout=log, stderr=subprocess.STDOUT, timeout=120)
    if label == 'candidate':
        assert result.returncode == 0
    else:
        assert result.returncode != 0
        assert 'active codec count' in (a.output/(label+'-results.jsonl')).read_text()
manifest = {'revision':subprocess.check_output(['git','-C',str(repo),'rev-parse','HEAD'],text=True).strip(),
            'commands':commands, 'mutation_rejected':True,
            'scope':'CPU component statistics and selector only; not a full reader correctness or query performance test',
            'files':{str(path):hashlib.sha256(path.read_bytes()).hexdigest()
                     for path in (source,header,unit,a.output/'candidate.bin')}}
(a.output/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
print(json.dumps(manifest))
