#!/usr/bin/env python3
"""检查 app target 的界面文案是不是都有英文。

扫描 ios/Simlink/ 下的 Swift 源码，找出会显示给用户的中文字面量，对照 app 主 bundle 的
String Catalog（ios/Simlink/Resources/Localizable.xcstrings，key 是中文原文）：

  1. 代码里用到、catalog 里没有英文的 key（漏翻）；
  2. catalog 里有、代码已经不用的 key（多半是改了代码里的原文、忘了改 catalog）；
  3. 英文和 key 的格式参数个数对不上的条目；
  4. Info.plist 里的用途说明（*UsageDescription）在对应的 InfoPlist.xcstrings 里缺中文或英文。

有任何一项就以状态码 1 退出。只用 Python 标准库。

用法（在仓库根目录）：
  python3 scripts/check_l10n.py           # 检查
  python3 scripts/check_l10n.py --list    # 另外列出每一处算作界面文案的字面量和它所在的调用，供人工核对

"会显示给用户的中文字面量"：含汉字或全角标点的字符串字面量，排除下面这些：
  - 注释（//、///、/* */）；
  - `#if DEBUG` 分支里的代码（调试界面、调试深链不翻译），`#else` 分支照常检查；
  - `#Preview { … }`（预览里的示例数据）；
  - 日志调用的参数：`AppLog.x.info(…)`、`Self.log.error(…)` 这类，接收者名字里带 log、方法是 os.Logger 的级别；
  - `Text(verbatim: "…")` 等 `verbatim:` 参数（明确不查表的原文）。

同一句中文在不同地方要译成不同英文时，用 `LocalizedStringResource("KEY", defaultValue: "中文")` 给一个显式 key，
这时按 KEY 查 catalog（中文写在它的 zh-Hans 里）。

字面量原样作为 key（插值 `\\(…)` 和 catalog 里的 `%@`、`%lld` 等格式符都归一成同一个占位符再比），
和包里的扫描测试（Packages/SimlinkKit/Tests/SimlinkCoreTests/LocalizationTests.swift）口径一致。
只看字面量本身：String 类型的字面量要经 `localized()` 才会按语言取，这一点靠代码审查，脚本判断不了。

catalog 里不是由代码字面量引用的 key（推送负载里网关下发的 loc-key，见 docs/api.md 5.2–5.3）
按 EXTERNAL_KEY_PREFIXES 豁免"代码不再用"的检查。
"""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import sys
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "ios" / "Simlink"
CATALOG = SOURCES / "Resources" / "Localizable.xcstrings"
# Info.plist 里给用户看的用途说明（*UsageDescription）→ 对应的 InfoPlist.xcstrings。
INFO_PLISTS = {
    ROOT / "ios" / "Config" / "Info.plist": SOURCES / "Resources" / "InfoPlist.xcstrings",
    ROOT / "ios" / "Config" / "SimlinkNotificationService-Info.plist":
        ROOT / "ios" / "SimlinkNotificationService" / "InfoPlist.xcstrings",
}

# 网关在推送里下发的 loc-key，代码里没有对应的字面量。
EXTERNAL_KEY_PREFIXES = ("PUSH_",)

# os.Logger 的输出方法。
LOG_METHODS = {"trace", "debug", "info", "notice", "log", "warning", "error", "critical", "fault"}

# 汉字、CJK 标点、全角符号。
CJK = re.compile(r"[\u3000-\u303f\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]")
# catalog 里的格式符。
FORMAT_SPECIFIER = re.compile(r"%(\d+\$)?(#@\w+@|@|lld|ld|lu|llu|d|i|u|f|lf|\.\d+f)")
PLACEHOLDER = "\u0000"


def normalized(key: str) -> str:
    """插值（扫描时已换成占位符）和格式符都换成同一个占位符。"""
    return FORMAT_SPECIFIER.sub(PLACEHOLDER, key)


def placeholder_count(text: str) -> int:
    return len(FORMAT_SPECIFIER.findall(text))


@dataclass
class Literal:
    path: Path
    line: int
    key: str  # 插值已换成占位符
    callee: str  # 最内层的调用（用于 --list 和日志判断）
    excluded: str | None  # 排除的原因；None 表示算作界面文案


