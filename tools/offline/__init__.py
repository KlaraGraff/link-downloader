"""核心离线测试。任何测试模块导入 app 之前，先把数据目录换成临时文件夹。"""
import sys
from testkit import ROOT, sandbox

if ROOT not in sys.path:
    sys.path.insert(0, ROOT)
from apple.shared.test_isolation import assert_runtime_isolated, install_test_isolation  # noqa: E402

install_test_isolation()        # Apple 版：HOME、XDG_* 也换成临时文件夹，指向真实数据就立刻失败
_TMP = sandbox()
assert_runtime_isolated()
