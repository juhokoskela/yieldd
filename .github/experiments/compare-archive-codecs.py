"""Time the pinned cache action's BSD tar commands on the same SwiftPM build."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


def contents(root):
    checksum = hashlib.sha256()
    count = 0
    file_mtimes = {}
    for path in sorted(root.rglob('*')):
        name = os.fsencode(path.relative_to(root))
        info = path.lstat()
        mode = info.st_mode
        checksum.update(len(name).to_bytes(4, 'big') + name + mode.to_bytes(4, 'big'))
        if path.is_symlink():
            target = os.fsencode(os.readlink(path))
            checksum.update(len(target).to_bytes(4, 'big') + target)
        elif path.is_file():
            file_mtimes[name] = info.st_mtime_ns
            digest = hashlib.sha256()
            with path.open('rb') as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    digest.update(block)
            checksum.update(digest.digest())
        elif not path.is_dir():
            raise ValueError(f'Unsupported entry {path}')
        count += 1
    return count, checksum.hexdigest(), file_mtimes


def timed(command, directory):
    start = time.monotonic()
    subprocess.run(command, cwd=directory, check=True)
    return round(time.monotonic() - start, 3)


def main():
    workspace = Path(os.environ['GITHUB_WORKSPACE'])
    relative = (Path(os.environ['PACKAGE']) / '.build').relative_to(workspace)
    reference = contents(workspace / relative)
    codecs = ('zstd', 'gzip', 'gzip', 'zstd')
    for index, codec in enumerate(codecs):
        with tempfile.TemporaryDirectory(dir=os.environ['RUNNER_TEMP']) as directory:
            trial = Path(directory)
            destination = trial / 'restore'
            destination.mkdir()
            (trial / 'manifest.txt').write_text(str(relative) + '\n')
            name = 'cache.tgz' if codec == 'gzip' else 'cache.tzst'
            pack = ['-z'] if codec == 'gzip' else ['--use-compress-program', 'zstdmt']
            unpack = ['-z'] if codec == 'gzip' else ['--use-compress-program', 'unzstd']
            save = timed(['/usr/bin/tar', '--posix', '-cf', name, '--exclude', name, '-P', '-C', workspace,
                          '--files-from', 'manifest.txt', *pack], trial)
            restore = timed(['/usr/bin/tar', '-xf', name, '-P', '-C', destination, *unpack], trial)
            result = contents(destination / relative)
            if result[:2] != reference[:2]:
                raise RuntimeError(f'{codec} changed the restored build')
            changed_mtimes = sum(reference[2][name] != value for name, value in result[2].items())
            print('CODEC_RESULT ' + json.dumps(dict(codec=codec, save_s=save, restore_s=restore,
                                                   archive_bytes=(trial / name).stat().st_size,
                                                   entries=result[0], sha256=result[1],
                                                   changed_file_mtimes=changed_mtimes)), flush=True)
            if index == len(codecs) - 1:
                # Run the normal checks using the final zstd extraction at the original path.
                source = workspace / relative
                preserved = trial / 'original'
                source.rename(preserved)
                try:
                    (destination / relative).rename(source)
                except OSError:
                    preserved.rename(source)
                    raise


if __name__ == '__main__':
    main()
