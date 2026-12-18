"""隔离构建两个桌面版本，检查复用、升级和签名失败时保留原应用。"""
import os
from pathlib import Path
import shutil
import subprocess
import sys

import pytest


@pytest.mark.skipif(sys.platform != "darwin", reason="需要 macOS 的签名工具")
def test_widget_upgrade_identity(tmp_path):
    source = Path(__file__).resolve().parents[1] / "macos-widget"
    widget = tmp_path / "项目 & 测试" / "macos-widget"
    widget.mkdir(parents=True)
    for name in ("build.sh", "gen_icon.swift", "install.py", "local_signing.py"):
        shutil.copy2(source / name, widget / name)
    (widget / "NativeAudioCapturer.swift").touch()
    main = widget / "TingjiWidget.swift"
    main.write_text('@main struct Widget { static func main() { print(1) } }')
    dest = tmp_path / "Applications"
    app = dest / "伢记.app"
    binary = app / "Contents/MacOS/TingjiWidget"

    def build(identity=None, *, success=True):
        env = dict(os.environ, HOME=str(tmp_path / "测试用户"), YAJI_INSTALL_DIR=str(dest))
        env.pop("YAJI_SIGN_IDENTITY", None)
        if identity:
            env["YAJI_SIGN_IDENTITY"] = identity
        result = subprocess.run(
            ["/bin/bash", widget / "build.sh"], env=env,
            capture_output=True, text=True, timeout=120,
        )
        assert (result.returncode == 0) == success, result.stdout + result.stderr
        subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
        return result.stdout + result.stderr

    # 仅在明确指定测试证书时调用钥匙串私钥。普通测试不创建或信任任何证书。
    signing_id = os.environ.get("YAJI_TEST_SIGN_IDENTITY")
    build(signing_id or "-")
    first = binary.read_bytes()
    inode = app.stat().st_ino
    (widget.parent / "live.js").write_text("// 仅更改网页")
    assert "桌面组件没有变化" in build(None if signing_id else "-")
    assert app.stat().st_ino == inode
    main.write_text('@main struct Widget { static func main() { print(2) } }')
    assert "钥匙串中没有可用的签名身份" in build("0" * 40, success=False)
    assert binary.read_bytes() == first
    assert app.stat().st_ino == inode
    if signing_id:
        assert "不能将固定签名降级" in build("-", success=False)
    # 第二次不再传证书，自动沿用已安装版本；固定签名会执行双向身份校验。
    build(None if signing_id else "-")
    assert binary.read_bytes() != first
    assert "桌面组件没有变化" in build(None if signing_id else "-")


@pytest.fixture
def signing(monkeypatch):
    monkeypatch.syspath_prepend(str(Path(__file__).resolve().parents[1] / "macos-widget"))
    import local_signing
    return local_signing


class FakeKeychain:
    def __init__(self):
        self.pem = None
        self.trusted = False
        self.created = 0
        self.attempts = 0
        self.cancel = False

    def certificate(self):
        return self.pem

    def create(self):
        import ssl
        self.created += 1
        self.pem = ssl.DER_cert_to_PEM_cert(os.urandom(32)).encode()
        return self.pem

    def usable(self, identity):
        return self.trusted

    def trust(self, pem):
        self.attempts += 1
        assert pem == self.pem
        if self.cancel:
            raise PermissionError("已取消")
        self.trusted = True


def test_two_accounts_reuse_separate_signatures_after_reinstall(tmp_path, signing):
    ids = set()
    for name in ("用户一", "用户二"):
        record = tmp_path / name
        keys = FakeKeychain()
        confirmations = []
        def install(previous):
            return signing.choose_identity(previous, None, record, keys, lambda: confirmations.append(1))
        first = install("-")
        assert len(first) == 40
        assert install(first) == install(None) == first
        assert keys.created == keys.attempts == len(confirmations) == 1
        assert b"PRIVATE" not in record.read_bytes()
        ids.add(first)
    assert len(ids) == 2


