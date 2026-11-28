#!/usr/bin/env python3
"""Filewise 多语言工具：把 fragments/*.json 合成 .strings，并把「有没有漏翻」变成可机检的闸。

  python3 Localization/loc.py build    # fragments → generated/<lang>.lproj/Localizable.strings
  python3 Localization/loc.py check    # 源码键集 vs 词表键集 + 占位符一致性 + 未包裹的中文字面量

check 非 0 退出即视为发版阻塞。设计理由见 docs/2026-09-16-多语言方案.md。
"""
import json
import os
import re
import sys
from collections import defaultdict

ROOT = os.path.dirname(os.path.abspath(__file__))
APP = os.path.dirname(ROOT)
SOURCES = os.path.join(APP, "Sources")
FRAGMENTS = os.path.join(ROOT, "fragments")
GENERATED = os.path.join(ROOT, "generated")

SOURCE_LANG = "zh-Hans"
TARGET_LANGS = ["en"]

# L("...") 的第一个实参；允许键里出现转义的引号
L_CALL = re.compile(r'\bL\(\s*"((?:[^"\\]|\\.)*)"')
# 任意 Swift 字符串字面量
STR_LIT = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
CJK = re.compile(r'[\u4e00-\u9fff\u3400-\u4dbf]')
# printf 占位符（含 %% 字面百分号）
FMT = re.compile(r'%(?:%|[-+ #0]*[0-9]*(?:\.[0-9]+)?(?:hh|h|ll|l|q|L|z|j|t)?[@dioruxXeEfgGcCsSpaAF])')

TRIPLE = re.compile(r'"""(.*?)"""', re.S)   # Swift 多行字符串

IGNORE_LINE = "loc:keep"        # 行尾标记：这句中文是内容识别关键词/样例数据，故意不翻
IGNORE_FILE = "loc:keep-file"   # 文件头标记：整份文件不参与 UI 文案检查


def unescape(s):
    return (s.replace('\\"', '"').replace("\\n", "\n").replace("\\t", "\t").replace("\\\\", "\\"))


def escape(s):
    return (s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t"))


def swift_files():
    for base, dirs, files in os.walk(SOURCES):
        dirs[:] = [d for d in dirs if d not in (".build", "checkouts")]
        for f in sorted(files):
            if f.endswith(".swift"):
                yield os.path.join(base, f)


def load_fragments():
    """返回 {lang: {key: value}}，并在同键不同译时报错。"""
    tables = {lang: {} for lang in TARGET_LANGS}
    origin = {lang: {} for lang in TARGET_LANGS}
    conflicts = []
    if not os.path.isdir(FRAGMENTS):
        return tables, conflicts
    for name in sorted(os.listdir(FRAGMENTS)):
        if not name.endswith(".json"):
            continue
        lang = name.split(".")[-2] if name.count(".") >= 2 else "en"
        if lang not in tables:
            conflicts.append("片段 %s 的语言码 %s 不在 %s 内" % (name, lang, TARGET_LANGS))
            continue
        with open(os.path.join(FRAGMENTS, name), encoding="utf-8") as fh:
            data = json.load(fh)
        for k, v in data.items():
            if k in tables[lang] and tables[lang][k] != v:
                conflicts.append('键「%s」在 %s 与 %s 里译文不同：「%s」 vs 「%s」'
                                 % (k, origin[lang][k], name, tables[lang][k], v))
            tables[lang][k] = v
            origin[lang][k] = name
    return tables, conflicts


def source_keys():
    """{key: [file:line, ...]}"""
    keys = defaultdict(list)
    for path in swift_files():
        rel = os.path.relpath(path, APP)
        with open(path, encoding="utf-8") as fh:
            for i, line in enumerate(fh, 1):
                if line.lstrip().startswith("//"):
                    continue          # 文档注释里的 L("…") 是用法示例，不是真键
                for m in L_CALL.finditer(line):
                    keys[unescape(m.group(1))].append("%s:%d" % (rel, i))
    return keys


def unwrapped_chinese():
    """没走 L() 的中文字面量 —— 这些就是英文界面里会漏出中文的地方。"""
    out = []
    for path in swift_files():
        rel = os.path.relpath(path, APP)
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        if IGNORE_FILE in text.split("\n")[0:5] or IGNORE_FILE in text[:400]:
            continue
        for i, line in enumerate(text.split("\n"), 1):
            stripped = line.lstrip()
            if stripped.startswith("//"):
                continue
            if IGNORE_LINE in line:
                continue
            wrapped = {m.group(1) for m in L_CALL.finditer(line)}
            for m in STR_LIT.finditer(line):
                lit = m.group(1)
                if not CJK.search(lit) or lit in wrapped:
                    continue
                # 行内注释里的中文不算
                cpos = line.find("//")
                if cpos != -1 and m.start() > cpos:
                    continue
                out.append(("%s:%d" % (rel, i), lit))
    return out


def cmd_build():
    tables, conflicts = load_fragments()
    if conflicts:
        for c in conflicts:
            print("❌ %s" % c)
        return 1
    keys = source_keys()
    # 源语言：键即中文，生成恒等表，让 bundle 如实声明自己支持 zh-Hans
    langs = {SOURCE_LANG: {k: k for k in keys}}
    langs.update(tables)
    for lang, tbl in langs.items():
        d = os.path.join(GENERATED, "%s.lproj" % lang)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "Localizable.strings"), "w", encoding="utf-8") as fh:
            fh.write("/* Filewise — 由 Localization/loc.py build 生成，请勿手改。改 fragments/*.json。 */\n\n")
            for k in sorted(tbl):
                fh.write('"%s" = "%s";\n' % (escape(k), escape(tbl[k])))
        print("✓ %s.lproj/Localizable.strings — %d 条" % (lang, len(tbl)))
    return 0


