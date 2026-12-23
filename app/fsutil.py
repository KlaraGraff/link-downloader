"""共用的文件写入和整文件校验。写之前的权限、锁和出错处理由调用方负责。"""
import hashlib
import json
import os
import tempfile
from contextlib import contextmanager


@contextmanager
def atomic_writer(path, *, binary=False, unique=False):
    """同目录写完再替换。设置等用独立临时文件并回收，其余保留原来的 .tmp 路径和失败处理。"""
    mode, encoding = ('wb', None) if binary else ('w', 'utf-8')
    if unique:
        f = tempfile.NamedTemporaryFile(mode, encoding=encoding, dir=os.path.dirname(path), delete=False)
    else:
        f = open(os.fspath(path) + '.tmp', mode, encoding=encoding)
    try:
        with f:
            yield f
        os.replace(f.name, path)
    finally:
        if unique and os.path.exists(f.name):
            os.remove(f.name)


def write_json(path, data, *, unique=False, **options):
    with atomic_writer(path, unique=unique) as f:
        json.dump(data, f, **options)


def clean_text(value):
    """网站有时把表情切成半个，这种字符写不进文件、数据库，也不能当文件名。只去掉半个的，完整的表情照旧。"""
    if isinstance(value, str):
        try:
            value.encode('utf-8')
            return value
        except UnicodeEncodeError:
            return value.encode('utf-16-le', 'surrogatepass').decode('utf-16-le', 'ignore')
    if isinstance(value, dict):
        return {clean_text(k): clean_text(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return type(value)(map(clean_text, value))
    return value


def sha256(path, block_size=1024 * 1024):
    with open(path, 'rb') as f:
        h = hashlib.sha256()
        while chunk := f.read(block_size):
            h.update(chunk)
        return h.hexdigest()