def test_cancelled_setup_resumes_without_new_key(tmp_path, signing):
    record = tmp_path / "签名"
    keys = FakeKeychain()
    def deny():
        raise PermissionError("已取消")
    with pytest.raises(PermissionError):
        signing.local_identity(record, keys, deny)
    assert keys.created == 0 and not record.exists()
    keys.cancel = True
    with pytest.raises(PermissionError):
        signing.local_identity(record, keys, lambda: None)
    keys.cancel = False
    signing.local_identity(record, keys, lambda: None)
    assert keys.attempts == 2 and keys.created == 1
    # 已经授权后又撤销信任，不得擅自恢复。
    keys.trusted = False
    with pytest.raises(signing.InstallError):
        signing.local_identity(record, keys, pytest.fail)
    assert keys.attempts == 2


def test_unknown_replaced_and_missing_certificates_never_auto_trusted(tmp_path, signing):
    record = tmp_path / "签名"
    keys = FakeKeychain()
    keys.create()
    with pytest.raises(signing.InstallError, match="同名"):
        signing.local_identity(record, keys, pytest.fail)
    assert keys.attempts == 0
    keys = FakeKeychain()
    signing.local_identity(record, keys, lambda: None)
    keys.pem = None
    with pytest.raises(signing.InstallError, match="丢失"):
        signing.local_identity(record, keys, pytest.fail)
    keys.create()
    with pytest.raises(signing.InstallError, match="更换"):
        signing.local_identity(record, keys, pytest.fail)
    with pytest.raises(signing.InstallError, match="降级"):
        signing.choose_identity(None, "-", record, keys, pytest.fail)
    assert keys.attempts == 1


@pytest.mark.skipif(sys.platform != "darwin", reason="需要 macOS 的 LibreSSL")
def test_key_import_has_no_export_or_global_trust(tmp_path, signing, monkeypatch):
    # 实际生成短生命周期的测试密钥，拦截所有钥匙串操作。
    original = signing.run
    calls = []
    def intercept(*args, **kwargs):
        if args[0] == signing.OPENSSL:
            return original(*args, **kwargs)
        assert args[0] == signing.SECURITY
        calls.append(args[1])
        if args[1] == "import":
            assert "-x" in args and "-A" not in args and args[2] == "/dev/stdin"
            assert args[args.index("-T") + 1] == "/usr/bin/codesign"
            assert b"PRIVATE KEY" in kwargs["stdin"]
        else:
            assert args[1] == "add-trusted-cert" and "-d" not in args
            assert args[args.index("-p") + 1] == "codeSign"
            assert b"PRIVATE KEY" not in Path(args[-1]).read_bytes()
        assert args[args.index("-k") + 1] == tmp_path / "Library/Keychains/login.keychain-db"
        return b""
    monkeypatch.setattr(signing, "run", intercept)
    keys = signing.Keychain(tmp_path)
    cert = keys.create()
    assert b"PRIVATE KEY" not in cert
    keys.trust(cert)
    assert calls == ["import", "add-trusted-cert"]


