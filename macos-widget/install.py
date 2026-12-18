"""源码构建和独立安装包共用的 macOS 安装入口。不会退出应用或终止录音。"""
from __future__ import annotations

import ctypes
import fcntl
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from local_signing import InstallError, Keychain, atomic_text, choose_identity, run

BUNDLE_ID = "local.yaji.meeting"
NAME = "伢记.app"
CODESIGN = "/usr/bin/codesign"
BINARY = Path("Contents/MacOS/TingjiWidget")
PLIST = Path("Contents/Info.plist")
RUNTIME_MARKER = ".yaji-runtime"


def inspect_app(app):
    """校验程序、标识与实际证书，不能只看应用名或 Info.plist。"""
    if app.is_symlink() or not (app / BINARY).is_file():
        raise InstallError("安装目录中的伢记不是预期的应用，已保留原文件。")
    run(CODESIGN, "--verify", "--strict", "--deep", f'-R=identifier "{BUNDLE_ID}"', app)
    info = plistlib.loads((app / PLIST).read_bytes())
    if info["CFBundleIdentifier"] != BUNDLE_ID or info["CFBundleExecutable"] != BINARY.name:
        raise InstallError("应用标识不匹配。")
    with tempfile.TemporaryDirectory() as folder:
        prefix = Path(folder) / "cert-"
        display = subprocess.run(
            [CODESIGN, "-dv", "-r-", f"--extract-certificates={prefix}", app],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=True, text=True,
        ).stdout
        cert = prefix.with_name("cert-0")
        if cert.is_file():
            signer = hashlib.sha1(cert.read_bytes()).hexdigest().upper()
        elif "Signature=adhoc" in display.splitlines():
            signer = "-"
        else:
            raise InstallError("无法识别原签名。")
    dr = next((line.partition("designated => ")[2] for line in display.splitlines()
               if "designated => " in line), "")
    if signer != "-" and (not dr or "cdhash" in dr):
        raise InstallError("签名身份仍绑定到单个版本，已保留原应用。")
    return signer, dr, info


def sign_candidate(candidate, target, identity, old):
    if identity != "-":
        available = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning")
        if identity.encode() not in available.split():
            raise InstallError("钥匙串中没有可用的签名身份，请检查证书与私钥。")
    run(CODESIGN, "--force", "--sign", identity, candidate)
    signer, dr, _ = inspect_app(candidate)
    if signer != identity:
        raise InstallError("签名证书与预期不一致。")
    if old and old[0] != "-":
        # 双向核对系统用于识别同一应用的指定要求，禁止静默换身份。
        run(CODESIGN, "--verify", "--strict", "-R=" + old[1], candidate)
        run(CODESIGN, "--verify", "--strict", "-R=" + dr, target)


def swap(source, dest):
    """同卷交换完整目录，旧版保留在暂存位置，直至两个组件都已就位。"""
    if not dest.exists():
        source.rename(dest)
        return
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    if rename(os.fsencode(source), os.fsencode(dest), 2):  # macOS RENAME_SWAP
        raise OSError(ctypes.get_errno(), "无法替换伢记，请检查目标目录权限")


def check_runtime_dir(current):
    if current.is_symlink() or (current.exists() and not (current / RUNTIME_MARKER).is_file()):
        raise InstallError("运行环境目录中有未知文件，已停止安装。")


def publish(candidate, target, runtime, current):
    had_runtime = current.exists()
    if runtime:
        check_runtime_dir(current)
        swap(runtime, current)
    try:
        swap(candidate, target)
    except BaseException:
        if runtime:
            if had_runtime:
                swap(runtime, current)
            else:
                current.rename(runtime)
        raise


def stamp(widget, app):
    inputs = hashlib.sha256()
    for item in (os.uname().machine, str(widget.parent)):
        inputs.update(item.encode())
    for name in ("build.sh", "TingjiWidget.swift", "NativeAudioCapturer.swift", "gen_icon.swift"):
        inputs.update((widget / name).read_bytes())
    return inputs.hexdigest() + " " + hashlib.sha256((app / BINARY).read_bytes()).hexdigest()


def check_idle(target, support, data):
    # 不向现有进程发送信号。独立版还要防止替换运行中的后台解释器。
    processes = run("/bin/ps", "-axww", "-o", "command=").decode(errors="replace").splitlines()
    if any(line.strip().startswith(str(target / BINARY)) for line in processes):
        raise InstallError("伢记正在运行。请在录音和整理完成后退出桌面组件，再安装更新。")
    if any(str(support / "runtime/python/") in line and "uvicorn" in line for line in processes):
        raise InstallError("伢记后台服务正在运行。请等处理完成后从菜单退出并停止服务。")
    pidfile = data / "logs/tingji.pid"
    if pidfile.is_file():
        pid = pidfile.read_text().strip()
        if pid.isdigit() and int(pid) > 1:
            proc = subprocess.run(["/bin/ps", "-p", pid, "-o", "command="], capture_output=True)
            if b"uvicorn" in proc.stdout and b"app.main" in proc.stdout:
                raise InstallError("正在使用原后台服务，请等处理完成后从伢记菜单退出并停止服务。")


