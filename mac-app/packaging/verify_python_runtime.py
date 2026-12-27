#!/usr/bin/env python3
"""驗內附的 Python 執行環境 —— 兩個架構各自完整、依賴齊全、而且架構沒放錯。

## 為什麼非驗不可

這次改動最容易**只壞一半使用者**:把 arm64 的 wheel 裝進 x86_64 那棵樹,
在 Apple Silicon 上怎麼測都正常,只有 Intel Mac 的使用者會在 import 當下炸。
而我們手上沒有 Intel Mac。所以這支改成**靜態驗架構**:逐一讀每個 Mach-O
的檔頭,拿它實際宣告的 CPU 型別跟它所在的那棵樹比對。

同理,「依賴齊不齊」也不能只在本機 import 一次就算 —— 本機只跑得動一個架構。
所以:原生那棵樹真的 import 一遍(行為驗證),另一棵樹比對檔案清單與 Mach-O
架構(靜態驗證)。兩邊都過才算數。

用法:
    python3 packaging/verify_python_runtime.py build/pyruntime
    python3 packaging/verify_python_runtime.py "Pocket.app/Contents/Resources/python"
"""
import json
import os
import platform
import struct
import subprocess
import sys

# bridge 的執行期依賴 → import 名稱(套件名跟 import 名常常不一樣)。
# 這份清單與 fetch_python_runtime.sh 的 PY_DEPS、以及 bridge 那邊的
# install-local-bridge.sh / requirements.txt 是同一組依賴的不同抄本。
IMPORTS = {
    "fastapi": "fastapi",
    "uvicorn": "uvicorn",
    "httpx[http2]": "httpx",
    "PyJWT": "jwt",
    "cryptography": "cryptography",
    "websockets": "websockets",
    "python-multipart": "multipart",
    "eval_type_backport": "eval_type_backport",
    "qrcode": "qrcode",
    # 票 #97:Apple 驗簽抓 JWKS 改走系統信任鏈 —— HTTPS 攔截環境(防毒/企業
    # 代理)下 python.org/內附 Python 不讀鑰匙圈,少了它登入必死。
    "truststore": "truststore",
}
# httpx[http2] 的重點就是 h2;少了它 extras 等於沒裝到。
IMPORTS["h2 (httpx[http2] 的重點)"] = "h2"

MH_MAGIC_64, MH_CIGAM_64 = 0xFEEDFACF, 0xCFFAEDFE
FAT_MAGIC, FAT_CIGAM = 0xCAFEBABE, 0xBEBAFECA
CPU_ARM64, CPU_X86_64 = 0x0100000C, 0x01000007
WANT = {"arm64": CPU_ARM64, "x86_64": CPU_X86_64}
NAME = {CPU_ARM64: "arm64", CPU_X86_64: "x86_64"}


def macho_arches(path):
    """回傳這個檔案裡有哪些 CPU 架構;不是 Mach-O 就回 None。"""
    try:
        with open(path, "rb") as fh:
            head = fh.read(8)
            if len(head) < 8:
                return None
            magic = struct.unpack(">I", head[:4])[0]
            if magic in (FAT_MAGIC, FAT_CIGAM):
                fh.seek(0)
                raw = fh.read(4096)
                big = magic == FAT_MAGIC
                (count,) = struct.unpack(">I" if big else "<I", raw[4:8])
                out = set()
                for i in range(min(count, 32)):
                    off = 8 + i * 20
                    if off + 4 > len(raw):
                        break
                    (cpu,) = struct.unpack(">I" if big else "<I", raw[off:off + 4])
                    out.add(cpu)
                return out
            if magic == MH_MAGIC_64:
                return {struct.unpack(">I", head[4:8])[0]}
            if magic == MH_CIGAM_64:
                return {struct.unpack("<I", head[4:8])[0]}
            return None
    except OSError:
        return None