def multiline_chinese():
    """三引号多行字符串里的中文。逐行正则扫不到它们 —— 整段界面文案可以从闸下溜过去。
    本项目里这类块目前全是模型提示词（该保持中文），所以要求它们在开头 3 行内显式标 loc:keep，
    把「我知道它是中文且故意的」变成写下来的事实，而不是无人看见。"""
    out = []
    for path in swift_files():
        rel = os.path.relpath(path, APP)
        text = open(path, encoding="utf-8").read()
        lines = text.split("\n")
        for m in TRIPLE.finditer(text):
            if not CJK.search(m.group(1)):
                continue
            ln = text[:m.start()].count("\n") + 1
            window = "\n".join(lines[max(0, ln - 4):ln])   # 开头行 + 前 3 行
            if IGNORE_LINE in window:
                continue
            first = next((x.strip() for x in m.group(1).strip().split("\n") if x.strip()), "")
            out.append(("%s:%d" % (rel, ln), first[:70]))
    return out


def cmd_check():
    fail = 0
    tables, conflicts = load_fragments()
    for c in conflicts:
        print("❌ 片段冲突：%s" % c)
        fail = 1

    keys = source_keys()
    print("源码 L() 键：%d 条" % len(keys))

    for lang in TARGET_LANGS:
        tbl = tables[lang]
        missing = sorted(set(keys) - set(tbl))
        orphan = sorted(set(tbl) - set(keys))
        if missing:
            fail = 1
            print("❌ [%s] 缺译 %d 条（英文界面会漏出中文）：" % (lang, len(missing)))
            for k in missing[:40]:
                print("   · 「%s」  %s" % (k, keys[k][0]))
            if len(missing) > 40:
                print("   …… 另有 %d 条" % (len(missing) - 40))
        if orphan:
            fail = 1
            print("❌ [%s] 词表里有 %d 条源码已不再使用的孤儿键：" % (lang, len(orphan)))
            for k in orphan[:20]:
                print("   · 「%s」" % k)
        bad_fmt = []
        for k, v in tbl.items():
            if FMT.findall(k) != FMT.findall(v):
                bad_fmt.append((k, v))
        if bad_fmt:
            fail = 1
            print("❌ [%s] 占位符不匹配 %d 条（String(format:) 会崩或输出错乱）：" % (lang, len(bad_fmt)))
            for k, v in bad_fmt[:20]:
                print("   · 「%s」%s → 「%s」%s" % (k, FMT.findall(k), v, FMT.findall(v)))
        if not (missing or orphan or bad_fmt):
            print("✓ [%s] %d 条全覆盖，占位符一致，无孤儿键" % (lang, len(tbl)))

    multi = multiline_chinese()
    if multi:
        fail = 1
        print("❌ 三引号多行字符串里有未标记的中文 %d 处（是模型提示词就在上方 3 行内写 // %s；"
              "是界面文案则必须拆出来走 L()）：" % (len(multi), IGNORE_LINE))
        for loc_, first in multi:
            print("   · %s  「%s…」" % (loc_, first))
    else:
        print("✓ 多行字符串里的中文都已显式标记")

    leaks = unwrapped_chinese()
    if leaks:
        fail = 1
        print("❌ 未包裹的中文字面量 %d 处（确属内容识别关键词/样例数据的，行尾加 // %s）：" % (len(leaks), IGNORE_LINE))
        for loc, lit in leaks[:60]:
            print("   · %s  「%s」" % (loc, lit[:60]))
        if len(leaks) > 60:
            print("   …… 另有 %d 处" % (len(leaks) - 60))
        per_file = defaultdict(int)
        for loc_, _lit in leaks:
            per_file[loc_.rsplit(":", 1)[0]] += 1
        print("   按文件：" + " · ".join("%s %d" % (f.rsplit("/", 1)[-1], n)
                                        for f, n in sorted(per_file.items(), key=lambda kv: -kv[1])))
    else:
        print("✓ 源码里没有漏网的中文字面量")

    print("—— %s ——" % ("检查未通过，不可发版" if fail else "全部通过"))
    return fail


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "check"
    sys.exit({"build": cmd_build, "check": cmd_check}.get(cmd, cmd_check)())