def destination(home, portable):
    if not portable and os.getenv("YAJI_INSTALL_DIR"):
        return Path(os.environ["YAJI_INSTALL_DIR"]).resolve() / NAME
    personal = home / "Applications" / NAME
    system = Path("/Applications") / NAME
    if personal.exists():
        return personal
    if system.exists() and system.lstat().st_uid == os.getuid():
        return system
    if not portable and not system.exists() and os.access(system.parent, os.W_OK):
        return system
    return personal


def confirm_local():
    print("将为当前用户生成本机代码签名证书。私钥保存在登录钥匙串，仅申请代码签名信任。")
    if not sys.stdin.isatty() or input("是否继续？[y/N] ").strip().lower() not in ("y", "yes"):
        raise InstallError("已取消。可在终端重新安装或指定已有的 YAJI_SIGN_IDENTITY。")


def deploy(portable, home, support):
    target = destination(home, portable)
    if target == HERE / "build" / NAME or target.is_symlink() or (HERE / "build").is_symlink():
        raise InstallError("请检查安装目录，不能指向构建目录或符号链接。")
    old = inspect_app(target) if target.exists() else None
    data = support if portable else HERE.parent
    if portable and old and old[2].get("TingjiProjectDir"):
        # 兼容源码版原地升级。沿用原来的数据位置，不搬动会议、模型、密钥或配置。
        data = Path(old[2]["TingjiProjectDir"])
        if not data.is_absolute() or not data.is_dir() or data.stat().st_uid != os.getuid():
            raise InstallError("原数据目录无法访问，请先确认原版伢记的数据位置。")
    previous = old[0] if old else None
    requested = None if portable else os.getenv("YAJI_SIGN_IDENTITY")
    cache = HERE / "build" / "installed.sha256"
    if not portable and old and (requested or previous).upper() == previous and (
        previous != "-" or requested == "-"
    ):
        if cache.is_file() and cache.read_text().strip() == stamp(HERE, target):
            print("桌面组件没有变化，保留现有应用与签名。")
            return
    check_idle(target, support, data)
    if portable:
        check_runtime_dir(support / "runtime")
        template = HERE / NAME
        runtime = HERE / "runtime"
        for rel in (RUNTIME_MARKER, "python/bin/python3.11", "bin/ffmpeg", "bin/ffprobe",
                    "app/main.py", "static/index.html", "config.yaml.example"):
            if not (runtime / rel).is_file():
                raise InstallError(f"安装包缺少 {rel}，请重新获取完整安装包。")
    else:
        run("/bin/bash", HERE / "build.sh", "--source-template")
        template = HERE / "build" / NAME
        runtime = None
    _, _, info = inspect_app(template)
    if bool(info.get("YajiStandalone")) != portable:
        raise InstallError("安装包类型不匹配。")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent, prefix=".yaji-install-") as temp:
        candidate = Path(temp) / NAME
        run("/usr/bin/ditto", template, candidate)
        if portable:
            info["TingjiProjectDir"] = str(data)
            (candidate / PLIST).write_bytes(plistlib.dumps(info))
        check_idle(target, support, data)
        # 独立安装器已通过原生确认框征得许可，源码安装由终端询问。
        identity = choose_identity(previous, requested, support / "signing.json",
                                   Keychain(home), (lambda: None) if portable else confirm_local)
        sign_candidate(candidate, target, identity, old)
        check_idle(target, support, data)
        if target.is_symlink() or (inspect_app(target) if target.exists() else None) != old:
            raise InstallError("安装期间目标应用已变化，请重试。")
        publish(candidate, target, runtime, support / "runtime")
    if not portable:
        atomic_text(cache, stamp(HERE, target) + "\n")
    print(target)


def main():
    if sys.argv[1:] not in (["--bundle"], ["--source"]):
        raise InstallError("请从安装器或 macos-widget/build.sh 启动。")
    if sys.platform != "darwin" or os.getuid() == 0:
        raise InstallError("请以当前 Mac 登录用户运行安装器，不要使用 sudo。")
    home = Path.home()
    support = home / "Library/Application Support/YajiMeeting"
    support.mkdir(mode=0o700, parents=True, exist_ok=True)
    if support.is_symlink() or support.stat().st_uid != os.getuid():
        raise InstallError("请核对伢记用户目录权限。")
    with (support / ".install.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise InstallError("另一个安装进程正在运行。") from None
        deploy(sys.argv[1] == "--bundle", home, support)


if __name__ == "__main__":
    try:
        main()
    except (InstallError, OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"安装中止。{error}")