class Scanner:
    """一个够用的 Swift 词法扫描：认得注释、字符串（含多行、raw、插值嵌套）、括号和花括号的嵌套。"""

    def __init__(self, path: Path):
        self.path = path
        self.src = path.read_text(encoding="utf-8")
        self.i = 0
        self.line = 1
        self.literals: list[Literal] = []
        # 每层括号：(种类, 调用名)。种类是 "(" 或 "{" 或 "["。
        self.stack: list[tuple[str, str]] = []
        # 和 stack 对齐：每层里已经出现过的字面量（`defaultValue:` 要找同一个调用里的 key）。
        self.frame_texts: list[list[str]] = []
        # 条件编译：每层 #if 是否排除（True 表示这一层当前分支在 DEBUG 里）。
        self.conditions: list[tuple[bool, bool]] = []  # (是不是 DEBUG 条件, 当前是否在 #else)
        # #Preview 的花括号深度；在里面时为 [深度]。
        self.preview_depth: int | None = None
        self.pending_preview = False

    # MARK: 状态

    def in_debug(self) -> bool:
        return any(is_debug and not in_else for is_debug, in_else in self.conditions)

    def exclusion(self, callee_chain: list[str], verbatim: bool) -> str | None:
        if self.in_debug():
            return "#if DEBUG"
        if self.preview_depth is not None or self.pending_preview:
            return "#Preview"
        if verbatim:
            return "verbatim"
        for callee in callee_chain:
            parts = callee.split(".")
            if len(parts) >= 2 and parts[-1] in LOG_METHODS and any("log" in p.lower() for p in parts[:-1]):
                return "log"
        return None

    def callee_chain(self) -> list[str]:
        return [name for kind, name in self.stack if kind == "(" and name]

    # MARK: 扫描

    def peek(self, n: int = 0) -> str:
        j = self.i + n
        return self.src[j] if j < len(self.src) else ""

    def advance(self, n: int = 1) -> None:
        for _ in range(n):
            if self.i < len(self.src) and self.src[self.i] == "\n":
                self.line += 1
            self.i += 1

    def identifier_before(self, pos: int) -> str:
        """`(` 前面的调用名，如 `AppLog.app.error`、`Text`、`.accessibilityLabel`。"""
        j = pos - 1
        while j >= 0 and self.src[j] in " \t":
            j -= 1
        end = j + 1
        while j >= 0 and (self.src[j].isalnum() or self.src[j] in "_.?!"):
            j -= 1
        return self.src[j + 1:end].strip(".?!")

    def scan(self) -> list[Literal]:
        at_line_start = True
        while self.i < len(self.src):
            c = self.peek()
            if c == "\n":
                at_line_start = True
                self.advance()
                continue
            if c in " \t":
                self.advance()
                continue
            if c == "/" and self.peek(1) == "/":
                while self.i < len(self.src) and self.peek() != "\n":
                    self.advance()
                continue
            if c == "/" and self.peek(1) == "*":
                self.skip_block_comment()
                continue
            if c == "#" and at_line_start and self.directive():
                continue
            at_line_start = False
            if c == "#" and self.src.startswith("#Preview", self.i):
                self.pending_preview = True
                self.advance(len("#Preview"))
                continue
            if c == '"' or (c == "#" and self.raw_string_start()):
                self.string_literal()
                continue
            if c in "([{":
                name = self.identifier_before(self.i) if c == "(" else ""
                self.push(c, name)
                if c == "{" and self.pending_preview and self.preview_depth is None:
                    self.preview_depth = len(self.stack)
                    self.pending_preview = False
                self.advance()
                continue
            if c in ")]}":
                if c == "}" and self.preview_depth is not None and len(self.stack) == self.preview_depth:
                    self.preview_depth = None
                self.pop()
                self.advance()
                continue
            self.advance()
        return self.literals

    def push(self, kind: str, name: str) -> None:
        self.stack.append((kind, name))
        self.frame_texts.append([])

    def pop(self) -> None:
        if self.stack:
            self.stack.pop()
            self.frame_texts.pop()

    def skip_block_comment(self) -> None:
        depth = 0
        while self.i < len(self.src):
            if self.peek() == "/" and self.peek(1) == "*":
                depth += 1
                self.advance(2)
            elif self.peek() == "*" and self.peek(1) == "/":
                depth -= 1
                self.advance(2)
                if depth == 0:
                    return
            else:
                self.advance()

    def directive(self) -> bool:
        end = self.src.find("\n", self.i)
        end = len(self.src) if end < 0 else end
        text = self.src[self.i:end].split("//")[0].strip()
        if text.startswith("#if "):
            condition = text[4:].strip()
            self.conditions.append((condition == "DEBUG", False))
        elif text.startswith("#elseif"):
            if self.conditions:
                self.conditions[-1] = (self.conditions[-1][0], True)
        elif text == "#else":
            if self.conditions:
                self.conditions[-1] = (self.conditions[-1][0], True)
        elif text == "#endif":
            if self.conditions:
                self.conditions.pop()
        else:
            return False
        while self.i < end:
            self.advance()
        return True

    def raw_string_start(self) -> bool:
        j = self.i
        while j < len(self.src) and self.src[j] == "#":
            j += 1
        return j < len(self.src) and self.src[j] == '"'

    def string_literal(self) -> None:
        """从当前位置读一个字符串字面量（可能是 raw / 多行），记录它；插值里的表达式递归扫描。"""
        start_line = self.line
        before = self.src[max(0, self.i - 40):self.i]
        verbatim = re.search(r"verbatim:\s*$", before) is not None
        # `LocalizedStringResource("KEY", defaultValue: "…")`：同一句中文要两种译法时用的显式 key。
        is_default_value = re.search(r"defaultValue:\s*$", before) is not None
        frame = self.frame_texts[-1] if self.frame_texts else None
        hashes = 0
        while self.peek() == "#":
            hashes += 1
            self.advance()
        multiline = self.src.startswith('"""', self.i)
        self.advance(3 if multiline else 1)
        closing = ('"""' if multiline else '"') + "#" * hashes
        escape = "\\" + "#" * hashes
        chain = self.callee_chain()
        key = ""
        while self.i < len(self.src):
            if self.src.startswith(closing, self.i):
                self.advance(len(closing))
                break
            if self.src.startswith(escape, self.i):
                self.advance(len(escape))
                nxt = self.peek()
                if nxt == "(":
                    key += PLACEHOLDER
                    self.interpolation()
                    continue
                self.advance()
                key += {"n": "\n", "t": "\t", "0": "\0", "r": "\r"}.get(nxt, nxt)
                continue
            key += self.peek()
            self.advance()
        if multiline:
            key = dedent_multiline(key)
        text = key
        if is_default_value and frame:
            key = frame[0]
        if frame is not None:
            frame.append(key)
        if CJK.search(text):
            self.literals.append(Literal(
                self.path, start_line, key, chain[-1] if chain else "", self.exclusion(chain, verbatim)))

    def interpolation(self) -> None:
        """`\\(` 之后：按括号配对扫到对应的 `)`，中间的字符串字面量照常记录。"""
        self.push("(", "\\(")
        base = len(self.stack)
        self.advance()  # (
        while self.i < len(self.src) and len(self.stack) >= base:
            c = self.peek()
            if c == '"' or (c == "#" and self.raw_string_start()):
                self.string_literal()
            elif c in "([{":
                name = self.identifier_before(self.i) if c == "(" else ""
                self.push(c, name)
                self.advance()
            elif c in ")]}":
                self.pop()
                self.advance()
            else:
                self.advance()


