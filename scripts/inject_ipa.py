#!/usr/bin/env python3
"""向已解密的 Telegram iOS .ipa 注入 TelegramZhiYao.dylib，并重签（ad-hoc，保留 entitlements）。

用法:
    python3 scripts/inject_ipa.py <input.ipa> <TelegramZhiYao.dylib> <output.ipa>

依赖:
    - insert_dylib（PATH 中，或环境变量 INSERT_DYLIB 指向可执行文件）
    - ldid（推荐，导出/保留 entitlements 并重签）；没有 ldid 时退回 macOS 自带的 codesign

说明:
    - 只适用于未加密（已解密）的 IPA；App Store 直接下载的加密 IPA 无法被 dyld 注入。
    - 注入路径为 @executable_path/Frameworks/<dylib 文件名>（即 TelegramZhiYao.dylib）。
    - 注入后移除旧签名（insert_dylib --strip-codesig），再用原 entitlements 做 ad-hoc 重签。
"""

import glob
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile


def log(msg: str) -> None:
    print(f"[inject] {msg}", flush=True)


def run(cmd, **kwargs):
    log("+ " + " ".join(str(c) for c in cmd))
    return subprocess.run(cmd, check=True, **kwargs)


def find_tool(name: str, env_key: str = "") -> str:
    if env_key and os.environ.get(env_key):
        path = os.environ[env_key]
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
        raise SystemExit(f"环境变量 {env_key}={path!r} 不是可执行文件")
    path = shutil.which(name)
    if not path:
        raise SystemExit(f"未找到工具 {name}，请先安装并加入 PATH")
    return path


def extract_ipa(ipa_path: str, workdir: str) -> None:
    unzip = shutil.which("unzip")
    if unzip:
        run([unzip, "-q", "-o", ipa_path, "-d", workdir])
    else:
        with zipfile.ZipFile(ipa_path) as zf:
            zf.extractall(workdir)


def zip_dir(workdir: str, out_path: str) -> None:
    out_path = os.path.abspath(out_path)
    if os.path.exists(out_path):
        os.remove(out_path)
    zip_bin = shutil.which("zip")
    if zip_bin:
        run([zip_bin, "-qry", "-X", out_path, "Payload"], cwd=workdir)
    else:
        with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED) as zf:
            for root, _dirs, files in os.walk(os.path.join(workdir, "Payload")):
                for name in files:
                    full = os.path.join(root, name)
                    arc = os.path.relpath(full, workdir)
                    zf.write(full, arc)


def export_entitlements(exe_path: str, out_path: str) -> bool:
    """导出主二进制自带的 entitlements；失败返回 False。"""
    ldid = shutil.which("ldid")
    if ldid:
        res = subprocess.run([ldid, "-e", exe_path], capture_output=True)
        if res.returncode == 0 and res.stdout.strip():
            with open(out_path, "wb") as f:
                f.write(res.stdout)
            log(f"entitlements exported via ldid ({len(res.stdout)} bytes)")
            return True

    codesign = shutil.which("codesign")
    if codesign:
        res = subprocess.run(
            [codesign, "-d", "--entitlements", ":-", exe_path],
            capture_output=True,
        )
        blob = (res.stdout or b"") + (res.stderr or b"")
        start = blob.find(b"<?xml")
        end = blob.find(b"</plist>")
        if start != -1 and end != -1:
            data = blob[start:end + len(b"</plist>")] + b"\n"
            with open(out_path, "wb") as f:
                f.write(data)
            log(f"entitlements exported via codesign ({len(data)} bytes)")
            return True

    log("未导出到 entitlements（原二进制可能没有），将做无 entitlements 的 ad-hoc 签名")
    return False


def sign_binary(path: str, ent_path: str = "") -> None:
    ldid = shutil.which("ldid")
    if ldid:
        if ent_path:
            run([ldid, f"-S{ent_path}", path])
        else:
            run([ldid, "-S", path])
        return

    codesign = shutil.which("codesign")
    if not codesign:
        raise SystemExit("没有 ldid 也没有 codesign，无法重签")
    cmd = [codesign, "--force", "--sign", "-"]
    if ent_path:
        cmd += ["--entitlements", ent_path]
    cmd.append(path)
    run(cmd)


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__)
        return 2

    ipa_in, dylib_in, ipa_out = sys.argv[1], sys.argv[2], sys.argv[3]
    for p in (ipa_in, dylib_in):
        if not os.path.isfile(p):
            raise SystemExit(f"文件不存在: {p}")

    insert_dylib = find_tool("insert_dylib", "INSERT_DYLIB")
    dylib_name = os.path.basename(dylib_in)
    load_path = f"@executable_path/Frameworks/{dylib_name}"

    workdir = tempfile.mkdtemp(prefix="tg_inject_")
    try:
        log(f"解压 {ipa_in} -> {workdir}")
        extract_ipa(ipa_in, workdir)

        apps = glob.glob(os.path.join(workdir, "Payload", "*.app"))
        if len(apps) != 1:
            raise SystemExit(f"Payload/*.app 数量异常: {apps}")
        app_dir = apps[0]
        log(f"app bundle: {app_dir}")

        info_plist = os.path.join(app_dir, "Info.plist")
        with open(info_plist, "rb") as f:
            info = plistlib.load(f)
        exe_name = info.get("CFBundleExecutable")
        if not exe_name:
            raise SystemExit("Info.plist 缺少 CFBundleExecutable")
        exe_path = os.path.join(app_dir, exe_name)
        if not os.path.isfile(exe_path):
            raise SystemExit(f"主二进制不存在: {exe_path}")
        log(f"bundle id: {info.get('CFBundleIdentifier')}, executable: {exe_name}")

        frameworks_dir = os.path.join(app_dir, "Frameworks")
        os.makedirs(frameworks_dir, exist_ok=True)
        dylib_dst = os.path.join(frameworks_dir, dylib_name)
        shutil.copy2(dylib_in, dylib_dst)
        os.chmod(dylib_dst, 0o755)
        log(f"dylib 已拷贝: {dylib_dst}")

        ent_path = os.path.join(workdir, "entitlements.plist")
        has_ent = export_entitlements(exe_path, ent_path)

        # 注入 LC_LOAD_DYLIB，同时去掉旧代码签名（稍后重签）
        run([insert_dylib, "--inplace", "--strip-codesig", "--all-yes", load_path, exe_path])

        # ad-hoc 重签：主二进制保留原 entitlements，dylib 单独签
        sign_binary(exe_path, ent_path if has_ent else "")
        sign_binary(dylib_dst)

        log(f"打包输出 {ipa_out}")
        zip_dir(workdir, ipa_out)
        size_mb = os.path.getsize(ipa_out) / (1024.0 * 1024.0)
        log(f"完成: {ipa_out} ({size_mb:.1f} MB)")
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
