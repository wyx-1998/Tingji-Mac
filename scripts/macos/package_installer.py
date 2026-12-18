"""在当前架构的 Mac 上构建独立安装器。打包阶段不创建证书、不安装、不启动用户应用。"""
import argparse
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile
import tomllib


ROOT = Path(__file__).resolve().parents[2]
WIDGET = ROOT / "macos-widget"
ARCH = platform.machine()
VERSION = tomllib.loads((ROOT / "pyproject.toml").read_text())["project"]["version"]


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def prepare_python(runtime):
    # 只取 uv 提供的独立解释器与标准库，不复制开发者虚拟环境、凭证或已有第三方包。
    python = Path(output("uv", "python", "find", "--managed-python", "--no-python-downloads",
                         "3.11")).resolve()
    base = python.parents[1]
    dest = runtime / "python"
    (dest / "bin").mkdir(parents=True)
    exe = dest / "bin/python3.11"
    shutil.copy2(python, exe)
    shutil.copytree(base / "lib", dest / "lib", symlinks=True,
                    ignore=shutil.ignore_patterns("site-packages", "__pycache__", "*.pyc", "test"))
    site = dest / "lib/python3.11/site-packages"
    # torch 与 torchaudio 必须使用配套版本；Intel 的最后一批可用轮子使用 NumPy 1.x。
    torch = "2.10.0" if ARCH == "arm64" else "2.2.2"
    run("uv", "pip", "install", "--no-config", "--no-sources", "--link-mode", "copy",
        "--python", str(python), "--target", site, "--index-url", "https://pypi.org/simple",
        "-r", ROOT / "pyproject.toml", f"torch=={torch}", f"torchaudio=={torch}",
        "modelscope>=1.15", "setuptools<81", "numpy<2" if ARCH == "x86_64" else "numpy>=1.26")
    # 命令行入口的 shebang 含打包机路径，独立版统一使用内置解释器的 -m 入口。
    if (site / "bin").exists():
        shutil.rmtree(site / "bin")
    for path in dest.rglob("*"):
        if path.is_symlink() and (path.readlink().is_absolute() or not path.resolve().is_relative_to(dest)):
            raise RuntimeError(f"运行时包含外部链接 {path.relative_to(dest)}")
    return exe


def wheel_minimum(runtime):
    # 一个 wheel 可能同时声明多个兼容标签。先取每个依赖的最低版本，再取整个包的上限。
    minimum = (13, 0)
    for wheel in (runtime / "python/lib/python3.11/site-packages").glob("*.dist-info/WHEEL"):
        versions = [(int(major), int(minor)) for major, minor, arch in re.findall(
            r"macosx_(\d+)_(\d+)_(arm64|x86_64|universal2)", wheel.read_text())
            if arch in (ARCH, "universal2")]
        if versions:
            minimum = max(minimum, min(versions))
    return minimum


def copy_audio_tools(runtime, directory):
    """复制可移植工具，也支持收集 Homebrew 工具的动态库并改为同目录加载。"""
    dest = runtime / "bin"
    dest.mkdir()
    sources = {}
    queue = []
    for name in ("ffmpeg", "ffprobe"):
        path = directory / name if directory else shutil.which(name)
        if not path or not Path(path).is_file():
            raise RuntimeError(f"缺少 {name}，请安装 FFmpeg 或指定 --ffmpeg-dir。")
        queue.append(Path(path))
    minimum = (13, 0)
    for src in queue:
        name = src.name
        if name in sources:
            if sources[name] != src.resolve():
                raise RuntimeError(f"不同依赖库重名 {name}，请使用独立静态版 FFmpeg。")
            continue
        sources[name] = src.resolve()
        binary = dest / name
        shutil.copy2(src, binary)
        binary.chmod(0o755)
        if ARCH not in output("/usr/bin/lipo", "-archs", binary).split():
            raise RuntimeError(f"{name} 不支持 {ARCH}")
        for major, minor in re.findall(r"minos (\d+)\.(\d+)", output("otool", "-l", binary)):
            minimum = max(minimum, (int(major), int(minor)))
        edits = []
        if name.endswith(".dylib"):
            edits += ["-id", "@loader_path/" + name]
        for line in output("otool", "-L", src).splitlines()[1:]:
            dep = line.strip().split(" (compatibility")[0]
            if dep.startswith(("/System/", "/usr/lib/")):
                continue
            if dep.startswith("@loader_path/"):
                queue.append(src.parent / dep.removeprefix("@loader_path/"))
                continue
            if not dep.startswith("/"):
                raise RuntimeError(f"无法定位 {dep}，请使用独立静态版 FFmpeg。")
            if Path(dep).resolve() != src.resolve():
                queue.append(Path(dep))
                edits += ["-change", dep, "@loader_path/" + Path(dep).name]
        if edits:
            run("/usr/bin/install_name_tool", *edits, binary)
        run("/usr/bin/codesign", "--force", "--sign", "-", binary)
        # 将本地工具随附的许可证与发行信息一并保留。
        package = src.resolve().parents[1]
        if package.parent.parent.name == "Cellar":
            notices = runtime / "licenses" / package.parent.name
            notices.mkdir(parents=True, exist_ok=True)
            for notice in package.iterdir():
                if notice.is_file() and notice.name.startswith(("LICENSE", "COPYING", "NOTICE")):
                    shutil.copy2(notice, notices)
    for binary in dest.iterdir():
        for line in output("otool", "-L", binary).splitlines()[1:]:
            if not line.strip().startswith(("/System/", "/usr/lib/", "@loader_path/")):
                raise RuntimeError(f"残留外部动态库引用 {line}")
    return minimum