def dedent_multiline(text: str) -> str:
    lines = text.split("\n")
    if lines and not lines[0].strip():
        lines = lines[1:]
    if lines and not lines[-1].strip():
        indent = lines[-1]
        lines = [line[len(indent):] if line.startswith(indent) else line for line in lines[:-1]]
    return "\n".join(lines)


def load_catalog(path: Path) -> dict[str, dict]:
    return json.loads(path.read_text(encoding="utf-8"))["strings"]


def english_values(entry: dict) -> list[str]:
    """一个条目的全部英文形式（普通、复数各形、替换变量里的各形）。没有英文时为空。"""
    en = entry.get("localizations", {}).get("en", {})
    values = []
    if "stringUnit" in en:
        values.append(en["stringUnit"].get("value", ""))
    for forms in en.get("variations", {}).values():
        values.extend(form["stringUnit"]["value"] for form in forms.values() if "stringUnit" in form)
    return [v for v in values if v]


def english_problems(key: str, entry: dict) -> list[str]:
    en = entry.get("localizations", {}).get("en", {})
    problems = []
    units = [en.get("stringUnit")] if "stringUnit" in en else []
    for forms in en.get("variations", {}).values():
        units.extend(form.get("stringUnit") for form in forms.values())
    for unit in units:
        if not unit or unit.get("state") != "translated" or not unit.get("value"):
            problems.append("英文不是 translated 状态或为空")
            continue
        value = unit["value"]
        # 复数的替换变量（%#@name@）自己算一个参数。
        expected, actual = placeholder_count(key), placeholder_count(value)
        if actual != expected:
            problems.append(f"格式参数个数不一致：key {expected} 个，英文 {actual} 个（{value!r}）")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--list", action="store_true", help="列出每一处算作界面文案的字面量")
    args = parser.parse_args()

    literals: list[Literal] = []
    for path in sorted(SOURCES.rglob("*.swift")):
        literals.extend(Scanner(path).scan())
    visible = [lit for lit in literals if lit.excluded is None]

    catalog = load_catalog(CATALOG)
    by_normalized = {normalized(key): (key, entry) for key, entry in catalog.items()}

    if args.list:
        for lit in visible:
            print(f"{lit.path.relative_to(ROOT)}:{lit.line}\t{lit.callee or '-'}\t{lit.key!r}")
        print()

    missing = []
    for lit in visible:
        found = by_normalized.get(normalized(lit.key))
        if found is None or not english_values(found[1]):
            missing.append(lit)

    used = {normalized(lit.key) for lit in visible}
    stale = sorted(key for key in catalog
                   if normalized(key) not in used and not key.startswith(EXTERNAL_KEY_PREFIXES))

    malformed = []
    for key, entry in sorted(catalog.items()):
        malformed.extend(f"{key!r}：{problem}" for problem in english_problems(key, entry))
        # 显式 key（不是中文原文）的中文写在 zh-Hans 里，少了就会把 key 本身显示出来。
        if not CJK.search(key) and not entry.get("localizations", {}).get("zh-Hans", {}).get("stringUnit"):
            malformed.append(f"{key!r}：显式 key 缺 zh-Hans")

    info_plist_gaps = []
    for plist, path in INFO_PLISTS.items():
        strings = load_catalog(path) if path.exists() else {}
        descriptions = [key for key in plistlib.loads(plist.read_bytes()) if key.endswith("UsageDescription")]
        for key in sorted(set(descriptions) | set(strings)):
            localizations = strings.get(key, {}).get("localizations", {})
            for language in ("zh-Hans", "en"):
                if not localizations.get(language, {}).get("stringUnit", {}).get("value"):
                    info_plist_gaps.append(f"{path.relative_to(ROOT)}：{key} 缺 {language}")

    excluded: dict[str, int] = {}
    for lit in literals:
        if lit.excluded:
            excluded[lit.excluded] = excluded.get(lit.excluded, 0) + 1

    for lit in missing:
        print(f"缺英文  {lit.path.relative_to(ROOT)}:{lit.line}  {lit.key!r}".replace(PLACEHOLDER, "%"))
    for key in stale:
        print(f"没人用  {key!r}")
    for line in malformed:
        print(f"格式错  {line}")
    for line in info_plist_gaps:
        print(f"Info.plist  {line}")

    files = len({lit.path for lit in visible})
    print(
        f"界面文案 {len(visible)} 处（{len(used)} 个 key，{files} 个文件）；catalog {len(catalog)} 条；"
        f"排除 {sum(excluded.values())} 处（" + "，".join(f"{k} {v}" for k, v in sorted(excluded.items())) + "）。")
    print(f"缺英文 {len(missing)}，没人用 {len(stale)}，格式错 {len(malformed)}，Info.plist 缺 {len(info_plist_gaps)}。")
    return 1 if missing or stale or malformed or info_plist_gaps else 0


if __name__ == "__main__":
    sys.exit(main())
