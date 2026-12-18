"""伢记的用户级代码签名。私钥只经内存和管道导入，不随应用分发。"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import tempfile
import time


LABEL = "Yaji Meeting Local Signing"
SECURITY = "/usr/bin/security"
OPENSSL = "/usr/bin/openssl"


class InstallError(Exception):
    pass


def run(*args, stdin=None, missing_ok=False):
    # 不回显参数、标准输入或标准输出，避免密钥或用户信息进入安装日志。
    result = subprocess.run(args, input=stdin, capture_output=True)
    if missing_ok and result.returncode == 44:  # errSecItemNotFound
        return b""
    if result.returncode:
        detail = "" if stdin is not None else result.stderr.decode(errors="replace").strip()[-400:]
        raise InstallError(f"{Path(args[0]).name} 失败（{result.returncode}） {detail}")
    return result.stdout


def fingerprints(pem):
    raw = ssl.PEM_cert_to_DER_cert(pem.decode("ascii"))
    # codesign 使用 SHA-1 选择证书，同时校验本机存档的 SHA-256。
    return hashlib.sha1(raw).hexdigest().upper(), hashlib.sha256(raw).hexdigest()


def atomic_text(path, value):
    fd, temp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            out.write(value)
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)


class Keychain:
    """仅操作当前用户的登录钥匙串。信任范围限定为代码签名。"""

    def __init__(self, home):
        self.path = home / "Library/Keychains/login.keychain-db"

    def certificate(self):
        if not self.path.is_file():
            raise InstallError("无法访问登录钥匙串，请先登录当前 Mac 用户并解锁钥匙串。")
        pem = run(SECURITY, "find-certificate", "-a", "-c", LABEL, "-p", self.path,
                  missing_ok=True)
        if not pem.strip():
            return None
        if pem.count(b"BEGIN CERTIFICATE") != 1:
            raise InstallError("发现多张伢记证书，请在钥匙串访问中核对。未改动证书。")
        return pem.strip() + b"\n"

    def usable(self, fingerprint):
        result = run(SECURITY, "find-identity", "-v", "-p", "codesigning", self.path)
        return fingerprint.encode() in result.split()

    def create(self):
        # 临时目录只存公钥证书。-x 禁止导出私钥，-T 仅预授权系统 codesign。
        with tempfile.TemporaryDirectory() as tmp:
            cert = Path(tmp) / "public.pem"
            private = run(
                OPENSSL, "req", "-batch", "-newkey", "rsa:3072", "-x509", "-sha256",
                "-nodes", "-days", "3650", "-subj", f"/CN={LABEL}",
                "-addext", "basicConstraints=critical,CA:FALSE",
                "-addext", "keyUsage=critical,digitalSignature",
                "-addext", "extendedKeyUsage=critical,codeSigning",
                "-keyout", "/dev/stdout", "-out", cert,
            )
            pem = cert.read_bytes()
            if b"PRIVATE KEY" not in private or b"PRIVATE KEY" in pem:
                raise InstallError("本机密钥生成失败。")
            run(SECURITY, "import", "/dev/stdin", "-k", self.path, "-x", "-T",
                "/usr/bin/codesign", "-f", "pemseq", stdin=pem + private)
            return pem

    def trust(self, pem):
        with tempfile.TemporaryDirectory() as tmp:
            cert = Path(tmp) / "public.pem"
            cert.write_bytes(pem)
            # 不传 -d，不添加系统级信任。系统会显示独立的授权确认框。
            run(SECURITY, "add-trusted-cert", "-r", "trustRoot", "-p", "codeSign",
                "-k", self.path, cert)


def check_record(record, pem):
    state = json.loads(record.read_text(encoding="utf-8"))
    if not isinstance(state, dict) or not isinstance(state.get("pending"), bool):
        raise InstallError("本机签名记录不完整，请检查签名配置。")
    if not pem or fingerprints(pem)[1] != state.get("sha256"):
        raise InstallError("本机签名证书丢失或已更换。请检查登录钥匙串，原应用已保留。")
    return state


def local_identity(record, keychain, confirm):
    """重装仍用同一证书。取消系统授权后，仅对上次生成的证书继续配置。"""
    pem = keychain.certificate()
    if record.exists():
        state = check_record(record, pem)
    else:
        if pem is not None:
            # 不能仅凭可重复的证书名称授予信任，尤其不能为同名外来证书自动授权。
            raise InstallError("钥匙串已有同名证书，但缺少本机记录。请核对证书指纹。")
        confirm()
        pem = keychain.create()
        state = {"sha256": fingerprints(pem)[1], "pending": True}
        atomic_text(record, json.dumps(state))
        check_record(record, keychain.certificate())
        confirm = None  # 本轮已在生成密钥之前确认过
    identity, digest = fingerprints(pem)
    if state["pending"]:
        if not keychain.usable(identity):
            if confirm:
                confirm()
            keychain.trust(pem)
            for _ in range(10):
                if keychain.usable(identity):
                    break
                time.sleep(.2)
        if keychain.usable(identity):
            atomic_text(record, json.dumps({"sha256": digest, "pending": False}))
    if not keychain.usable(identity):
        raise InstallError("伢记证书或私钥不可用，请检查钥匙串及代码签名信任设置。")
    return identity


def choose_identity(previous, requested, record, keychain, confirm):
    """显式选择、已安装的签名、首次本机签名。绝不把签名故障降级成临时签名。"""
    if requested:
        identity = requested.upper()
        if identity == "-" and (previous not in (None, "-") or record.exists()):
            raise InstallError("不能将固定签名降级为临时签名。")
        if identity != "-" and not re.fullmatch(r"[0-9A-F]{40}", identity):
            raise InstallError("YAJI_SIGN_IDENTITY 需填写签名证书的 40 位 SHA-1 指纹。")
        return identity
    if previous and previous != "-":
        if record.exists():
            pem = keychain.certificate()
            check_record(record, pem)
            if fingerprints(pem)[0] != previous:
                raise InstallError("已安装的应用与本机签名记录不一致，请核对安装来源。")
        return previous
    return local_identity(record, keychain, confirm)