def check_tree(root, arch):
    """逐檔驗架構。回傳 (檢查過的 Mach-O 數, 錯誤清單)。"""
    want, problems, seen = WANT[arch], [], 0
    for base, _dirs, files in os.walk(root):
        for name in files:
            path = os.path.join(base, name)
            if os.path.islink(path):
                continue
            arches = macho_arches(path)
            if arches is None:
                continue
            seen += 1
            if want not in arches:
                got = ", ".join(sorted(NAME.get(a, hex(a)) for a in arches)) or "(讀不出來)"
                problems.append(f"{os.path.relpath(path, root)} 是 {got},這棵樹要的是 {arch}")
    return seen, problems


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    root = os.path.abspath(sys.argv[1])
    native = platform.machine()
    failures, lines = [], []

    for arch in ("arm64", "x86_64"):
        tree = os.path.join(root, arch)
        if not os.path.isdir(tree):
            failures.append(f"{arch}:整棵樹不存在({tree})")
            continue
        py = os.path.join(tree, "bin", "python3")
        if not os.access(py, os.X_OK):
            failures.append(f"{arch}:找不到可執行的 bin/python3")
            continue

        seen, problems = check_tree(tree, arch)
        failures += [f"{arch}:{p}" for p in problems]
        lines.append(f"  {arch}: {seen} 個 Mach-O 全部是 {arch}" if not problems
                     else f"  {arch}: {len(problems)}/{seen} 個 Mach-O 架構不對")

        if arch == native:
            # 原生架構:真的跑一遍。靜態驗不到「裝上去但 import 會炸」。
            code = ("import json,sys;"
                    "mods=" + json.dumps(sorted(set(IMPORTS.values()))) + ";"
                    "bad=[];\n"
                    "for m in mods:\n"
                    "    try: __import__(m)\n"
                    "    except Exception as e: bad.append(m+': '+type(e).__name__+' '+str(e)[:80])\n"
                    "print(json.dumps({'version': sys.version.split()[0], 'bad': bad}))")
            # ⚠️ `-B` 不可省。沒有它,import 會在樹裡寫出 __pycache__ ——
            # 若這棵樹已經在簽好名的 app bundle 裡,那就等於**把簽章弄壞**
            # (`codesign --verify` 回 "a sealed resource is missing or invalid")。
            # 2026-12-27 實際踩到:驗證動作自己破壞了被驗證的東西。
            proc = subprocess.run([py, "-IB", "-c", code], capture_output=True, text=True, timeout=120)
            if proc.returncode != 0:
                failures.append(f"{arch}:直譯器跑不起來 — {proc.stderr.strip()[:200]}")
                continue
            got = json.loads(proc.stdout.strip().splitlines()[-1])
            lines.append(f"  {arch}: 直譯器 {got['version']}，"
                         + ("依賴全部 import 成功" if not got["bad"] else "import 失敗"))
            failures += [f"{arch}:import 失敗 — {b}" for b in got["bad"]]
            # pip 必須不在 —— 出貨的執行環境不該能對外抓套件。
            pip = subprocess.run([py, "-IB", "-c", "import pip"], capture_output=True, text=True)
            if pip.returncode == 0:
                failures.append(f"{arch}:pip 還在裡面,應該要在打包前被清掉")
        else:
            # 跨架構:至少確認依賴的目錄都在(import 不了,本機跑不動這個架構)。
            site = None
            libdir = os.path.join(tree, "lib")
            for entry in sorted(os.listdir(libdir)) if os.path.isdir(libdir) else []:
                cand = os.path.join(libdir, entry, "site-packages")
                if os.path.isdir(cand):
                    site = cand
                    break
            if site is None:
                failures.append(f"{arch}:找不到 site-packages")
                continue
            present = {n.lower().replace("_", "-") for n in os.listdir(site)}
            missing = [imp for imp in sorted(set(IMPORTS.values()))
                       if imp.lower().replace("_", "-") not in present
                       and f"{imp.lower()}.py" not in {n.lower() for n in os.listdir(site)}]
            lines.append(f"  {arch}: site-packages {len(present)} 項"
                         + ("，依賴目錄齊全" if not missing else f"，缺 {missing}"))
            failures += [f"{arch}:site-packages 缺 {m}" for m in missing]

    print("▸ 內附 Python 執行環境驗證")
    for line in lines:
        print(line)
    if failures:
        print("\n✗ 不合格:")
        for f in failures:
            print("   ", f)
        sys.exit(1)
    print("✓ 兩個架構都合格。")


if __name__ == "__main__":
    main()