def smoke(runtime, exe, temp):
    # 使用空数据目录、干净的 PATH 和独立解释器，禁止读取开发机的模型或服务配置。
    home = temp / "临时用户"
    home.mkdir()
    env = {"HOME": str(home), "PATH": f"{runtime}/bin:/usr/bin:/bin:/usr/sbin:/sbin",
           "OMP_NUM_THREADS": "1", "NUMBA_NUM_THREADS": "1", "NUMBA_THREADING_LAYER": "workqueue",
           "OPENBLAS_NUM_THREADS": "1", "HF_HUB_OFFLINE": "1", "TMPDIR": str(home)}
    code = """
import sys, asyncio
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import torch, torchaudio, funasr, fastapi, uvicorn, modelscope, openai, docx
from app import main, audio, mcp_server
assert Path(sys.prefix).resolve() == Path(sys.argv[1]) / 'python'
assert main.STATIC_DIR.joinpath('live.html').is_file()
assert asyncio.run(main.get_mcp_settings())['python_path'] == sys.executable
audio.ensure_ffmpeg()
audio.convert_to_wav('short.wav', 'check.wav')
assert 900 <= audio.get_duration_ms('check.wav') <= 1100
print('独立运行环境检查通过', sys.version.split()[0], torch.__version__, funasr.__version__)
"""
    run(runtime / "bin/ffmpeg", "-v", "error", "-f", "lavfi", "-i",
        "anullsrc=r=16000:cl=mono", "-t", "1", "short.wav", cwd=home, env=env)
    run(exe, "-I", "-B", "-c", code, runtime, cwd=home, env=env, timeout=150)
    request = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}'
    reply = run(exe, "-B", "-m", "app.mcp_server", cwd=runtime, env=env, text=True,
                input=request + "\n", capture_output=True, timeout=30)
    if '"yaji-meeting"' not in reply.stdout:
        raise RuntimeError("MCP 初始化失败。")


def build(temp, ffmpeg_dir, out):
    payload = temp / "payload"
    runtime = payload / "runtime"
    runtime.mkdir(parents=True)
    print("正在准备 Python 和转写依赖", flush=True)
    exe = prepare_python(runtime)
    minimum = max(wheel_minimum(runtime), copy_audio_tools(runtime, ffmpeg_dir))
    for folder, extensions in (("app", (".py",)), ("static", (".css", ".js", ".html"))):
        (runtime / folder).mkdir()
        for source in (ROOT / folder).iterdir():
            if source.suffix in extensions and source.is_file() and not source.is_symlink():
                shutil.copy2(source, runtime / folder / source.name)
    for filename in ("config.yaml.example", "LICENSE"):
        shutil.copy2(ROOT / filename, runtime)
    (runtime / ".yaji-runtime").write_text(VERSION)
    smoke(runtime, exe, temp)
    native = temp / "macos-widget"
    native.mkdir()
    for name in ("build.sh", "TingjiWidget.swift", "gen_icon.swift", "NativeAudioCapturer.swift"):
        shutil.copy2(WIDGET / name, native)
    run("/bin/bash", native / "build.sh", "--portable-template")
    run("/usr/bin/ditto", native / "build/伢记.app", payload / "伢记.app")
    for name in ("install.py", "local_signing.py"):
        shutil.copy2(WIDGET / name, payload / name)

    installer = temp / "安装伢记.app"
    contents = installer / "Contents"
    resources = contents / "Resources"
    resources.mkdir(parents=True)
    (contents / "MacOS").mkdir()
    shutil.copy2(payload / "伢记.app/Contents/Resources/AppIcon.icns", resources)
    info = dict(CFBundleIdentifier="local.yaji.meeting.installer", CFBundleExecutable="InstallYaji",
                CFBundleName="安装伢记", CFBundleIconFile="AppIcon", CFBundlePackageType="APPL",
                CFBundleVersion=VERSION, CFBundleShortVersionString=VERSION,
                LSMinimumSystemVersion=".".join(map(str, minimum)))
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    run("swiftc", "-O", "-target", f"{ARCH}-apple-macos13.0", "-framework", "AppKit",
        WIDGET / "Installer.swift", "-o", contents / "MacOS/InstallYaji")
    print("正在封装安装器", flush=True)
    run("/usr/bin/ditto", "-c", "-k", "--norsrc", "--zlibCompressionLevel", "1",
        payload, resources / "payload.zip")
    run("/usr/bin/codesign", "--force", "--sign", "-", installer)
    run("/usr/bin/codesign", "--verify", "--strict", installer)
    archive = f"YajiMeeting-Setup-{VERSION}-macOS-{ARCH}.zip"
    run("/usr/bin/ditto", "-c", "-k", "--keepParent", "--zlibCompressionLevel", "0",
        installer, temp / archive)
    (temp / archive).replace(out / archive)
    print(f"最低系统版本 macOS {info['LSMinimumSystemVersion']}，当前架构 {ARCH}")
    print(out / archive)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ffmpeg-dir", type=Path, help="包含 ffmpeg 和 ffprobe 的目录")
    args = parser.parse_args()
    dest = ROOT / "dist/installer"
    dest.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=dest) as tmp:
        build(Path(tmp), args.ffmpeg_dir, dest)
