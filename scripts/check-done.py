#!/usr/bin/env python3
"""章节 .done 客观核验（与 scripts/check-done.ps1 同口径）。

【同步约定】规则源 = scripts/check-done-rules.json（单源）。
改规则只改 JSON，并跑 `python .github/scripts/test-check-done.py` 确认 py+ps1 双入口一致。

标准：
- 闭环只认 `[书名]/.done/` 空标记（size=0）；非空无效。
- 标记/报告章号：`第NNN章` 与 `第N章`。
- 默认硬校验（有 zhuque 时）：报告须含「人工证据包」；结构证据类别 ≥2 且至少 1 类强证据；
  报告声明的段号不得超过正文段落数（能找到正文时）。`--soft-report` 降为警告。
- 默认要求 `第NNN章_chapter.done`；`--no-chapter-done` 仅供流水线中途检查。
- `.done_zhuque` = 4.1b–4.1e 已登记；朱雀达标以用户回传三态为准。

用法：
  python scripts/check-done.py --project "路径/书名" --chapter 12
  python scripts/check-done.py -p . -c 10 --no-chapter-done
  python scripts/check-done.py -p . -c 12 --soft-report
  python scripts/check-done.py -p . -c 12 --allow-non-empty
  python scripts/check-done.py -p . -c 12 --require-task-sheet   # 写后闭环：校验细纲任务书四段+必落拍全勾
  python scripts/check-done.py -p . --sweep                      # 全量审计：扫描所有已闭环章（事后漂移兜底）

退出码：0=必需空标记齐且默认硬校验通过；1=缺标记/非空/路径错误/硬校验失败/参数错误（与 ps1 一致，仅 0/1）。
`--allow-non-empty`：仅限用户调试；宿主/LLM 禁止携带。
`--strict-report`：兼容别名（默认已硬校验，等价于不加）。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

RULES_PATH = Path(__file__).resolve().parent / "check-done-rules.json"


def _i64(s):
    # Int64 范围收口（对齐 ps1 [long] 绑定失败 rc1 / check-doc-budget _in_i64 先例）
    _t = str(s)
    if not re.fullmatch(r"-?[0-9]+", _t):  # 纯 ASCII 十进制（int(…,10) 会接受下划线/非 ASCII 数字如 3_0/١٢，ps1 [long] 绑定拒绝 → 反向裁决）
        raise argparse.ArgumentTypeError(f"非十进制整数：{s}")
    try:
        v = int(_t, 10)
    except ValueError:
        raise argparse.ArgumentTypeError(f"非十进制整数：{s}")
    if not (-2**63 <= v < 2**63):
        raise argparse.ArgumentTypeError(f"超出 Int64 范围：{s}")
    return v


class _ArgParser(argparse.ArgumentParser):
    """退出码契约仅 0/1（与 check-done.ps1 参数绑定失败=1 对齐）：用法错误也走 1。"""

    def error(self, message: str):  # type: ignore[override]
        self.print_usage(sys.stderr)
        print(f"❌ 参数错误：{message}", file=sys.stderr)
        raise SystemExit(1)


def load_rules() -> dict:
    if not RULES_PATH.is_file():
        print(f"❌ 缺少规则单源：{RULES_PATH}")
        raise SystemExit(1)
    try:
        with RULES_PATH.open(encoding="utf-8-sig") as f:
            rules = json.load(f)
    except json.JSONDecodeError as exc:
        print(f"❌ 规则单源解析失败：{RULES_PATH}")
        print(f"解析详情：{exc}", file=sys.stderr)
        raise SystemExit(1)
    if not isinstance(rules, dict):
        print(f"❌ 规则单源解析失败：{RULES_PATH}（须为 JSON 对象）")
        raise SystemExit(1)
    errs: list[str] = []
    for key in ("base_marks", "evidence_rules", "section_title", "min_hits",
                "require_strong", "claim_para_pattern", "body_globs", "task_sheet"):
        if key not in rules:
            errs.append(f"缺 {key}")
    bm = rules.get("base_marks")
    if "base_marks" in rules:
        if not isinstance(bm, list):
            errs.append("base_marks 须为数组")
        elif not all(isinstance(x, str) for x in bm):
            errs.append("base_marks 元素须为字符串")
    if "evidence_rules" in rules:
        if not isinstance(rules["evidence_rules"], list):
            errs.append("evidence_rules 须为数组")
        elif not all(isinstance(r, dict) and {"name", "pattern", "strong"} <= set(r) for r in rules["evidence_rules"]):
            errs.append("evidence_rules[i] 须为含 name/pattern/strong 的对象")
        else:
            for _er in rules["evidence_rules"]:
                _ep = _er["pattern"]
                if not isinstance(_ep, str):
                    errs.append("evidence_rules[i].pattern 须为字符串")
                elif re.search(r"\(\?P<|\(\?<|\(\?P=", _ep):
                    errs.append("evidence_rules[i].pattern 须为跨引擎安全语法（禁命名组/命名回引 (?P<、(?<、(?P=）")
                else:
                    try:
                        re.compile(_ep)
                    except re.error:
                        errs.append("evidence_rules[i].pattern 正则无效")
    if "section_title" in rules and not isinstance(rules["section_title"], str):
        errs.append("section_title 须为字符串")
    if "min_hits" in rules:
        mh = rules["min_hits"]
        if not (isinstance(mh, int) and not isinstance(mh, bool)):
            errs.append("min_hits 须为整数")
    if "claim_para_pattern" in rules:
        if not isinstance(rules["claim_para_pattern"], str):
            errs.append("claim_para_pattern 须为字符串")
        else:
            _cp = rules["claim_para_pattern"]
            # 命名组/命名回引两方言互不兼容（py 只认 (?P<x>、ps1 只认 (?<x>）→ 统一在双引擎拒收，跨引擎才可判
            if re.search(r"\(\?P<|\(\?<|\(\?P=", _cp):
                errs.append("claim_para_pattern 须为跨引擎安全语法（禁命名组/命名回引 (?P<、(?<、(?P=）")
            else:
                try:
                    re.compile(_cp)
                except re.error:
                    errs.append("claim_para_pattern 正则无效")
    if "body_globs" in rules:
        if not isinstance(rules["body_globs"], list):
            errs.append("body_globs 须为数组")
        elif not all(isinstance(x, str) for x in rules["body_globs"]):
            errs.append("body_globs 元素须为字符串")
    if "task_sheet" in rules:
        ts = rules["task_sheet"]
        if not isinstance(ts, dict):
            errs.append("task_sheet 须为对象")
        else:
            for sub, typ, lab in (("dirs", list, "dirs"), ("suffix", str, "suffix"),
                                  ("required_sections", list, "required_sections"),
                                  ("required_item_mark", str, "required_item_mark")):
                if sub not in ts:
                    errs.append(f"task_sheet 缺 {sub}")
                elif not isinstance(ts[sub], typ):
                    errs.append(f"task_sheet.{lab} 类型错误")
                elif typ is list and sub in ("dirs", "required_sections") and not all(isinstance(x, str) for x in ts[sub]):
                    errs.append(f"task_sheet.{lab} 元素须为字符串")
    if errs:
        print(f"❌ 规则单源校验失败：{RULES_PATH}（{'；'.join(errs)}）")
        raise SystemExit(1)
    return rules


# 惰性加载（对齐 ps1 同序：项目目录 → .done → 规则单源；导入期不加载，复合故障首条归因与 ps1 一致）
RULES: dict = {}
BASE_MARKS: list[str] = []
EVIDENCE_RULES: list[tuple[str, str, bool]] = []
SECTION_TITLE: str = ""
MIN_HITS: int = 0
REQUIRE_STRONG: bool = False
CLAIM_PARA_RE: re.Pattern[str] | None = None
STATE_MARK: dict = {}
BODY_GLOBS: list[str] = []
PHASE_COMPRESS: dict = {}
FILE_GATES: list[dict] = []
CONTENT_CHECKS: list[dict] = []


def _init_rules() -> None:
    global RULES, BASE_MARKS, EVIDENCE_RULES, SECTION_TITLE, MIN_HITS, REQUIRE_STRONG, CLAIM_PARA_RE, STATE_MARK, BODY_GLOBS, PHASE_COMPRESS, FILE_GATES, CONTENT_CHECKS, TASK_SHEET, TASK_DIRS, TASK_SUFFIX, TASK_SECTIONS, TASK_ITEM_MARK
    RULES = load_rules()
    BASE_MARKS = list(RULES["base_marks"])
    EVIDENCE_RULES = [(r["name"], r["pattern"], bool(r["strong"])) for r in RULES["evidence_rules"]]
    SECTION_TITLE = RULES["section_title"]
    MIN_HITS = int(RULES["min_hits"])
    REQUIRE_STRONG = bool(RULES["require_strong"])
    CLAIM_PARA_RE = re.compile(RULES["claim_para_pattern"])
    STATE_MARK = RULES.get("state_mark", {})
    BODY_GLOBS = list(RULES["body_globs"])
    PHASE_COMPRESS = RULES.get("phase_compress", {})
    _fg = RULES.get("file_gates", {})
    FILE_GATES = list(_fg.get("gates", [])) if isinstance(_fg, dict) else []
    _cc = RULES.get("content_checks", {})
    CONTENT_CHECKS = list(_cc.get("checks", [])) if isinstance(_cc, dict) else []
    TASK_SHEET = RULES["task_sheet"]
    TASK_DIRS = list(TASK_SHEET["dirs"])
    TASK_SUFFIX = TASK_SHEET["suffix"]
    TASK_SECTIONS = list(TASK_SHEET["required_sections"])
    TASK_ITEM_MARK = TASK_SHEET["required_item_mark"]
    _init_evidence_rules()

# 章节任务书结构门禁（P0-2）——同为规则单源派生，随 _init_rules 惰性加载
TASK_SHEET: dict = {}
TASK_DIRS: list[str] = []
TASK_SUFFIX: str = ""
TASK_SECTIONS: list[str] = []
TASK_ITEM_MARK: str = ""


def required_marks(chapter: int) -> list[str]:
    marks = list(BASE_MARKS)
    if chapter % 10 == 0:
        marks.append("innovation")
    return marks


def classify_marker(path: Path) -> str:
    """返回 present / nonempty / missing。"""
    if not path.exists():
        return "missing"
    try:
        if path.is_file() and path.stat().st_size == 0:
            return "present"
        return "nonempty"
    except OSError:
        return "nonempty"


def _candidate_names(nnn: str, chapter: int, suffix: str) -> list[str]:
    """章号文件名：优先零填充 NNN，同时兼容不填充 N。"""
    names = [f"第{nnn}章{suffix}"]
    unpadded = f"第{chapter}章{suffix}"
    if unpadded not in names:
        names.append(unpadded)
    return names


def resolve_existing(
    base_dir: Path, nnn: str, chapter: int, suffix: str
) -> tuple[Path | None, list[str]]:
    """返回 (首个命中路径, 冲突告警列表)。"""
    found: list[Path] = []
    for name in _candidate_names(nnn, chapter, suffix):
        path = base_dir / name
        if path.exists():
            found.append(path)
    warnings: list[str] = []
    if len(found) > 1:
        names = ", ".join(p.name for p in found)
        warnings.append(f"章号命名冲突：同时存在 {names}（默认优先零填充）→ {base_dir}")
    return (found[0] if found else None), warnings


def classify_first(
    base_dir: Path, nnn: str, chapter: int, suffix: str
) -> tuple[str, list[str]]:
    found, warnings = resolve_existing(base_dir, nnn, chapter, suffix)
    if found is None:
        return "missing", warnings
    return classify_marker(found), warnings


def match_evidence(text: str) -> tuple[list[str], list[str], list[str]]:
    """返回 (命中类别, 强证据类别, 强类别全表)。"""
    hits: list[str] = []
    strong_hits: list[str] = []
    strong_names: list[str] = []
    for name, pattern, is_strong in EVIDENCE_RULES:
        if is_strong:
            strong_names.append(name)
        if re.search(pattern, text):
            hits.append(name)
            if is_strong:
                strong_hits.append(name)
    return hits, strong_hits, strong_names


def split_body_paragraphs(text: str) -> list[str]:
    """按空行分段；无空行则按非空行。首块为章节标题时不计入（与 count_body_paragraphs 同口径）。"""
    blocks: list[str] = []
    cur: list[str] = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            if cur:
                blocks.append("\n".join(cur))
                cur = []
            continue
        cur.append(line)
    if cur:
        blocks.append("\n".join(cur))
    if not blocks:
        return []
    # 约定：首块为章节标题时段号从正文块起算（标题不计）。
    # 标题判定（与 check-done.ps1 Count-BodyParagraphs 逐字同口径）：
    # 块数>1 且首块前 40 个 UTF-16 码元内含「第」或「章」→ 视为标题。
    def _head40(s: str) -> str:
        return s.encode("utf-16-le")[:80].decode("utf-16-le", errors="ignore")

    if len(blocks) > 1:
        is_heading = any(x in _head40(blocks[0]) for x in ("第", "章"))
        if is_heading:
            blocks = blocks[1:]
    elif len(blocks) == 1 and "\n" in blocks[0]:
        # 单块内换行且首行以「第」开头 → 视作逐行段落且首行为标题
        lines = [ln for ln in blocks[0].splitlines() if ln.strip()]
        if len(lines) > 1 and lines[0][:2].startswith("第"):
            return lines[1:]
        return lines
    return blocks


def count_body_paragraphs(text: str) -> int:
    """按空行分段计数（正文段落数；标题不计入段号口径）。"""
    return len(split_body_paragraphs(text))


def find_body(project: Path, nnn: str, chapter: int) -> Path | None:
    body_dir = project / "正文"
    if not body_dir.is_dir():
        return None
    def _guard_dir(cands) -> Path | None:
        # 目录冒充正文 → 双引擎同文案 rc1（对 ps1 fail-closed 头注「目录当报告等场景不得 exit0 放行」纪律）
        for p in cands:
            if p.is_dir():
                print(f"❌ 正文交叉校验：正文候选路径是目录（应为 .txt 文件）：{p}")
                raise SystemExit(1)
        return None
    for glob in BODY_GLOBS:
        pattern = glob.format(nnn=nnn, ch=chapter)
        # 排序取首个：文件系统 glob 顺序不定，与 ps1 Sort-OrdinalPaths（Ordinal 码点序）对齐（ps1 已弃 culture Sort-Object）
        _c1 = sorted(body_dir.parent.glob(pattern.replace("\\", "/")))
        _guard_dir(_c1)
        for p in _c1:
            if p.is_file():
                return p
        _c2 = sorted(body_dir.glob(Path(pattern).name))
        _guard_dir(_c2)
        for p in _c2:
            if p.is_file():
                return p
    # 兜底：前缀匹配
    for prefix in (f"第{nnn}章", f"第{chapter}章"):
        matches = sorted(body_dir.glob(f"{prefix}*.txt"))
        _guard_dir(matches)
        if matches:
            return matches[0]
    return None


def _try_i32(s: object) -> int | None:
    """对齐 .NET Int32.TryParse：去前导零后仅 ASCII 十进制、≤10 位且 ≤ 2^31-1。"""
    txt = s if isinstance(s, str) else ("" if s is None else str(s))
    t = txt.lstrip("0") or "0"
    if not re.fullmatch(r"[0-9]{1,10}", t):
        return None
    n = int(t)
    return n if n <= 2_147_483_647 else None


def check_body_claims(report_text: str, body: Path) -> list[str]:
    """报告声明段号 vs 正文段落数（上限口径）+ 人工证据存在性/规模校验（防按正则模板伪造报告）。"""
    claimed = []
    for m in CLAIM_PARA_RE.findall(report_text):
        n = _try_i32(m)  # 对齐 ps1 Int32.TryParse：仅 ASCII 十进制且 ≤ 2^31-1，其余安全跳过
        if n is not None:
            claimed.append(n)
    try:
        body_text = body.read_text(encoding="utf-8-sig", errors="replace")
    except OSError as exc:
        return [f"正文交叉校验：无法读取正文 {body}：{exc}"]
    para_n = count_body_paragraphs(body_text)
    errs: list[str] = []
    max_claim = max(claimed) if claimed else 0
    if max_claim > para_n:  # para_n == 0（空正文）同样报错：段号声明不得被空正文吞掉
        errs.append(
            f"正文交叉校验：报告声明最大段号 第{max_claim}段，但正文仅约 {para_n} 段"
            f"（报告段号必须落在正文范围内）→ {body}"
        )
    errs.extend(_check_evidence(report_text, body_text, para_n, body))
    return errs


# 人工证据存在性/规模校验（规则派生：仅强证据规则参与的声明才校验）
_STRONG_PARA_RULES: list[tuple[str, re.Pattern[str]]] = []   # 名以「段号」结尾的强规则
_STRONG_TOTAL_RULES: list[tuple[str, re.Pattern[str]]] = []  # 名以「字数」结尾的强规则
_PARA_NUM_RE = re.compile(r"第\s*(\d+)\s*段")
_CLAIM_NUM_RE = re.compile(r"(约|合计|共|至少|超过|≥|>)\s*(\d+)\s*字")
_POINT_PREFIX = ("约", "合计", "共")           # 点估计声明
_LOWER_PREFIX = ("至少", "超过", "≥", ">")    # 下限声明


def _init_evidence_rules() -> None:
    global _STRONG_PARA_RULES, _STRONG_TOTAL_RULES
    _STRONG_PARA_RULES = []
    _STRONG_TOTAL_RULES = []
    for _name, _pat, _strong in EVIDENCE_RULES:
        if not _strong:
            continue
        _p = re.compile(_pat)
        if _name.endswith("段号"):
            _STRONG_PARA_RULES.append((_name, _p))
        elif _name.endswith("字数"):
            _STRONG_TOTAL_RULES.append((_name, _p))
        # 名含「300」的强规则（人工段-≥300字）的声明按前缀归入下限口径提取，不再
        # 单独走「最长单段≥300」判定——那与「合计≥300字」聚合语义冲突（多段合计
        # 达标但单段不足会误伤），统一为：实际合计 ≥ 声明值。


def _han_len(s: str) -> int:
    """汉字口径字数（与 03_06 步骤4⑤ / _state.json wordcounts 主口径一致）。"""
    return sum(1 for ch in s if "\u4e00" <= ch <= "\u9fff")


def _extract_evidence_claims(line: str) -> tuple[list[int], list[int], list[int]]:
    """单行提取：(段号声明, 点估计字数, 下限字数)。仅统计强证据规则命中的声明。

    点估计=约/合计/共N字；下限=至少/超过/≥/>N字。同值去重、保序。
    """
    paras: list[int] = []
    for _name, p in _STRONG_PARA_RULES:
        for m in p.finditer(line):
            # 命中处到行尾全量提取：同行「第3段、第7段」全收（懒惰匹配只吃到第3段）
            for pm in _PARA_NUM_RE.finditer(line[m.start():]):
                v = _try_i32(pm.group(1))
                if v is not None and v >= 1:
                    paras.append(v)
    points: list[int] = []
    lowers: list[int] = []
    for _name, p in _STRONG_TOTAL_RULES:
        for m in p.finditer(line):
            for nm in _CLAIM_NUM_RE.finditer(line[m.start():]):
                v = _try_i32(nm.group(2))
                if v is None:
                    continue
                if nm.group(1) in _POINT_PREFIX:
                    points.append(v)
                else:
                    lowers.append(v)
    return (
        list(dict.fromkeys(paras)),
        list(dict.fromkeys(points)),
        list(dict.fromkeys(lowers)),
    )


def _check_evidence(
    report_text: str, body_text: str, para_n: int, body: Path
) -> list[str]:
    """存在性：声明段号须真实落在正文；规模：字数声明与正文核对（汉字口径）。

    归因口径 = 同行声明段号对应段落的汉字合计（人工段必为正文子集）。
    - 点估计（约/合计/共N字）：同行仅一条时按 50%–160% 容差；同行多条（「各约N字」
      并列形式）逐条只核 50% 下限——逐条归属不明，拿并列单段值去比段落合计会误伤。
    - 下限（至少/超过/≥/>N字）：实际合计 ≥ 声明值（聚合语义，非最长单段）。
    - 同行未列段号：以正文整体规模作上限粗校（防虚报总量逃逸）。
    """
    errs: list[str] = []
    para_list = split_body_paragraphs(body_text)
    han_list = [_han_len(p) for p in para_list]
    total_han = sum(han_list)
    for line in report_text.splitlines():
        paras, points, lowers = _extract_evidence_claims(line)
        if not (paras or points or lowers):
            continue
        for n in sorted(set(paras)):
            if n > para_n:
                errs.append(
                    f"人工证据存在性校验：报告声明人工段 第{n}段，但正文不存在（正文共 {para_n} 段）→ {body}"
                )
        valid = sorted({n for n in paras if 1 <= n <= para_n})
        if valid:
            actual = sum(han_list[n - 1] for n in valid)
            pts = [t for t in points if t >= 50]
            if len(pts) == 1:
                t = pts[0]
                if not (0.5 * t <= actual <= 1.6 * t):
                    errs.append(
                        f"人工证据规模校验：报告声明人工段合计约 {t} 字，"
                        f"但对应段落实际合计 {actual} 字（汉字口径，容差 50%–160%）→ {body}"
                    )
            else:
                for t in pts:  # 0 条或多条：只核 50% 下限
                    if actual < 0.5 * t:
                        errs.append(
                            f"人工证据规模校验：报告声明人工段字数 {t} 字，"
                            f"但对应段落实际合计 {actual} 字（汉字口径，不足声明的 50%）→ {body}"
                        )
            for t in lowers:
                if actual < t:
                    errs.append(
                        f"人工证据规模校验：报告声明人工段字数 ≥{t} 字（下限），"
                        f"但对应段落实际合计 {actual} 字（汉字口径，未达声明下限）→ {body}"
                    )
        elif not paras and (points or lowers):
            for t in dict.fromkeys(list(points) + list(lowers)):
                if t > total_han:
                    errs.append(
                        f"人工证据规模校验：报告声明人工段字数 {t} 字，超过正文整体规模"
                        f"（全文约 {total_han} 字，汉字口径）→ {body}"
                    )
    return errs


def check_report(
    project: Path, nnn: str, chapter: int, has_zhuque: bool
) -> tuple[str, list[str], list[str]]:
    """返回 (状态, 错误/警告消息列表, 章号冲突告警)。

    状态：skipped / missing / no-section / weak-section / body-mismatch / ok
    """
    if not has_zhuque:
        return "skipped", [], []
    report_dir = project / "报告"
    report_path, report_warns = resolve_existing(
        report_dir, nnn, chapter, "_全量审核报告.md"
    )
    if report_path is None or not report_path.is_file():
        expected = " / ".join(
            str(report_dir / n)
            for n in _candidate_names(nnn, chapter, "_全量审核报告.md")
        )
        return (
            "missing",
            [
                f"报告校验：存在 .done_zhuque，但未找到审核报告（疑似只造标记未写报告）：{expected}"
            ],
            report_warns,
        )
    text = report_path.read_text(encoding="utf-8-sig", errors="replace")
    if SECTION_TITLE not in text:
        return (
            "no-section",
            [
                f"报告校验：审核报告未出现「{SECTION_TITLE}」节标题（4.1e 可能未真正执行）：{report_path}"
            ],
            report_warns,
        )
    hits, strong_hits, strong_names = match_evidence(text)
    need_strong = REQUIRE_STRONG
    if len(hits) < MIN_HITS or (need_strong and not strong_hits):
        hit_txt = ", ".join(hits) if hits else "（无）"
        strong_txt = ", ".join(strong_hits) if strong_hits else "（无）"
        return (
            "weak-section",
            [
                "报告校验：报告含「人工证据包」标题但结构证据不足"
                f"（证据类别命中 {len(hits)}/≥{MIN_HITS}"
                + (" 且须含强证据：" + " / ".join(strong_names) if need_strong else "")
                + "；强证据=人工段/人工注入/段落位置与段号或字数邻接）"
                f"。命中类别：{hit_txt}；强证据：{strong_txt} → {report_path}"
            ],
            report_warns,
        )
    body = find_body(project, nnn, chapter)
    if body is not None:
        body_errs = check_body_claims(text, body)
        if body_errs:
            return "body-mismatch", body_errs, report_warns
    return "ok", [], report_warns


def check_phase_compress(project: Path, chapter: int) -> list[str]:
    """阶段压缩门禁：10倍数章须存在对应阶段压缩文件。返回错误消息列表。"""
    if not PHASE_COMPRESS.get("enabled", False):
        return []
    phase_len = int(PHASE_COMPRESS.get("phase_length", 10))
    if phase_len <= 0 or chapter % phase_len != 0:
        return []
    n = chapter // phase_len
    start = (n - 1) * phase_len + 1
    end = n * phase_len
    phase_dir = project / PHASE_COMPRESS.get("phase_dir", "记忆系统/阶段")
    name = PHASE_COMPRESS.get(
        "phase_name_template", "阶段{n}_第{start}-{end}章.md"
    ).format(n=n, start=start, end=end)
    phase_path = phase_dir / name
    if not phase_path.is_file():
        return [
            f"阶段压缩校验：第{chapter}章为{phase_len}倍数章，缺阶段压缩文件 {phase_path}"
            f"（03_18 工作流D：每{phase_len}章自动触发阶段压缩）"
        ]
    return []


def check_file_gates(project: Path, chapter: int) -> list[str]:
    """通用文件门禁（P0-P3）：按频率检查项目文件存在性/非空。返回错误消息列表。"""
    errs: list[str] = []
    if not FILE_GATES:
        return errs
    nnn = f"{chapter:03d}"
    for gate in FILE_GATES:
        if not isinstance(gate, dict):
            continue
        if not gate.get("enabled", True):
            continue
        try:
            every = int(gate.get("every_n", 1))
        except (TypeError, ValueError):
            continue
        if every <= 0 or chapter % every != 0:
            continue
        tpl = str(gate.get("path_template", ""))
        if not tpl:
            continue
        period = chapter // every
        start = (period - 1) * every + 1
        end = period * every
        # 双候选：{nnn} 同时尝试零填充与不填充（与 _candidate_names 同口径，兼容 pad=False 项目）
        if "{nnn}" in tpl:
            cands = [
                tpl.format(nnn=nnn, ch=chapter, n=period, start=start, end=end),
                tpl.format(nnn=str(chapter), ch=chapter, n=period, start=start, end=end),
            ]
        else:
            try:
                cands = [tpl.format(nnn=nnn, ch=chapter, n=period, start=start, end=end)]
            except (KeyError, IndexError, ValueError) as exc:
                errs.append(f"文件门禁 {gate.get('name', '?')}：path_template 变量错误（{exc}）→ {tpl}")
                continue
        cands = list(dict.fromkeys(cands))  # 去重（chapter≥100 时两候选相同）
        try:
            paths = [project / c for c in cands]
        except (KeyError, IndexError, ValueError) as exc:
            errs.append(f"文件门禁 {gate.get('name', '?')}：path_template 变量错误（{exc}）→ {tpl}")
            continue
        name = str(gate.get("name", tpl))
        desc = str(gate.get("desc", ""))
        if gate.get("use_glob", False):
            import glob as _glob
            found_path = None
            for c in cands:
                hits = sorted(_glob.glob(str(project / c)))
                hit = next((h for h in hits if Path(h).is_file()), None)
                if hit:
                    found_path = Path(hit)
                    break
        else:
            found_path = next((p for p in paths if p.is_file()), None)
        if found_path is None:
            if gate.get("missing_ok", False):
                continue  # 缺失交给更专门的检测（如摘要 stale 点名），此处只查非空
            errs.append(
                f"文件门禁 {name}：第{chapter}章（每{every}章触发）缺文件 {paths[0]}"
                + (f"（{desc}）" if desc else "")
            )
        elif gate.get("require_nonempty", False):
            try:
                if found_path.stat().st_size == 0:
                    errs.append(f"文件门禁 {name}：文件为空 {found_path}" + (f"（{desc}）" if desc else ""))
            except OSError as exc:
                errs.append(f"文件门禁 {name}：无法读取 {found_path}：{exc}")
    return errs


def check_content_checks(project: Path, chapter: int) -> list[str]:
    """内容级门禁（P4-P5）：每章校验内容一致性。返回错误消息列表。

    text_digest：正文 sha256 与 .story/text-digests.json 比对（防改稿未刷指纹）
    state_consistency：调用 state_commit check（防手改派生件）
    """
    errs: list[str] = []
    if not CONTENT_CHECKS:
        return errs
    nnn = f"{chapter:03d}"
    for chk in CONTENT_CHECKS:
        if not isinstance(chk, dict) or not chk.get("enabled", True):
            continue
        try:
            every = int(chk.get("every_n", 1))
        except (TypeError, ValueError):
            continue
        if every <= 0 or chapter % every != 0:
            continue
        name = str(chk.get("name", ""))
        desc = str(chk.get("desc", ""))
        suffix = f"（{desc}）" if desc else ""

        if name == "text_digest":
            digest_path = project / str(chk.get("digest_file", ".story/text-digests.json"))
            if not digest_path.is_file():
                # 新架构项目（存在 _state.json）+ require_when_state → 缺账本即硬红：
                # 防「从未跑 digest」导致指纹层整体失效（核心场景=文件存在但内容不匹配仍严格报错，同 P5 RequireStateFile 逻辑）
                if chk.get("require_when_state") and (project / "记忆系统" / "_state.json").is_file():
                    errs.append(
                        f"内容门禁 text_digest：新架构项目（存在 _state.json）缺指纹账本 {digest_path}"
                        f"（防改稿未刷指纹失去防线）→ 先跑 text_guard digest --chapter N 生成账本{suffix}"
                    )
                continue  # 旧架构项目无 state 文件：维持跳过
            try:
                data = json.loads(digest_path.read_text(encoding="utf-8-sig"))
            except (OSError, json.JSONDecodeError) as exc:
                errs.append(f"内容门禁 text_digest：指纹文件解析失败 {digest_path}：{exc}{suffix}")
                continue
            recs = data.get("chapters", {}) if isinstance(data, dict) else {}
            rec = recs.get(nnn) if isinstance(recs, dict) else None
            if rec is None:
                errs.append(f"内容门禁 text_digest：第{chapter}章无指纹记录（先跑 text_guard digest --chapter {chapter}）{suffix}")
                continue
            body_rel = str(rec.get("file", "")) if isinstance(rec, dict) else ""
            body_path = Path(body_rel) if body_rel and Path(body_rel).is_absolute() else (project / body_rel if body_rel else None)
            if body_path is None or not body_path.is_file():
                errs.append(f"内容门禁 text_digest：正文文件缺失 {body_rel}{suffix}")
                continue
            import hashlib as _hashlib
            actual = _hashlib.sha256(body_path.read_bytes()).hexdigest()
            recorded = str(rec.get("sha256", ""))
            if recorded and not (actual.startswith(recorded) or recorded.startswith(actual)):
                errs.append(
                    f"内容门禁 text_digest：第{chapter}章正文指纹不一致"
                    f"（记录 {recorded[:12]} ≠ 实际 {actual[:12]}）——改稿后未重跑 digest → {body_path}{suffix}"
                )

        elif name == "state_consistency":
            if chk.get("require_state_file", True) and not (project / "记忆系统" / "_state.json").is_file():
                continue  # 旧项目无 _state.json → 走旧路径，跳过
            import subprocess as _sp, sys as _sys
            script = Path(__file__).resolve().parent / "state_commit.py"
            try:
                _r = _sp.run(
                    [_sys.executable, str(script), "check", "--project", str(project)],
                    capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=180,
                )
                if _r.returncode != 0:
                    _tail = (_r.stdout or _r.stderr or "").strip().splitlines()
                    _last = _tail[-1] if _tail else "无输出"
                    errs.append(f"内容门禁 state_consistency：state_commit check 未通过（{_last}）{suffix}")
            except Exception as exc:
                errs.append(f"内容门禁 state_consistency：调用失败 {exc}{suffix}")

        elif name == "read_proof":
            # P7 读取牌验（opt-in）：项目 _state.json 声明 read_proof_min_chapter 起生效；无字段/无 state 文件 → 跳过（存量项目与最小用例不受影响）
            sp = project / str(chk.get("state_path", "记忆系统/_state.json"))
            _mval = None
            if sp.is_file():
                try:
                    _sobj = json.loads(sp.read_text(encoding="utf-8-sig"))
                    if isinstance(_sobj, dict):
                        _mval = _sobj.get(str(chk.get("state_field", "read_proof_min_chapter")))
                except (OSError, json.JSONDecodeError):
                    _mval = None
            if _mval is None or not isinstance(_mval, int) or isinstance(_mval, bool) or chapter < _mval:
                continue
            _rel = str(chk.get("proof_file", "报告/第{nnn}章_读取证明.json")).replace("{nnn}", nnn).replace("{ch}", str(chapter))
            if not (project / _rel).is_file():
                errs.append(f"内容门禁 read_proof：第{chapter}章缺读取证明文件 {_rel}（写作输入留证；先跑 scripts/read_proof.py --init（或 scripts/read_proof.ps1 --Init）再填写 extracts）{suffix}")
                continue
            _api = Path(__file__).resolve().parent / "read_proof.py"
            if not _api.is_file():
                errs.append(f"内容门禁 read_proof：缺校验工具 scripts/read_proof.py{suffix}")
                continue
            import subprocess as _sp2, sys as _sys2
            try:
                _r2 = _sp2.run(
                    [_sys2.executable, str(_api), "-p", str(project), "-c", str(chapter),
                     "--proof", _rel,
                     "--min-files", str(int(chk.get("min_files", 3))),
                     "--min-extracts", str(int(chk.get("min_extracts_per_file", 2))),
                     "--min-chars", str(int(chk.get("min_chars_per_extract", 6)))],
                    capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=120,
                )
                if _r2.returncode != 0:
                    _t2 = (_r2.stdout or _r2.stderr or "").strip().splitlines()
                    _t2 = [ln2.strip() for ln2 in _t2 if ln2.strip() and ln2.strip().startswith("❌")]
                    _tail2 = "；".join(_t2)[:200] if _t2 else "无输出"
                    errs.append(f"内容门禁 read_proof：{_tail2}{suffix}")
            except Exception as _exc2:
                errs.append(f"内容门禁 read_proof：调用失败 {_exc2}{suffix}")

    return errs


def check_task_sheet(
    project: Path, nnn: str, chapter: int
) -> tuple[str, list[str]]:
    """章节任务书结构门禁（写后闭环用）。返回 (状态, 错误列表)。

    状态：skipped（未启用）/ missing / no-section / no-item / unchecked / ok
    规则：细纲/第NNN章_细纲.md 必须含四段（TASK/GOAL/MUST DO/CONTEXT）；
    MUST DO 内至少 1 条带「（必落）」的清单项，且写后须全部勾选 [x]。
    """
    sheet_path = None
    expected_parts: list[str] = []
    for rel in TASK_DIRS:
        sheet_dir = project / rel
        found, _warns = resolve_existing(sheet_dir, nnn, chapter, TASK_SUFFIX)
        expected_parts.extend(
            str(sheet_dir / n) for n in _candidate_names(nnn, chapter, TASK_SUFFIX)
        )
        if found is not None and found.is_file():
            sheet_path = found
            break
    if sheet_path is None:
        return "missing", [
            "任务书校验：缺章节任务书（写前应构造、写后必须存在）："
            + " / ".join(expected_parts)
        ]
    text = sheet_path.read_text(encoding="utf-8-sig", errors="replace")
    lines = text.splitlines()
    headings: dict[str, int] = {}
    for i, line in enumerate(lines):
        stripped = line.strip()
        for sec in TASK_SECTIONS:
            if stripped.startswith(f"### {sec}") and sec not in headings:
                headings[sec] = i
    missing_secs = [s for s in TASK_SECTIONS if s not in headings]
    if missing_secs:
        return "no-section", [
            f"任务书校验：缺段 {', '.join(missing_secs)}"
            f"（必需四段：{'/'.join(TASK_SECTIONS)}）→ {sheet_path}"
        ]
    if "MUST DO" not in TASK_SECTIONS:
        return "config-error", [
            "任务书校验：check-done-rules.json 的 task_sheet.required_sections 缺 MUST DO"
            "（节拍清单锚点不可移除/改名）→ 修改规则单源后需同步双实现测试"
        ]
    # MUST DO 块范围：从其标题到下一个同级/更高级标题
    start = headings["MUST DO"]
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if lines[i].strip().startswith("### "):
            end = i
            break
    item_re = re.compile(r"^\s*-\s*\[([ xX])\][^\n]*" + re.escape(TASK_ITEM_MARK))
    items: list[tuple[bool, str]] = []
    for line in lines[start + 1 : end]:
        m = item_re.match(line)
        if m:
            items.append((m.group(1).lower() == "x", line.strip()))
    if not items:
        return "no-item", [
            f"MUST DO 缺「{TASK_ITEM_MARK}」节拍清单项（不允许边写边想）→ {sheet_path}"
        ]
    unchecked = [label for done, label in items if not done]
    if unchecked:
        return "unchecked", [
            f"任务书校验：漏必落拍 {len(unchecked)}/{len(items)}（写后须全勾，否则本章判未完成）："
            + "；".join(unchecked)
        ]
    return "ok", []


def _classify_marks(
    done_dir: Path, nnn: str, chapter: int, required: list[str]
) -> tuple[list[str], list[str], list[str]]:
    """返回 (present, nonempty, missing)——single 模式与 sweep 共用。"""
    present: list[str] = []
    nonempty: list[str] = []
    missing: list[str] = []
    for mark in required:
        state, _w = classify_first(done_dir, nnn, chapter, f"_{mark}.done")
        if state == "present":
            present.append(mark)
        elif state == "nonempty":
            nonempty.append(mark)
        else:
            missing.append(mark)
    return present, nonempty, missing


def _chapter_gate_errors(project: Path, chapter: int) -> list[str]:
    """单章全量门禁错误（sweep 口径）：标记 + chapter.done + 报告 + 状态单 + 阶段/文件/内容门禁。"""
    errs: list[str] = []
    nnn = f"{chapter:03d}"
    done_dir = project / ".done"
    required = required_marks(chapter)
    state_rel = STATE_MARK.get("state_file", "记忆系统/_state.json")
    state_file = project / state_rel
    state_on = bool(STATE_MARK.get("auto_when_state_file", True)) and state_file.is_file()
    if state_on:
        required = required + [str(STATE_MARK.get("name", "state"))]
    present, nonempty, missing = _classify_marks(done_dir, nnn, chapter, required)
    if missing:
        errs.append(f"缺 {len(missing)} 项必需 .done：{'、'.join(missing)}")
    if nonempty:
        errs.append(f"{len(nonempty)} 项标记非空（标准=size0）：{'、'.join(nonempty)}")
    cstate, _ = classify_first(done_dir, nnn, chapter, "_chapter.done")
    if cstate == "missing":
        errs.append("缺 chapter.done")
    elif cstate == "nonempty":
        errs.append("chapter.done 非空（标准=size0）")
    report_status, report_msgs, _ = check_report(project, nnn, chapter, "zhuque" in present)
    errs.extend(report_msgs)
    if state_on and STATE_MARK.get("require_last_committed", True):
        try:
            with state_file.open(encoding="utf-8-sig") as fh:
                _st = json.load(fh)
            _last = _st.get("last_committed_chapter") if isinstance(_st, dict) else None
            if not (isinstance(_last, int) and not isinstance(_last, bool)
                    and -(2 ** 63) <= _last < 2 ** 63):
                errs.append("last_committed_chapter 不是整数")
            elif _last < chapter:
                errs.append(f"状态单落后：last_committed_chapter={_last} < 第{chapter}章")
        except (OSError, json.JSONDecodeError):
            errs.append(f"无法读取 {state_file}")
    errs.extend(check_phase_compress(project, chapter))
    errs.extend(check_file_gates(project, chapter))
    errs.extend(check_content_checks(project, chapter))
    return errs


def _scan_chapters(project: Path) -> list[int]:
    """扫描范围 = .done 章号 ∪ 正文章号（零填充/不填充双形名同收）。"""
    chs: set[int] = set()
    done_dir = project / ".done"
    if done_dir.is_dir():
        for f in done_dir.iterdir():
            # 任一 第N章_*.done 标记都算该章在场（不止 chapter.done）——只认 chapter.done
            # 会让「删 chapter.done+正文、留其余标记」的漂移章从 sweep 视野消失
            m = re.fullmatch(r"第(\d+)章_.*\.done", f.name)
            if m:
                v = _try_i32(m.group(1))
                if v is not None and v >= 1:
                    chs.add(v)
    body_dir = project / "正文"
    if body_dir.is_dir():
        for f in body_dir.iterdir():
            m = re.match(r"第(\d+)章", f.name)
            if m:
                v = _try_i32(m.group(1))
                if v is not None and v >= 1:
                    chs.add(v)
    return sorted(chs)


def sweep_project(project: Path) -> int:
    """--sweep：全量审计所有已闭环章（事后漂移兜底：改稿/删档案/删摘要不再逃逸核验）。"""
    chs = _scan_chapters(project)
    if not chs:
        print(f"【check-done --sweep】项目={project} 无可扫描章节（.done 与 正文 均无章号）")
        return 0
    print(f"【check-done --sweep】项目={project} 扫描 {len(chs)} 章（.done ∪ 正文）")
    all_errs: list[str] = []
    for ch in chs:
        errs = _chapter_gate_errors(project, ch)
        if errs:
            all_errs.append(f"第{ch}章：" + "；".join(errs))
    if all_errs:
        print(f"❌ sweep 发现 {len(all_errs)} 章异常（上限显示 50 条）：")
        for e in all_errs[:50]:
            print(f"  {e}")
        return 1
    print(f"✅ sweep 通过：{len(chs)} 章全部有效（标记/报告/状态单/阶段/文件/内容门禁）")
    return 0


def main() -> int:
    parser = _ArgParser(description="核验第 N 章写后流水线 .done 空标记")
    parser.add_argument("-p", "--project", required=True, help="项目（书名）目录")
    parser.add_argument("-c", "--chapter", type=_i64, default=None, help="章节号，如 12（--sweep 时可省略）")
    parser.add_argument(
        "--no-chapter-done",
        action="store_true",
        help="流水线中途检查：不要求 chapter.done（闭环宣称禁止使用）",
    )
    parser.add_argument(
        "--include-chapter-done",
        action="store_true",
        help="兼容别名：默认已要求 chapter.done",
    )
    parser.add_argument(
        "--soft-report",
        action="store_true",
        help="报告/正文交叉校验失败仅警告（闭环宣称禁止使用）",
    )
    parser.add_argument(
        "--strict-report",
        action="store_true",
        help="兼容别名：默认已硬校验报告",
    )
    parser.add_argument(
        "--allow-non-empty",
        action="store_true",
        help="仅限用户本地调试：非空标记仍视为存在（宿主/LLM 闭环核验禁止使用）",
    )
    parser.add_argument(
        "--require-task-sheet",
        action="store_true",
        help="写后闭环：校验细纲章节任务书四段齐全且必落拍全勾（缺则 exit1）",
    )
    parser.add_argument(
        "--sweep",
        action="store_true",
        help="全量审计：扫描所有已闭环章的标记/报告/状态单/阶段/文件/内容门禁（事后漂移兜底，不需要 --chapter）",
    )
    args = parser.parse_args()

    # 兼容：--strict-report 与默认硬校验一致；--include-chapter-done 与默认一致
    soft_report = bool(args.soft_report)
    require_chapter = not args.no_chapter_done

    chapter = args.chapter
    if not args.sweep and chapter is None:
        print("❌ 参数错误：缺章节号（-c/--chapter；--sweep 模式可省略）")
        return 1
    if chapter is not None and chapter < 1:
        print(f"❌ 章节号无效：{chapter}（应为 ≥1 的整数）")
        return 1

    project = Path(args.project).expanduser()
    if not project.is_absolute():
        project = Path.cwd() / project
    if not project.is_dir():
        print(f"❌ 项目目录不存在：{project}")
        return 1

    if args.sweep:
        _init_rules()  # sweep 也走规则单源（阶段/文件/内容门禁同口径）
        return sweep_project(project)

    done_dir = project / ".done"
    if not done_dir.is_dir():
        print(f"❌ 缺少 .done 目录：{done_dir}（项目可能未初始化写后流水线）")
        return 1

    _init_rules()  # 规则单源在项目/.done 检查后加载（对齐 ps1 诊断顺序）

    nnn = f"{chapter:03d}"
    required = required_marks(chapter)
    # P0-3：存在 记忆系统/_state.json → 追加 state 标记（无 state 文件的存量项目不追加）
    state_rel = STATE_MARK.get("state_file", "记忆系统/_state.json")
    state_file = project / state_rel
    state_on = bool(STATE_MARK.get("auto_when_state_file", True)) and state_file.is_file()
    state_errs: list[str] = []
    if state_on:
        required = required + [str(STATE_MARK.get("name", "state"))]
    present: list[str] = []
    nonempty: list[str] = []
    missing: list[str] = []
    name_conflicts: list[str] = []
    for mark in required:
        state, warns = classify_first(done_dir, nnn, chapter, f"_{mark}.done")
        name_conflicts.extend(warns)
        if state == "present":
            present.append(mark)
        elif state == "nonempty":
            if args.allow_non_empty:
                present.append(mark)
            else:
                nonempty.append(mark)
        else:
            missing.append(mark)

    chapter_state, chapter_warns = classify_first(done_dir, nnn, chapter, "_chapter.done")
    name_conflicts.extend(chapter_warns)
    has_chapter = chapter_state == "present" or (
        chapter_state == "nonempty" and args.allow_non_empty
    )
    has_zhuque = "zhuque" in present

    report_status, report_msgs, report_warns = check_report(
        project, nnn, chapter, has_zhuque
    )
    name_conflicts.extend(report_warns)
    report_fail = bool(report_msgs) and not soft_report

    report_mode = "soft" if soft_report else "hard"
    chapter_req = "required" if require_chapter else "skipped"
    print(f"【check-done】项目={project} 章节=第{nnn}章")
    print(
        f"必需标记数：{len(required)}（10 倍数章含 innovation；只认空标记 size=0；"
        f"chapter={chapter_req}；报告={report_mode}）"
    )
    print(f"已有（空）：{', '.join(present) if present else '（无）'}")
    print(f"非空无效：{', '.join(nonempty) if nonempty else '（无）'}")
    print(f"缺失：{', '.join(missing) if missing else '（无）'}")
    if chapter_state == "present":
        print("chapter.done：存在（空）")
    elif chapter_state == "nonempty":
        print(
            "chapter.done：存在但非空（无效）"
            if not args.allow_non_empty
            else "chapter.done：存在（非空，已兼容放行）"
        )
    else:
        print("chapter.done：不存在")
    print(f"报告校验：{report_status}（{report_mode}）")
    if state_on and STATE_MARK.get("require_last_committed", True):
        try:
            with state_file.open(encoding="utf-8-sig") as fh:
                _st = json.load(fh)
            # 顶层非对象（数组/标量）→ 与 last_committed 缺失同文案（中文兜底，不裸崩）
            _last = _st.get("last_committed_chapter") if isinstance(_st, dict) else None
            if not (isinstance(_last, int) and not isinstance(_last, bool)
                    and -(2 ** 63) <= _last < 2 ** 63):
                state_errs.append(f"状态单校验：last_committed_chapter 不是整数 → {state_file}")
            elif _last < chapter:
                state_errs.append(
                    f"状态单落后：last_committed_chapter={_last} < 第{chapter}章"
                    f"（先 state_commit commit --chapter {chapter} 再闭环）"
                )
        except (OSError, json.JSONDecodeError) as exc:
            state_errs.append(f"状态单校验：无法读取 {state_file}：{exc}")
    _state_line = (
        f"状态单：required（{state_rel} 存在）"
        if state_on
        else (
            "状态单：skipped（auto_when_state_file=false，走旧路径）"
            if not STATE_MARK.get("auto_when_state_file", True)
            else "状态单：skipped（无 _state.json，走旧路径）"
        )
    )
    print(_state_line)
    if args.require_task_sheet:
        task_status, task_errs = check_task_sheet(project, nnn, chapter)
        print(f"任务书校验：{task_status}（require-task-sheet）")
    else:
        task_status, task_errs = "skipped", []
    if name_conflicts:
        print("⚠️ 章号命名冲突：")
        for m in name_conflicts:
            print(f"  {m}")

    def print_report_msgs(prefix: str = "报告校验：") -> None:
        if not report_msgs:
            return
        print(prefix)
        for m in report_msgs:
            print(f"  {m}")

    if missing or nonempty:
        print()
        if missing:
            print(f"❌ 未闭环：缺 {len(missing)} 项必需 .done：{', '.join(missing)}")
        if nonempty:
            print(
                f"❌ 未闭环：{len(nonempty)} 项标记非空（标准=size0）：{', '.join(nonempty)}"
            )
            print("修复：清空对应 .done 文件内容（保留文件名），或删除后重写")
        if state_on and str(STATE_MARK.get("name", "state")) in missing:
            print(
                f"提示：缺 {str(STATE_MARK.get('name', 'state'))} → 先 draft --chapter N 生成事务、填 delta，再 commit --chapter N --input <事务文件>"
                "（派生一致性用 state_commit check 核验）"
            )
        if "zhuque" in missing:
            print(
                "提示：缺 zhuque → 须补跑 03_26 4.1b–4.1e 人工证据包（见 modules/03_26_功能模块.md）"
            )
        if has_chapter:
            print("异常：chapter.done 已存在但必需标记不齐/非空（疑似提前闭环/标记被删）")
        print("语义提醒：.done 齐全 ≠ 朱雀「人工>疑似」达标；达标以用户回传三态为准")
        if args.allow_non_empty:
            print("⚠️ 已启用 --allow-non-empty（仅限用户调试；宿主/LLM 禁止用此开关宣称闭环）")
        print_report_msgs("⚠️ 报告校验诊断：")
        print("下一步：主代理按漏步自愈矩阵补缺，或用户回复「补缺」/「写后」")
        return 1

    if require_chapter and not has_chapter:
        print()
        print("❌ 必需标记已齐，但缺有效 chapter.done（默认要求；中途检查用 --no-chapter-done）")
        print_report_msgs("⚠️ 报告校验诊断：")
        return 1

    if report_fail:
        print()
        print("❌ 报告校验未通过（默认硬校验；仅调试可用 --soft-report）：")
        for m in report_msgs:
            print(f"  {m}")
        return 1

    if state_errs:
        print()
        print("❌ 状态单校验未通过：")
        for m in state_errs:
            print(f"  {m}")
        return 1

    phase_errs = check_phase_compress(project, chapter)
    if phase_errs:
        print()
        print("❌ 阶段压缩校验未通过：")
        for m in phase_errs:
            print(f"  {m}")
        return 1

    file_gate_errs = check_file_gates(project, chapter)
    if file_gate_errs:
        print()
        print("❌ 文件门禁未通过（file_gates）：")
        for m in file_gate_errs:
            print(f"  {m}")
        return 1

    content_errs = check_content_checks(project, chapter)
    if content_errs:
        print()
        print("❌ 内容门禁未通过（content_checks）：")
        for m in content_errs:
            print(f"  {m}")
        return 1

    if task_errs:
        print()
        print("❌ 任务书校验未通过（--require-task-sheet）：")
        for m in task_errs:
            print(f"  {m}")
        print("修复：补写 细纲/第NNN章_细纲.md 任务书四段并勾选必落拍（模板见 templates/章节任务书模板.md）")
        return 1

    print()
    print(
        f"✅ 第{nnn}章必需空 .done 已齐（允许称流水线闭环；朱雀目标仍以用户回传三态为准）"
    )
    print(
        "对外汇报硬约定：必须分列「流水线闭环」与「朱雀三态/待检测」；"
        "禁止只贴 .done 或本脚本 exit0 冒充检测通过"
    )
    if args.allow_non_empty:
        print("⚠️ 已启用 --allow-non-empty（仅限用户调试；宿主/LLM 禁止用此开关宣称闭环）")
    if soft_report and report_msgs:
        print("⚠️ 报告校验警告（--soft-report 不阻断；闭环宣称禁止使用本开关）：")
        for m in report_msgs:
            print(f"  {m}")
    if not require_chapter and not has_chapter:
        print(
            "⚠️ 已启用 --no-chapter-done（仅限流水线中途检查；闭环宣称必须含 chapter.done）"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