@pytest.fixture
def installer(signing):
    if sys.platform != "darwin":
        pytest.skip("需要 macOS 目录交换接口")
    import importlib.util
    spec = importlib.util.spec_from_file_location("yaji_installer", Path(signing.__file__).with_name("install.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.mark.parametrize("had_previous", [True, False])
def test_failure_restores_runtime_and_preserves_meeting(tmp_path, installer, had_previous):
    target, runtime, current = (tmp_path / n for n in ("伢记.app", "staging", "runtime"))
    runtime.mkdir()
    (runtime / installer.RUNTIME_MARKER).write_text("new")
    meeting = tmp_path / "data" / "record.wav"
    meeting.parent.mkdir()
    meeting.write_bytes(b"test audio")
    if had_previous:
        current.mkdir()
        (current / installer.RUNTIME_MARKER).write_text("old")
        target.mkdir()
        (target / "old").touch()
    with pytest.raises(OSError):
        installer.publish(tmp_path / "missing", target, runtime, current)
    assert current.exists() == target.exists() == had_previous
    if had_previous:
        assert (current / installer.RUNTIME_MARKER).read_text() == "old"
        assert (target / "old").exists()
    assert (runtime / installer.RUNTIME_MARKER).read_text() == "new"
    assert meeting.read_bytes() == b"test audio"


def test_busy_guard_does_not_stop_user_process(tmp_path, installer, monkeypatch):
    target = tmp_path / "伢记.app"
    for line in (str(target / installer.BINARY), f"{tmp_path}/runtime/python/bin/python3.11 -m uvicorn"):
        monkeypatch.setattr(installer, "run", lambda *args: line.encode())
        with pytest.raises(installer.InstallError, match="正在运行"):
            installer.check_idle(target, tmp_path, tmp_path)


def test_rejects_incompatible_designated_requirement(tmp_path, installer, monkeypatch):
    cert = "A" * 40
    old = (cert, "old-requirement", {})
    monkeypatch.setattr(installer, "inspect_app", lambda _: (cert, "new-requirement", {}))
    calls = []
    def fake_run(*args):
        calls.append(args)
        if "-R=new-requirement" in args:
            raise installer.InstallError("身份不兼容")
        return cert.encode()
    monkeypatch.setattr(installer, "run", fake_run)
    with pytest.raises(installer.InstallError, match="身份不兼容"):
        installer.sign_candidate(tmp_path / "new", tmp_path / "old", cert, old)
    assert calls[-2][-2:] == ("-R=old-requirement", tmp_path / "new")
    assert calls[-1][-2:] == ("-R=new-requirement", tmp_path / "old")


def test_rejects_installed_certificate_different_from_local_record(tmp_path, signing):
    record = tmp_path / "签名"
    keys = FakeKeychain()
    signing.local_identity(record, keys, lambda: None)
    with pytest.raises(signing.InstallError, match="不一致"):
        signing.choose_identity("0" * 40, None, record, keys, pytest.fail)
    assert keys.created == keys.attempts == 1


def test_portable_upgrade_keeps_original_data_and_settings(tmp_path, installer, monkeypatch):
    payload = tmp_path / "解包"
    support = tmp_path / "用户目录"
    legacy = tmp_path / "原有项目"
    target = tmp_path / installer.NAME
    template = payload / installer.NAME
    config = legacy / "config.yaml"
    recording = legacy / "data/会议/audio.wav"
    marker = Path(installer.RUNTIME_MARKER)
    for folder in (template / "Contents", target, support / "runtime", recording.parent):
        folder.mkdir(parents=True)
    (support / "runtime" / marker).write_text("old")
    for file in (marker, "python/bin/python3.11", "bin/ffmpeg", "bin/ffprobe", "app/main.py",
                 "static/index.html", "config.yaml.example"):
        path = payload / "runtime" / file
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("new")
    config.write_text("原配置")
    recording.write_bytes(b"original")
    monkeypatch.setattr(installer, "HERE", payload)
    monkeypatch.setattr(installer, "destination", lambda *_: target)
    monkeypatch.setattr(installer, "check_idle", lambda *_: None)
    monkeypatch.setattr(installer, "choose_identity", lambda *_: "test")
    monkeypatch.setattr(installer, "sign_candidate", lambda *_: None)
    def inspect(app):
        if app == target:
            return "-", "", {"TingjiProjectDir": str(legacy)}
        return "-", "", {"YajiStandalone": True}
    monkeypatch.setattr(installer, "inspect_app", inspect)
    installer.deploy(True, tmp_path, support)
    assert config.read_text() == "原配置" and recording.read_bytes() == b"original"
    assert (support / "runtime" / marker).read_text() == "new"
    assert installer.plistlib.loads((target / installer.PLIST).read_bytes())["TingjiProjectDir"] == str(legacy)
